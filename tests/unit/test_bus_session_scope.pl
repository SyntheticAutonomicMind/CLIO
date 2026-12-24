#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: per-session bus connection scoping.
#
# The bus is configured (bus_enabled, peers) vs CONNECTED (this session joined).
# Connecting is explicit: --bus-connect, /bus connect, or a project opt-in in
# <project>/.clio/bus.json. Configuration alone never connects.
# Also: a live bus of the same identity is JOINED (two sessions on one bus);
# a live bus of a different identity makes the session take the next free port.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');

use Test::More;

use CLIO::Bus::Config;
use CLIO::Bus::Service;
use CLIO::Util::JSON qw(encode_json decode_json);

{
    package TestBusCfgStub;
    sub new { my ($c, %v) = @_; return bless \%v, $c }
    sub get { my ($s, $k) = @_; return $s->{$k} }
}

my $home = tempdir(CLEANUP => 1);
local $ENV{HOME} = $home;

my $project = tempdir(CLEANUP => 1);
make_path("$project/.clio");

# --- configured != connected ------------------------------------------------

{
    my $cfg = CLIO::Bus::Config->new(
        config => TestBusCfgStub->new(
            bus_enabled => 1,
            bus_peers   => { 'peer-a' => 'http://127.0.0.1:1' },
        ),
        working_directory => $project,
        session_id => 'sess-1',
    );

    ok($cfg->enabled, 'configured: bus_enabled is set');
    ok(!$cfg->connect, 'a configured bus does NOT connect a session on its own');
    ok(!$cfg->connect_persistent, 'no project opt-in yet');
}

# --- --bus-connect sets the session flag (runtime) -------------------------

{
    my $cfg = CLIO::Bus::Config->new(
        config => TestBusCfgStub->new(bus_enabled => 1, bus_connect => 1),
        working_directory => $project,
        session_id => 'sess-1',
    );
    ok($cfg->connect, 'bus_connect (--bus-connect / /bus connect) connects this session');
}

# --- project opt-in: .clio/bus.json connect: true --------------------------

{
    open my $fh, '>:encoding(UTF-8)', "$project/.clio/bus.json" or die $!;
    print $fh encode_json({
        connect => \1,
        identity => 'clio-proj',
        listen  => '127.0.0.1:18230',
        peers   => { 'peer-a' => { url => 'http://127.0.0.1:18231', token_env => 'PA_TOKEN' } },
    });
    close $fh;

    my $cfg = CLIO::Bus::Config->new(
        config => TestBusCfgStub->new(bus_enabled => 1, bus_identity => 'global-id'),
        working_directory => $project,
        session_id => 'sess-1',
    );

    ok($cfg->connect, 'a project opt-in connects sessions in that project');
    ok($cfg->connect_persistent, 'connect_persistent reports the project opt-in');
    is($cfg->identity, 'clio-proj', 'project identity wins over the global one');
    is($cfg->listen, '127.0.0.1:18230', 'project listen wins over the global one');
    is($cfg->peer('peer-a')->{url}, 'http://127.0.0.1:18231', 'project peer is visible');
    like($cfg->project_file, qr/\.clio\/bus\.json$/, 'project_file names the project file');
}

# --- a different project does not inherit the opt-in -----------------------

{
    my $other = tempdir(CLEANUP => 1);
    make_path("$other/.clio");
    my $cfg = CLIO::Bus::Config->new(
        config => TestBusCfgStub->new(bus_enabled => 1, bus_peers => { 'peer-a' => 'http://127.0.0.1:1' }),
        working_directory => $other,
        session_id => 'sess-2',
    );
    ok(!$cfg->connect, 'another project does not inherit the opt-in');
    ok(!$cfg->connect_persistent, 'and has no project opt-in of its own');
}

# --- identity: per-session by default ---------------------------------------

{
    my $cfg_a = CLIO::Bus::Config->new(
        config => TestBusCfgStub->new(bus_enabled => 1),
        working_directory => tempdir(CLEANUP => 1),
        session_id => 'session-aaaa',
    );
    my $cfg_b = CLIO::Bus::Config->new(
        config => TestBusCfgStub->new(bus_enabled => 1),
        working_directory => tempdir(CLEANUP => 1),
        session_id => 'session-bbbb',
    );
    like($cfg_a->identity, qr/^clio-[0-9a-f]{4}$/, 'default identity is per-session');
    isnt($cfg_a->identity, $cfg_b->identity, 'two sessions get different identities');
}

# --- Service: join an existing bus of the same identity ---------------------

