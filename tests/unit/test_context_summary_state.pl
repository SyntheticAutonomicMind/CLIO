#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# State that has to survive more than one trim.
#
# The context summary is rebuilt from the messages in each compression
# batch plus the previous summary. Anything a batch cannot rebuild - work
# that was completed before its tool calls were dropped - must be read back
# from the previous summary, or the record lives for exactly one cycle.
# These tests pin that contract, the eviction order that decides what is
# lost first, and the two parser fixes that keep the summary stable across
# cycles (the [original] marker and a Current task that follows the user).

use strict;
use warnings;
use utf8;
use lib './lib';

use Test::More;
use CLIO::Memory::YaRN;

my $yarn = CLIO::Memory::YaRN->new();

sub write_call {
    my ($id, $path) = @_;
    return {
        role       => 'assistant',
        content    => '',
        tool_calls => [ {
            id       => $id,
            function => {
                name      => 'write_file',
                arguments => '{"path":"' . $path . '","content":"x"}',
            },
        } ],
    };
}

sub tool_result {
    my ($id, $content) = @_;
    return { role => 'tool', tool_call_id => $id, content => $content };
}

# --------------------------------------------------------------- carryover --

subtest 'work completed survives every compression cycle' => sub {
    my $cycle1 = [
        { role => 'user', content => 'Build the audit harness end to end please' },
        write_call('c1', 'lib/CLIO/Core/ContextBuilder.pm'),
        tool_result('c1', 'File written successfully: lib/CLIO/Core/ContextBuilder.pm'),
        write_call('v1', 'lib/CLIO/Memory/YaRN.pm'),
        tool_result('v1', 'File written successfully: lib/CLIO/Memory/YaRN.pm'),
        { role => 'assistant', content => 'Done.' },
    ];

    my $r1 = $yarn->compress_messages($cycle1,
        original_task  => 'Build the audit harness end to end please',
        context_window => 200_000,
    );
    like($r1->{content}, qr/Work completed:/, 'cycle 1 records work');
    like($r1->{content}, qr/ContextBuilder\.pm/, 'cycle 1 names the path');

    # Later cycles contain no tool calls. The previous summary is the only
    # place the completion record can come from.
    my $prev = $r1->{content};
    for my $cycle (2 .. 5) {
        my $r = $yarn->compress_messages(
            [ { role => 'user', content => "continue with step $cycle please" },
              { role => 'assistant', content => 'ok' } ],
            previous_summary => $prev,
            original_task    => "continue with step $cycle please",
            context_window   => 200_000,
        );
        $prev = $r->{content};

        like($prev, qr/Work completed:/, "cycle $cycle keeps the Work completed section");
        like($prev, qr/ContextBuilder\.pm/, "cycle $cycle keeps the first path");
        like($prev, qr/YaRN\.pm/, "cycle $cycle keeps the second path");

        my $occurrences = () = $prev =~ /written: lib\/CLIO\/Core\/ContextBuilder\.pm/g;
        is($occurrences, 1, "cycle $cycle records the path exactly once");
    }
};

subtest 'verification verdicts survive every compression cycle' => sub {
    my $cycle1 = [
        { role => 'user', content => 'Run the suite and report the result' },
        { role => 'assistant', content => '', tool_calls => [ {
            id => 't1', function => {
                name      => 'terminal_operations',
                arguments => '{"operation":"exec","command":"prove -Ilib tests/unit/test_yarn_work_completed.pl"}',
            },
        } ] },
        tool_result('t1', "All tests passed\n[exit:0]"),
        { role => 'assistant', content => 'Suite passes.' },
    ];

    my $r1 = $yarn->compress_messages($cycle1,
        original_task  => 'Run the suite and report the result',
        context_window => 200_000,
    );
    like($r1->{content}, qr/verified:.*test_yarn_work_completed\.pl.*all tests passed/,
        'cycle 1 records the verification and its verdict');

    my $r2 = $yarn->compress_messages(
        [ { role => 'user', content => 'next step please' },
          { role => 'assistant', content => 'ok' } ],
        previous_summary => $r1->{content},
        original_task    => 'next step please',
        context_window   => 200_000,
    );
    like($r2->{content}, qr/verified:.*test_yarn_work_completed\.pl.*all tests passed/,
        'cycle 2 keeps the verification');
};

subtest 'a failed call is never carried as completed work' => sub {
    my $messages = [
        { role => 'user', content => 'write the file' },
        write_call('bad', 'lib/CLIO/Core/Nope.pm'),
        tool_result('bad', 'Error: permission denied'),
        { role => 'assistant', content => 'That failed.' },
    ];
    my $r = $yarn->compress_messages($messages,
        original_task => 'write the file', context_window => 200_000);
    unlike($r->{content}, qr/written: lib\/CLIO\/Core\/Nope\.pm/,
        'a failed write is not reported as completed');
};

# The projection path pre-filters the messages it hands to YaRN. An
# assistant message carrying a tool call usually has empty content, so a
# content-only filter removes the call and leaves the result unpaired.
subtest 'the projection path records completed work' => sub {
    require CLIO::Core::ContextBuilder;

    my @history;
    for my $i (1 .. 30) {
        push @history,
            { role => 'user', content => "step $i please " . ('u' x 200) },
            {
                role    => 'assistant',
                content => '',
                tool_calls => [ {
                    id       => "w$i",
                    function => {
                        name      => 'write_file',
                        arguments => '{"path":"lib/File' . $i . '.pm","content":"x"}',
                    },
                } ],
            },
            {
                role         => 'tool',
                tool_call_id => "w$i",
                content      => 'File written successfully: lib/File' . $i . ".pm\n" . ('r' x 2000),
            },
            { role => 'assistant', content => 'ok' };
    }

    my $projection = CLIO::Core::ContextBuilder::build_projection(
        history         => \@history,
        user_input      => 'continue',
        prompt_budget   => 20_000,
        reserved_tokens => 5_000,
        context_window  => 100_000,
        session         => {},
    );

    like($projection->{compressed_tail}, qr/Work completed:/,
        'the projection tail records completed work');
    like($projection->{compressed_tail}, qr/lib\/File\d+\.pm/,
        'the projection tail names the completed path');
};

