# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Adapter::Script;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use File::Temp qw(tempfile);
use CLIO::Core::Logger qw(log_debug);
use CLIO::Util::JSON qw(encode_json decode_json);
use CLIO::Bus::Wire qw(to_wire);

=head1 NAME

CLIO::Bus::Adapter::Script - Plugin-supplied bus adapter for a non-HTTP peer

=head1 DESCRIPTION

For a peer whose protocol is not the built-in HTTP inbox. A plugin declares
`bus_adapters` in plugin.json:

  "bus_adapters": [
    { "name": "acme", "script": "bin/acme-adapter.pl",
      "operations": ["send", "probe", "setup"] }
  ]

The script is called with a JSON object on stdin and must print a JSON
object on stdout:

  { "operation": "send",  "peer": {...}, "message": {...} }
      -> { "ok": true|false, "error": "..." }

  { "operation": "probe", "peer": {...}, "our_id": "..." }
      -> { "reachable": true|false, "enabled": ..., "instance": "...",
           "peers": [...], "ours": true|false, "error": "..." }

  { "operation": "setup", "peer": {...}, "identity": "...",
    "listen": "...", "token_env": "..." }
      -> { "text": "...", "notes": ["..."] }

The peer object carries id, url, adapter, token_env, paths and the resolved
`token` value for that peer (the plugin is already trusted code). The script
inherits CLIO's environment, so it may also read the token env itself.

=cut

sub new {
    my ($class, %args) = @_;
    my $peer = $args{peer} or croak "peer required";
    my $spec = $args{spec} or croak "spec required";
    return bless {
        peer    => $peer,
        spec    => $spec,
        timeout => $args{timeout} || $spec->{timeout} || 15,
    }, $class;
}

sub _peer_payload {
    my ($self) = @_;
    my $p = $self->{peer};
    my $payload = {
        id        => $p->{id},
        url       => $p->{url},
        adapter   => $p->{adapter},
        token_env => $p->{token_env},
        inbox_path => $p->{inbox_path},
        view_path => $p->{view_path},
    };
    my $token = $p->can('token') ? $p->token : '';
    $payload->{token} = $token if defined $token && length $token;
    return $payload;
}

sub _run {
    my ($self, $payload) = @_;

    my $script = $self->{spec}{script};
    return { error => 'adapter has no script' } unless defined $script && length $script;
    return { error => "adapter script not found: $script" } unless -f $script;
    return { error => "adapter script not executable: $script" } unless -x $script;

    my $input = encode_json($payload);
    my $timeout = $self->{timeout} || 15;
    my $output = '';
    my $failed;

    # Pass the request through a real file rather than an in-memory scalar
    # handle: a PerlIO scalar is not a file descriptor, so it does not
    # survive exec() and the script would read an empty STDIN.
    my ($tmpfh, $tmpfile) = tempfile(UNLINK => 1);
    print $tmpfh $input;
    close $tmpfh;

    eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm($timeout);

        my $pid = open my $pipe, '-|';
        if (!defined $pid) {
            croak "Cannot fork: $!";
        }
        if ($pid == 0) {
            open STDIN, '<', $tmpfile;
            exec($script) or exit 127;
        }

        $output = do { local $/; <$pipe> };
        close $pipe;
        alarm(0);
    };
    unlink $tmpfile if defined $tmpfile && -e $tmpfile;
    if ($@) {
        $failed = $@ =~ /timeout/ ? "adapter script timed out after ${timeout}s" : "adapter script error: $@";
        alarm(0);
        return { error => $failed };
    }

    my $parsed = eval { decode_json($output || '') };
    if (!$parsed || ref($parsed) ne 'HASH') {
        my $snippet = substr(($output // ''), 0, 200);
        $snippet =~ s/\s+/ /g;
        return { error => "adapter script returned no JSON: $snippet" };
    }
    return $parsed;
}

=head2 send($message)

Deliver one outbound envelope through the plugin script. Never dies.

=cut

sub send {
    my ($self, $message) = @_;

    my $res = $self->_run({
        operation => 'send',
        peer      => $self->_peer_payload,
        message   => to_wire($message),
    });
    return { ok => $res->{ok} ? 1 : 0, error => ($res->{error} || '') };
}

=head2 probe(%args)

Liveness check through the plugin script.

=cut

sub probe {
    my ($self, %args) = @_;

    my $res = $self->_run({
        operation => 'probe',
        peer      => $self->_peer_payload,
        (defined $args{our_id} ? (our_id => $args{our_id}) : ()),
    });

    return {
        reachable => $res->{reachable} ? 1 : 0,
        enabled   => $res->{enabled},
        instance  => $res->{instance},
        peers     => (ref($res->{peers}) eq 'ARRAY' ? $res->{peers} : []),
        ours      => $res->{ours},
        error     => ($res->{error} || ''),
    };
}

=head2 setup(%args)

The peer-side setup text from the plugin script.

=cut

sub setup {
    my ($self, %args) = @_;

    my $res = $self->_run({
        operation => 'setup',
        peer      => $self->_peer_payload,
        identity  => $args{identity},
        listen    => $args{listen},
        token_env => $args{token_env},
    });

    return {
        text  => ($res->{text} || ''),
        notes => (ref($res->{notes}) eq 'ARRAY' ? $res->{notes} : []),
    };
}

sub close { return 1 }

1;
