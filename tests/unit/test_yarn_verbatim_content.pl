#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Verbatim-content contract for YaRN compression.
#
# Three properties are covered:
#
#   A. User messages and interact Q/A are never sliced to a character
#      limit. An item is rendered in full or dropped in full, and every
#      drop is recorded in an omission marker.
#   B. The current task is rendered once, not once as "Current task:"
#      and again as a duplicate request bullet.
#   C. The summary cap is enforced by whole-item eviction in priority
#      order, not by truncating the assembled text (which used to cut
#      "Next action:" and "Current blockers:" off the end).
#
# Why this exists: a user message capped at 600 characters lost its tail
# on every compression, and the tail is where acceptance criteria and
# "do not do X" constraints live. Interact replies were capped the same
# way, so a sub-agent's conclusion was dropped while its preamble
# survived.

use strict;
use warnings;
use utf8;
use lib './lib';

use Test::More;
use CLIO::Memory::YaRN;

# ===========================================================================
# A. User messages are never sliced
# ===========================================================================
subtest 'long user message survives compression byte-for-byte' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my $head = 'REQUIREMENTS: ' . ('the trim must keep user intent. ' x 40);
    my $tail = 'FINAL CONSTRAINT: never drop the user message.';
    my $request = $head . $tail;

    ok(length($request) > 600, 'fixture well beyond the old 600-char cap');

    my $r = $yarn->compress_messages([ { role => 'user', content => $request } ],
        original_task   => $request,
        context_window  => 131072,
    );

    ok(index($r->{content}, $request) >= 0,
        'request rendered verbatim, not sliced');
    like($r->{content}, qr/FINAL CONSTRAINT: never drop the user message\./,
        'tail of the message (the constraints) preserved');
};

subtest 'multi-line and multi-paragraph user message round-trips' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    # Contains a blank line and a line that looks exactly like a section
    # header. A naive line-based reader would cut the message there.
    my $request = join("\n",
        'REQUIREMENTS:',
        '- keep the user message',
        '- keep the interact reply',
        '',
        'Error: connection refused',
        'Notes: this line must not be read as a new section',
        'FINAL CONSTRAINT: preserve byte-exact.',
    );

    my $s1 = $yarn->compress_messages([ { role => 'user', content => $request } ],
        original_task  => $request,
        context_window => 131072,
    );

    # Every line survives (continuation lines are indented for the
    # section reader; indentation is reversible, truncation is not).
    my @missing;
    for my $line (grep { length } split /\n/, $request) {
        push @missing, $line unless index($s1->{content}, $line) >= 0;
    }
    is(scalar(@missing), 0, 'every line of the request present in cycle 1')
        or diag("missing:\n" . join("\n", @missing));

    # The parser must reproduce the text exactly, including the blank
    # line and the header-shaped line.
    my @parsed;
    CLIO::Memory::YaRN::_parse_previous_summary($s1->{content}, {
        commits => [], files_touched => [], decisions => [],
        user_requests => \@parsed, collaboration_exchanges => [],
    });
    my $task_field = CLIO::Memory::YaRN::_extract_indented_field(
        $s1->{content}, 'Current task');
    $task_field =~ s/^\[original\]\s*// if defined $task_field;
    is($task_field, $request, 'Current task round-trips byte-exact');

    my $s2 = $yarn->compress_messages([ { role => 'user', content => 'continue' } ],
        original_task    => 'continue',
        previous_summary => $s1->{content},
        context_window   => 131072,
    );
    my $round_trip = CLIO::Memory::YaRN::_extract_indented_field(
        $s2->{content}, 'Current task');
    $round_trip =~ s/^\[original\]\s*// if defined $round_trip;
    is($round_trip, $request, 'request survives a second cycle unchanged');
};

subtest 'user message length is not a limit key' => sub {
    my $limits = CLIO::Memory::YaRN::_compute_limits(131072);
    ok(!exists $limits->{user_request_len},
        'no user_request_len: user messages are not length-capped');
    ok(!exists $limits->{collaboration_len},
        'no collaboration_len: interact Q/A is not length-capped');
};

# ===========================================================================
# A. Interact Q/A is never sliced
# ===========================================================================
subtest 'interact reply preserved verbatim including its conclusion' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my $report = "AGENT REPORT:\n"
        . ("step detail line for the audit.\n" x 100)
        . "CRITICAL FINDING: root cause is the trim at file.pm line 123.";

    my @messages = (
        { role => 'assistant', content => '', tool_calls => [
            { id => 'call_1', function => { name => 'interact',
              arguments => '{"message":"Status?"}' } }
        ]},
        { role => 'tool', tool_call_id => 'call_1', content => $report },
    );

    my $r = $yarn->compress_for_context_recovery(\@messages,
        original_task  => 'audit task',
        context_window => 131072,
    );

    like($r->{content}, qr/CRITICAL FINDING: root cause is the trim/,
        'conclusion at the end of the reply survives');
    like($r->{content}, qr/^  A: AGENT REPORT:$/m,
        'reply rendered as a verbatim answer, not condensed');
    unlike($r->{content}, qr/\.\.\.\s*$/m,
        'no ellipsis truncation marker on the reply');
};

