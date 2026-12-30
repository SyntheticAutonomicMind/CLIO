#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# reasoning_details echo policy.
#
# _build_payload used to echo every reasoning_details block back to the
# provider on every request. Plain {"type":"reasoning.text","text":"..."}
# blocks are the model's private thinking for a call that already happened:
# no signature, no encrypted state, nothing the provider needs. Measured on
# a real session: 219,386 characters (54,338 tokens of a 160,280 estimate,
# 34%) in one request, 7.3M characters in the session file.
#
# The policy:
#   - signed / encrypted blocks are continuity material -> always kept
#   - plain text blocks -> dropped, except for providers that require
#     interleaved reasoning in a tool loop (MiniMax)
#   - reasoning_content -> always dropped (unchanged)
#
# The clone loop must not mutate the caller's messages.

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use lib './lib';
use Test::More;
use File::Temp;
use CLIO::Providers;
use CLIO::Core::APIManager;
use CLIO::Core::Config;

sub _payload {
    my ($provider, $model, $messages) = @_;
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    my $config = CLIO::Core::Config->new(config_dir => $dir);
    $config->set('api_key', 'sk-test');
    $config->set('api_base', 'https://api.example.com/v1/chat/completions');
    my $mgr = CLIO::Core::APIManager->new(
        provider => $provider,
        model    => $model,
        config   => $config,
    );
    my $ec = CLIO::Providers::build_endpoint_config($provider, 'sk-test');
    return $mgr->_build_payload($messages, $model, $ec);
}

my $text = 'reasoning text ' x 40;

# ── 1: plain text reasoning blocks are dropped ────────────────────────────
{
    my $messages = [
        { role => 'user', content => 'do the thing' },
        {
            role    => 'assistant',
            content => '',
            tool_calls => [ {
                id => 'c1', type => 'function',
                function => { name => 'read_file', arguments => '{"path":"/tmp/x"}' },
            } ],
            reasoning_content => $text,
            reasoning_details => [ { type => 'reasoning.text', text => $text } ],
        },
        { role => 'tool', tool_call_id => 'c1', content => 'ok' },
    ];
    my $payload = _payload('openrouter', 'qwen/qwen3-next', $messages);
    my $assistant = $payload->{messages}[1];
    ok(!exists $assistant->{reasoning_details},
        'plain reasoning.text block is not sent to the provider');
    ok(!exists $assistant->{reasoning_content},
        'reasoning_content is still not sent');
    # the caller's message must be untouched
    ok(ref($messages->[1]{reasoning_details}) eq 'ARRAY',
        'caller message keeps its reasoning_details (clone only)');
}

# ── 2: signed blocks survive ──────────────────────────────────────────────
{
    my $messages = [
        { role => 'user', content => 'do the thing' },
        {
            role    => 'assistant',
            content => 'done',
            reasoning_details => [ {
                type      => 'reasoning.text',
                text      => $text,
                signature => 'sig_abc123',
            } ],
        },
    ];
    my $payload = _payload('openrouter', 'anthropic/claude-sonnet-4.6', $messages);
    my $details = $payload->{messages}[1]{reasoning_details};
    is(ref($details), 'ARRAY', 'signed block is kept');
    is(scalar(@$details), 1, 'exactly one block kept');
    is($details->[0]{signature}, 'sig_abc123', 'signature preserved verbatim');
}

# ── 3: encrypted blocks survive ───────────────────────────────────────────
{
    my $messages = [
        { role => 'user', content => 'do the thing' },
        {
            role    => 'assistant',
            content => 'done',
            reasoning_details => [
                { type => 'reasoning.encrypted', data => 'BASE64BLOB' },
                { type => 'reasoning.text', text => $text },
            ],
        },
    ];
    my $payload = _payload('openrouter', 'google/gemini-3-pro', $messages);
    my $details = $payload->{messages}[1]{reasoning_details};
    is(scalar(@$details), 1, 'only the encrypted block survives');
    is($details->[0]{data}, 'BASE64BLOB', 'encrypted data preserved verbatim');
}

# ── 4: MiniMax keeps the text blocks (interleaved reasoning) ──────────────
{
    my $messages = [
        { role => 'user', content => 'do the thing' },
        {
            role    => 'assistant',
            content => '',
            tool_calls => [ {
                id => 'c1', type => 'function',
                function => { name => 'read_file', arguments => '{"path":"/tmp/x"}' },
            } ],
            reasoning_content => $text,
            reasoning_details => [ { type => 'reasoning.text', text => $text } ],
        },
        { role => 'tool', tool_call_id => 'c1', content => 'ok' },
    ];
    my $payload = _payload('minimax', 'MiniMax-M3', $messages);
    my $details = $payload->{messages}[1]{reasoning_details};
    ok(ref($details) eq 'ARRAY' && @$details == 1,
        'MiniMax keeps text reasoning blocks for interleaved thinking');
    ok(!exists $payload->{messages}[1]{reasoning_content},
        'MiniMax still does not receive reasoning_content');
}

# ── 5: a payload with no reasoning is unchanged ───────────────────────────
{
    my $messages = [
        { role => 'user', content => 'hi' },
        { role => 'assistant', content => 'hello' },
    ];
    my $payload = _payload('openai', 'gpt-4.1', $messages);
    is(scalar(@{$payload->{messages}}), 2, 'message count unchanged');
    ok(!exists $payload->{messages}[1]{reasoning_details}, 'no stray field');
}

done_testing();