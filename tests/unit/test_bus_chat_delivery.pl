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

done_testing();
