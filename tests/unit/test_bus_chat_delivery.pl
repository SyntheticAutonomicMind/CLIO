#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: peer messages arrive on the chat the way a sub-agent message does.
#
# A peer_message from the broker user inbox becomes a peer_message event with
# the peer's provenance and kind, raises an alert that wakes the prompt, and
# renders in the MESSAGE BUS shape - the label and the headline the model was
# given - rather than as a local AGENT-1 or a chat participant.

use strict;
use warnings;
use utf8;
use File::Basename qw(dirname);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');

BEGIN {
    no warnings 'redefine';
    eval { require CLIO::Compat::Terminal; };
    *CLIO::Compat::Terminal::GetTerminalSize = sub { return (80, 24); };
    *CLIO::Compat::Terminal::ReadMode     = sub { };
    *CLIO::Compat::Terminal::ReadKey      = sub { undef };
}
BEGIN { $ENV{CLIO_NO_CONFIG_LOAD} = 1; }

use Test::More;
use CLIO::UI::Chat;
use CLIO::Bus::Config;
use CLIO::Bus::Store;
use CLIO::Bus::Wire qw(new_message);
use File::Temp qw(tempdir);

{
    package TestPeerBrokerClient;
    sub new { my ($c, @msgs) = @_; return bless { messages => \@msgs, acked => [] }, $c; }
    sub poll_user_inbox { return $_[0]->{messages} }
    sub poll_status_updates { return [] }
    sub poll_activity { return [] }
    sub acknowledge_messages { my ($s, @ids) = @_; push @{ $s->{acked} }, @ids; return 1 }
}

my $chat = eval {
    CLIO::UI::Chat->new(debug => 0, config => undef, session => undef, ai_agent => undef, no_color => 1)
};
ok(defined $chat && !$@, 'Chat->new succeeds') or BAIL_OUT("no chat: $@");

my $peer_message = {
    id   => 77,
    from => 'bus',
    type => 'peer_message',
    timestamp => time(),
    content => {
        id         => 'peer-msg-1',
        from       => 'mandy',
        kind       => 'guidance',
        text       => 'Please look at the provenance question.',
        thread     => 'thread-1',
        in_reply_to => 'prev-1',
        sent_at    => time(),
    },
};

my $client = TestPeerBrokerClient->new($peer_message);
my $events = $chat->_poll_broker_events($client);

is(scalar(@$events), 1, 'one event from the peer message');
my $ev = $events->[0];
is($ev->{type}, 'peer_message', 'event type is peer_message');
is($ev->{peer_id}, 'mandy', 'peer id carried');
is($ev->{agent_id}, 'mandy', 'agent_id is the peer');
is($ev->{kind}, 'guidance', 'kind carried');
is($ev->{content}, 'Please look at the provenance question.', 'text carried inline');
is($ev->{thread}, 'thread-1', 'thread carried');

ok($chat->has_pending_agent_alerts(), 'the peer message raises a pending alert');
my $alerts = $chat->pending_agent_alerts;
is(scalar(@$alerts), 1, 'one alert');
is($alerts->[0]{message_type}, 'peer_message', 'alert records the message type');
is($alerts->[0]{kind}, 'guidance', 'alert records the kind');
like($alerts->[0]{text}, qr/provenance question/, 'alert carries the text');

my $pointer = $chat->_agent_event_pointer($alerts);
like($pointer, qr/\[MESSAGE BUS\] new from mandy \(guidance\)/,
    'pointer names the peer in the MESSAGE BUS headline');
like($pointer, qr/Please look at the provenance question\./, 'pointer is inline - the text is there');
like($pointer, qr/bus_send/, 'pointer tells the manager how to reply');
like($pointer, qr/bus_acknowledge/, 'pointer mentions acknowledge');

