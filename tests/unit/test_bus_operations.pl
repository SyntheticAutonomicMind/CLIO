#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: the bus_operations tool (send, inbox, acknowledge, history, status,
# peers) against a temp config/home.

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
use CLIO::Tools::BusOperations;
use CLIO::Bus::Store;
use CLIO::Bus::Config;
use CLIO::Bus::Wire qw(new_message);

{
    package TestBusSessionStub;
    sub new { bless { id => $_[1] }, $_[0] }
    sub id { return $_[0]{id} }
}

my $home = tempdir(CLEANUP => 1);
my $cfgdir = tempdir(CLEANUP => 1);
local $ENV{HOME} = $home;

my $config = CLIO::Core::Config->new(config_dir => $cfgdir);
my $session = TestBusSessionStub->new('bus-tool-test-session');
my $ctx = { config => $config, session => $session };

my $tool = CLIO::Tools::BusOperations->new();

# --- the bus is opt-in per session ---------------------------------------

{
    my $r = $tool->execute({ operation => 'status' }, $ctx);
    ok(!$r->{success}, 'bus_operations refuses when this session is not connected');
    like($r->{error} // '', qr/not connected/i, 'error names the reason');
    like($r->{error} // '', qr/--bus-connect/, 'error says how to connect');
}

{
    # configured (bus_enabled) but not connected in this session: still refused
    $config->set('bus_enabled', 1);
    $config->set('bus_peers', { 'peer-a' => { url => 'http://127.0.0.1:1', token_env => 'PEER_A_BUS_TOKEN' } });
    my $r = $tool->execute({ operation => 'status' }, $ctx);
    ok(!$r->{success}, 'configured but not connected is still refused');
    like($r->{error} // '', qr/not connected/i, 'the refusal is the session gate');
}

# --- configure the bus ----------------------------------------------------

$config->set('bus_enabled', 1);
$config->set('bus_connect', 1, 0);   # session switch: this session joined the bus
$config->set('bus_peers', { 'peer-a' => { url => 'http://127.0.0.1:1', token_env => 'PEER_A_BUS_TOKEN' } });
$config->set('bus_identity', 'clio-tooltest');

my $bus_config = CLIO::Bus::Config->new(config => $config, session_id => $session->id);

# --- status ----------------------------------------------------------------

{
    my $r = $tool->execute({ operation => 'status' }, $ctx);
    ok($r->{success}, 'status succeeds');
    like($r->{output}, qr/clio-tooltest/, 'status names the identity');
    like($r->{output}, qr/peer-a/, 'status lists the peer');
    like($r->{action_description} // '', qr/^identity clio-tooltest, listening on /,
        'status is shown under the bus status headline');
}

# --- peers -----------------------------------------------------------------

{
    my $r = $tool->execute({ operation => 'peers' }, $ctx);
    ok($r->{success}, 'peers succeeds');
    like($r->{output}, qr/peer-a/, 'peers names the configured peer');
    like($r->{output}, qr/127\.0\.0\.1:1/, 'peers shows the url');
    is($r->{action_description}, 'peers: peer-a', 'peers is shown under the peer list headline');
}

# --- send: unknown peer -----------------------------------------------------

{
    my $r = $tool->execute({ operation => 'send', peer => 'ghost', text => 'hi' }, $ctx);
    ok(!$r->{success}, 'send to an unknown peer fails');
    like($r->{error} // '', qr/Unknown peer 'ghost'/, 'error names the peer');
}

# --- send: missing text -----------------------------------------------------

{
    my $r = $tool->execute({ operation => 'send', peer => 'peer-a' }, $ctx);
    ok(!$r->{success}, 'send without text fails');
    like($r->{error} // '', qr/Missing required parameter: text/, 'error names the missing field');
}

# --- send: queued (the peer is unreachable) ---------------------------------

{
    my $r = $tool->execute({ operation => 'send', peer => 'peer-a', text => 'hello peer',
        kind => 'guidance' }, $ctx);
    ok($r->{success}, 'send returns success even when the peer is unreachable (queued)');
    like($r->{output}, qr/Queued/, 'output says queued');
    is($r->{action_description}, 'queued for peer-a (pending)',
        'a send that did not land is shown as queued');
    ok($r->{metadata}{message_id}, 'message id returned');

    my $store = CLIO::Bus::Store->new(path => $bus_config->store_path);
    my $m = $store->get($r->{metadata}{message_id});
    ok($m, 'message recorded in the store');
    is($m->{text}, 'hello peer', 'text recorded');
    is($m->{kind}, 'guidance', 'kind recorded');
    is($m->{from}, 'clio-tooltest', 'from is our identity');
    ok(!defined $m->{delivered_at}, 'still pending');
    cmp_ok($m->{attempts}, '>=', 1, 'a failed attempt was recorded');
}

# --- inbox + acknowledge + history -----------------------------------------

{
    my $store = CLIO::Bus::Store->new(path => $bus_config->store_path);
    $store->add(new_message(id => 'in-42', from => 'peer-a', to => 'clio-tooltest',
        text => 'a question from the peer', kind => 'question', direction => 'in', sent_at => time()));

    my $r = $tool->execute({ operation => 'inbox' }, $ctx);
    ok($r->{success}, 'inbox succeeds');
    like($r->{output}, qr/in-42/, 'inbox shows the message id');
    like($r->{output}, qr/a question from the peer/, 'inbox shows the text');
    is($r->{action_description}, 'inbox: 1 message', 'inbox headline counts the messages');
    like($r->{output}, qr/ 1\/1  peer-a \(question\)  in-42: a question from the peer/,
        'inbox rows are numbered and attributed');

    my $ack = $tool->execute({ operation => 'acknowledge', id => 'in-42' }, $ctx);
    ok($ack->{success}, 'acknowledge succeeds');
    like($ack->{output}, qr/Acknowledged in-42|Ack queued/, 'acknowledge reports the outcome');

    my $store2 = CLIO::Bus::Store->new(path => $bus_config->store_path);
    my ($ack_msg) = grep { ($_->{kind} || '') eq 'ack' } @{ $store2->recent };
    ok($ack_msg, 'ack message written');
    is($ack_msg->{in_reply_to}, 'in-42', 'ack threaded on the message');
    is($ack_msg->{to}, 'peer-a', 'ack addressed to the sender');

    my $h = $tool->execute({ operation => 'history' }, $ctx);
    ok($h->{success}, 'history succeeds');
    like($h->{output}, qr/a question from the peer/, 'history includes the inbound text');
    like($h->{output}, qr/hello peer/, 'history includes the outbound text');
    like($h->{action_description} // '', qr/^history: \d+ messages$/,
        'history headline counts the lines');
    like($h->{output}, qr/<- peer-a \(question\)\s+in-42/, 'history row shows the direction and peer');

    my $h2 = $tool->execute({ operation => 'history', peer => 'peer-a', limit => 5 }, $ctx);
    ok($h2->{success}, 'history filtered by peer succeeds');
}

# --- acknowledge unknown message ---------------------------------------------

{
    my $r = $tool->execute({ operation => 'acknowledge', id => 'nope' }, $ctx);
    ok(!$r->{success}, 'acknowledge of an unknown id fails');
    like($r->{error} // '', qr/No message with id/, 'error names the id');
}

# --- inbox/history return the NEWEST rows, not the oldest -------------------

{
    my $store = CLIO::Bus::Store->new(path => $bus_config->store_path);
    my $now   = time();
    $store->add(new_message(id => 'in-older', from => 'peer-a', to => 'clio-tooltest',
        text => 'older inbound row', kind => 'message', direction => 'in', sent_at => $now - 30));
    $store->add(new_message(id => 'in-newest', from => 'peer-a', to => 'clio-tooltest',
        text => 'newest inbound row', kind => 'message', direction => 'in', sent_at => $now + 5));
    $store->add(new_message(id => 'in-middle', from => 'peer-a', to => 'clio-tooltest',
        text => 'middle inbound row', kind => 'message', direction => 'in', sent_at => $now + 2));

    my $r = $tool->execute({ operation => 'inbox', limit => 2 }, $ctx);
    ok($r->{success}, 'inbox with a limit succeeds');
    like($r->{output}, qr/newest inbound row/, 'inbox shows the newest message');
    like($r->{output}, qr/middle inbound row/, 'inbox shows the next newest');
    unlike($r->{output}, qr/older inbound row/, 'inbox does not fall back to the oldest rows');
    is($r->{action_description}, 'inbox: 2 messages', 'headline counts the rows actually returned');

    my $h = $tool->execute({ operation => 'history', limit => 2 }, $ctx);
    ok($h->{success}, 'history with a limit succeeds');
    like($h->{output}, qr/newest inbound row/, 'history shows the newest rows');
    unlike($h->{output}, qr/older inbound row/, 'history does not fall back to the oldest rows');
}

# --- an ack to this instance is refused before it is queued -----------------

{
    my $store = CLIO::Bus::Store->new(path => $bus_config->store_path);
    $store->add(new_message(id => 'in-self', from => 'clio-tooltest', to => 'clio-tooltest',
        text => 'self-addressed row', kind => 'message', direction => 'in', sent_at => time() + 7));

    my $before = scalar @{ $store->pending('out') };
    my $r = $tool->execute({ operation => 'acknowledge', id => 'in-self' }, $ctx);
    ok(!$r->{success}, 'acknowledge of a self-addressed message fails');
    like($r->{error} // '', qr/from this instance/, 'error says the sender is this instance');

    my $store2 = CLIO::Bus::Store->new(path => $bus_config->store_path);
    is(scalar @{ $store2->pending('out') }, $before,
        'no outbound ack row was queued for the refused ack');
}

done_testing();
