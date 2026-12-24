#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: bus configuration, identity, token resolution, peers and profiles.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Test::More;

use CLIO::Bus::Config;
use CLIO::Bus::Peer;
use CLIO::Bus::Profile;
use CLIO::Bus::Adapter;

# A minimal config object: get(key).
{
    package TestBusConfigStub;
    sub new { my ($c, %v) = @_; return bless \%v, $c }
    sub get { my ($s, $k) = @_; return $s->{$k} }
}

my $dir = tempdir(CLEANUP => 1);

# --- off by default ------------------------------------------------------

{
    my $cfg = CLIO::Bus::Config->new(config => TestBusConfigStub->new());
    ok(!$cfg->enabled, 'bus disabled by default');
    ok(!$cfg->ready, 'not ready when disabled');
}

# --- identity: per-session derived from the session id -------------------

{
    my $cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(bus_enabled => 1),
        session_id => 'session-abcdef-1234',
    );
    like($cfg->identity, qr/^clio-[0-9a-f]{4}$/, 'generated identity is clio-<4 hex>');
    my $first = $cfg->identity;
    is($cfg->identity, $first, 'identity is stable for the life of the object');
}

{
    my $cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(bus_enabled => 1, bus_identity => 'CLIO_Main'),
    );
    is($cfg->identity, 'clio_main', 'fixed bus_identity is normalized');
}

{
    my $cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(bus_enabled => 1, bus_identity_prefix => 'desk'),
        session_id => 'abc',
    );
    like($cfg->identity, qr/^desk-[0-9a-f]{4}$/, 'identity prefix is configurable');
}

# --- listen --------------------------------------------------------------

{
    my $cfg = CLIO::Bus::Config->new(config => TestBusConfigStub->new());
    is($cfg->listen, '127.0.0.1:8199', 'default listen address');
    is($cfg->listen_host, '127.0.0.1', 'host parsed');
    is($cfg->listen_port, 8199, 'port parsed');

    my $cfg2 = CLIO::Bus::Config->new(config => TestBusConfigStub->new(bus_listen => '0.0.0.0:9000'));
    is($cfg2->listen_host, '0.0.0.0', 'config listen host');
    is($cfg2->listen_port, 9000, 'config listen port');
}

# --- token: env wins, token file is the fallback -------------------------

{
    local $ENV{CLIO_BUS_TOKEN} = '';
    delete $ENV{CLIO_BUS_TOKEN};

    my $file = "$dir/bus.token";
    open my $fh, '>', $file or die $!;
    print $fh "file-secret\n";
    close $fh;

    my $cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(),
        token_file => $file,
    );
    is($cfg->token, 'file-secret', 'token file is the fallback');
    is($cfg->token_source, 'file', 'token source reported as file');

    local $ENV{CLIO_BUS_TOKEN} = 'env-secret';
    is($cfg->token, 'env-secret', 'env var wins over the token file');
    is($cfg->token_source, 'env', 'token source reported as env');
}

{
    local $ENV{CLIO_BUS_TOKEN} = '';
    delete $ENV{CLIO_BUS_TOKEN};

    my $cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(bus_token_env => 'MY_BUS_TOKEN'),
        token_file => "$dir/no-such-token-file",
    );
    is($cfg->token, '', 'no env, no file -> empty token');
    ok(!$cfg->token_source, 'no token source');

    local $ENV{MY_BUS_TOKEN} = 'custom-secret';
    is($cfg->token, 'custom-secret', 'bus_token_env names the env var');
}

# --- peers ---------------------------------------------------------------

