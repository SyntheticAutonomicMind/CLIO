#!/usr/bin/env perl
# Regression tests for YaRN save/load and cross-cycle section carryover.
# Tests the enriched format that includes decisions, files, and commits
# from dropped turns (not just original task + recent user requests).

use strict;
use warnings;
use utf8;
use lib './lib';
use Test::More;
use File::Temp qw(tempfile);

use CLIO::Memory::YaRN;

# Test 1: YaRN::save() actually writes JSON (and load() reads it back)
subtest 'save/load roundtrip' => sub {
    my $yarn = CLIO::Memory::YaRN->new();
    $yarn->create_thread('alpha');
    $yarn->add_to_thread('alpha', { role => 'user', content => 'hi' });
    $yarn->add_to_thread('alpha', { role => 'assistant', content => 'hello' });

    my ($fh, $path) = tempfile(SUFFIX => '.json', UNLINK => 1);
    close $fh;
    ok($yarn->save($path), 'save() does not croak on imported encode_json');
    ok(-s $path > 0, 'save() wrote non-empty file');

    my $loaded = CLIO::Memory::YaRN->load($path);
    my $thread = $loaded->get_thread('alpha');
    is(scalar(@$thread), 2, 'load() recovered both messages');
    is($thread->[0]{content}, 'hi', 'first message content preserved');
    is($thread->[1]{role}, 'assistant', 'second message role preserved');
};

# Test 2: Slim format — no commits, files, decisions, tool counts
subtest 'slim format has no statistical noise' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my $summary = <<'EOF';
<thread_summary>

Current task: The initial widget construction task

Recent user requests:
- [original] The initial widget construction task
- Follow up request
</thread_summary>
EOF

    my @cycle2 = ({ role => 'user', content => 'next step ' . ('x' x 60) });
    my $r = $yarn->compress_messages(\@cycle2,
        original_task => 'next step',
        previous_summary => $summary,
    );

    like($r->{content}, qr/Current task:/, 'Current task section present');
    like($r->{content}, qr/Current task: \[original\] The initial widget construction task/,
        'previous original request carried forward on the task line, marker intact');
    like($r->{content}, qr/- Follow up request/, 'previous user request carried forward');
    like($r->{content}, qr/next step/, 'new user request included');

    # The current task must be rendered once. Emitting it both as the task
    # line and as a duplicate bullet wasted the summary budget on a second
    # copy of the same text.
    my $task_occurrences = () = $r->{content} =~ /The initial widget construction task/g;
    is($task_occurrences, 1, 'current task text rendered exactly once');

    unlike($r->{content}, qr/Commits:|Files:|Decisions:|Tools:|Git commits|Files created|Tool usage/,
        'no statistical noise sections in slim output');
    unlike($r->{content}, qr/abc1234|def5678|file_operations: \d+ calls/,
        'no commit hashes or tool counts in slim output');
};

# Test 2b: Extracted intelligence (commits, files, decisions) is
# included when present in the dropped messages. This was the
# context-loss bug: the old code extracted these buckets but then
# discarded them, leaving the model with only user-request text.
subtest 'extracted intelligence surfaced in summary' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @msgs = (
        { role => 'user', content => 'Let us continue the performance work on the fork' },
        { role => 'tool', content => 'abc1234 perf(roc): add fused HIP kernels for RMSNorm+residual' },
    );

    my $r = $yarn->compress_for_context_recovery(\@msgs,
        original_task => 'fork performance work',
    );

    ok(defined $r, 'compression succeeded');
    like($r->{content}, qr/abc1234/, 'commit hash preserved in summary');
    like($r->{content}, qr/perf\(roc\): add fused HIP/, 'commit subject in summary');
};

# Test 3: [original] marker is scoped to its bullet line
subtest 'original marker is scoped' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    # Body text mentions [original] mid-line - should NOT be carried
    my $summary_no_marker = <<'EOF';
<thread_summary>

Current task: do thing

Recent user requests:
- This body line mentions [original] but is not a marker
</thread_summary>
EOF

    my @cycle2 = ({ role => 'user', content => 'yes' });
    my $r = $yarn->compress_messages(\@cycle2,
        original_task => 'yes',
        previous_summary => $summary_no_marker,
    );
    unlike($r->{content}, qr/- \[original\]/, 'No [original] marker carryover from body text');

    # Legitimate [original] marker on its own bullet — the original task
    # is carried into the "Recent user requests:" section.
    my $summary_real_marker = <<'EOF';
<thread_summary>

Current task: a short placeholder

Recent user requests:
- [original] The initial widget construction task that we started with
</thread_summary>
EOF

    @cycle2 = ({ role => 'user', content => 'no' });
    $r = $yarn->compress_messages(\@cycle2,
        original_task => 'no',
        previous_summary => $summary_real_marker,
    );
    like($r->{content}, qr/The initial widget construction task/, 'carried [original] appears in output');

    # Carried [original] (>= 50 chars) populates Current task when caller
    # original_task is short.
    my $summary_full = <<'EOF';
<thread_summary>

Current task: The initial widget construction task that we started with

Recent user requests:
- [original] The initial widget construction task that we started with
</thread_summary>
EOF

    @cycle2 = ({ role => 'user', content => 'no' });
    $r = $yarn->compress_messages(\@cycle2,
        original_task => 'no',
        previous_summary => $summary_full,
    );
    like($r->{content}, qr/Current task: (?:\[original\] )?The initial widget construction task/,
        'carried [original] (>=50 chars) populates Current task');
};

# Test 4: Current task: regex is anchored to line start (no false positives
# from prose that mentions "Current task:" mid-line).
subtest 'Current task regex is anchored' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my $summary = <<'EOF';
<thread_summary>

Current task: The initial widget construction task

Recent user requests:
- First user request that is quite long indeed
</thread_summary>
EOF

    my @cycle2 = ({ role => 'user', content => 'continue doing the thing please' });
    my $r = $yarn->compress_messages(\@cycle2,
        original_task => 'continue doing the thing please',
        previous_summary => $summary,
    );
    like($r->{content}, qr/Current task: (?:\[original\] )?The initial widget construction task/,
        'carried task used when caller original_task is short');

    my @ct_lines = ($r->{content} =~ /^Current task: ([^\n]+)$/mg);
    is(scalar(@ct_lines), 1, 'exactly one Current task line emitted');
    is($ct_lines[0], '[original] The initial widget construction task',
        'Current task body is the carried task value');
};

# Test 5: User request bullets keep their own line (no cross-line bleed)
subtest 'user request bullets are line-bounded' => sub {
    my $yarn = CLIO::Memory::YaRN->new();

    my @messages = (
        { role => 'user', content => 'First request' },
        { role => 'assistant', content => 'Working' },
        { role => 'user', content => 'Second request' },
    );
    my $r = $yarn->compress_for_context_recovery(\@messages,
        # original_task is the live direction. Pass the latest request,
        # as every production caller does; the earlier one is history.
        original_task => 'Second request'
    );

    # Both texts must appear. The most recent one is also the current
    # task, so it is rendered once as "Current task:" instead of a
    # duplicate bullet.
    like($r->{content}, qr/First request/, 'first request present');
    like($r->{content}, qr/Second request/, 'second request present');
    my @first_lines = ($r->{content} =~ /^- .*First request.*$/mg);
    is(scalar(@first_lines), 1, 'first request rendered as exactly one bullet');
    unlike($first_lines[0] // '', qr/Second request/, 'bullet does not bleed into the next request');
};

done_testing();