my $port_owner = 18240;
{
    my $bus = CLIO::Bus::Config->new(
        config => TestBusCfgStub->new(bus_enabled => 1),
        identity => 'clio-shared', listen => "127.0.0.1:$port_owner", token => 'tok',
        peers => { 'peer-a' => { url => 'http://127.0.0.1:1' } },
    );

    my $svc1 = CLIO::Bus::Service->new(bus_config => $bus, session_id => 'sess-owner');
    my $listener = $svc1->bind_listener;
    ok($listener, 'first session binds the bus')
        or diag("bind failed: " . ($svc1->{last_error} // '?'));

    # A second session, same identity, same configured port: JOINS, does not bind.
    my $svc2 = CLIO::Bus::Service->new(bus_config => $bus, session_id => 'sess-joiner');
    my $l2 = $svc2->bind_listener;
    ok(!$l2, 'second session does not bind a second listener');
    ok($svc2->joined, 'second session joins the existing bus');
    is($svc2->{bound_listen}, "127.0.0.1:$port_owner", 'joined session points at the existing bus address');
    is($svc2->{joined_host}{pid}, $$, 'joined session records the host pid');

    # A different identity on the same configured port: takes the next free port.
    my $bus_other = CLIO::Bus::Config->new(
        config => TestBusCfgStub->new(bus_enabled => 1),
        identity => 'clio-other', listen => "127.0.0.1:$port_owner", token => 'tok',
        peers => { 'peer-a' => { url => 'http://127.0.0.1:1' } },
    );
    my $svc3 = CLIO::Bus::Service->new(bus_config => $bus_other, session_id => 'sess-other');
    my $l3 = $svc3->bind_listener;
    ok($l3, 'a different identity still gets a listener')
        or diag("bind failed: " . ($svc3->{last_error} // '?'));
    ok(!$svc3->joined, 'a different identity does not join');
    cmp_ok($svc3->{bound_port}, '>', $port_owner, 'it takes the next free port');
    is($svc3->{bound_listen}, "127.0.0.1:$svc3->{bound_port}", 'bound_listen reports the actual port');

    $svc3->{listener}->close if $svc3->{listener};
    unlink "$home/.clio/bus/listen-$svc3->{bound_port}.lock" if -f "$home/.clio/bus/listen-$svc3->{bound_port}.lock";
    $listener->close;
    unlink "$home/.clio/bus/listen-$port_owner.lock" if -f "$home/.clio/bus/listen-$port_owner.lock";
}

# --- command: /bus connect --persist writes the project opt-in --------------

{
    package TestBusCmdChat;
    sub new { my ($c, %a) = @_; return bless { out => [], %a }, $c }
    sub colorize { return $_[1] }
    sub writeline { push @{ $_[0]{out} }, (defined $_[1] ? $_[1] : ''); return }
    sub _d { my ($s, $k, $m) = @_; push @{ $s->{out} }, "$k: " . ($m // ''); }
    sub display_system_message   { shift->_d('system', @_) }
    sub display_error_message    { shift->_d('error', @_) }
    sub display_success_message  { shift->_d('success', @_) }
    sub display_warning_message  { shift->_d('warning', @_) }
    sub display_info_message     { shift->_d('info', @_) }
    sub display_command_header   { my ($s, $t) = @_; push @{ $s->{out} }, "=== $t ==="; }
    sub display_section_header   { my ($s, $t) = @_; push @{ $s->{out} }, "-- $t --"; }
    sub display_key_value        { my ($s, $k, $v) = @_; push @{ $s->{out} }, "$k: $v"; }
    sub display_command_row      { }
    sub display_tip              { my ($s, $t) = @_; push @{ $s->{out} }, "tip: $t"; }
    sub text { return join("\n", @{ $_[0]{out} }) }
    sub clear { @{ $_[0]{out} } = (); }
    sub _start_bus_service { return 0 }
    sub _set_bus_tool { return 1 }
    sub _bus_working_directory { return $_[0]{wd} }
    sub non_interactive { return 0 }
}

{
    require CLIO::Core::Config;
    require CLIO::UI::Commands::Bus;

    my $cfgdir = tempdir(CLEANUP => 1);
    my $config = CLIO::Core::Config->new(config_dir => $cfgdir);
    $config->set('bus_enabled', 1);
    $config->set('bus_peers', { 'peer-a' => { url => 'http://127.0.0.1:1', token_env => 'PA_TOKEN' } });

    my $proj2 = tempdir(CLEANUP => 1);
    make_path("$proj2/.clio");

    my $chat = TestBusCmdChat->new(config => $config, wd => $proj2, session => undef);
    my $cmd = CLIO::UI::Commands::Bus->new(chat => $chat);

    $chat->clear;
    $cmd->handle('connect', '--persist');
    ok(-f "$proj2/.clio/bus.json", '/bus connect --persist writes the project file');
    my $data = decode_json(do { local @ARGV; open my $fh, '<:encoding(UTF-8)', "$proj2/.clio/bus.json" or die $!; local $/; <$fh> });
    ok($data->{connect}, 'the project file has connect: true');
    is($config->get('bus_connect'), 1, '/bus connect sets the session flag');

    $chat->clear;
    $cmd->handle('disconnect', '--persist');
    my $data2 = decode_json(do { open my $fh, '<:encoding(UTF-8)', "$proj2/.clio/bus.json" or die $!; local $/; <$fh> });
    ok(!$data2->{connect}, '/bus disconnect --persist clears the project opt-in');
    is($config->get('bus_connect'), 0, '/bus disconnect clears the session flag');

    $chat->clear;
    $cmd->handle('status');
    like($chat->text, qr/not connected/, 'status reports not connected after disconnect');
    like($chat->text, qr/--bus-connect/, 'and suggests the ways to connect');
}

done_testing();
