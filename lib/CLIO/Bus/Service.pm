# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Service;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use IO::Socket::INET;
use IO::Select;
use File::Path qw(make_path);
use Fcntl qw(:flock);
use Time::HiRes qw(time);

use CLIO::Core::Logger qw(log_debug log_warning);
use CLIO::Util::JSON qw(encode_json decode_json);
use CLIO::Util::AtomicWrite qw(atomic_write);
use CLIO::Bus::Wire qw(from_wire to_wire new_message normalize_id);
use CLIO::Bus::Store;
use CLIO::Bus::Adapter;

=head1 NAME

CLIO::Bus::Service - The bus listener and outbox for one session

=head1 DESCRIPTION

Runs in a forked process beside the session (one per active session, the
same lifecycle as the coordination broker). Two loops, one process:

  inbound   POST /api/bus/inbox with a bearer token -> validate -> durable
            store -> 200 -> relay to the session's broker user inbox as a
            `peer_message`, so the manager sees it like any other participant
            message.
  outbound  pending rows in the store -> adapter->send -> delivered, or an
            attempt is recorded and the retry backoff doubles.

`GET /api/bus` answers with this instance's view (identity, peers,
participants, recent messages) for a peer's liveness check.

The store is the record; the wire is best-effort. A duplicate message id is
acknowledged and does not become a second turn.

=cut

my $IDLE_TIMEOUT   = 1.0;   # select timeout; one outbox pass per wake
my $OUTBOX_BACKOFF = 2.0;   # first retry delay after a failed pass
my $OUTBOX_BACKOFF_MAX = 60.0;
my $OUTBOX_MAX_ATTEMPTS = 20;   # give up on an outbound row after this many tries

sub new {
    my ($class, %args) = @_;

    my $bus_config = $args{bus_config} or croak "bus_config required";

    my $self = bless {
        bus_config    => $bus_config,
        store         => $args{store},
        broker_client => $args{broker_client},
        session_id    => $args{session_id},
        identity      => $bus_config->identity,
        parent_pid    => $args{parent_pid},   # the session process that forked us
        debug         => $args{debug} || 0,
        listener      => undef,
        _stopped      => 0,
        _outbox_retry_at => 0,
        _outbox_terminal => {},
        _outbox_peer_retry_at => {},
        _outbox_peer_failures => {},
        _outbox_failures => {},
        _inbound_retry_at => {},
        _inbound_failures => {},
        _lock_file    => $args{lock_file},
        last_error    => '',
        # The watch cursor starts when the service does: messages already in
        # the peer's view before this session joined are not replayed.
        _watch_started => time(),
    }, $class;

    $self->{store} ||= CLIO::Bus::Store->new(path => $bus_config->store_path);
    return $self;
}

sub identity { return $_[0]->{identity} }
sub store    { return $_[0]->{store} }

# -- token / auth -------------------------------------------------------

=head2 _secure_eq($a, $b)

Length-safe, constant-time-ish comparison for the bearer token.

=cut

sub _secure_eq {
    my ($a, $b) = @_;
    $a = '' unless defined $a;
    $b = '' unless defined $b;
    return 0 if length($a) != length($b);
    my $diff = 0;
    for my $i (0 .. length($a) - 1) {
        $diff |= ord(substr($a, $i, 1)) ^ ord(substr($b, $i, 1));
    }
    return $diff == 0;
}

=head2 authorize($presented)

True only for the configured token. An unset token refuses every message
(fail closed).

=cut

sub authorize {
    my ($self, $presented) = @_;
    my $expected = $self->{bus_config}->token;
    return 0 unless defined $expected && length $expected;
    return _secure_eq($presented, $expected) ? 1 : 0;
}

# -- lock file ----------------------------------------------------------

sub _lock_path {
    my ($self) = @_;
    return $self->{_lock_file} if $self->{_lock_file};
    my $port = $self->{bound_port} || $self->{bus_config}->listen_port;
    return $self->_lock_file_for_port($port);
}

sub _lock_file_for_port {
    my ($self, $port) = @_;
    return $self->{bus_config}->state_dir . "/listen-$port.lock";
}

=head2 check_lock($port)

Return the current listener owner record when the lock belongs to a live
process, or undef when the port is free (or the lock is stale). With no
argument, checks the port this service is bound to (or was configured to).

A service whose session process is gone is an orphan: its lock is stale even
though the service process itself may still be alive for a moment.

=cut

