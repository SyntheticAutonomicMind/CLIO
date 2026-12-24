#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: the /bus command - status, join, peer add/rm, token, identity,
# send, inbox, read, ack, history (with a stub chat capturing output).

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

use CLIO::Core::Config;
use CLIO::UI::Commands::Bus;
use CLIO::Bus::Store;
use CLIO::Bus::Wire qw(new_message);

{
    package TestBusChatStub;
    sub new {
        my ($class, %args) = @_;
        return bless { out => [], config => $args{config}, session => undef, %args }, $class;
    }
    sub colorize { return $_[1] }
    sub writeline { push @{ $_[0]{out} }, (defined $_[1] ? $_[1] : ''); return }
    sub _display { my ($self, $kind, $msg) = @_; push @{ $self->{out} }, "$kind: " . ($msg // ''); return; }
    sub display_system_message   { shift->_display('system', @_) }
    sub display_error_message    { shift->_display('error', @_) }
    sub display_success_message  { shift->_display('success', @_) }
    sub display_warning_message  { shift->_display('warning', @_) }
    sub display_info_message     { shift->_display('info', @_) }
    sub display_command_header   { my ($s, $t) = @_; push @{ $s->{out} }, "=== $t ==="; return }
    sub display_section_header   { my ($s, $t) = @_; push @{ $s->{out} }, "-- $t --"; return }
    sub display_key_value        { my ($s, $k, $v) = @_; push @{ $s->{out} }, "$k: $v"; return }
    sub display_command_row      { my ($s, $c, $d) = @_; push @{ $s->{out} }, "$c  $d"; return }
    sub display_tip              { my ($s, $t) = @_; push @{ $s->{out} }, "tip: $t"; return }
    sub text                     { return join("\n", @{ $_[0]{out} }) }
    sub clear                    { @{ $_[0]{out} } = (); return }
    sub _start_bus_service       { return 1 }
    sub _stop_bus_service        { return 1 }
}

my $home = tempdir(CLEANUP => 1);
my $cfgdir = tempdir(CLEANUP => 1);
local $ENV{HOME} = $home;
local $ENV{CLIO_BUS_TOKEN} = '';
delete $ENV{CLIO_BUS_TOKEN};

my $config = CLIO::Core::Config->new(config_dir => $cfgdir);
my $chat = TestBusChatStub->new(config => $config);
my $cmd = CLIO::UI::Commands::Bus->new(chat => $chat);

# --- status when not configured -------------------------------------------

{
    $chat->clear;
    $cmd->handle('status');
    like($chat->text, qr/not configured/, 'status reports not configured before join');
    like($chat->text, qr/\/bus join/, 'and suggests /bus join');
    like($chat->text, qr/not connected/, 'and is not connected in this session');
}

# --- the bus is opt-in per session: configured but not connected ----------

{
    my $c2 = CLIO::Core::Config->new(config_dir => $cfgdir);
    $c2->set('bus_enabled', 1);
    $c2->set('bus_peers', { 'peer-a' => { url => 'http://127.0.0.1:1', token_env => 'PEER_A_BUS_TOKEN' } });
    my $chat2 = TestBusChatStub->new(config => $c2);
    my $cmd2 = CLIO::UI::Commands::Bus->new(chat => $chat2);

    $chat2->clear;
    $cmd2->handle('status');
    like($chat2->text, qr/not connected/, 'a configured session that did not pass --bus-connect is not connected');
    like($chat2->text, qr/--bus-connect/, 'status says how to connect');
}

# --- help ----------------------------------------------------------------

{
    $chat->clear;
    $cmd->handle('help');
    like($chat->text, qr/join <peer>/, 'help lists join');
    like($chat->text, qr/peer test/, 'help lists peer test');
}

# --- token generate --------------------------------------------------------

{
    $chat->clear;
    $cmd->handle('token', '--generate');
    my $file = "$home/.clio/bus.token";
    ok(-f $file, 'token file generated');
    open my $fh, '<', $file or die $!;
    my $value = <$fh>;
    close $fh;
    chomp $value;
    like($value, qr/^[0-9a-f]{32,}$/, 'token file holds a hex token');

    my @st = stat($file);
    is($st[2] & 0777, 0600, 'token file is 0600');

    $chat->clear;
    $cmd->handle('token');
    like($chat->text, qr/file\s*:/, 'token status shows the file');
    unlike($chat->text, qr/\Q$value\E/, 'token status does not print the token value');

    $chat->clear;
    $cmd->handle('token', '--show');
    like($chat->text, qr/\Q$value\E/, '--show prints the token value explicitly');
}

# --- join ------------------------------------------------------------------

{
    $chat->clear;
    $cmd->handle('join', 'peer-a', 'http://127.0.0.1:1/');
    my $all = $chat->text;

    is($config->get('bus_enabled'), 1, 'join enables the bus');
    is($config->get('bus_connect'), 1, 'join connects THIS session (runtime switch)');
    ok(!$config->is_user_set('bus_connect'), 'bus_connect is not persisted');
    my $peers = $config->get('bus_peers');
    ok(ref($peers) eq 'HASH' && $peers->{'peer-a'}, 'join writes the peer entry');
    is($peers->{'peer-a'}{url}, 'http://127.0.0.1:1', 'url trailing slash trimmed');
    is($peers->{'peer-a'}{token_env}, 'PEER_A_BUS_TOKEN', 'token_env derived from the peer id');

    like($all, qr/identity\s*:/, 'join prints the identity');
    like($all, qr/peer-a -> http:\/\/127.0.0.1:1/, 'join prints the peer');
    like($all, qr/ON THE PEER/, 'join prints the peer-side snippet');
    like($all, qr/\[\[bus\.peers\]\]/, 'generic snippet names the peer block');
}

# --- leave clears the session switch --------------------------------------

{
    $chat->clear;
    $cmd->handle('leave');
    is($config->get('bus_connect'), 0, 'leave disconnects this session');
    is($config->get('bus_enabled'), 1, 'leave keeps the bus configured');
    ok($config->get('bus_peers')->{'peer-a'}, 'leave keeps the peers');

    $chat->clear;
    $cmd->handle('status');
    like($chat->text, qr/not connected/, 'status is not connected after leave');
    like($chat->text, qr/--bus-connect/, 'and says how to reconnect');

    # reconnect for the later send/inbox/ack checks
    $config->set('bus_connect', 1, 0);
}

# --- peers -----------------------------------------------------------------

{
    $chat->clear;
    $cmd->handle('peers');
    like($chat->text, qr/peer-a/, 'peers lists the configured peer');
    like($chat->text, qr/127\.0\.0\.1:1/, 'with its url');
}

# --- peer add / rm ---------------------------------------------------------

{
    $chat->clear;
    $cmd->handle('peer', 'add', 'peer-b', 'http://127.0.0.1:9999');
    my $peers = $config->get('bus_peers');
    ok($peers->{'peer-b'}, 'peer add writes the peer');
    is($peers->{'peer-b'}{token_env}, 'PEER_B_BUS_TOKEN', 'peer add derives token_env');

    $cmd->handle('peer', 'rm', 'peer-b');
    $peers = $config->get('bus_peers');
    ok(!$peers->{'peer-b'}, 'peer rm removes it');

    $chat->clear;
    $cmd->handle('peer', 'rm', 'no-such-peer');
    like($chat->text, qr/No such peer/, 'peer rm reports an unknown peer');
}

# --- peer test (unreachable) ----------------------------------------------

{
    $chat->clear;
    $cmd->handle('peer', 'test', 'peer-a');
    like($chat->text, qr/unreachable/, 'peer test reports an unreachable peer');
}

# --- send ------------------------------------------------------------------

{
    $chat->clear;
    $cmd->handle('send', 'ghost', 'hello');
    like($chat->text, qr/Unknown peer 'ghost'/, 'send to an unknown peer is refused with a hint');
}

{
    $chat->clear;
    $cmd->handle('send', 'peer-a', 'hello', 'there', '--kind', 'guidance');
    like($chat->text, qr/pending|delivered/, 'send to a configured peer is queued or delivered');

    my $bus = $cmd->_bus_config;
    my $store = CLIO::Bus::Store->new(path => $bus->store_path);
    my @out = grep { ($_->{direction} || '') eq 'out' } @{ $store->recent };
    is(scalar(@out), 1, 'the send was recorded in the store');
    is($out[0]{text}, 'hello there', 'text captured (flags stripped)');
    is($out[0]{kind}, 'guidance', '--kind honoured');
}

# --- inbox / read / ack ----------------------------------------------------

{
    my $bus = $cmd->_bus_config;
    my $store = CLIO::Bus::Store->new(path => $bus->store_path);
    my $in = new_message(id => 'in-1', from => 'peer-a', to => $bus->identity,
        text => 'hello from the peer', kind => 'question', direction => 'in', sent_at => time());
    $store->add($in);

    $chat->clear;
    $cmd->handle('inbox');
    like($chat->text, qr/in-1/, 'inbox lists the inbound message');
    like($chat->text, qr/hello from the peer/, 'inbox shows a preview');

    $chat->clear;
    $cmd->handle('read', 'in-1');
    like($chat->text, qr/hello from the peer/, 'read shows the full text');

    $chat->clear;
    $cmd->handle('ack', 'in-1');
    like($chat->text, qr/pending|ack sent/, 'ack is queued or sent');

    my $store2 = CLIO::Bus::Store->new(path => $bus->store_path);
    my @acks = grep { ($_->{kind} || '') eq 'ack' } @{ $store2->recent };
    is(scalar(@acks), 1, 'an ack message was recorded');
    is($acks[0]{in_reply_to}, 'in-1', 'the ack is threaded on the message');
    is($acks[0]{to}, 'peer-a', 'the ack goes back to the sender');
}

# --- history / log ---------------------------------------------------------

{
    $chat->clear;
    $cmd->handle('history');
    like($chat->text, qr/BUS HISTORY/, 'history renders');
    like($chat->text, qr/hello from the peer/, 'history includes inbound text');

    $chat->clear;
    $cmd->handle('log');
    like($chat->text, qr/BUS LOG/, 'log renders');
}

# --- identity --------------------------------------------------------------

{
    $chat->clear;
    $cmd->handle('identity');
    like($chat->text, qr/identity\s*:/, 'identity shows the current identity');

    $chat->clear;
    $cmd->handle('identity', '--set', 'clio_fixed');
    is($config->get('bus_identity'), 'clio_fixed', 'identity --set writes bus_identity');

    $chat->clear;
    $cmd->handle('identity', '--rotate');
    is($config->get('bus_identity'), '', 'identity --rotate clears bus_identity');
}

# --- unknown subcommand ----------------------------------------------------

{
    $chat->clear;
    $cmd->handle('frobnicate');
    like($chat->text, qr/Unknown \/bus subcommand/, 'unknown subcommand is reported');
}

done_testing();
