#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Work-completed tracking in the context summary.
#
# An agent that resumes after a trim sees the user's requests and whatever
# the summary preserved. If the summary records only intent, the agent
# cannot distinguish finished work from pending work and repeats work that
# already landed. These tests cover the record that prevents it:
#
#   1. Successful file writes appear in "Work completed"
#   2. Failed calls do not - a claim the tool layer did not confirm is a
#      claim the summary must not make
#   3. Commits are extracted from real git output shapes
#   4. Verification runs report their verdict
#   5. A completed path is not repeated in "Files worked on"
#   6. usize appears only for reads, not for completed work
#   7. Noisy candidates are rejected from blockers and discoveries

use strict;
use warnings;
use utf8;
use lib './lib';

use Test::More;
use CLIO::Memory::YaRN;

sub call {
    my ($id, $name, $args) = @_;
    return {
        role    => 'assistant',
        content => '',
        tool_calls => [ { id => $id, function => { name => $name, arguments => $args } } ],
    };
}

sub result {
    my ($id, $name, $content, %meta) = @_;
    return {
        role         => 'tool',
        tool_call_id => $id,
        name         => $name,
        content      => $content,
        %meta,
    };
}

# ===========================================================================
# 1. Successful changes are reported
# ===========================================================================
subtest 'successful file changes appear in Work completed' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Build the widget subsystem.' },
        call('c1', 'write_file', '{"path":"lib/Widget.pm","content":"package Widget;"}'),
        result('c1', 'write_file', 'File created successfully'),
        call('c2', 'replace_string', '{"path":"lib/App.pm","old_string":"a","new_string":"b"}'),
        result('c2', 'replace_string', 'Replaced 1 occurrence(s) successfully'),
        call('c3', 'delete_file', '{"path":"lib/Old.pm"}'),
        result('c3', 'delete_file', 'Deleted successfully'),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    my $content = $r->{content};

    like($content, qr/^Work completed:$/m, 'Work completed section present');
    like($content, qr/^\- created: lib\/Widget\.pm$/m, 'file creation recorded');
    like($content, qr/^\- edited: lib\/App\.pm$/m, 'edit recorded');
    like($content, qr/^\- deleted: lib\/Old\.pm$/m, 'deletion recorded');
};

subtest 'a create followed by an edit reports the stronger verb once' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Add the module then fix a typo in it.' },
        call('c1', 'write_file', '{"path":"lib/Widget.pm","content":"x"}'),
        result('c1', 'write_file', 'File created successfully'),
        call('c2', 'replace_string', '{"path":"lib/Widget.pm","old_string":"x","new_string":"y"}'),
        result('c2', 'replace_string', 'Replaced 1 occurrence(s) successfully'),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);

    my $mentions = () = $r->{content} =~ /lib\/Widget\.pm/g;
    is($mentions, 1, 'path listed exactly once');
    like($r->{content}, qr/^\- created: lib\/Widget\.pm$/m,
        'reported as created, the most informative verb');
};

subtest 'a deleted path outranks an earlier edit' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Remove the obsolete module after editing it.' },
        call('c1', 'replace_string', '{"path":"lib/Dead.pm","old_string":"a","new_string":"b"}'),
        result('c1', 'replace_string', 'Replaced 1 occurrence(s) successfully'),
        call('c2', 'delete_file', '{"path":"lib/Dead.pm"}'),
        result('c2', 'delete_file', 'Deleted successfully'),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    like($r->{content}, qr/^\- deleted: lib\/Dead\.pm$/m, 'reported as deleted');
};

# ===========================================================================
# 2. Unconfirmed work is not claimed
# ===========================================================================
subtest 'a failed call is not reported as completed work' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Write the module.' },
        call('c1', 'write_file', '{"path":"lib/Denied.pm","content":"x"}'),
        result('c1', 'write_file', 'Permission denied', is_error => 1),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    unlike($r->{content}, qr/Work completed/,
        'no Work completed section when nothing succeeded');
    unlike($r->{content}, qr/lib\/Denied\.pm.*created/,
        'failed write not claimed as a creation');
};

subtest 'a call whose result never arrived is not claimed' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    # The result was dropped at the trim boundary. The call alone proves
    # intent, not completion.
    my @messages = (
        { role => 'user', content => 'Write the module and keep going.' },
        call('c1', 'write_file', '{"path":"lib/Orphan.pm","content":"x"}'),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    unlike($r->{content}, qr/created: lib\/Orphan\.pm/,
        'unpaired call not reported as completed');
};

subtest 'a non-zero exit is not reported as completed work' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Run the build.' },
        call('c1', 'terminal_operations', '{"operation":"exec","command":"make build"}'),
        result('c1', 'terminal_operations', "compile error\n[exit:1 | 20ms]"),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    unlike($r->{content}, qr/verified: make build/,
        'failing command not recorded as verification');
};

# ===========================================================================
# 3. Commit extraction accepts real git output
# ===========================================================================
subtest 'commits are extracted from git output shapes' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Commit the work so far, then check the log.' },
        call('c1', 'commit', '{"message":"feat: add widget"}'),
        result('c1', 'commit', "[main 756733e9] feat: add widget\n 2 files changed, 10 insertions(+)"),
        call('c2', 'log', '{}'),
        result('c2', 'log', "a1b2c3d chore(release): prepare version 20261209.1\n7d3347bd fix(cli): reject unrecognized options"),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    my $content = $r->{content};

    like($content, qr/Commits:/, 'Commits section present');
    like($content, qr/756733e9: feat: add widget/, 'commit with branch prefix extracted');
    like($content, qr/a1b2c3d: chore\(release\)/, 'git log --oneline entry extracted');
    like($content, qr/7d3347bd: fix\(cli\)/, 'second log entry extracted');
};

