#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# The compressed-tail cap is sized against the budget that is free after the
# kept window: free = prompt_budget - reserved - kept.
#
# kept used to be measured BEFORE the repeat collapses (cross-turn dedup and
# collapse_repeated_tool_exchanges). Those collapses remove the bulk of a
# long tool loop, so a window that the collapse had already shrunk looked
# like it filled the budget, free went negative, and the tail fell back to
# the 0.5%-of-window floor - the "fixed cap regardless of volume" behavior
# the proportional cap was written to replace.

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use lib './lib';
use Test::More;
use CLIO::Core::ContextBuilder;

my $ctext = 'working on the thing ' x 1000;  # ~20,000 chars per message

sub _exchange {
    my ($n) = @_;
    my $id = "call_$n";
    return (
        { role => 'assistant', content => '',
          tool_calls => [ {
              id => $id, type => 'function',
              function => { name => 'read_file', arguments => '{"path":"/tmp/same.txt"}' },
          } ] },
        { role => 'tool', tool_call_id => $id, content => ('x' x 400) },
    );
}

# Two big dropped turns (so a large tail is warranted) + two small recent
# turns, the first carrying a long repeated tool loop (so the collapse
# fires).
my @history = (
    { role => 'user', content => 'original task: ' . $ctext },
    { role => 'assistant', content => 'I looked at the repository ' . $ctext },
    { role => 'user', content => 'second request: ' . $ctext },
    { role => 'assistant', content => 'I read the module ' . $ctext },
    { role => 'user', content => 'recent turn' },
);
push @history, _exchange($_) for 1 .. 200;
push @history, { role => 'user', content => 'one more thing' },
               { role => 'assistant', content => 'ok' },
               { role => 'user', content => 'now' };

my $CTX      = 200_000;
my $budget   = 20_000;
my $reserved = 1_000;

my $proj = CLIO::Core::ContextBuilder::build_projection(
    history         => \@history,
    user_input      => 'now',
    active_task     => 'original task',
    context_window  => $CTX,
    prompt_budget   => $budget,
    reserved_tokens => $reserved,
);

my $stats = $proj->{stats};

# The collapse fired: 200 exchanges shrank to a handful of messages.
ok($stats->{recent_messages} < 20,
    "repeat collapse shrank the window ($stats->{recent_messages} messages)");

# kept_estimate is the post-collapse cost of the window.
my $post_collapse_kept = $stats->{kept_estimate};
cmp_ok($post_collapse_kept, '<', 5_000,
    "kept_estimate is the post-collapse cost ($post_collapse_kept tokens)");

# Free budget is positive once the window is measured post-collapse.
my $free = $budget - $reserved - $post_collapse_kept;
cmp_ok($free, '>', 0, "free budget is positive ($free tokens)");

# The cap: max(0.5% of window, 10% of dropped), bounded by 15% of free.
# 0.5% of 200,000 = 1,000 tokens (~4,040 chars) is the floor.
my $dropped_estimate = $stats->{dropped_estimate};
my $cap = CLIO::Core::ContextBuilder::_compute_compressed_tail_cap(
    $CTX, $dropped_estimate, $budget, $reserved, $post_collapse_kept,
);
my $floor_cap = CLIO::Core::ContextBuilder::_compute_compressed_tail_cap(
    $CTX, $dropped_estimate, $budget, $reserved, $budget * 2,   # pre-collapse
);
cmp_ok($cap, '>', $floor_cap,
    "post-collapse cap ($cap chars) exceeds the floor cap ($floor_cap chars)");

# The tail content itself is non-empty and within the cap.
ok(length($proj->{compressed_tail} // '') > 0, 'a tail was produced');
cmp_ok(length($proj->{compressed_tail} // ''), '<=', $cap + 100,
    'tail fits the cap');

done_testing();