sub check_lock {
    my ($self, $port) = @_;
    my $path = defined $port ? $self->_lock_file_for_port($port) : $self->_lock_path;
    return undef unless -f $path;

    open my $fh, '<:encoding(UTF-8)', $path or return undef;
    my $json = do { local $/; <$fh> };
    close $fh;

    my $rec = eval { decode_json($json || '{}') };
    return undef unless ref($rec) eq 'HASH' && $rec->{pid};

    my $pid = $rec->{pid};
    return undef unless kill(0, $pid);   # stale lock - the process is gone
    return undef if $rec->{parent_pid} && !kill(0, $rec->{parent_pid});   # orphan
    return $rec;
}

=head2 _live_locks()

Every lock file in the state directory whose owner is alive. Stale lock
files (dead service, or a service whose session is gone) are removed as they
are found.

Returns: list of records, each with C<port> and C<file> added.

=cut

sub _live_locks {
    my ($self) = @_;

    my $dir = $self->{bus_config}->state_dir;
    my @live;
    return @live unless -d $dir;

    opendir my $dh, $dir or return @live;
    my @names = sort grep { /^listen-(\d+)\.lock$/ } readdir($dh);
    closedir $dh;

    for my $name (@names) {
        my ($port) = $name =~ /^listen-(\d+)\.lock$/;
        my $rec = $self->check_lock($port);
        if ($rec) {
            push @live, { %$rec, port => $port, file => "$dir/$name" };
        }
        else {
            unlink "$dir/$name";   # stale: the service or its session is gone
        }
    }

    return @live;
}

sub _write_lock {
    my ($self) = @_;
    my $path = $self->_lock_path;
    (my $dir = $path) =~ s{/[^/]+$}{};
    make_path($dir) if length($dir) && !-d $dir;
    atomic_write($path, encode_json({
        pid        => $$,
        parent_pid => $self->{parent_pid},
        identity   => $self->{identity},
        session_id => $self->{session_id} || '',
        listen     => ($self->{bound_listen} || $self->{bus_config}->listen),
        started_at => time(),
    }), mode => 0600);
    return 1;
}

sub _remove_lock {
    my ($self) = @_;
    my $path = $self->_lock_path;
    return unless -f $path;
    open my $fh, '<:encoding(UTF-8)', $path or return;
    my $json = do { local $/; <$fh> };
    close $fh;
    my $rec = eval { decode_json($json || '{}') };
    unlink $path if ref($rec) eq 'HASH' && ($rec->{pid} || 0) == $$;
}

# -- listener -----------------------------------------------------------

=head2 bind_listener()

Bind the listen socket. Returns the listener or undef.

Three outcomes:

  - a live bus with THIS identity already exists (on any port) -> this service
    does not bind: `joined` is set and `bound_listen` points at the existing
    bus. More than one CLIO session can be on the same bus, and the identity
    is what a peer addresses, not the port;
  - a free port was bound -> listener returned (`bound_listen` / `bound_port`
    carry it; the configured port first, then the next free ones when another
    bus, or some other program, is on the configured port);
  - nothing could be bound -> undef, with `last_error` set.

Stale lock files (dead service, or a service whose session process is gone)
are removed during the scan, so an orphaned listener cannot keep a port.

=cut

sub bind_listener {
    my ($self) = @_;

    my $host = $self->{bus_config}->listen_host;
    my $port = $self->{bus_config}->listen_port;

    my @live = $self->_live_locks;

    # 1. A live bus for this identity already exists: join it, do not bind.
    #    Checked before binding because the port may be a fallback one: a
    #    second start of the same session must join its own bus, not take
    #    8201, 8202, ... and leave a listener behind on every restart.
    my ($same) = grep {
        ($_->{identity} || '') eq $self->{identity}
            && (($_->{pid} || 0) != $$ || !$self->{_lock_written_by_me})
    } @live;

    if ($same && !$self->{_lock_written_by_me}) {
        $self->{joined}       = 1;
        $self->{joined_host}  = $same;
        $self->{bound_listen} = $same->{listen} || "$host:$same->{port}";
        $self->{bound_port}   = $same->{port};
        return undef;
    }

    # 2. Bind: the configured port first, then the next free ones.
    my %taken = map { $_->{port} => $_ } grep { ($_->{pid} || 0) != $$ } @live;
    my ($listener, $chosen, $foreign);

    for my $candidate ($port .. $port + 20) {
        next if $taken{$candidate};   # another CLIO bus holds this port

        my $sock = IO::Socket::INET->new(
            LocalAddr => $host,
            LocalPort => $candidate,
            Proto     => 'tcp',
            Listen    => 8,
            ReuseAddr => 1,
        );
        if ($sock) {
            $listener = $sock;
            $chosen   = $candidate;
            last;
        }
        $foreign ||= $candidate;   # in use by something that is not a CLIO bus
    }

    if (!$listener) {
        $self->{last_error} = "cannot listen on $host:$port: $!";
        return undef;
    }

    $self->{listener}     = $listener;
    $self->{bound_port}   = $chosen;
    $self->{bound_listen} = "$host:$chosen";
    $self->{port_note}    = (defined $foreign && $chosen != $port)
        ? "$host:$port is in use by another program; listening on $host:$chosen"
        : undef;
    $self->{_lock_written_by_me} = 1;
    eval { $self->_write_lock };
    return $listener;
}

