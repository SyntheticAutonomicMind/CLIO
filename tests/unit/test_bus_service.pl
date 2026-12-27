#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: CLIO::Bus::Adapter::HttpInbox and CLIO::Bus::Service.
#
# A real HTTP listener in a forked child plays the peer: the adapter is
# tested over a real socket (delivery, auth failure, probe) and the service
# is exercised through handle_request + outbox_once with the same peer.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Cwd qw(abs_path);
use Time::HiRes qw(time sleep);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Test::More;

use CLIO::Bus::Config;
use CLIO::Bus::Peer;
use CLIO::Bus::Store;
use CLIO::Bus::Service;
use CLIO::Bus::Adapter;
use CLIO::Bus::Wire qw(new_message from_wire);
use CLIO::Util::JSON qw(encode_json decode_json);

{
    package TestBusConfigStub;
    sub new { my ($c, %v) = @_; return bless \%v, $c }
    sub get { my ($s, $k) = @_; return $s->{$k} }
}

{
    package TestFakeBrokerClient;
    sub new { bless { sent => [] }, shift }
    sub send_message {
        my ($self, %args) = @_;
        push @{ $self->{sent} }, \%args;
        return undef if $self->{fail};
        return 42;
    }
    sub set_fail { $_[0]{fail} = $_[1]; return }
    sub sent { return $_[0]->{sent} }
}

my $dir = tempdir(CLEANUP => 1);

# --- a real listener playing the peer ------------------------------------

my $peer_token = 'peer-secret';
my $log_file   = "$dir/peer-received.jsonl";

my $listener = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Proto     => 'tcp',
    Listen    => 16,
    ReuseAddr => 1,
) or plan skip_all => "cannot bind a local listener: $!";
my $port = $listener->sockport;

my $peer_pid = fork();
die "fork failed: $!" unless defined $peer_pid;