my $rendered = $chat->_render_broker_event($ev);
like($rendered, qr/MESSAGE BUS/, 'renders under the MESSAGE BUS label');
like($rendered, qr/new from mandy \(guidance\)/, 'renders the same headline the model got');
unlike($rendered, qr/AGENT-1/, 'not a local AGENT label');
like($rendered, qr/Please look at the provenance question\./, 'renders the text');

{
    # a second poll of the same message does not produce a second event
    my $again = $chat->_poll_broker_events($client);
    is(scalar(@$again), 0, 'the same broker message is not shown twice');
}

{
    # an ordinary sub-agent message keeps its existing pointer behaviour
    $chat->{_pending_agent_alerts} = {};
    my $sub_msg = {
        id => 78, from => 'agent-1', type => 'question',
        content => 'should I proceed?', timestamp => time(),
    };
    my $c2 = TestPeerBrokerClient->new($sub_msg);
    my $ev2 = $chat->_poll_broker_events($c2);
    is(scalar(@$ev2), 1, 'sub-agent message event');
    is($ev2->[0]{type}, 'agent_message', 'sub-agent message is still agent_message');
    my $p2 = $chat->_agent_event_pointer($chat->pending_agent_alerts);
    like($p2, qr/agent_inbox\(\)/, 'sub-agent pointer still asks for agent_inbox()');
}

# --- the bus is opt-in per session: no bus_connect, no service ------------

{
    package TestBusGateConfig;
    sub new { my ($c, %v) = @_; return bless \%v, $c }
    sub get { my ($s, $k) = @_; return $s->{$k} }
}

{
    my $gate_chat = CLIO::UI::Chat->new(
        debug => 0,
        config => TestBusGateConfig->new(
            bus_enabled => 1,          # the bus IS configured
            bus_connect => 0,          # but this session did not ask to join
            bus_peers => { 'mandy' => { url => 'http://127.0.0.1:1', token_env => 'X' } },
        ),
        session => undef, ai_agent => undef, no_color => 1,
    );

    my $started = $gate_chat->_start_bus_service();
    is($started, 0, 'a session without --bus-connect does not start the bus service');
    ok(!$gate_chat->{_bus_started}, 'no service was launched');
}

# --- starting the service twice does not fork a second service ------------

{
    my $chat2 = CLIO::UI::Chat->new(
        debug => 0,
        config => TestBusGateConfig->new(
            bus_enabled => 1, bus_connect => 1,
            bus_peers => { 'mandy' => { url => 'http://127.0.0.1:1', token_env => 'X' } },
        ),
        session => undef, ai_agent => undef, no_color => 1,
    );

    # Pretend a service is already running: this process is alive, so the
    # liveness check must treat it as "already started".
    $chat2->{_bus_started}     = 1;
    $chat2->{_bus_service_pid} = $$;
    $chat2->{_bus_identity}    = 'clio-keep';

    my $again = $chat2->_start_bus_service();
    is($again, 1, 'a second start on a live service returns success');
    is($chat2->{_bus_identity}, 'clio-keep', 'and does not restart or replace it');
}

# --- a message recorded while the model was busy is still waiting -----------

{
    # The security poll runs before the activity poll in the tool round. It
    # must leave peer messages for the peer path - consuming them there
    # would record an alert with the relay client ('bus') as the sender.
    my $sec_chat = CLIO::UI::Chat->new(
        debug => 0, config => undef, session => undef, ai_agent => undef, no_color => 1,
    );
    my $client = TestPeerBrokerClient->new({
        id   => 502,
        from => 'bus',
        type => 'peer_message',
        timestamp => time(),
        content => {
            id => 'bus-sec-1', from => 'mandy', kind => 'question',
            text => 'did the security poll eat this?', sent_at => time(),
        },
    });

    my $out = '';
    open my $sink, '>:encoding(UTF-8)', \$out;
    my $processed = do { local *STDOUT = $sink; $sec_chat->{security}->check_agent_messages($client) };
    close $sink;

    ok(!$sec_chat->has_pending_agent_alerts(),
        'the security poll does not record an alert for a peer message');
    unlike($out, qr/BUS:/, 'and does not print it as a raw relay-client line');

    my $events = $sec_chat->_poll_broker_events($client);
    my @peer = grep { ($_->{type} || '') eq 'peer_message' } @$events;
    is(scalar(@peer), 1, 'the peer poll still sees the message fresh');
    is($peer[0]{agent_id}, 'mandy', 'the event names the peer, not the relay client');
    is($peer[0]{kind}, 'question', 'and carries the real kind');
    my $alerts = $sec_chat->pending_agent_alerts;
    is(scalar(@$alerts), 1, 'one alert raised');
    is($alerts->[0]{agent_id}, 'mandy', 'the alert names the peer');
    is($alerts->[0]{kind}, 'question', 'the alert carries the real kind');
}