=head2 bound_listen

The address the listener actually bound (which may differ from the configured
one when another bus was already on that port).

=cut

sub bound_listen { return $_[0]->{bound_listen} }
sub joined       { return $_[0]->{joined} ? 1 : 0 }

=head2 run()

Bind, then serve until stopped. This is the blocking loop the forked
session process runs.

=cut

sub run {
    my ($self) = @_;

    my $listener = $self->bind_listener;
    return 0 unless $listener;

    return $self->run_bound;
}

=head2 run_bound()

Serve until stopped, on an already-bound listener (L</bind_listener> was
called and the caller has already reported the result, e.g. over a pipe).
This is the blocking loop the forked session process runs.

The service is a child of the session: when the session process is gone the
loop ends and the lock is released. An orphaned listener (the terminal was
closed, the session was killed) must not hold a port or a lock for the rest
of the machine's uptime.

=cut

sub run_bound {
    my ($self) = @_;

    my $listener = $self->{listener};
    return 0 unless $listener;

    local $SIG{TERM} = sub { $self->{_stopped} = 1 };
    local $SIG{INT}  = sub { $self->{_stopped} = 1 };

    my $select = IO::Select->new($listener);
    my $next_watch = 0;

    while (!$self->{_stopped}) {
        # The session that forked us is gone: stop (see _stop_orphan).
        last if $self->_parent_gone();

        my @ready = $select->can_read($IDLE_TIMEOUT);
        for my $sock (@ready) {
            my $conn = $listener->accept
                or next;
            eval { $self->handle_connection($conn) };
            log_debug('Bus', "connection handler died: $@") if $@;
            eval { close $conn };
            $conn->close if ref($conn) && $conn->can('close') && !$@;
        }
        $self->outbox_once();
        $self->retry_pending_inbound();

        # Peers that do not push to this listener: read their bus views.
        if (time() >= $next_watch) {
            eval { $self->watch_once() };
            $next_watch = time() + 2;
        }
    }

    eval { $listener->close };
    $self->_remove_lock;
    return 1;
}

# True when the session process that forked this service is no longer alive.
# A service created directly (tests, run()) has no parent_pid and never
# reports gone.
sub _parent_gone {
    my ($self) = @_;
    my $parent = $self->{parent_pid};
    return 0 unless defined $parent && $parent > 1;
    return 1 unless kill(0, $parent);
    return 0;
}

sub stop { $_[0]->{_stopped} = 1 }

# -- HTTP ---------------------------------------------------------------

sub handle_connection {
    my ($self, $conn) = @_;

    my $req = $self->_read_request($conn);
    return unless $req;

    my ($status, $payload) = $self->handle_request($req);

    my $body = encode_json($payload);
    my $reason = $status == 200 ? 'OK'
        : $status == 400 ? 'Bad Request'
        : $status == 401 ? 'Unauthorized'
        : $status == 403 ? 'Forbidden'
        : $status == 404 ? 'Not Found'
        : 'Error';
    my $response = "HTTP/1.1 $status $reason\r\n"
        . "Content-Type: application/json\r\n"
        . 'Content-Length: ' . length($body) . "\r\n"
        . "Connection: close\r\n\r\n"
        . $body;
    eval { $conn->syswrite($response) };
    return;
}

