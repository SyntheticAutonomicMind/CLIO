#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: the three bugs behind a bus session that could not reach MANDY.
#
#   1. A restart of the same session bound 8201, 8202, ... instead of joining
#      its own bus, because the identity join only looked at the configured
#      port (and the configured port was held by a non-CLIO listener).
#   2. An orphaned bus service (its session process gone) kept its lock and
#      its port, so every later session was pushed to a new port.
#   3. The peer token was read from the env only. A session started without
#      sourcing the env file sent no Authorization header (401 from the peer).

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use IO::Socket::INET;
use Cwd qw(abs_path);
use Time::HiRes qw(sleep);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');

use Test::More;

use CLIO::Bus::Config;
use CLIO::Bus::Service;
use CLIO::Bus::Peer;
use CLIO::Util::JSON qw(encode_json decode_json);

{
    package TestOrphanCfgStub;
    sub new { my ($c, %v) = @_; return bless \%v, $c }
    sub get { my ($s, $k) = @_; return $s->{$k} }
}

my $home = tempdir(CLEANUP => 1);
local $ENV{HOME} = $home;
make_path("$home/.clio/bus");

sub free_port {
    my $sock = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 1, ReuseAddr => 1,
    ) or die "no ephemeral port: $!";
    my $port = $sock->sockport;
    close $sock;
    return $port;
}

# --- 1. configured port held by a non-CLIO listener: bind next, then JOIN --

{
    my $blocked = free_port();
    my $foreign = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => $blocked, Proto => 'tcp', Listen => 1, ReuseAddr => 1,
    ) or plan skip_all => "cannot hold port $blocked: $!";

    my $bus = CLIO::Bus::Config->new(
        config => TestOrphanCfgStub->new(bus_enabled => 1),
        identity => 'clio-joinme',
        listen   => "127.0.0.1:$blocked",
        token    => 'tok',
        peers    => { 'peer-a' => { url => 'http://127.0.0.1:1' } },
    );

    my $svc1 = CLIO::Bus::Service->new(bus_config => $bus, session_id => 'sess-1');
    my $l1 = $svc1->bind_listener;
    ok($l1, 'first service binds a listener')
        or diag("bind failed: " . ($svc1->{last_error} // '?'));
    cmp_ok($svc1->{bound_port}, '>', $blocked, 'it moved off the blocked configured port');
    like($svc1->{port_note} // '', qr/in use/, 'and says the configured port was in use');

    # A second start of the SAME identity: must JOIN, not take another port.
    my $svc2 = CLIO::Bus::Service->new(bus_config => $bus, session_id => 'sess-1');
    my $l2 = $svc2->bind_listener;
    ok(!$l2, 'the second start does not bind a listener');
    ok($svc2->joined, 'the second start joins the existing bus');
    is($svc2->{bound_port}, $svc1->{bound_port}, 'it joins on the port the first one bound');

    # And no third lock file was created.
    my @locks = glob("$home/.clio/bus/listen-*.lock");
    is(scalar(@locks), 1, 'only one lock file exists after a restart of the same session');

    $svc1->{listener}->close if $svc1->{listener};
    unlink @locks;
    close $foreign;
}

# --- 2. an orphaned service (its session is gone) does not hold the port ---

{
    my $port = free_port();

    my $orphan = fork();
    die "fork: $!" unless defined $orphan;
    if ($orphan == 0) {
        sleep 30;
        exit 0;
    }

    # The lock names that live process as the listener, and a session process
    # that does not exist (the terminal was closed).
    open my $fh, '>:encoding(UTF-8)', "$home/.clio/bus/listen-$port.lock" or die $!;
    print $fh encode_json({
        pid => $orphan, parent_pid => 999999, identity => 'clio-orphan',
        session_id => 'gone-session', listen => "127.0.0.1:$port", started_at => time(),
    });
    close $fh;

    my $bus = CLIO::Bus::Config->new(
        config => TestOrphanCfgStub->new(bus_enabled => 1),
        identity => 'clio-new', listen => "127.0.0.1:$port", token => 'tok',
        peers => { 'peer-a' => { url => 'http://127.0.0.1:1' } },
    );
    my $svc = CLIO::Bus::Service->new(bus_config => $bus, session_id => 'sess-new');

    ok(!$svc->check_lock($port), 'a lock whose session process is gone is stale');
    my $l = $svc->bind_listener;
    ok($l, 'the new session can bind that port')
        or diag("bind failed: " . ($svc->{last_error} // '?'));
    is($svc->{bound_port}, $port, 'it bound the configured port (the orphan lock was removed)');

    $svc->{listener}->close if $svc->{listener};
    unlink "$home/.clio/bus/listen-$port.lock";
    kill 'TERM', $orphan;
    waitpid($orphan, 0);
    $? = 0;
}

# --- a live session keeps its lock -----------------------------------------

{
    my $port = free_port();
    my $live = fork();
    die "fork: $!" unless defined $live;
    if ($live == 0) { sleep 30; exit 0 }

    open my $fh, '>:encoding(UTF-8)', "$home/.clio/bus/listen-$port.lock" or die $!;
    print $fh encode_json({
        pid => $live, parent_pid => $$, identity => 'clio-live',
        session_id => 'live-session', listen => "127.0.0.1:$port", started_at => time(),
    });
    close $fh;

    my $probe = CLIO::Bus::Service->new(
        bus_config => CLIO::Bus::Config->new(
            config => TestOrphanCfgStub->new(bus_enabled => 1),
            identity => 'clio-other', listen => "127.0.0.1:$port", token => 'tok',
            peers => { 'peer-a' => { url => 'http://127.0.0.1:1' } },
        ),
    );
    ok($probe->check_lock($port), 'a lock whose service and session are both alive is honoured');

    unlink "$home/.clio/bus/listen-$port.lock";
    kill 'TERM', $live;
    waitpid($live, 0);
    $? = 0;
}

# --- 3. the peer token falls back to ~/.clio/bus.env ------------------------

{
    my $dir = tempdir(CLEANUP => 1);
    make_path("$dir/.clio");
    open my $fh, '>:encoding(UTF-8)', "$dir/.clio/bus.env" or die $!;
    print $fh "export PEER_X_BUS_TOKEN='from-file'\n";
    print $fh "PEER_Y_BUS_TOKEN=no-quotes\n";
    close $fh;

    local $ENV{HOME} = $dir;
    local $ENV{PEER_X_BUS_TOKEN} = '';
    delete $ENV{PEER_X_BUS_TOKEN};
    local $ENV{PEER_Y_BUS_TOKEN} = '';
    delete $ENV{PEER_Y_BUS_TOKEN};

    my $x = CLIO::Bus::Peer->new(id => 'x', url => 'http://127.0.0.1:1', token_env => 'PEER_X_BUS_TOKEN');
    is($x->token, 'from-file', 'token read from ~/.clio/bus.env when the env var is missing');

    my $y = CLIO::Bus::Peer->new(id => 'y', url => 'http://127.0.0.1:1', token_env => 'PEER_Y_BUS_TOKEN');
    is($y->token, 'no-quotes', 'unquoted form works too');

    local $ENV{PEER_X_BUS_TOKEN} = 'from-env';
    is($x->token, 'from-env', 'the environment still wins');

    my $z = CLIO::Bus::Peer->new(id => 'z', url => 'http://127.0.0.1:1', token_env => 'NO_SUCH_TOKEN');
    is($z->token, '', 'unknown name stays empty (fail closed)');
}

done_testing();