{
    # poll_agent_activity sees the broker message but does not surface it as
    # an event. The alert must stay pending, and the tool loop's drain must
    # hand it to the model in so many words.
    my $busy_chat = CLIO::UI::Chat->new(
        debug => 0, config => undef, session => undef, ai_agent => undef, no_color => 1,
    );
    my $client = TestPeerBrokerClient->new({
        id   => 501,
        from => 'bus',
        type => 'peer_message',
        timestamp => time(),
        content => {
            id => 'bus-busy-1', from => 'mandy', kind => 'question',
            text => 'did the fold finish?', sent_at => time(),
        },
    });

    my $rendered = $busy_chat->poll_agent_activity($client);
    is($rendered, 0, 'poll_agent_activity does not render a peer message');
    ok($busy_chat->has_pending_agent_alerts(), 'the alert survives the activity poll');

    my $out = '';
    open my $sink, '>:encoding(UTF-8)', \$out;
    my $drained = do { local *STDOUT = $sink; $busy_chat->drain_pending_agent_alerts() };
    close $sink;
    like($drained // '', qr/\[MESSAGE BUS\] new from mandy \(question\)/,
        'the drain hands the model the MESSAGE BUS pointer');
    like($drained // '', qr/did the fold finish\?/, 'with the peer text inline');
    ok(!$busy_chat->has_pending_agent_alerts(), 'the alarm is consumed by the drain');
    ok(!defined $busy_chat->drain_pending_agent_alerts(), 'a second drain has nothing');
}

# --- the store is a second delivery path, deduped by message id ------------

{
    my $home = tempdir(CLEANUP => 1);
    local $ENV{HOME} = $home;

    my $cfg = CLIO::Bus::Config->new(
        config => TestBusGateConfig->new(
            bus_enabled => 1, bus_connect => 1, bus_identity => 'clio-storetest',
            bus_peers => { mandy => { url => 'http://127.0.0.1:1', token_env => 'X' } },
        ),
        identity => 'clio-storetest',
    );
    my $store = CLIO::Bus::Store->new(path => $cfg->store_path);
    my $now   = time();

    # Rows already in the store at connect time: a delivered one is history,
    # a never-relayed one is still waiting.
    my $old_delivered = new_message(id => 'old-delivered', from => 'mandy', to => 'clio-storetest',
        text => 'already handled', kind => 'message', sent_at => $now - 600);
    $old_delivered->{direction} = 'in';
    $store->add($old_delivered);
    $store->mark_delivered('old-delivered');

    my $old_pending = new_message(id => 'old-pending', from => 'mandy', to => 'clio-storetest',
        text => 'never relayed to any session', kind => 'question', sent_at => $now - 300);
    $old_pending->{direction} = 'in';
    $store->add($old_pending);

    my $store_chat = CLIO::UI::Chat->new(
        debug => 0, config => undef, session => undef, ai_agent => undef, no_color => 1,
    );
    $store_chat->{_bus_started} = 1;
    $store_chat->{_bus_config}  = $cfg;
    $store_chat->_bootstrap_bus_seen();

    my $new_in = new_message(id => 'new-in', from => 'mandy', to => 'clio-storetest',
        text => 'fresh message after connect', kind => 'guidance', sent_at => $now + 1);
    $new_in->{direction} = 'in';
    $store->add($new_in);

    my $events = $store_chat->_poll_bus_inbound();
    my %ids = map { $_->{id} => 1 } @$events;
    ok($ids{'old-pending'}, 'a never-relayed row is surfaced even though it predates the session');
    ok($ids{'new-in'}, 'a new inbound row is surfaced from the store');
    ok(!$ids{'old-delivered'}, 'a row delivered before this session started is not replayed');

    my $again = $store_chat->_poll_bus_inbound();
    is(scalar(@$again), 0, 'store rows are delivered once');

    # The broker relay of the same message must not produce a second event.
    my $relay_client = TestPeerBrokerClient->new({
        id => 601, from => 'bus', type => 'peer_message', timestamp => time(),
        content => { id => 'new-in', from => 'mandy', kind => 'guidance',
                     text => 'fresh message after connect', sent_at => $now + 1 },
    });
    my $broker_events = $store_chat->_poll_broker_events($relay_client);
    my @peer = grep { ($_->{type} || '') eq 'peer_message' } @$broker_events;
    is(scalar(@peer), 0, 'the broker relay of a store-seen message is deduped by id');

    # _poll_broker_events tolerates a missing broker client and still polls
    # the store.
    my $no_broker = eval { $store_chat->_poll_broker_events(undef) };
    ok(ref($no_broker) eq 'ARRAY', 'polling with no broker client returns events, not an error');
}

# --- an interact prompt wakes on a pending alert with no fresh event --------

{
    package TestEmptyBrokerClient;
    sub new { bless {}, shift }
    sub poll_user_inbox    { return [] }
    sub poll_status_updates { return [] }
    sub poll_activity      { return [] }
    sub acknowledge_messages { return 1 }

    package TestBreakReadline;
    sub new { my ($c) = @_; return bless { cb_result => undef, calls => 0 }, $c }
    sub readline {
        my ($self, $prompt, %opts) = @_;
        $self->{calls}++;
        my $cb = $opts{event_callback};
        $self->{cb_result} = $cb ? $cb->() : undef;
        return { type => '__AGENT_EVENT__', partial_input => '' };
    }
}

{
    my $wake_chat = CLIO::UI::Chat->new(
        debug => 0, config => undef, session => undef, ai_agent => undef, no_color => 1,
    );
    $wake_chat->{command_handler}{subagent_cmd}{broker_client} = TestEmptyBrokerClient->new;
    $wake_chat->{readline} = TestBreakReadline->new;

    # A peer message that was polled during the tool loop: the broker returns
    # nothing fresh now, but the alert is still pending.
    $wake_chat->{_pending_agent_alerts} = {
        'bus-pending-1' => {
            agent_id => 'mandy', kind => 'question', message_type => 'peer_message',
            text => 'the answer is waiting here', time => time(),
        },
    };

    my $out = '';
    open my $sink, '>:encoding(UTF-8)', \$out;
    local *STDOUT = $sink;
    my $result = $wake_chat->request_collaboration('Waiting on Mandy - continue?', 'context',
        { listen_broker => 1, empty_cancels => 1 });
    close $sink;

    is($wake_chat->{readline}{cb_result}, 'BREAK',
        'the interact prompt breaks on a pending alert even with no fresh event');
    ok(ref($result) eq 'HASH' && ($result->{source} || '') eq 'agent_event',
        'the broken prompt returns the agent event');
    my @returned = @{ $result->{alerts} || [] };
    is(scalar(@returned), 1, 'the pending alert is returned to the caller');
    is($returned[0]{id}, 'bus-pending-1', 'and it is the alert that was waiting');
    ok(!$wake_chat->has_pending_agent_alerts(), 'the alert is consumed once returned');
}

done_testing();