{
    my $cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(
            bus_enabled => 1,
            bus_peers => {
                'peer-a' => 'http://127.0.0.1:9100',
                'peer-b' => { url => 'http://127.0.0.1:9200', token_env => 'PEER_B_TOKEN', inbox_path => '/custom/inbox' },
            },
        ),
        token => 'tok',
    );

    my $peers = $cfg->peers;
    is(scalar(keys %$peers), 2, 'two peers loaded');
    is($peers->{'peer-a'}{url}, 'http://127.0.0.1:9100', 'string peer is a url');
    is($peers->{'peer-a'}{adapter}, 'http-inbox', 'default adapter');
    is($peers->{'peer-b'}{token_env}, 'PEER_B_TOKEN', 'hash peer token_env');
    is($peers->{'peer-b'}{inbox_path}, '/custom/inbox', 'hash peer inbox_path');
    is($cfg->peer('peer-b')->inbox_url, 'http://127.0.0.1:9200/custom/inbox', 'inbox_url uses the peer inbox_path');

    ok($cfg->ready, 'enabled + token + peer = ready');
}

{
    my $cfg = CLIO::Bus::Config->new(
        config => TestBusConfigStub->new(bus_enabled => 1, bus_peers => {}),
        token => 'tok',
    );
    ok(!$cfg->ready, 'enabled + token but no peers = not ready');
}

# --- Peer ----------------------------------------------------------------

{
    my $p = CLIO::Bus::Peer->new(id => 'Peer-A', url => 'http://x:1/', token_env => 'PEER_A_TOKEN');
    is($p->{id}, 'peer-a', 'peer id normalized');
    is($p->{url}, 'http://x:1', 'trailing slash trimmed');
    is($p->endpoint('/api/bus/inbox'), 'http://x:1/api/bus/inbox', 'endpoint appends path');
    is($p->endpoint('api/bus'), 'http://x:1/api/bus', 'endpoint adds a missing slash');
    is($p->token, '', 'token empty when env unset');

    local $ENV{PEER_A_TOKEN} = 'peer-secret';
    is($p->token, 'peer-secret', 'token read from token_env');

    my $h = $p->to_hash;
    is($h->{url}, 'http://x:1', 'to_hash url');
    my $p2 = CLIO::Bus::Peer->from_hash('peer-a', $h);
    is($p2->{url}, $p->{url}, 'from_hash round-trips');
}

# --- Profiles ------------------------------------------------------------

{
    my $default = CLIO::Bus::Profile->get('http-inbox');
    ok($default, 'built-in http-inbox profile exists');
    is($default->{adapter}, 'http-inbox', 'built-in profile adapter');

    my $setup = $default->setup_text(identity => 'clio-abcd', listen => '127.0.0.1:8199', token_env => 'CLIO_BUS_TOKEN');
    like($setup->{text}, qr/id = "clio-abcd"/, 'generic setup text names our identity');
    like($setup->{text}, qr|url = "http://127.0.0.1:8199"|, 'generic setup text names our listen address');

    my $custom = CLIO::Bus::Profile->new(
        name => 'acme',
        adapter => 'http-inbox',
        token_env => 'ACME_BUS_TOKEN',
        default_url => 'http://acme:7000',
        setup_template => "ACME:\n  peer = {{identity}}\n  url = http://{{listen}}\n  token = {{token_env}}\n",
        setup_note => 'restart acme',
    );
    my $s = $custom->setup_text(identity => 'clio-abcd', listen => '127.0.0.1:8199', token_env => 'CLIO_BUS_TOKEN');
    like($s->{text}, qr/peer = clio-abcd/, 'profile setup_template substitutes identity');
    like($s->{text}, qr|url = http://127.0.0.1:8199|, 'profile setup_template substitutes listen');
    like($s->{text}, qr/token = CLIO_BUS_TOKEN/, 'profile setup_template substitutes token_env');
    is($s->{notes}[0], 'restart acme', 'profile setup_note carried');
}

# --- Adapter factory -----------------------------------------------------

{
    my $peer = CLIO::Bus::Peer->new(id => 'peer-a', url => 'http://127.0.0.1:1');
    my $adapter = CLIO::Bus::Adapter->for_peer($peer);
    ok($adapter && ref($adapter) eq 'CLIO::Bus::Adapter::HttpInbox', 'default adapter is HttpInbox');

    my $bad = CLIO::Bus::Peer->new(id => 'peer-a', url => 'http://127.0.0.1:1', adapter => 'nope');
    ok(!CLIO::Bus::Adapter->for_peer($bad), 'unknown adapter returns undef');
}

done_testing();