sub _read_request {
    my ($self, $conn) = @_;

    my $buf = '';
    my $select = IO::Select->new($conn);
    my $deadline = time() + 5;

    my $read_more = sub {
        my $remaining = $deadline - time();
        return 0 if $remaining <= 0;
        return 0 unless $select->can_read($remaining);
        my $chunk = '';
        my $n = sysread($conn, $chunk, 65536);
        return 0 unless $n;
        $buf .= $chunk;
        return 1;
    };

    while (index($buf, "\r\n\r\n") < 0) {
        return undef unless $read_more->();
    }

    my ($head, $body) = split /\r\n\r\n/, $buf, 2;
    $body = '' unless defined $body;

    my ($request_line, @header_lines) = split /\r\n/, $head;
    my ($method, $path) = split /\s+/, ($request_line // '');

    my %headers;
    for my $line (@header_lines) {
        my ($k, $v) = split /:\s*/, $line, 2;
        next unless defined $v;
        $headers{lc $k} = $v;
    }

    my $length = $headers{'content-length'} || 0;
    while (length($body) < $length) {
        return undef unless $read_more->();
        if (index($buf, "\r\n\r\n") >= 0) {
            my (undef, $tail) = split /\r\n\r\n/, $buf, 2;
            $body = $tail if defined $tail;
            last if length($body) >= $length;
        }
    }

    return {
        method  => uc($method || ''),
        path    => ($path || '/'),
        headers => \%headers,
        body    => $body,
    };
}

=head2 handle_request($req)

Route one parsed request. Returns ($status, $payload_hashref). Pure enough
to test without a socket.

=cut

sub handle_request {
    my ($self, $req) = @_;

    my $path = $req->{path} || '/';
    $path =~ s/\?.*$//;

    if ($req->{method} eq 'GET' && $path eq '/api/bus') {
        return (200, $self->view);
    }

    if ($req->{method} eq 'POST' && $path eq '/api/bus/inbox') {
        return $self->handle_inbox($req);
    }

    return (404, { ok => 0, error => 'not found' });
}

sub handle_inbox {
    my ($self, $req) = @_;

    my $header = $req->{headers}{authorization} || '';
    my $token = $header =~ /^Bearer\s+(.+)$/i ? $1 : '';
    $token =~ s/^\s+|\s+$//g;

    unless ($self->authorize($token)) {
        return (401, { ok => 0, error => 'bad bus token' });
    }

    my $payload = eval { decode_json($req->{body} || '') };
    if ($@ || ref($payload) ne 'HASH') {
        return (400, { ok => 0, error => 'bad json' });
    }

    my $message = eval {
        from_wire($payload, direction => 'in', self_id => $self->{identity});
    };
    if (!$message) {
        my $err = $@ || 'invalid message';
        $err =~ s/\s+at\s+\S+\s+line\s+\d+.*$//s;
        return (400, { ok => 0, error => $err });
    }

    # Only a configured peer may put a message on this inbox.
    my $peers = $self->{bus_config}->peers;
    if (%$peers && !$peers->{ $message->{from} }) {
        return (403, { ok => 0, error => "unknown peer '$message->{from}'" });
    }

    my $is_new = $self->{store}->add($message);

    if ($is_new) {
        $self->_relay_inbound($message);
    }

    return (200, { ok => 1, id => $message->{id}, new => $is_new ? 1 : 0 });
}

=head2 _relay_inbound($message)

Hand a new inbound message to the session: a broker `send_message` to the
user inbox with `message_type = peer_message`. When it lands the store row
is marked delivered; when the broker is unreachable the row stays pending
for the next pass.

=cut

sub _relay_inbound {
    my ($self, $message) = @_;

    my $client = $self->{broker_client};
    unless ($client) {
        log_debug('Bus', "no broker client; $message->{id} stays pending");
        return 0;
    }

    my $content = {
        id          => $message->{id},
        from        => $message->{from},
        kind        => $message->{kind},
        text        => $message->{text},
        thread      => $message->{thread},
        in_reply_to => $message->{in_reply_to},
        sent_at     => $message->{sent_at},
    };

    my $ok = eval {
        my $id = $client->send_message(
            to           => 'user',
            message_type => 'peer_message',
            content      => $content,
        );
        $id ? 1 : 0;
    };
    if ($@) {
        log_debug('Bus', "broker relay failed: $@");
        return 0;
    }
    if (!$ok) {
        log_debug('Bus', "broker relay of $message->{id} was not acknowledged");
        return 0;
    }

    $self->{store}->mark_delivered($message->{id});
    return 1;
}

=head2 retry_pending_inbound()

Re-attempt the broker relay for inbound rows that were stored but never
handed to the session (e.g. the broker was down at the moment the message
arrived). Called on each outbox pass.

Each row backs off on its own schedule (2s doubling to 60s) so a broker
that is down is not hammered and the log does not grow by one record per
row per pass. A row is never dropped here: the session also reads the
store directly, and the relay is just the copy into the broker inbox.

=cut

sub retry_pending_inbound {
    my ($self) = @_;

    my $now = time();
    $self->{store}->refresh;
    my $pending = $self->{store}->pending('in');
    return 0 unless @$pending;

    # A disconnected client never recovers by itself. Try once per pass,
    # throttled by the client's own reconnect interval.
    my $client = $self->{broker_client};
    my $disconnected = $client ? eval { $client->{_disconnected} } : 0;
    if ($client && $disconnected && $client->can('reconnect')) {
        eval { $client->reconnect() };
    }

    my $relayed = 0;
    for my $m (@$pending) {
        last if $relayed >= 20;

        my $id = $m->{id};
        my $retry_at = $self->{_inbound_retry_at}{$id} || 0;
        next if $retry_at > $now;

        my $ok = $self->_relay_inbound($m);
        if ($ok) {
            delete $self->{_inbound_retry_at}{$id};
            delete $self->{_inbound_failures}{$id};
            $relayed++;
            next;
        }

        my $failures = $self->{_inbound_failures}{$id} = ($self->{_inbound_failures}{$id} || 0) + 1;
        my $delay = $OUTBOX_BACKOFF * (2 ** ($failures - 1));
        $delay = $OUTBOX_BACKOFF_MAX if $delay > $OUTBOX_BACKOFF_MAX;
        $self->{_inbound_retry_at}{$id} = $now + $delay;
    }
    return $relayed;
}

# -- watch --------------------------------------------------------------

=head2 watch_once()

Read the peers' bus views and ingest the messages they sent to this
identity that have not arrived on the listener.

A peer that pushes to our inbox delivers directly. This is the other
direction of the same relationship: CLIO connects to the peer's listener
(its bus view) and takes what is addressed to it. It matters when the peer
does not push to a CLIO address at all, or pushes to one that is not this
session (another listener holds the peer's configured URL).

Each message goes through the same path as a pushed one: stored
(idempotent by id), then relayed to the session's broker inbox.

Returns: how many new messages were ingested.

=cut

sub watch_once {
    my ($self) = @_;

    my $now = time();
    $self->{_watch_started} //= $now;

    my $peers = $self->{bus_config}->peers;
    my $added = 0;

    for my $peer_id (sort keys %$peers) {
        my $peer = $peers->{$peer_id};
        next unless $peer && $peer->{watch};

        my $adapter = CLIO::Bus::Adapter->for_peer($peer, timeout => 5);
        next unless $adapter && $adapter->can('watch');

        my $since = $self->{_watch_since}{$peer_id};
        $since = $self->{_watch_started} unless defined $since;
        $self->{_watch_since}{$peer_id} = $since;

        my $r = eval { $adapter->watch(our_id => $self->{identity}, since => $since) };
        next unless $r && ref($r->{messages}) eq 'ARRAY';

        # Advance the cursor first, with a small overlap: a message that lands
        # while we are reading is picked up on the next pass; the store makes
        # the overlap harmless (an id we already have is not added again).
        $self->{_watch_since}{$peer_id} = $now - 2 if !length($r->{error} // '');

        for my $payload (@{ $r->{messages} }) {
            my %p = %$payload;
            $p{to} = $self->{identity} if (($p{to} // '') eq '*');
            my $msg = eval { from_wire(\%p, direction => 'in', self_id => $self->{identity}) };
            next unless $msg;
            next if ($msg->{from} // '') eq $self->{identity};

            my $is_new = $self->{store}->add($msg);
            if ($is_new) {
                $self->_relay_inbound($msg);
                $added++;
            }
        }
    }

    return $added;
}

# -- outbox -------------------------------------------------------------

=head2 outbox_once()

Attempt every pending outbound message once. A peer that fails its first
message in a pass is skipped for the rest of the pass.

Returns: how many were delivered.

=cut

sub outbox_once {
    my ($self) = @_;

    $self->{store}->refresh;
    my $delivered = 0;
    my %failed;
    my $now = time();

    for my $message (@{ $self->{store}->pending('out') }) {
        my $id = $message->{id};
        next if $self->{_outbox_terminal}{$id};

        my $peer_id = $message->{to};
        next if $failed{$peer_id};
        next if ($self->{_outbox_peer_retry_at}{$peer_id} || 0) > $now;

        # A message addressed to this instance has no peer to reach. Refuse
        # it once instead of retrying it forever.
        if (defined $peer_id && $peer_id eq ($self->{identity} // '')) {
            $self->{store}->mark_attempt($id, "cannot send to self ('$peer_id')");
            $self->{_outbox_terminal}{$id} = 1;
            $failed{$peer_id} = 1;
            next;
        }

        my $peer = $self->{bus_config}->peer($peer_id);
        unless ($peer) {
            $self->{store}->mark_attempt($id, "unknown peer '$peer_id'");
            $self->{_outbox_terminal}{$id} = 1;
            $failed{$peer_id} = 1;
            next;
        }

        my $adapter = CLIO::Bus::Adapter->for_peer($peer, timeout => 10);
        unless ($adapter) {
            $self->{store}->mark_attempt($id, "no adapter '$peer->{adapter}'");
            $self->{_outbox_terminal}{$id} = 1;
            $failed{$peer_id} = 1;
            next;
        }

        my $result = eval { $adapter->send($message) };
        $result = { ok => 0, error => "$@" } if $@ || !$result;

        if ($result->{ok}) {
            $self->{store}->mark_delivered($id);
            delete $self->{_outbox_peer_retry_at}{$peer_id};
            delete $self->{_outbox_failures}{$id};
            $self->{_outbox_peer_failures}{$peer_id} = 0;
            $delivered++;
        } else {
            my $error = $result->{error} || 'delivery failed';
            my $attempts = $self->{_outbox_failures}{$id} = ($self->{_outbox_failures}{$id} || 0) + 1;
            my $peers_failed = $self->{_outbox_peer_failures}{$peer_id}
                = ($self->{_outbox_peer_failures}{$peer_id} || 0) + 1;
            $self->{store}->mark_attempt($id, $error);

            if ($attempts >= $OUTBOX_MAX_ATTEMPTS) {
                $self->{_outbox_terminal}{$id} = 1;
                log_warning('Bus', "giving up on outbound $id after $attempts attempts: $error");
            }
            else {
                my $delay = $OUTBOX_BACKOFF * (2 ** ($peers_failed - 1));
                $delay = $OUTBOX_BACKOFF_MAX if $delay > $OUTBOX_BACKOFF_MAX;
                $self->{_outbox_peer_retry_at}{$peer_id} = $now + $delay;
            }
            $failed{$peer_id} = 1;
        }
    }

    return $delivered;
}

# -- view ---------------------------------------------------------------

=head2 view()

This instance's bus view, for `GET /api/bus` and for `/bus status`.

=cut

sub view {
    my ($self) = @_;

    $self->{store}->refresh;
    my $peers = $self->{bus_config}->peers;
    my $recent = $self->{store}->recent(100);

    my @peer_rows;
    for my $id (sort keys %$peers) {
        my $peer = $peers->{$id};
        my ($last_in)  = sort { $b <=> $a } map { $_->{sent_at} } grep { $_->{from} eq $id } @$recent;
        my ($last_out) = sort { $b <=> $a } map { $_->{sent_at} } grep { $_->{to}   eq $id } @$recent;
        my $pending = scalar grep { ($_->{to} || '') eq $id && !defined $_->{delivered_at} } @$recent;
        push @peer_rows, {
            id          => $id,
            url         => $peer->{url},
            connected   => 0,
            last_in     => $last_in,
            last_out    => $last_out,
            pending     => $pending,
            last_error  => '',
        };
    }

    return {
        enabled   => 1,
        instance  => $self->{identity},
        peers     => [ map { $_->{id} } @peer_rows ],
        participants => [
            { id => $self->{identity}, role => 'instance', connected => 1 },
            (map { { id => $_->{id}, role => 'peer', connected => $_->{connected} } } @peer_rows),
        ],
        peer_rows => \@peer_rows,
        messages  => [
            map {
                {
                    id          => $_->{id},
                    from        => $_->{from},
                    to          => $_->{to},
                    kind        => $_->{kind},
                    text        => substr($_->{text}, 0, 500),
                    sent_at     => $_->{sent_at},
                    in_reply_to => $_->{in_reply_to},
                    thread      => $_->{thread},
                    direction   => $_->{direction},
                    delivered   => defined $_->{delivered_at} ? 1 : 0,
                }
            } @$recent
        ],
    };
}

1;
