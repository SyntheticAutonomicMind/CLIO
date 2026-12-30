#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# The recent-window floor: RECENT_MIN_TURNS is a floor in turns, and a turn
# is not a unit of budget. An agentic turn is hundreds of messages, so a
# 2-turn floor can exceed the whole available budget (measured: 568 messages
# / 173,652 tokens against 168,316 available; another snapshot 735 messages
# / 358,204 tokens, 2.1x the budget). The validator then trims inside the
# window on the first iteration of every turn.
#
# The floor now cuts the oldest kept turn instead: whole message units from
# its front (an assistant tool_call with its tool results, or a single
# message) until the window fits the low watermark. The newest turn stays
# whole and what was cut goes to the dropped set for the compressed tail.

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use lib './lib';
use Test::More;
use CLIO::Core::ContextBuilder;
use CLIO::Memory::TokenEstimator qw(estimate_messages_tokens);

sub _exchanges {
    my ($prefix, $count) = @_;
    my @msgs;
    for my $n (1 .. $count) {
        my $id = "${prefix}_$n";
        push @msgs,
            { role => 'assistant', content => '',
              tool_calls => [ {
                  id => $id, type => 'function',
                  function => { name => 'read_file', arguments => qq|{"path":"/tmp/big_$n.txt"}| },
              } ] },
            { role => 'tool', tool_call_id => $id, content => ('x' x 4000) };
    }
    return @msgs;
}

# Turn 1: one big turn (60 exchanges -> ~120 messages, > the whole budget).
# Turn 2: the newest turn, small (1 exchange).
my @history = (
    { role => 'user', content => 'old request' },
    _exchanges('a', 60),
    { role => 'user', content => 'recent request' },
    _exchanges('b', 1),
    { role => 'user', content => 'now' },   # current turn, popped by _select_turns
);

my $budget_tokens = 6_000;
my $reserved      = 1_000;
my $available     = $budget_tokens - $reserved;
my $low           = int($available * $CLIO::Core::ContextBuilder::RECENT_LOW_FRACTION);

my $proj = CLIO::Core::ContextBuilder::build_projection(
    history         => \@history,
    user_input      => 'now',
    active_task     => 'old request',
    context_window  => 128_000,
    prompt_budget   => $budget_tokens,
    reserved_tokens => $reserved,
);

my @kept;
for my $turn (@{ $proj->{turns} }) { push @kept, @$turn; }
my $kept_cost = estimate_messages_tokens(\@kept);

cmp_ok($kept_cost, '<=', $low,
    "window fits the low watermark ($kept_cost <= $low)");

# The newest turn is whole: its exchange is there.
my @newest_ids = map { $_->{tool_call_id} // () }
                 grep { ($_->{role} // '') eq 'tool' } @kept;
is(scalar(grep { /^b_/ } @newest_ids), 1,
    'the newest turn survives whole');

# Tool calls and results were cut as units, never separated.
my %calls = map { ($_->{tool_calls}[0]{id} => 1) }
            grep { ($_->{role} // '') eq 'assistant' && $_->{tool_calls} } @kept;
my %results = map { ($_->{tool_call_id} => 1) }
              grep { ($_->{role} // '') eq 'tool' } @kept;
is_deeply([ sort keys %calls ], [ sort keys %results ],
    'every kept tool_call has its tool result (no orphaned pairs)');

# What was cut went to the dropped set so the tail summarizes it.
cmp_ok($proj->{stats}{dropped_messages}, '>', 60,
    'the cut messages are in the dropped set');

# The floor protects the newest turn even when it alone exceeds the low
# watermark: the work in progress is never cut, the validator trims it
# only if it exceeds the hard limit.
{
    my @big_newest = (
        { role => 'user', content => 'old request' },
        _exchanges('a', 60),
        { role => 'user', content => 'recent request' },
        _exchanges('c', 10),
        { role => 'user', content => 'now' },
    );
    my $p2 = CLIO::Core::ContextBuilder::build_projection(
        history         => \@big_newest,
        user_input      => 'now',
        active_task     => 'old request',
        context_window  => 128_000,
        prompt_budget   => $budget_tokens,
        reserved_tokens => $reserved,
    );
    my @k2;
    for my $turn (@{ $p2->{turns} }) { push @k2, @$turn; }
    my @ids2 = map { $_->{tool_call_id} // () }
               grep { ($_->{role} // '') eq 'tool' } @k2;
    is(scalar(grep { /^c_/ } @ids2), 10,
        'a newest turn larger than the watermark is still kept whole');
}

done_testing();