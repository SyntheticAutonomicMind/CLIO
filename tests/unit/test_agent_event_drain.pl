#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: the tool loop drains pending agent / peer alerts into the model.
#
# A message that arrives while the model is working is recorded by the UI as
# a pending alert (the broker poll sees it, but a tool-loop poll does not
# render it as an event). Nothing used to read those alerts until the turn
# ended at a prompt, so a long autonomous turn ran deaf. The orchestrator
# now polls and drains at the top of every iteration, injecting the pointer
# as a user message and persisting it.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;

use CLIO::Core::WorkflowOrchestrator;

{
    package DrainFakeBroker;
    sub new { bless {}, shift }
}

{
    package DrainUI;
    sub new {
        my ($class, %args) = @_;
        return bless {
            pointer  => $args{pointer},
            polled   => 0,
            events_polled => 0,
            drained  => 0,
        }, $class;
    }
    sub _get_broker_client { return DrainFakeBroker->new }
    sub poll_agent_activity {
        my ($self) = @_;
        $self->{polled}++;
        return 0;
    }
    sub poll_agent_events { $_[0]{events_polled}++; return }
    sub drain_pending_agent_alerts {
        my ($self) = @_;
        $self->{drained}++;
        return delete $self->{pointer};
    }
}

{
    package DrainSession;
    sub new { bless { messages => [] }, shift }
    sub add_message {
        my ($self, $role, $content, $opts) = @_;
        push @{ $self->{messages} }, { role => $role, content => $content, opts => $opts || {} };
        return 1;
    }
}

# A bare orchestrator is enough: _drain_pending_agent_alerts only uses its
# UI and the session's add_message.
sub orch_with {
    my ($ui) = @_;
    return bless { ui => $ui }, 'CLIO::Core::WorkflowOrchestrator';
}

{
    my $ui = DrainUI->new(pointer => '[MESSAGE BUS] new from mandy (question)' . "\n" . 'are you there?');
    my $orch = orch_with($ui);
    my $session = DrainSession->new;
    my @messages = ({ role => 'user', content => 'the current task' });

    my $injected = $orch->_drain_pending_agent_alerts($session, \@messages);
    is($injected, 1, 'a waiting pointer is injected');
    is($ui->{polled}, 1, 'the UI activity poll ran first');
    is($ui->{drained}, 1, 'the alert drain ran');
    is(scalar(@messages), 2, 'one message added to the conversation');
    is($messages[-1]{role}, 'user', 'the pointer is a user message');
    like($messages[-1]{content}, qr/MESSAGE BUS/, 'carrying the pointer text');
    is(scalar(@{ $session->{messages} }), 1, 'the pointer is persisted on the session');
    is($session->{messages}[0]{role}, 'user', 'persisted as a user message');
    is($session->{messages}[0]{opts}{collaboration}, 'agent_event',
        'marked as an agent event for trimming');
}

{
    my $ui = DrainUI->new(pointer => undef);
    my $orch = orch_with($ui);
    my $session = DrainSession->new;
    my @messages = ({ role => 'user', content => 'the current task' });

    is($orch->_drain_pending_agent_alerts($session, \@messages), 0,
        'nothing pending injects nothing');
    is(scalar(@messages), 1, 'the conversation is unchanged');
    is(scalar(@{ $session->{messages} }), 0, 'nothing is persisted');
    is($ui->{events_polled}, 0, 'the bus store poll is skipped when a broker client exists');
}

{
    # No broker client: the UI's own poll (the bus store) still runs.
    package DrainBusOnlyUI;
    use parent -norequire, 'DrainUI';
    sub _get_broker_client { return undef }
    sub new {
        my ($class, %args) = @_;
        my $self = DrainUI->new(%args);
        return bless $self, $class;
    }
    package main;

    my $ui = DrainBusOnlyUI->new(pointer => '[MESSAGE BUS] new from mandy (message)' . "\n" . 'from the store');
    my $orch = orch_with($ui);
    my $session = DrainSession->new;
    my @messages = ({ role => 'user', content => 'the current task' });

    is($orch->_drain_pending_agent_alerts($session, \@messages), 1,
        'a store-only session still drains');
    is($ui->{events_polled}, 1, 'the UI bus poll ran when there is no broker client');
    like($messages[-1]{content}, qr/from the store/, 'and the pointer reached the conversation');
}

{
    # A UI that cannot drain is a no-op, not an error.
    package DrainPlainUI;
    sub poll_agent_activity { return 0 }
    package main;

    my $orch = orch_with(bless {}, 'DrainPlainUI');
    my $session = DrainSession->new;
    my @messages = ({ role => 'user', content => 'x' });
    is($orch->_drain_pending_agent_alerts($session, \@messages), 0,
        'a UI without the drain method is a no-op');
    is(scalar(@messages), 1, 'conversation unchanged');
}

done_testing();