# ===========================================================================
# B. The current task is rendered once
# ===========================================================================
subtest 'current task is not duplicated as a request bullet' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my $task = 'Implement the streaming renderer for the wire protocol with tests';
    my $r = $yarn->compress_messages([
        { role => 'user', content => $task },
        { role => 'assistant', content => 'ok' },
    ], original_task => $task, context_window => 131072);

    my $count = () = $r->{content} =~ /\Q$task\E/g;
    is($count, 1, 'task text appears exactly once in the summary');
    like($r->{content}, qr/^\s*Current task: (?:\[original\] )?\Q$task\E/m,
        'the single copy is the Current task line');
};

# ===========================================================================
# C. Cap is enforced by whole-item eviction, never by slicing the tail
# ===========================================================================
subtest 'over-cap eviction drops whole items and records the count' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages;
    for my $i (1 .. 40) {
        push @messages,
            { role => 'user', content => "User request $i: " . ('detail ' x 150) };
        push @messages,
            { role => 'assistant', content => 'ok',
              tool_calls => [ { id => "t$i", function => {
                  name => 'file_operations',
                  arguments => "{\"path\":\"lib/File$i.pm\"}" } } ] };
        push @messages,
            { role => 'tool', content => "[abcdef$i] feat: commit $i", tool_call_id => "t$i" };
    }

    # Establish what the summary looks like with no budget pressure.
    my $uncapped = $yarn->compress_messages(\@messages,
        original_task  => 'Build the whole subsystem end to end carefully',
        max_chars      => 10_000_000,
        context_window => 131072,
    );
    my $natural_len = length($uncapped->{content});
    # The request list is capped by count (12 at 128K), so 40 requests
    # produce a count-cap marker even with a generous character budget.
    # The budget-eviction assertions below are what this test guards.
    like($uncapped->{content}, qr/omitted to fit the summary budget/,
        'the request count cap is recorded in an omission marker');

    for my $cap (2000, 5000, 12000) {
        my $r = $yarn->compress_messages(\@messages,
            original_task  => 'Build the whole subsystem end to end carefully',
            max_chars      => $cap,
            context_window => 131072,
        );
        my $len = length($r->{content});

        ok($len <= $cap, "cap=$cap respected (got $len)");
        unlike($r->{content}, qr/\S\.\.\.\n/,
            "cap=$cap: no item ends in a truncation ellipsis");

        if ($cap < $natural_len) {
            like($r->{content}, qr/omitted to fit the summary budget/,
                "cap=$cap: eviction is recorded in an omission marker");
        }
    }
};

subtest 'evicting an item never leaves half a message' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    # Distinctive head and tail per request: if an item is rendered at
    # all, both ends must be present.
    my @messages;
    for my $i (1 .. 12) {
        push @messages, {
            role    => 'user',
            content => "REQUEST-$i-HEAD " . ('body ' x 20) . "REQUEST-$i-TAIL",
        };
    }

    my $r = $yarn->compress_messages(\@messages,
        original_task  => 'Test the eviction behaviour thoroughly here',
        max_chars      => 3000,
        context_window => 131072,
    );

    my $rendered = () = $r->{content} =~ /REQUEST-\d+-HEAD/g;
    my $complete = () = $r->{content} =~ /REQUEST-(\d+)-HEAD(?:(?!REQUEST-\d+-HEAD).)*REQUEST-\1-TAIL/gs;

    ok($rendered > 0, 'at least one request rendered');
    is($complete, $rendered,
        "every rendered request ($rendered) is complete, none cut in half");
};

subtest 'protected content overflows the cap rather than being sliced' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    # Larger than the whole cap on its own.
    my $huge = 'CRITICAL: ' . ('x' x 5000) . ' END-OF-CONSTRAINT.';

    my $r = $yarn->compress_messages([ { role => 'user', content => $huge } ],
        original_task  => $huge,
        max_chars      => 1000,
        context_window => 131072,
    );

    ok(length($r->{content}) > 1000,
        'summary overflows the cap instead of slicing the message');
    like($r->{content}, qr/END-OF-CONSTRAINT\./,
        'the end of the message is still present');
    ok(index($r->{content}, $huge) >= 0,
        'message rendered byte-for-byte');
};

subtest 'eviction order keeps user requests over derived excerpts' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages;
    for my $i (1 .. 6) {
        push @messages,
            { role => 'user', content => "Important requirement $i " . ('r' x 120) };
        push @messages,
            { role => 'assistant', content => 'ok',
              tool_calls => [ { id => "f$i", function => {
                  name => 'file_operations',
                  arguments => "{\"path\":\"lib/Derived$i.pm\"}" } } ] };
        push @messages,
            { role => 'tool', content => "[deadbe$i] chore: derived $i", tool_call_id => "f$i" };
    }

    # A budget that fits the requirements but not the derived sections.
    my $r = $yarn->compress_messages(\@messages,
        original_task  => 'Keep the requirements, drop the bookkeeping',
        max_chars      => 1100,
        context_window => 131072,
    );

    like($r->{content}, qr/Important requirement 6/,
        'the newest requirement survives');
    unlike($r->{content}, qr/Files worked on:/,
        'file paths (lowest priority) are evicted first');
};

done_testing();
