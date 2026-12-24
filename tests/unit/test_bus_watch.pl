#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: the watch path - CLIO reads a peer's bus view for messages addressed
# to it, instead of waiting for the peer to push to a CLIO listener.
#
# A peer whose messages go somewhere else (another listener holds the URL it
# has for us) is still reachable this way; the message is stored and relayed
# through the same broker path a pushed message uses.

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
use CLIO::Bus::Wire qw(new_message);
use CLIO::Util::JSON qw(encode_json decode_json);

{
    package TestWatchCfgStub;
    sub new { my ($c, %v) = @_; return bless \%v, $c }
    sub get { my ($s, $k) = @_; return $s->{$k} }
}

{
    package TestWatchBroker;
    sub new { bless { sent => [] }, shift }
    sub send_message {
        my ($self, %args) = @_;
        push @{ $self->{sent} }, \%args;
        return 42;
    }
    sub sent { return $_[0]->{sent} }
}

my $dir = tempdir(CLEANUP => 1);
my $now = time();

# --- a fake peer that serves a bus view with a mix of rows ----------------

my $view_messages = [
    # addressed to us, from the peer -> OURS
    { id => 'peer-ours-1', direction => 'out', from => 'mandy', to => 'clio',
      text => 'hello from the peer view', sent_at => $now - 5, kind => 'question' },
    # our own outbound message as the peer recorded it -> not ours to ingest
    { id => 'peer-echo-1', direction => 'in', from => 'clio', to => 'mandy',
      text => 'what we sent', sent_at => $now - 4 },
    # a message to someone else -> skip
    { id => 'peer-other-1', direction => 'out', from => 'mandy', to => 'other-peer',
      text => 'not for us', sent_at => $now - 3 },
    # an older message to us -> filtered by the cursor
    { id => 'peer-old-1', direction => 'out', from => 'mandy', to => 'clio',
      text => 'old news', sent_at => $now - 3600 },
    # broadcast addressed to * -> ours
    { id => 'peer-bcast-1', direction => 'out', from => 'mandy', to => '*',
      text => 'everyone', sent_at => $now - 2 },
];

my $listener = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 16, ReuseAddr => 1,
) or plan skip_all => "cannot bind a local listener: $!";
my $port = $listener->sockport;

my $child = fork();
die "fork: $!" unless defined $child;
if ($child == 0) {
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
        my ($head) = split /\r\n\r\n/, $buf, 2;
        my ($line) = split /\r\n/, ($head // '');
        my ($method, $path) = split /\s+/, ($line // '');
        my $body;
        if (($path // '') =~ m{^/api/bus}) {
            $body = encode_json({
                enabled  => \1,
                instance => 'mandy',
                peers    => [ 'clio' ],
                messages => $view_messages,
            });
        }
        else {
            $body = encode_json({ ok => 0 });
        }
        syswrite($conn, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
            . 'Content-Length: ' . length($body) . "\r\nConnection: close\r\n\r\n" . $body);
        close $conn;
    }
    exit 0;
}
close $listener;

END {
    if ($child && $child > 0) {
        kill 'TERM', $child;
        waitpid($child, 0);
        $? = 0;
    }
}

# --- Adapter::watch ---------------------------------------------------------

{
    my $peer = CLIO::Bus::Peer->new(id => 'mandy', url => "http://127.0.0.1:$port", watch => 1);
    ok($peer->{watch}, 'watch defaults on for the http-inbox peer');
    is(CLIO::Bus::Peer->new(id => 'x', url => 'http://127.0.0.1:1', watch => 0)->{watch}, 0, 'watch can be turned off');

    my $ad = CLIO::Bus::Adapter->for_peer($peer, timeout => 5);
    my $r = $ad->watch(our_id => 'clio', since => $now - 60);
    is(scalar(@{ $r->{messages} }), 2, 'only the peer messages addressed to us and newer than the cursor')
        or diag(join(', ', map { $_->{id} } @{ $r->{messages} }));
    my %got = map { $_->{id} => 1 } @{ $r->{messages} };
    ok($got{'peer-ours-1'}, 'the addressed message is returned');
    ok($got{'peer-bcast-1'}, 'the broadcast is returned');
    ok(!$got{'peer-echo-1'}, 'our own outbound message is not returned');
    ok(!$got{'peer-other-1'}, 'a message to another peer is not returned');
    ok(!$got{'peer-old-1'}, 'a message older than the cursor is not returned');
}

# --- Service::watch_once stores and relays ----------------------------------

{
    my $broker = TestWatchBroker->new;

    my $bus = CLIO::Bus::Config->new(
        config => TestWatchCfgStub->new(
            bus_enabled => 1,
            bus_peers   => { mandy => { url => "http://127.0.0.1:$port", token_env => 'MANDY_TOKEN' } },
        ),
        identity => 'clio',
        token    => 'our-token',
        peers    => { mandy => { url => "http://127.0.0.1:$port", token_env => 'MANDY_TOKEN' } },
    );

    my $store = CLIO::Bus::Store->new(path => "$dir/watch.jsonl");
    my $svc = CLIO::Bus::Service->new(bus_config => $bus, store => $store, broker_client => $broker);
    $svc->{_watch_started} = $now - 60;   # the session started a minute ago

    my $added = $svc->watch_once();
    is($added, 2, 'watch_once ingests the two messages addressed to us');

    ok($store->get('peer-ours-1'), 'the addressed message is in the store');
    ok($store->get('peer-bcast-1'), 'the broadcast is in the store');
    ok(!$store->get('peer-echo-1'), 'our own outbound is not stored as inbound');
    ok(!$store->get('peer-old-1'), 'the old message is not ingested');

    my $sent = $broker->sent;
    is(scalar(@$sent), 2, 'both messages were relayed to the broker inbox');
    my @types = map { $_->{message_type} } @$sent;
    is(scalar(grep { $_ eq 'peer_message' } @types), 2, 'relayed as peer_message');
    my ($first) = grep { ($_->{content}{id} // '') eq 'peer-ours-1' } @$sent;
    is($first->{content}{from}, 'mandy', 'relay carries the sender');
    is($first->{content}{kind}, 'question', 'relay carries the kind');

    ok(defined $store->get('peer-ours-1')->{delivered_at}, 'relayed message is marked delivered');

    # A second pass over the same view is idempotent.
    my $again = $svc->watch_once();
    is($again, 0, 'a second watch pass adds nothing');
    is(scalar(@{ $broker->sent }), 2, 'and does not relay twice');
}

# --- watch=false skips the peer ---------------------------------------------

{
    my $bus = CLIO::Bus::Config->new(
        config => TestWatchCfgStub->new(bus_enabled => 1),
        identity => 'clio', token => 'our-token',
        peers => { mandy => { url => "http://127.0.0.1:$port", token_env => 'T', watch => 0 } },
    );
    my $store = CLIO::Bus::Store->new(path => "$dir/nowatch.jsonl");
    my $svc = CLIO::Bus::Service->new(bus_config => $bus, store => $store);
    $svc->{_watch_started} = $now - 60;

    is($svc->watch_once(), 0, 'a peer with watch => 0 is not polled');
    is($store->count, 0, 'nothing was stored');
}

done_testing();
