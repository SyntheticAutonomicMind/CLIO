#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# enforces_message_alternation rebuilds every message hash. It used to copy
# only role, content, tool_calls, tool_call_id, reasoning_details and
# reasoning_content - so it silently dropped reasoning_blocks (Anthropic
# thinking blocks with the signature the API requires on the next turn) and
# responses_reasoning_items (Responses API items with encrypted_content)
# on every request. Both were captured by the orchestrator for exactly this
# round-trip and never reached the provider.

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use lib './lib';
use Test::More;
use CLIO::Core::ConversationManager qw(enforce_message_alternation);

# ── 1: reasoning_blocks survive ───────────────────────────────────────────
{
    my $blocks = [ { type => 'thinking', thinking => 'hmm', signature => 'sig_abc' } ];
    my $messages = [
        { role => 'user', content => 'do it' },
        { role => 'assistant', content => 'done', reasoning_blocks => $blocks },
        { role => 'user', content => 'thanks' },
    ];
    my $out = enforce_message_alternation($messages, 'anthropic');
    my $assistant = (grep { $_->{role} eq 'assistant' } @$out)[0];
    is(ref($assistant->{reasoning_blocks}), 'ARRAY', 'reasoning_blocks preserved');
    is($assistant->{reasoning_blocks}[0]{signature}, 'sig_abc', 'signature preserved');
}

# ── 2: responses_reasoning_items survive ──────────────────────────────────
{
    my $items = [ { type => 'reasoning', id => 'rs_1', encrypted_content => 'enc' } ];
    my $messages = [
        { role => 'user', content => 'do it' },
        { role => 'assistant', content => 'done', responses_reasoning_items => $items },
    ];
    my $out = enforce_message_alternation($messages, 'openai');
    my $assistant = (grep { $_->{role} eq 'assistant' } @$out)[0];
    is(ref($assistant->{responses_reasoning_items}), 'ARRAY', 'responses_reasoning_items preserved');
    is($assistant->{responses_reasoning_items}[0]{encrypted_content}, 'enc', 'encrypted_content preserved');
}

# ── 3: consecutive assistants merge their blocks, not drop one ────────────
{
    my $messages = [
        { role => 'user', content => 'go' },
        { role => 'assistant', content => 'one',
          reasoning_blocks => [ { type => 'thinking', thinking => 'a', signature => 's1' } ] },
        { role => 'assistant', content => 'two',
          reasoning_blocks => [ { type => 'thinking', thinking => 'b', signature => 's2' } ] },
    ];
    my $out = enforce_message_alternation($messages, 'anthropic');
    my @assistants = grep { $_->{role} eq 'assistant' } @$out;
    is(scalar @assistants, 1, 'consecutive assistants merged');
    is(scalar @{$assistants[0]{reasoning_blocks}}, 2, 'both blocks kept on merge');
    is($assistants[0]{reasoning_blocks}[1]{signature}, 's2', 'second block came through');
}

# ── 4: messages without reasoning fields stay clean ───────────────────────
{
    my $out = enforce_message_alternation(
        [ { role => 'user', content => 'hi' }, { role => 'assistant', content => 'hey' } ],
        'openai',
    );
    my $assistant = (grep { $_->{role} eq 'assistant' } @$out)[0];
    ok(!exists $assistant->{reasoning_blocks}, 'no empty reasoning_blocks added');
    ok(!exists $assistant->{responses_reasoning_items}, 'no empty responses_reasoning_items added');
}

done_testing();