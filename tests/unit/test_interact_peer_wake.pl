#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: an interact prompt wakes for a peer message.
#
# The manager blocks in `interact` waiting for the user. A peer message on
# the inter-agent bus must wake it there the same way it wakes the idle
# prompt - not wait for the user to type or cancel.
#
# Two things had to hold for that:
#   1. interact must ask the UI to multiplex the broker even when the model
#      did not pass listen_broker (the model never does; the session has a
#      broker because the bus started it).
#   2. the peer_message event that breaks the prompt must be rendered into
#      the tool result (only agent_message events were).

use strict;
use warnings;
use utf8;
use lib './lib';
use Test::More;
use CLIO::Tools::Interact;

# A UI that behaves like the real Chat: it has a broker client (the bus
# started one) and request_collaboration returns a hashref when it is asked
# to listen to the broker.
package WakeUI;
sub new {
    my ($class, %args) = @_;
    return bless {
        has_broker => $args{has_broker} // 1,
        next_result => $args{next_result} // undef,
        next_input  => $args{next_input} // 'user reply',
        saw_options => undef,
    }, $class;
}
sub _get_broker_client { return $_[0]{has_broker} ? bless({}, 'FakeBrokerClient') : undef }
sub request_collaboration {
    my ($self, $message, $context, $options) = @_;
    $self->{saw_options} = $options;
    if ($options && $options->{listen_broker}) {
        return $self->{next_result} if defined $self->{next_result};
        return { source => 'user', input => $self->{next_input}, events => [] };
    }
    return $self->{next_input};
}
sub can             { 1 }
sub colorize        { $_[1] }
sub spinner         { undef }
sub theme_mgr       { undef }
sub get_tool_display_format { 'inline' }

package main;

sub run_interact {
    my (%args) = @_;
    my $ui   = WakeUI->new(%args);
    my $tool = CLIO::Tools::Interact->new(debug => 0);
    my $result = $tool->execute(
        { operation => 'request_input', message => 'Continue?', %{ $args{params} || {} } },
        { ui => $ui, session => undef }
    );
    return ($result, $ui);
}

# === 1: the model did not pass listen_broker, but the session has a broker ===
{
    my ($result, $ui) = run_interact(
        next_result => {
            source => 'agent_event',
            input  => undef,
            events => [
                { type => 'peer_message', agent_id => 'mandy', peer_id => 'mandy',
                  message_type => 'peer_message', kind => 'question',
                  content => 'CLIO, the lamp test came back negative.' },
            ],
        },
    );

    ok($ui->{saw_options}{listen_broker}, 'interact listens to the broker when the session has one');
    ok($result->{success}, 'the tool returns success on the wake');
    like($result->{output}, qr/\[MESSAGE BUS\] new from mandy \(question\)/,
        'the peer message is rendered into the tool result in the MESSAGE BUS shape');
    like($result->{output}, qr/the lamp test came back negative\./,
        'the peer text is there');
    like($result->{output}, qr/bus_send\(peer: "mandy"/,
        'and it says how to answer');
    is($result->{metadata}{source}, 'agent_event', 'metadata says the prompt was broken by an event');
}

# === 2: a peer message plus a user reply both come through =================
{
    my ($result, $ui) = run_interact(
        next_result => {
            source => 'user',
            input  => 'yes, go ahead',
            events => [
                { type => 'peer_message', agent_id => 'mandy', kind => 'message',
                  content => 'one more thing' },
            ],
        },
        params => { listen_broker => 1 },
    );

    like($result->{output}, qr/\[USER REPLY to your question above\]/,
        'the user reply is still enveloped');
    like($result->{output}, qr/\[MESSAGE BUS\] new from mandy \(message\)/,
        'the peer message that arrived while waiting is included');
    like($result->{output}, qr/one more thing/, 'with its text');
}

# === 3: an agent message is still rendered as before ========================
{
    my ($result) = run_interact(
        next_result => {
            source => 'agent_event',
            input  => undef,
            events => [
                { type => 'agent_message', agent_id => 'agent-1',
                  message_type => 'message', content => 'subagent finished' },
            ],
        },
    );
    like($result->{output}, qr/Agent message received:/, 'agent message framing is unchanged');
    like($result->{output}, qr/\[agent-1\] \(message\): subagent finished/, 'agent message body is unchanged');
}

# === 4: no broker in the session: the plain path is still used ==============
{
    my ($result, $ui) = run_interact(has_broker => 0, next_input => 'plain reply');
    ok(!$ui->{saw_options}, 'without a broker client the prompt is a plain readline');
    like($result->{output}, qr/USER REPLY/, 'and the reply is enveloped');
}

# === 5: a pending alert returned with a user reply is not swallowed ==========
{
    my ($result) = run_interact(
        next_result => {
            source => 'user',
            input  => 'yes, go ahead',
            events => [],
            alerts => [
                { id => 'bus-1', message_type => 'peer_message', agent_id => 'mandy',
                  kind => 'question', text => 'the peer was still waiting' },
            ],
        },
        params => { listen_broker => 1 },
    );

    like($result->{output}, qr/\[USER REPLY to your question above\]/,
        'the user reply is still enveloped');
    like($result->{output}, qr/\[MESSAGE BUS\] new from mandy \(question\)/,
        'a pending alert not in the event list is included');
    like($result->{output}, qr/the peer was still waiting/, 'with its text');
}

# === 6: an alert already represented by an event is not repeated ============
{
    my ($result) = run_interact(
        next_result => {
            source => 'agent_event', input => undef,
            events => [
                { type => 'peer_message', agent_id => 'mandy', kind => 'question',
                  content => 'once only', id => 'bus-2' },
            ],
            alerts => [
                { id => 'bus-2', message_type => 'peer_message', agent_id => 'mandy',
                  kind => 'question', text => 'once only' },
            ],
        },
    );

    my $count = () = $result->{output} =~ /\[MESSAGE BUS\]/g;
    is($count, 1, 'an alert already in the event list is not repeated');
    like($result->{output}, qr/once only/, 'the text is there');
}

done_testing();