# ----------------------------------------------------------------- eviction --

subtest 'next action and blockers outlast a derived work list' => sub {
    my $long = 'lib/CLIO/Core/' . ('z' x 100) . '.pm';
    my @messages = ({ role => 'user', content => 'do a lot of work' });
    for my $i (0 .. 13) {
        push @messages,
            write_call("w$i", $long . $i),
            tool_result("w$i", 'File written successfully: ' . $long . $i);
    }
    push @messages, { role => 'assistant', content => 'done' };

    my $prev = "<thread_summary>\n\nNext action: run the full suite then commit\n\n</thread_summary>";

    my $r = $yarn->compress_messages(\@messages,
        previous_summary => $prev,
        original_task    => 'do a lot of work and keep the state coherent',
        unresolved       => ['the work record must survive'],
        context_window   => 200_000,
        max_chars        => 900,
    );

    like($r->{content}, qr/Next action:/, 'next action survives a tight cap');
    like($r->{content}, qr/Current blockers:/, 'blockers survive a tight cap');
};

# ----------------------------------------------------------- request bounds --

subtest 'recent user requests are bounded and the anchor is kept' => sub {
    my @messages = ({ role => 'user', content => 'ORIGINAL REQUEST: build the whole thing carefully' });
    for my $i (1 .. 40) {
        push @messages, { role => 'user', content => "request number $i with enough detail" },
                         { role => 'assistant', content => 'ok' };
    }

    my $r = $yarn->compress_messages(\@messages,
        original_task  => 'ORIGINAL REQUEST: build the whole thing carefully',
        context_window => 200_000,
        max_chars      => 60_000,
    );
    my $content = $r->{content};

    my $rendered = () = $content =~ /^- (?:\[original\] )?request number /mg;
    is($rendered, 12, 'at most twelve requests are retained at 128K');
    like($content, qr/ORIGINAL REQUEST/, 'the original request survives the cap');
    like($content, qr/\[original\]/, 'the original request keeps its marker');
    like($content, qr/omitted to fit the summary budget/, 'the drop is recorded');

    # The newest request must be the one kept, not the oldest.
    like($content, qr/request number 40/, 'the newest request is retained');
    unlike($content, qr/^- request number 1 with/m, 'the oldest requests are dropped first');
};

subtest 'an exact repeated request is stored once' => sub {
    my @messages = ({ role => 'user', content => 'the original task statement' });
    for my $i (1 .. 5) {
        push @messages, { role => 'user', content => 'continue' },
                         { role => 'assistant', content => 'ok' };
    }
    my $r = $yarn->compress_messages(\@messages,
        original_task => 'the original task statement', context_window => 200_000);
    my $count = () = $r->{content} =~ /^- continue$/mg;
    is($count, 1, 'five identical requests render as one bullet');
};

# ---------------------------------------------------------------- [original] --

subtest 'the original marker is not doubled across cycles' => sub {
    my $summary = <<'EOF';
<thread_summary>

Current task: The initial widget construction task

Recent user requests:
- [original] The initial widget construction task
</thread_summary>
EOF

    my $r = $yarn->compress_messages(
        [ { role => 'user', content => 'next step please' },
          { role => 'assistant', content => 'ok' } ],
        previous_summary => $summary,
        original_task    => 'next step please',
        context_window   => 200_000,
    );

    unlike($r->{content}, qr/\[original\] \[original\]/, 'the marker is emitted once');
    my $markers = () = $r->{content} =~ /\[original\]/g;
    is($markers, 1, 'exactly one [original] marker in the summary');

    # The original request must not be duplicated as both the carried task
    # and a request bullet.
    my $text = 'The initial widget construction task';
    my $occurrences = () = $r->{content} =~ /\Q$text\E/g;
    is($occurrences, 1, 'the original request is rendered once');
};

# -------------------------------------------------------------- current task --

subtest 'Current task follows a new short instruction' => sub {
    my $summary = "<thread_summary>\n\nCurrent task: the old task\n\n</thread_summary>";
    my $r = $yarn->compress_messages(
        [ { role => 'user', content => 'rename the helper' },
          { role => 'assistant', content => 'ok' } ],
        previous_summary => $summary,
        original_task    => 'rename the helper',
        context_window   => 200_000,
    );
    like($r->{content}, qr/^Current task: (?:\[original\] )?rename the helper$/m,
        'a concise instruction replaces the carried task');
};

subtest 'an acknowledgement does not replace the carried task' => sub {
    my $summary = "<thread_summary>\n\nCurrent task: refactor the session layer\n\n</thread_summary>";
    for my $ack ('continue', 'go ahead', 'yes please', 'continue doing the thing please') {
        my $r = $yarn->compress_messages(
            [ { role => 'user', content => $ack },
              { role => 'assistant', content => 'ok' } ],
            previous_summary => $summary,
            original_task    => $ack,
            context_window   => 200_000,
        );
        like($r->{content}, qr/^Current task: (?:\[original\] )?refactor the session layer$/m,
            "'$ack' leaves the carried task in place");
    }
};

done_testing();
