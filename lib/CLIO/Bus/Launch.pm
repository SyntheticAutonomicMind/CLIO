# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Launch;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use POSIX qw(setsid);
use CLIO::Core::Logger qw(log_debug log_warning);
use CLIO::Util::JSON qw(encode_json decode_json);
use CLIO::Bus::Service;

=head1 NAME

CLIO::Bus::Launch - Start/stop the forked bus service for a session

=head1 DESCRIPTION

The bus service is a forked process beside the session (the same pattern as
the coordination broker in Commands::SubAgent::start_broker). This module
owns the fork, the terminal detach, and the startup handshake (a pipe the
child writes `OK <identity>` or `ERR: <reason>` to, so the session can tell
the person why a listen address was refused).

=cut

sub default_log_path {
    my ($class, $session_id) = @_;
    $session_id = 'session' unless defined $session_id && length $session_id;
    (my $safe = $session_id) =~ s/[^A-Za-z0-9_-]/_/g;
    return "/tmp/clio-bus-$safe.log";
}

=head2 start_service(%args)

Fork the bus service for a session.

Arguments:
- bus_config   - CLIO::Bus::Config (required)
- session_id   - coordination session id (required; names the broker socket)
- log_path     - where the child's stdout/stderr go (default /tmp/clio-bus-<id>.log)
- debug        - 1/0

Returns: { ok => 1, pid => $pid, identity => $identity, log_path => ... }
         or { ok => 0, error => '...' }

=cut

sub start_service {
    my ($class, %args) = @_;

    my $bus_config = $args{bus_config} or croak "bus_config required";
    my $session_id = $args{session_id} or croak "session_id required";
    my $debug      = $args{debug} || 0;
    my $log_path   = $args{log_path} || $class->default_log_path($session_id);

    pipe(my $reader, my $writer) or croak "pipe: $!";

    my $session_pid = $$;   # the session process; the service stops when it is gone

    my $pid = fork();
    croak "fork: $!" unless defined $pid;

    if ($pid == 0) {
        # --- child: the bus service ---
        close $reader;

        eval {
            require CLIO::Compat::Terminal;
            CLIO::Compat::Terminal::reset_terminal();
        };

        open(STDERR, '>>', $log_path) or die "Cannot open $log_path: $!";
        open(STDOUT, '>&STDERR') or die "Cannot dup STDERR: $!";
        autoflush STDERR 1;
        autoflush STDOUT 1;
        close(STDIN);
        eval { setsid() };
        open(STDIN, '<', '/dev/null');

        my $client;
        eval {
            require CLIO::Coordination::Client;
            $client = CLIO::Coordination::Client->new(
                session_id => $session_id,
                agent_id   => 'bus',
                task       => 'inter-agent bus',
                debug      => $debug,
            );
        };
        # A missing broker is not fatal for the listener: inbound rows stay
        # pending in the store and are relayed once the broker is reachable.

        my $svc = eval {
            CLIO::Bus::Service->new(
                bus_config    => $bus_config,
                broker_client => $client,
                session_id    => $session_id,
                parent_pid    => $session_pid,
                debug         => $debug,
            );
        };
        if (!$svc) {
            my $err = $@ || 'could not construct the bus service';
            $err =~ s/\s+at\s+\S+\s+line\s+\d+.*$//s;
            print $writer "ERR: $err\n";
            close $writer;
            exit 1;
        }

        my $listener = $svc->bind_listener;
        if (!$listener) {
            if ($svc->joined) {
                # A live bus with this identity already serves the address:
                # this session joins it instead of binding a second time.
                my $owner = $svc->{joined_host} || {};
                print $writer "JOINED $svc->{identity} $svc->{bound_listen} "
                    . (($owner->{pid} || 0) . " " . ($owner->{session_id} || '')) . "\n";
                close $writer;
                exit 0;
            }
            print $writer "ERR: " . ($svc->{last_error} || 'could not bind the listen address') . "\n";
            close $writer;
            exit 1;
        }

        print $writer "OK $svc->{identity} $svc->{bound_listen} $svc->{bound_port}"
            . (defined $svc->{port_note} ? " | $svc->{port_note}" : '') . "\n";
        close $writer;

        $svc->run_bound();
        exit 0;
    }

    # --- parent: wait for the startup handshake ---
    close $writer;
    my $line = <$reader>;
    close $reader;
    $line = '' unless defined $line;
    chomp $line;

    if ($line =~ /^OK\s+(\S+)\s+(\S+)\s+(\d+)(?:\s*\|\s*(.*))?$/) {
        return { ok => 1, pid => $pid, identity => $1,
                 listen => $2, port => $3, note => $4,
                 log_path => $log_path };
    }

    if ($line =~ /^JOINED\s+(\S+)\s+(\S+)\s+(\d+)\s*(\S*)/) {
        # No child to keep: the session joined an existing bus, whose
        # listener delivers inbound messages. The joined session reads the
        # shared store for them (see Chat::_poll_bus_inbound).
        waitpid($pid, 0);
        $? = 0;
        return { ok => 1, joined => 1, identity => $1, listen => $2,
                 host_pid => $3, host_session => $4, log_path => $log_path };
    }

    my ($err) = $line =~ /^ERR:\s*(.*)$/;
    $err = 'bus service did not start' unless defined $err && length $err;
    waitpid($pid, 0);
    $? = 0;
    return { ok => 0, error => $err, log_path => $log_path };
}

=head2 service_record($lock_file)

The listener owner record when the lock names a live process, or undef.

=cut

sub service_record {
    my ($class, $lock_file) = @_;
    return undef unless defined $lock_file && -f $lock_file;
    open my $fh, '<:encoding(UTF-8)', $lock_file or return undef;
    my $json = do { local $/; <$fh> };
    close $fh;
    my $rec = eval { decode_json($json || '{}') };
    return undef unless ref($rec) eq 'HASH' && $rec->{pid};
    return undef unless kill(0, $rec->{pid});
    return $rec;
}

=head2 stop_service($lock_file)

Stop the service named by the lock file (SIGTERM its pid) and remove the
lock. Returns 1 when a live service was stopped, 0 when there was none.

=cut

sub stop_service {
    my ($class, $lock_file) = @_;
    my $rec = $class->service_record($lock_file);
    return 0 unless $rec;
    kill('TERM', $rec->{pid});
    for (1 .. 20) {
        last unless kill(0, $rec->{pid});
        select(undef, undef, undef, 0.05);
    }
    unlink $lock_file if -f $lock_file;
    return 1;
}

1;
