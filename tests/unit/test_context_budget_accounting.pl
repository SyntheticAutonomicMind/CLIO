#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Budget accounting for the per-request projection.
#
# Two properties matter here. The recent window must not move its first
# message on every request, because a moved first message invalidates the
# provider's cached prefix. And everything the request spends outside its
# history (system prompt, tool schema, user input, dynamic context) has to
# be subtracted before the window and the compressed tail are sized, or the
# tail turns a request that would have fitted into one that triggers a trim.

use strict;
use warnings;
use utf8;
use lib './lib';

use Test::More;
use CLIO::Core::ContextBuilder;
use CLIO::Memory::TokenEstimator qw(estimate_tokens estimate_messages_tokens);

sub make_turn {
    my ($i) = @_;
    return [
        { role => 'user',      content => "request $i " . ('u' x 400) },
        { role => 'assistant', content => "answer $i " . ('a' x 400) },
    ];
}

# ------------------------------------------------------- budget exhaustion --

subtest 'no budget keeps everything' => sub {
    my @turns = map { make_turn($_) } 1 .. 20;
    my $keep = CLIO::Core::ContextBuilder::_recent_count_for_budget(
        \@turns, { prompt_budget => undef, reserved => 0 }, {});
    is($keep, scalar(@turns), 'a caller with no budget keeps the session intact');
};

subtest 'an exhausted budget keeps the floor, not everything' => sub {
    my @turns = map { make_turn($_) } 1 .. 20;
    my $keep = CLIO::Core::ContextBuilder::_recent_count_for_budget(
        \@turns, { prompt_budget => 1000, reserved => 5000 }, {});
    is($keep, $CLIO::Core::ContextBuilder::RECENT_MIN_TURNS,
        'committed content that fills the budget leaves the minimum window');
};

# ------------------------------------------------------------ sticky window --

subtest 'the window start stays fixed while the kept turns fit' => sub {
    my @turns = map { make_turn($_) } 1 .. 90;
    my $budget = { prompt_budget => 30_000, reserved => 10_000 };

    my $session = {};
    my $first = CLIO::Core::ContextBuilder::_recent_count_for_budget(
        \@turns, $budget, $session);

    my @grown = (@turns, make_turn(91));
    my $second = CLIO::Core::ContextBuilder::_recent_count_for_budget(
        \@grown, $budget, $session);

    is($second, $first + 1,
        'one new turn grows the kept window by one, so the first message does not move');
};

subtest 'without a session the window re-anchors to the newest turn' => sub {
    my @turns = map { make_turn($_) } 1 .. 90;
    my $budget = { prompt_budget => 30_000, reserved => 10_000 };

    my $first = CLIO::Core::ContextBuilder::_recent_count_for_budget(
        \@turns, $budget, undef);
    my $second = CLIO::Core::ContextBuilder::_recent_count_for_budget(
        [@turns, make_turn(91)], $budget, undef);

    is($second, $first,
        'a stateless caller keeps a fixed turn count, which moves the start');
};

subtest 'the window advances when the kept turns outgrow the watermark' => sub {
    my @turns = map { make_turn($_) } 1 .. 120;
    my $budget = { prompt_budget => 30_000, reserved => 10_000 };
    my $session = {};

    my $previous = CLIO::Core::ContextBuilder::_recent_count_for_budget(
        \@turns, $budget, $session);

    # Add enough turns to cross the fill watermark. The start must move
    # rather than the window growing without bound.
    my @grown = (@turns, map { make_turn($_) } 121 .. 160);
    my $current = CLIO::Core::ContextBuilder::_recent_count_for_budget(
        \@grown, $budget, $session);

    ok($current <= $previous + 1,
        "the window does not grow without bound (was $previous, now $current)");
};

# ------------------------------------------------------- committed dynamic --

subtest 'the compressed tail is sized against the budget actually free' => sub {
    my @turns = map { make_turn($_) } 1 .. 60;
    my @history = map { @$_ } @turns;

    my $system = 'S' x (9_000 * 4);
    my $reserved = estimate_tokens($system);
    my $prompt_budget = 60_000;

    # A large paste that leaves enough budget for the window but not for a
    # tail sized as a fraction of the whole prompt budget.
    my $paste = ('2026-12-10 ERROR ' . ('y' x 200) . "\n") x 700;

    my $projection = CLIO::Core::ContextBuilder::build_projection(
        history             => \@history,
        user_input          => $paste,
        active_task         => 'analyze the log',
        prompt_budget       => $prompt_budget,
        reserved_tokens     => $reserved,
        context_window      => 100_000,
        session             => {},
    );

    my @messages = ({ role => 'system', content => $system });
    push @messages, @{ $projection->{turns} || [] };
    push @messages, {
        role    => 'user',
        content => ($projection->{compressed_tail} // '') . "\n---\n" . $paste,
    };

    my $total = estimate_messages_tokens(\@messages);
    ok($total <= $prompt_budget,
        "the projection fits the prompt budget (got $total, budget $prompt_budget)");
};

done_testing();
