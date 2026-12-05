#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Regression: a reasoning delta consisting of exactly "0" must not be dropped.
#
# Reasoning models stream one token per SSE delta, so a zero arrives as the
# string "0". Perl treats "0" as false, so the original guard
#   if (!$emitted && $delta->{reasoning_content} && $ss->{on_thinking})
# silently discarded every zero the model produced in thinking output while
# every other digit passed through. That made CLIO display "12s->30s" as
# "12s->3s" and store reasoning with all zeros missing.
#
# Run: perl -I./lib tests/unit/test_thinking_zero_delta.pl

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');
use FindBin;
use lib "$FindBin::Bin/../../lib";
use Test::More;
use CLIO::Core::APIManager;

# Build a minimal APIManager: _process_chat_completions_delta only needs
# {debug} plus a response_handler for stateful_marker (absent in these tests).
my $api = bless { debug => 0, config => undef, session => undef },
    'CLIO::Core::APIManager';

sub make_ss {
    my @seen;
    return (
        {
            opts            => {},
            model           => 'test-model',
            accum_reasoning => '',
            accum_content   => '',
            tool_calls_acc  => {},
            token_count     => 0,
            start_time      => time(),
            on_thinking     => sub { push @seen, $_[0] if defined $_[0] },
        },
        \@seen,
    );
}

sub feed {
    my ($ss, @deltas) = @_;
    my $out = '';
    for my $delta (@deltas) {
        my $data = { choices => [ { index => 0, delta => $delta } ] };
        my ($content) = $api->_process_chat_completions_delta($data, $ss);
        $out .= $content if defined $content;
    }
    return $out;
}

# --- 1: a lone "0" reasoning delta survives ---
subtest 'single "0" reasoning delta is accumulated' => sub {
    my ($ss, $seen) = make_ss();
    feed($ss, { reasoning_content => '0' });
    is($ss->{accum_reasoning}, '0',
        'accum_reasoning holds the zero');
    is_deeply($seen, ['0'],
        'on_thinking was called with the zero');
};

# --- 2: the real-world token stream for "12s->30s" ---
subtest '12s->30s survives token-by-token streaming' => sub {
    my ($ss, $seen) = make_ss();
    feed($ss, map { { reasoning_content => $_ } } split //, '12s->30s');
    is($ss->{accum_reasoning}, '12s->30s',
        'every character including the zero is preserved');
    is(join('', @$seen), '12s->30s',
        'the displayed stream matches');
};

# --- 3: numeric results that are entirely zero ---
subtest 'arithmetic results containing zeros survive' => sub {
    my ($ss) = make_ss();
    feed($ss, map { { reasoning_content => $_ } } split //, '400-400 = 0');
    is($ss->{accum_reasoning}, '400-400 = 0',
        'zeros inside and at the end are preserved');
};

# --- 4: legacy `reasoning` field has the same hazard ---
subtest 'legacy reasoning field keeps a lone "0"' => sub {
    my ($ss, $seen) = make_ss();
    feed($ss, { reasoning => '0' });
    is($ss->{accum_reasoning}, '0', 'legacy field accumulates the zero');
    is_deeply($seen, ['0'], 'legacy field emits the zero');
};

# --- 5: ordinary content is unaffected ---
subtest 'content path is unaffected' => sub {
    my ($ss) = make_ss();
    my $out = feed($ss, { content => '1' }, { content => '0' }, { content => '0' });
    is($out, '100', 'content deltas concatenate normally');
};

done_testing();