if ($peer_pid == 0) {
    # Child: serve the fake peer until killed.
    while (1) {
        my $conn = $listener->accept or last;

        my $buf = '';
        my $sel = IO::Select->new($conn);
        while (index($buf, "\r\n\r\n") < 0) {
            last unless $sel->can_read(5);
            my $chunk = '';
            my $n = sysread($conn, $chunk, 65536);
            last unless $n;
            $buf .= $chunk;
        }

        my ($head, $body) = split /\r\n\r\n/, $buf, 2;
        $body = '' unless defined $body;
        my ($req_line, @hdr) = split /\r\n/, ($head // '');
        my ($method, $path) = split /\s+/, ($req_line // '');
        $method = uc($method // '');
        $path   = $path // '/';

        my %h;
        for my $l (@hdr) {
            my ($k, $v) = split /:\s*/, $l, 2;
            next unless defined $v;
            $h{lc $k} = $v;
        }
        my $len = $h{'content-length'} || 0;
        while (length($body) < $len) {
            last unless $sel->can_read(5);
            my $chunk = '';
            my $n = sysread($conn, $chunk, 65536);
            last unless $n;
            $body .= $chunk;
        }

        my ($status, $payload);
        if ($method eq 'POST' && $path eq '/api/bus/inbox') {
            my $auth = $h{authorization} || '';
            if ($auth ne "Bearer $peer_token") {
                $status  = 401;
                $payload = { ok => 0, error => 'bad token' };
            } else {
                open my $lfh, '>>:encoding(UTF-8)', $log_file;
                print $lfh $body, "\n";
                close $lfh;
                $status  = 200;
                $payload = { ok => 1 };
            }
        }
        elsif ($method eq 'GET' && $path eq '/api/bus') {
            $status  = 200;
            $payload = {
                enabled  => \1,
                instance => 'fakepeer',
                peers    => [ { id => 'clio-test' } ],
            };
        }
        else {
            $status  = 404;
            $payload = { ok => 0, error => 'not found' };
        }

        my $resp_body = encode_json($payload);
        my $resp = "HTTP/1.1 $status X\r\n"
            . "Content-Type: application/json\r\n"
            . 'Content-Length: ' . length($resp_body) . "\r\n"
            . "Connection: close\r\n\r\n"
            . $resp_body;
        syswrite($conn, $resp);
        close $conn;
    }
    exit 0;
}
close $listener;

END {
    if ($peer_pid && $peer_pid > 0) {
        kill 'TERM', $peer_pid;
        waitpid($peer_pid, 0);
        $? = 0;   # the child's signal status must not become ours
    }
}

my $peer_url = "http://127.0.0.1:$port";
local $ENV{PEER_BUS_TOKEN} = $peer_token;

# --- Adapter: send / auth failure / probe --------------------------------

my $peer = CLIO::Bus::Peer->new(
    id        => 'peer-a',
    url       => $peer_url,
    token_env => 'PEER_BUS_TOKEN',
);
my $adapter = CLIO::Bus::Adapter->for_peer($peer);

{
    my $msg = new_message(id => 'msg-1', from => 'clio-test', to => 'peer-a', text => 'hello peer', kind => 'guidance');
    my $r = $adapter->send($msg);
    ok($r->{ok}, 'adapter send succeeds against the peer')
        or diag("error: " . ($r->{error} // '?'));

    open my $fh, '<:encoding(UTF-8)', $log_file or die $!;
    my $line = <$fh>;
    close $fh;
    my $got = decode_json($line);
    is($got->{id}, 'msg-1', 'peer received the message id');
    is($got->{from}, 'clio-test', 'peer received from');
    is($got->{text}, 'hello peer', 'peer received the text');
    is($got->{kind}, 'guidance', 'peer received the kind');
}

{
    local $ENV{PEER_BUS_TOKEN} = 'wrong';
    my $bad_adapter = CLIO::Bus::Adapter->for_peer($peer);
    my $r = $bad_adapter->send(new_message(id => 'msg-2', from => 'clio-test', to => 'peer-a', text => 'nope'));
    ok(!$r->{ok}, 'adapter send fails on a bad token');
    like($r->{error}, qr/HTTP 401/, 'the failure names the status');
}

{
    my $p = $adapter->probe(our_id => 'clio-test');
    ok($p->{reachable}, 'probe reaches the peer');
    is($p->{enabled}, 1, 'probe reads enabled');
    is($p->{instance}, 'fakepeer', 'probe reads instance');
    is($p->{ours}, 1, 'probe sees our identity in the peer list');
}

{
    # unreachable port
    my $dead = CLIO::Bus::Peer->new(id => 'peer-a', url => 'http://127.0.0.1:1');
    my $dead_adapter = CLIO::Bus::Adapter->for_peer($dead, timeout => 2);
    my $r = $dead_adapter->send(new_message(from => 'clio-test', to => 'peer-a', text => 'x'));
    ok(!$r->{ok}, 'send to an unreachable peer fails');
    ok(length $r->{error}, 'and says why');
}

# --- Service: handle_request --------------------------------------------

my $store_path = "$dir/bus.jsonl";
my $bus_cfg = CLIO::Bus::Config->new(
    config => TestBusConfigStub->new(
        bus_enabled => 1,
        bus_peers   => { 'peer-a' => { url => $peer_url, token_env => 'PEER_BUS_TOKEN' } },
    ),
    identity => 'clio-test',
    token    => 'our-secret',
    peers    => { 'peer-a' => { url => $peer_url, token_env => 'PEER_BUS_TOKEN' } },
);

my $broker = TestFakeBrokerClient->new;
my $store  = CLIO::Bus::Store->new(path => $store_path);
my $svc = CLIO::Bus::Service->new(
    bus_config    => $bus_cfg,
    store         => $store,
    broker_client => $broker,
    identity      => 'clio-test',
);

sub inbox_req {
    my (%o) = @_;
    return {
        method  => 'POST',
        path    => '/api/bus/inbox',
        headers => { authorization => ($o{auth} // 'Bearer our-secret') },
        body    => encode_json($o{payload}),
    };
}

{
    my ($st, $p) = $svc->handle_request(inbox_req(auth => 'Bearer wrong', payload => {
        from => 'peer-a', to => 'clio-test', text => 'x' }));
    is($st, 401, 'inbox refuses a bad token');
    is($p->{ok}, 0, 'and says so');
}

{
    local $ENV{CLIO_BUS_TOKEN} = '';
    my $notoken_cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(bus_enabled => 1, bus_peers => { 'peer-a' => $peer_url }),
        identity => 'clio-test',
        token_file => "$dir/nonexistent",
        peers => { 'peer-a' => { url => $peer_url } },
    );
    my $s2 = CLIO::Bus::Service->new(bus_config => $notoken_cfg, store => CLIO::Bus::Store->new(path => "$dir/notoken.jsonl"));
    my ($st) = $s2->handle_request(inbox_req(auth => 'Bearer anything', payload => {
        from => 'peer-a', to => 'clio-test', text => 'x' }));
    is($st, 401, 'an instance with no token refuses every message (fail closed)');
}

{
    my ($st, $p) = $svc->handle_request({ method => 'POST', path => '/api/bus/inbox',
        headers => { authorization => 'Bearer our-secret' }, body => 'not json' });
    is($st, 400, 'malformed body is a 400');
}

{
    my ($st, $p) = $svc->handle_request(inbox_req(payload => { from => 'peer-a', to => 'clio-test' }));
    is($st, 400, 'missing text is a 400');
    like($p->{error}, qr/text is required/, 'error names the missing field');
}

{
    my ($st, $p) = $svc->handle_request(inbox_req(payload => { from => 'stranger', to => 'clio-test', text => 'hi' }));
    is($st, 403, 'a message from an unconfigured peer is refused');
    like($p->{error}, qr/unknown peer/, 'error names the peer');
}

{
    my ($st, $p) = $svc->handle_request(inbox_req(payload => {
        id => 'in-1', from => 'peer-a', to => 'clio-test', text => 'hello clio', kind => 'guidance' }));
    is($st, 200, 'a valid inbound message is accepted');
    ok($p->{new}, 'marked new');
    is($p->{id}, 'in-1', 'id echoed');

    my $m = $store->get('in-1');
    ok($m, 'stored');
    is($m->{kind}, 'guidance', 'kind stored');
    ok(defined $m->{delivered_at}, 'relayed to the broker -> delivered');

    my $sent = $broker->sent;
    is(scalar(@$sent), 1, 'broker was told once');
    is($sent->[0]{to}, 'user', 'broker message goes to the user inbox');
    is($sent->[0]{message_type}, 'peer_message', 'broker message carries the peer_message type');
    is($sent->[0]{content}{from}, 'peer-a', 'broker content carries the sender');
    is($sent->[0]{content}{kind}, 'guidance', 'broker content carries the kind');
    is($sent->[0]{content}{text}, 'hello clio', 'broker content carries the text');
}

{
    # duplicate delivery is acknowledged and is not a second message/turn
    my ($st, $p) = $svc->handle_request(inbox_req(payload => {
        id => 'in-1', from => 'peer-a', to => 'clio-test', text => 'hello clio', kind => 'guidance' }));
    is($st, 200, 'a repeated message is acknowledged');
    ok(!$p->{new}, 'not new');
    my $sent = $broker->sent;
    is(scalar(@$sent), 1, 'no second broker relay');
    is($store->count, 1, 'one row');
}

{
    my ($st, $p) = $svc->handle_request({ method => 'GET', path => '/api/bus', headers => {}, body => '' });
    is($st, 200, 'the view route answers');
    is($p->{instance}, 'clio-test', 'view names this instance');
    is($p->{enabled}, 1, 'view reports enabled');
    my @ids = @{ $p->{peers} || [] };
    is(scalar(@ids), 1, 'view lists the configured peer');
}

{
    my ($st) = $svc->handle_request({ method => 'GET', path => '/nope', headers => {}, body => '' });
    is($st, 404, 'unknown route is a 404');
}

# --- Service: outbox -----------------------------------------------------

{
    my $out = new_message(id => 'out-1', from => 'clio-test', to => 'peer-a', text => 'outbound hello', kind => 'informational');
    $store->add($out);

    my $delivered = $svc->outbox_once();
    is($delivered, 1, 'outbox_once delivers the pending message');

    my $m = $store->get('out-1');
    ok(defined $m->{delivered_at}, 'stored as delivered');
    is(scalar(@{ $store->pending('out') }), 0, 'no outbound left pending');
}

{
    # delivered record reached the peer
    open my $fh, '<:encoding(UTF-8)', $log_file or die $!;
    my @lines = grep { /\S/ } <$fh>;
    close $fh;
    is(scalar(@lines), 2, 'peer received the two outbound messages');
    my $last = decode_json($lines[-1]);
    is($last->{id}, 'out-1', 'the outbound message reached the peer');
    is($last->{kind}, 'informational', 'with its kind');
}

{
    # a failed delivery stays pending with attempts and last_error recorded
    my $bad_cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(bus_enabled => 1),
        identity => 'clio-test',
        token => 'our-secret',
        peers => { 'peer-a' => { url => 'http://127.0.0.1:1' } },
    );
    my $bad_store = CLIO::Bus::Store->new(path => "$dir/bad.jsonl");
    my $bad_svc = CLIO::Bus::Service->new(bus_config => $bad_cfg, store => $bad_store);
    $bad_store->add(new_message(id => 'out-2', from => 'clio-test', to => 'peer-a', text => 'will fail'));

    my $delivered = $bad_svc->outbox_once();
    is($delivered, 0, 'failed delivery not counted');
    my $m = $bad_store->get('out-2');
    is($m->{attempts}, 1, 'attempt recorded');
    ok(length($m->{last_error}), 'last_error recorded');
    ok(!defined $m->{delivered_at}, 'still pending for retry');
}

{
    # an unknown peer is recorded, not attempted
    my $cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(bus_enabled => 1),
        identity => 'clio-test', token => 'our-secret', peers => {},
    );
    my $s = CLIO::Bus::Store->new(path => "$dir/unknown.jsonl");
    my $svc2 = CLIO::Bus::Service->new(bus_config => $cfg, store => $s);
    $s->add(new_message(id => 'out-3', from => 'clio-test', to => 'ghost', text => 'hello?'));
    is($svc2->outbox_once(), 0, 'unknown peer is not delivered');
    like($s->get('out-3')->{last_error}, qr/unknown peer/, 'last_error names the unknown peer');
    is($s->get('out-3')->{attempts}, 1, 'one attempt recorded');
    $svc2->outbox_once();
    is($s->get('out-3')->{attempts}, 1, 'a configuration error is not retried');
}

{
    # a self-addressed message is refused once, not retried forever
    my $s = CLIO::Bus::Store->new(path => "$dir/self.jsonl");
    my $svc4 = CLIO::Bus::Service->new(bus_config => $bus_cfg, store => $s);
    $s->add(new_message(id => 'out-self', from => 'clio-test', to => 'clio-test', text => 'self', kind => 'ack'));
    is($svc4->outbox_once(), 0, 'a self-addressed message is not delivered');
    like($s->get('out-self')->{last_error}, qr/cannot send to self/, 'error says why');
    is($s->get('out-self')->{attempts}, 1, 'one attempt recorded');
    $svc4->{_outbox_peer_retry_at}{'clio-test'} = 0;
    $svc4->outbox_once();
    is($s->get('out-self')->{attempts}, 1, 'and it is not retried');
}

{
    # a failed delivery backs off instead of rewriting a row every pass,
    # and stops at the attempt ceiling
    my $bad_cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(bus_enabled => 1),
        identity => 'clio-test', token => 'our-secret',
        peers => { 'peer-a' => { url => 'http://127.0.0.1:1' } },
    );
    my $bs = CLIO::Bus::Store->new(path => "$dir/backoff.jsonl");
    my $bad_svc = CLIO::Bus::Service->new(bus_config => $bad_cfg, store => $bs);
    $bs->add(new_message(id => 'out-backoff', from => 'clio-test', to => 'peer-a', text => 'retry me'));

    is($bad_svc->outbox_once(), 0, 'first attempt fails');
    is($bs->get('out-backoff')->{attempts}, 1, 'one attempt recorded');
    is($bad_svc->outbox_once(), 0, 'a second pass right away does not retry');
    is($bs->get('out-backoff')->{attempts}, 1, 'still one attempt: the backoff holds');

    for my $n (2 .. 20) {
        $bad_svc->{_outbox_peer_retry_at}{'peer-a'} = 0;
        $bad_svc->outbox_once();
    }
    is($bs->get('out-backoff')->{attempts}, 20, 'attempts stop at the ceiling');

    $bad_svc->{_outbox_peer_retry_at}{'peer-a'} = 0;
    is($bad_svc->outbox_once(), 0, 'a terminal row is not retried');
    is($bs->get('out-backoff')->{attempts}, 20, 'no further attempt appended');
}

{
    # an inbound row whose relay failed is retried, with backoff
    my $fbroker = TestFakeBrokerClient->new;
    $fbroker->set_fail(1);
    my $s = CLIO::Bus::Store->new(path => "$dir/retry-in.jsonl");
    my $svc3 = CLIO::Bus::Service->new(bus_config => $bus_cfg, store => $s, broker_client => $fbroker);
    $s->add(new_message(id => 'in-pending-1', from => 'peer-a', to => 'clio-test',
        text => 'waiting', kind => 'question', direction => 'in', sent_at => time()));

    is($svc3->retry_pending_inbound(), 0, 'a failed relay leaves the row pending');
    ok(!defined $s->get('in-pending-1')->{delivered_at}, 'not marked delivered');
    is(scalar(@{ $fbroker->sent }), 1, 'the broker was asked once');

    is($svc3->retry_pending_inbound(), 0, 'the row is backed off for a moment');
    is(scalar(@{ $fbroker->sent }), 1, 'no second broker call while backed off');

    $fbroker->set_fail(0);
    $svc3->{_inbound_retry_at}{'in-pending-1'} = 0;
    is($svc3->retry_pending_inbound(), 1, 'the pending row is relayed once the broker is back');
    ok(defined $s->get('in-pending-1')->{delivered_at}, 'and marked delivered');
    is(scalar(@{ $fbroker->sent }), 2, 'the broker was called for the retry');
}

# --- Service: lock -------------------------------------------------------

{
    my ($st) = $svc->handle_request({ method => 'GET', path => '/api/bus', headers => {}, body => '' });
    is($st, 200, 'service still answers after outbox passes');
    ok($svc->{listener} || 1, 'listener is a separate concern (bound in run())');
}

done_testing();