subtest 'root-commit and detached-HEAD shapes are extracted' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    for my $output (
        "[main (root-commit) 7d3347bd] chore(release): prepare version 20261209.1",
        "[detached HEAD abc1234] fix: detached work",
        "[feature/long-branch-name deadbee] feat: branch work",
        "[abc1234] legacy hash-only shape",
    ) {
        my @messages = (
            { role => 'user', content => 'Commit the current state of the work.' },
            call('c1', 'commit', '{"message":"x"}'),
            result('c1', 'commit', $output),
        );
        my $r = $yarn->compress_messages(\@messages, context_window => 131072);
        like($r->{content}, qr/Commits:/, "Commits section for: $output");
        my ($hash) = $output =~ /([0-9a-f]{7,40})\]/;
        like($r->{content}, qr/\Q$hash\E/, "hash $hash extracted from: $output");
    }
};

subtest 'preview markers are not mistaken for commits' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Read the large file and summarise what it does.' },
        call('c1', 'read_tool_result', '{"toolCallId":"abc"}'),
        result('c1', 'read_tool_result', "[TOOL_RESULT_PREVIEW: First 16384 bytes shown]\nsome content"),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    unlike($r->{content}, qr/Commits:/, 'no bogus Commits section');
};

# ===========================================================================
# 4. Verification runs report their verdict
# ===========================================================================
subtest 'test runs are recorded with their verdict' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Make the suite pass and report back.' },
        call('c1', 'terminal_operations', '{"operation":"exec","command":"perl tests/run_all_tests.pl"}'),
        result('c1', 'terminal_operations', "ok 1 - one\nok 2 - two\n1..2\n[exit:0 | 400ms]"),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    like($r->{content}, qr/^- verified: perl tests\/run_all_tests\.pl \(2 tests, all passed\)$/m,
        'verification recorded with its verdict');
};

subtest 'a failing test run reports the failure count' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Run the suite and show me the failures.' },
        call('c1', 'terminal_operations', '{"operation":"exec","command":"prove -Ilib t/"}'),
        result('c1', 'terminal_operations', "ok 1\nnot ok 2\nnot ok 3\n[exit:1 | 90ms]"),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    # A failing run is unresolved state, not completed work, but it is
    # still the record of a verification attempt.
    unlike($r->{content}, qr/verified: prove.*all passed/,
        'failing run not reported as passing');
};

subtest 'non-verification commands are not recorded' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Look at the working tree status before we start.' },
        call('c1', 'terminal_operations', '{"operation":"exec","command":"git status --short"}'),
        result('c1', 'terminal_operations', " M lib/A.pm\n[exit:0 | 10ms]"),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    unlike($r->{content}, qr/verified:/, 'plain inspection not recorded as verification');
};

# ===========================================================================
# 5/6. No duplication between sections
# ===========================================================================
subtest 'a completed path does not repeat under Files worked on' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Write the module and then read it back to check.' },
        call('c1', 'write_file', '{"path":"lib/Widget.pm","content":"x"}'),
        result('c1', 'write_file', 'File created successfully'),
        call('c2', 'read_file', '{"path":"lib/Widget.pm"}'),
        result('c2', 'read_file', 'package Widget;'),
        call('c3', 'read_file', '{"path":"lib/Other.pm"}'),
        result('c3', 'read_file', 'package Other;'),
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    my @work_lines = ($r->{content} =~ /^\- created: (.*)$/m);
    my @file_lines = ($r->{content} =~ /^Files worked on:\n((?:- .*\n?)+)/m);

    like($r->{content}, qr/^\- created: lib\/Widget\.pm$/m, 'completed path recorded once');
    unlike(join('', @file_lines), qr/lib\/Widget\.pm/,
        'completed path not repeated in Files worked on');
    like(join('', @file_lines), qr/lib\/Other\.pm/,
        'read-only path still listed under Files worked on');
};

# ===========================================================================
# 7. Noise filtering
# ===========================================================================
subtest 'process narration is not harvested as a discovery' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Investigate the rendering problem thoroughly please.' },
        { role => 'assistant',
          content => "I'll check what is important here. "
                   . "Let me look at the important parts next. " },
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    unlike($r->{content}, qr/Discoveries:/, 'no discoveries harvested from narration');
};

subtest 'a real finding is still harvested' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Investigate the rendering problem thoroughly please.' },
        { role => 'assistant',
          content => 'I discovered that the B glyph has a width bug in the renderer. ' },
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    like($r->{content}, qr/Discoveries:/, 'Discoveries section present');
    like($r->{content}, qr/B glyph has a width bug/, 'real finding preserved');
};

subtest 'context-machinery remarks are not harvested as discoveries' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'Fix the compression behaviour in the summary path.' },
        { role => 'assistant',
          content => 'The summary budget is important because the thread_summary is '
                   . 'regenerated on every request and must stay small. ' },
    );

    my $r = $yarn->compress_messages(\@messages, context_window => 131072);
    unlike($r->{content}, qr/Discoveries:/,
        'remarks about the context machinery not surfaced as findings');
};

done_testing();
