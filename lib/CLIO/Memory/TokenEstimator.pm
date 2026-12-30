# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Memory::TokenEstimator;

use strict;
use warnings;
use utf8;
use POSIX qw(ceil);
use Exporter 'import';
use CLIO::Core::Defaults ();

our @EXPORT_OK = qw(
    estimate_tokens estimate_messages_tokens estimate_messages_breakdown
    estimate_tools_tokens get_effective_ratio compute_prompt_budget
    message_character_count tool_call_character_count
    reasoning_character_count estimate_tool_call_tokens
    estimate_reasoning_tokens
);

=encoding UTF-8

=head1 NAME

CLIO::Memory::TokenEstimator - Utility for estimating token counts in text

=head1 DESCRIPTION

Provides token estimation for context management.
Uses a heuristic based on characters-per-token ratio. The default ratio is 4.0
(conservative estimate for English text), but this can be improved at runtime
by feeding back actual token counts from API responses via set_learned_ratio().

When a learned ratio is available, all estimation functions automatically use it
for more accurate token counting. This affects trim decisions in both
ConversationManager and Session::State.

=head1 SYNOPSIS

    use CLIO::Memory::TokenEstimator;
    
    my $tokens = CLIO::Memory::TokenEstimator::estimate_tokens($text);
    
    # After receiving API response with actual token counts:
    CLIO::Memory::TokenEstimator::set_learned_ratio(3.2);
    
    # Subsequent estimates use the learned ratio
    my $better_estimate = CLIO::Memory::TokenEstimator::estimate_tokens($text);

=cut

# Default characters per token (conservative estimate)
use constant DEFAULT_CHARS_PER_TOKEN => 4.0;

# Per-message overhead constants (from OpenAI tokenizer analysis)
# Every message costs additional tokens for role framing
use constant TOKENS_PER_MESSAGE    => 3;   # role + delimiters
use constant TOKENS_PER_NAME       => 1;   # tool_call_id or name field
use constant TOKENS_PER_COMPLETION => 3;   # response priming overhead

# Characters of JSON structure around a tool call, independent of its
# content: {"id":"","type":"function","function":{"name":"","arguments":""}}
# The id, name and arguments lengths are added on top (see
# tool_call_character_count).
use constant TOOL_CALL_ENVELOPE_CHARS => 65;

# Package-level learned ratio - updated from API response feedback
# When undef, falls back to DEFAULT_CHARS_PER_TOKEN
my $learned_ratio;

=head2 set_learned_ratio

Set the learned characters-per-token ratio from API response feedback.
Called by APIManager after observing actual prompt_tokens from API responses.
Propagates to ALL subsequent estimate_tokens calls across the codebase.

Arguments:
- $ratio: Characters per token (measured; clamped to
          CLIO::Core::Defaults::TOKEN_RATIO_MIN..TOKEN_RATIO_MAX)

=cut

sub set_learned_ratio {
    my ($ratio) = @_;
    return unless defined $ratio && $ratio > 0;
    
    # Clamp only to reject a corrupt measurement. The ceiling used to be
    # 5.0, which a real prompt easily exceeds; a ceiling below the model's
    # true ratio makes every estimate too high and trims too early.
    $ratio = CLIO::Core::Defaults::TOKEN_RATIO_MIN() if $ratio < CLIO::Core::Defaults::TOKEN_RATIO_MIN();
    $ratio = CLIO::Core::Defaults::TOKEN_RATIO_MAX() if $ratio > CLIO::Core::Defaults::TOKEN_RATIO_MAX();
    
    $learned_ratio = $ratio;
}

=head2 get_effective_ratio

Returns the currently active characters-per-token ratio.
Uses learned ratio if available, otherwise the default.

Returns: Current ratio (float)

=cut

sub get_effective_ratio {
    return $learned_ratio // DEFAULT_CHARS_PER_TOKEN;
}

=head2 has_learned_ratio

Returns true if a learned ratio has been set from API feedback.

=cut

sub has_learned_ratio {
    return defined $learned_ratio;
}

=head2 estimate_tokens

Estimate token count for a string.
Uses learned ratio from API feedback when available, otherwise DEFAULT_CHARS_PER_TOKEN.

Arguments:
- $text: The text to estimate tokens for

 Also accepts arrayref content (multimodal messages): sums text parts and
 adds image token estimates (85 tokens per image for low-res, scaled for
 high-res based on dimensions).

Returns: Estimated number of tokens

=cut

sub estimate_tokens {
    my ($text) = @_;
    return 0 unless defined $text;
    
    # Handle arrayref content (multimodal messages)
    if (ref($text) eq 'ARRAY') {
        my $total = 0;
        for my $part (@$text) {
            next unless ref($part) eq 'HASH';
            if ((($part->{type} // '') eq 'text') && defined $part->{text}) {
                $total += estimate_tokens($part->{text});
            }
            elsif (($part->{type} // '') eq 'image_url') {
                # OpenAI image token estimate: low-res = 85 tokens
                # For data URLs we can't easily get dimensions, so use conservative estimate
                $total += 85;
            }
        }
        return $total;
    }
    
    return 0 unless length($text) > 0;
    
    my $ratio = get_effective_ratio();
    my $char_count = message_character_count($text);
    return int(ceil($char_count / $ratio));
}

=head2 message_character_count

Compute the total character count of the textual content of a message's
content field, handling all representations CLIO supports:

- Scalar text: returns the character count of the string.
- Arrayref (multimodal with text + image parts): sums the character
  count of all text parts; image/binary parts contribute 0 (providers
  count them as fixed image tokens, not as text characters).
- undef or empty: returns 0.
- Other references (hash, code, etc.): returns 0 (malformed/safe
  fallback — the content is not valid text and must not be counted as
  such).

This is the AUTHORITATIVE definition of "the textual/tokenizable
content of a message for token-budget estimation."  Both the token-
ratio learning path (APIManager::_learn_from_api_response,
APIManager::_resolve_streaming_usage) and the estimation path
(TokenEstimator::estimate_tokens, MessageValidator::_estimate_tokens)
must use this same logic so that the ratio learned from actual API
responses is comparable to the estimates that drive trim decisions.

Arguments:
- $content: Scalar text, arrayref of content parts, or other

Returns: Integer character count (0 for non-text content)

=cut

sub message_character_count {
    my ($content) = @_;
    return 0 unless defined $content;

    # Handle arrayref content (multimodal messages with text + image parts)
    if (ref($content) eq 'ARRAY') {
        my $chars = 0;
        for my $part (@$content) {
            next unless ref($part) eq 'HASH';
            if (($part->{type} // '') eq 'text' && defined $part->{text}) {
                $chars += length($part->{text});
            }
            # image_url and other non-text parts contribute 0 characters
            # (providers count them as fixed image tokens, not text characters)
        }
        return $chars;
    }

    # Any other ref type (hash, code, glob) is malformed content — return 0
    return 0 if ref($content);

    # Scalar text (including empty string)
    return length($content);
}

=head2 tool_call_character_count

Characters a tool call costs in the prompt: the tool_call_id, the function
name, its arguments string, and the JSON envelope that wraps them.

This is the text the provider tokenizes. It is NOT the size of the encoded
tool call on the wire: an arguments string that already carries JSON escapes
(its own \n and \") is escaped a second time when the message is serialized,
so safe_encode_json() of the tool call measured up to 2.4x the payload the
model is billed for. On a measured 265-message request that inflation was
25,524 tokens, which drove the trim decision ~30% early.

Arguments:
- $tc: tool call hashref {id, type, function => {name, arguments}}

Returns: Integer character count (0 for malformed input)

=cut

sub tool_call_character_count {
    my ($tc) = @_;
    return 0 unless ref($tc) eq 'HASH';

    my $function = $tc->{function};
    $function = {} unless ref($function) eq 'HASH';

    my $id = defined $tc->{id} ? $tc->{id} : '';
    return TOOL_CALL_ENVELOPE_CHARS
         + length($id)
         + length($function->{name} // '')
         + length($function->{arguments} // '');
}

=head2 reasoning_character_count

Characters a message's reasoning costs in the prompt.

The four fields are alternative renderings of the same thinking, not four
separate payloads: the streaming finalize sets reasoning_content and
reasoning_details from the same accumulated text, and native providers add
reasoning_blocks (Anthropic thinking with signature) or
responses_reasoning_items (Responses API reasoning items). Counting every
field that is populated counted the same prose twice - measured 27,169
phantom tokens in one request, where reasoning_content and the details text
were byte-identical in all 2,172 messages that carried both.

Returns the largest single representation, not their sum.

Arguments:
- $msg: message hashref

Returns: Integer character count

=cut

sub reasoning_character_count {
    my ($msg) = @_;
    return 0 unless ref($msg) eq 'HASH';

    my $max = defined $msg->{reasoning_content}
        ? length($msg->{reasoning_content}) : 0;

    if (ref($msg->{reasoning_details}) eq 'ARRAY') {
        my $chars = 0;
        for my $block (@{$msg->{reasoning_details}}) {
            $chars += length($block->{text}) if ref($block) eq 'HASH' && defined $block->{text};
        }
        $max = $chars if $chars > $max;
    }

    if (ref($msg->{reasoning_blocks}) eq 'ARRAY') {
        my $chars = 0;
        for my $block (@{$msg->{reasoning_blocks}}) {
            next unless ref($block) eq 'HASH';
            $chars += length($block->{thinking} // $block->{text} // $block->{data} // '');
        }
        $max = $chars if $chars > $max;
    }

    if (ref($msg->{responses_reasoning_items}) eq 'ARRAY') {
        my $chars = 0;
        for my $item (@{$msg->{responses_reasoning_items}}) {
            $chars += length($item->{content}) if ref($item) eq 'HASH' && defined $item->{content};
        }
        $max = $chars if $chars > $max;
    }

    return $max;
}

=head2 estimate_tool_call_tokens

Token estimate for one tool call, using the characters the provider
tokenizes (see L</tool_call_character_count>).

Arguments:
- $tc: tool call hashref
- $ratio: characters per token (optional, default: effective ratio)

Returns: Integer token estimate

=cut

sub estimate_tool_call_tokens {
    my ($tc, $ratio) = @_;
    $ratio = get_effective_ratio() unless defined $ratio && $ratio > 0;
    my $chars = tool_call_character_count($tc);
    return 0 unless $chars > 0;
    return int(ceil($chars / $ratio));
}

=head2 estimate_reasoning_tokens

Token estimate for a message's reasoning, counting one representation
(see L</reasoning_character_count>).

Arguments:
- $msg: message hashref
- $ratio: characters per token (optional, default: effective ratio)

Returns: Integer token estimate

=cut

sub estimate_reasoning_tokens {
    my ($msg, $ratio) = @_;
    $ratio = get_effective_ratio() unless defined $ratio && $ratio > 0;
    my $chars = reasoning_character_count($msg);
    return 0 unless $chars > 0;
    return int(ceil($chars / $ratio));
}

=head2 exceeds_limit

Check if text would exceed a token limit.

Arguments:
- $text: The text to check
- $limit: Maximum token count allowed

Returns: True if text exceeds limit

=cut

sub exceeds_limit {
    my ($text, $limit) = @_;
    return estimate_tokens($text) > $limit;
}

=head2 truncate

Truncate text to fit within a token limit.

Arguments:
- $text: The text to truncate
- $limit: Maximum token count allowed

Returns: Truncated text that fits within limit

=cut

sub truncate {
    my ($text, $limit) = @_;
    
    my $estimated_tokens = estimate_tokens($text);
    
    return $text unless $estimated_tokens > $limit;
    
    # Calculate character limit using current ratio (with some buffer)
    my $ratio = get_effective_ratio();
    my $max_chars = int($limit * $ratio * 0.95);
    
    return $text unless length($text) > $max_chars;
    
    # Truncate to character limit
    my $truncated = substr($text, 0, $max_chars);
    return $truncated . "\n\n[Content truncated to fit token limit. Original size: $estimated_tokens tokens, truncated to $limit tokens]";
}

=head2 split_into_chunks

Split text into chunks that fit within a token limit.

Arguments:
- $text: The text to split
- $chunk_limit: Maximum tokens per chunk

Returns: Array of text chunks, each within the token limit

=cut

sub split_into_chunks {
    my ($text, $chunk_limit) = @_;
    
    my $total_tokens = estimate_tokens($text);
    
    return ($text) unless $total_tokens > $chunk_limit;
    
    # Split by lines first
    my @lines = split /\n/, $text;
    my @chunks;
    my @current_chunk;
    my $current_tokens = 0;
    
    for my $line (@lines) {
        my $line_tokens = estimate_tokens($line);
        
        if ($current_tokens + $line_tokens > $chunk_limit && @current_chunk) {
            # Current chunk is full, start new one
            push @chunks, join("\n", @current_chunk);
            @current_chunk = ($line);
            $current_tokens = $line_tokens;
        } else {
            push @current_chunk, $line;
            $current_tokens += $line_tokens;
        }
    }
    
    # Add remaining chunk
    if (@current_chunk) {
        push @chunks, join("\n", @current_chunk);
    }
    
    return @chunks;
}

=head2 estimate_messages_tokens

Estimate total token count for an array of messages.
Includes per-message overhead constants and uses learned ratio when available.

Arguments:
- $messages: Array reference of message hashes with 'role' and 'content'

Returns: Estimated total tokens including message overhead

=cut

sub estimate_messages_tokens {
    my ($messages) = @_;
    return 0 unless ref $messages eq 'ARRAY';

    my $total = TOKENS_PER_COMPLETION;  # Response priming overhead

    for my $msg (@$messages) {
        next unless ref $msg eq 'HASH';

        # Per-message overhead (role + delimiters)
        $total += TOKENS_PER_MESSAGE;

        # Content tokens
        if (defined $msg->{content}) {
            $total += estimate_tokens($msg->{content});
        }
        elsif (defined $msg->{parts} && ref($msg->{parts}) eq 'ARRAY') {
            # Google Gemini format: parts array with text/inlineData
            for my $part (@{$msg->{parts}}) {
                if ($part->{text}) {
                    $total += estimate_tokens($part->{text});
                }
                elsif ($part->{inlineData}) {
                    $total += 85;  # Image token estimate
                }
            }
        }

        # Name/tool_call_id overhead
        $total += TOKENS_PER_NAME if $msg->{tool_call_id} || $msg->{name};

        # Tool call tokens (if present). Measured from the text the
        # provider tokenizes - see tool_call_character_count for why the
        # encoded tool call is not the right measure.
        if ($msg->{tool_calls} && ref $msg->{tool_calls} eq 'ARRAY') {
            for my $tool_call (@{$msg->{tool_calls}}) {
                $total += estimate_tool_call_tokens($tool_call);
            }
        }

        # Reasoning/thinking fields count toward provider token limits.
        # These are sent on assistant messages that carry prior chain-of-
        # thought for cross-turn reasoning continuity. Without this
        # estimate, trim decisions ignore the token footprint of thinking
        # blocks, causing proactive trim to under-trim and reactive trim
        # to drop the wrong messages (the thinking block is the largest
        # component but wasn't counted).
        # - reasoning_content: string (DeepSeek, Anthropic native, Qwen)
        # - reasoning_details: arrayref of {text} hashes (OpenAI Responses,
        #   OpenRouter, MiniMax)
        # - reasoning_blocks: arrayref of {thinking/text} hashes (Anthropic)
        # - responses_reasoning_items: arrayref of reasoning items (OpenAI
        #   Responses API native format)
        # The fields are alternative renderings of the same thinking, so
        # one copy is counted - not their sum (see
        # reasoning_character_count for the measured double count).
        $total += estimate_reasoning_tokens($msg);
    }

    return $total;
}

=head2 estimate_messages_breakdown

Estimate message tokens with a per-component breakdown.

Answers "what is in the prompt and how big is each part" without
re-serializing anything. The total returned here is identical to
L</estimate_messages_tokens> for the same array; the breakdown only
attributes it.

Arguments:
- $messages: ArrayRef of message hashes

Returns: Hashref
    messages          => count of messages
    total             => estimated tokens (same as estimate_messages_tokens)
    overhead          => role framing, tool_call JSON structure, priming
    content_chars     => characters of message content
    content_tokens    => tokens attributed to content
    tool_call_chars   => characters of tool_call name+arguments
    tool_call_tokens  => tokens attributed to tool_calls
    reasoning_chars   => characters of reasoning fields
    reasoning_tokens  => tokens attributed to reasoning fields
    roles             => { $role => { messages, total, content, tool_calls, reasoning, overhead } }

=cut

sub estimate_messages_breakdown {
    my ($messages) = @_;

    my %out = (
        messages         => 0,
        total            => TOKENS_PER_COMPLETION,
        overhead         => TOKENS_PER_COMPLETION,
        content_chars    => 0,
        content_tokens   => 0,
        tool_call_chars  => 0,
        tool_call_tokens => 0,
        reasoning_chars  => 0,
        reasoning_tokens => 0,
        roles            => {},
    );

    return \%out unless ref $messages eq 'ARRAY';

    for my $msg (@$messages) {
        next unless ref $msg eq 'HASH';

        my $role = $msg->{role} // 'unknown';
        my $slot = $out{roles}{$role} ||= {
            messages   => 0,
            total      => TOKENS_PER_MESSAGE,
            content    => 0,
            tool_calls => 0,
            reasoning  => 0,
            overhead   => TOKENS_PER_MESSAGE,
        };

        $out{messages}++;
        $out{overhead} += TOKENS_PER_MESSAGE;
        $out{total}    += TOKENS_PER_MESSAGE;
        $slot->{messages}++;

        my ($content_chars, $content_tokens) = (0, 0);
        if (defined $msg->{content}) {
            $content_chars += message_character_count($msg->{content});
            $content_tokens += estimate_tokens($msg->{content});
        }
        elsif (defined $msg->{parts} && ref($msg->{parts}) eq 'ARRAY') {
            for my $part (@{$msg->{parts}}) {
                next unless ref $part eq 'HASH';
                if ($part->{text}) {
                    $content_chars  += length($part->{text});
                    $content_tokens += estimate_tokens($part->{text});
                }
                elsif ($part->{inlineData}) {
                    $content_tokens += 85;
                }
            }
        }

        my ($call_chars, $call_tokens) = (0, 0);
        if ($msg->{tool_calls} && ref $msg->{tool_calls} eq 'ARRAY') {
            for my $tool_call (@{$msg->{tool_calls}}) {
                next unless ref $tool_call eq 'HASH';
                $call_chars  += tool_call_character_count($tool_call);
                $call_tokens += estimate_tool_call_tokens($tool_call);
            }
        }

        # One copy of the reasoning, not one per representation (see
        # reasoning_character_count).
        my $reason_chars  = reasoning_character_count($msg);
        my $reason_tokens = estimate_reasoning_tokens($msg);

        my $name_overhead = 0;
        if ($msg->{tool_call_id} || $msg->{name}) {
            $name_overhead = TOKENS_PER_NAME;
        }

        $out{content_chars}     += $content_chars;
        $out{content_tokens}    += $content_tokens;
        $out{tool_call_chars}   += $call_chars;
        $out{tool_call_tokens}  += $call_tokens;
        $out{reasoning_chars}   += $reason_chars;
        $out{reasoning_tokens}  += $reason_tokens;

        my $slot_tokens = $content_tokens + $call_tokens + $reason_tokens
                        + TOKENS_PER_MESSAGE + $name_overhead;
        $slot->{content}    += $content_tokens;
        $slot->{tool_calls} += $call_tokens;
        $slot->{reasoning}  += $reason_tokens;
        $slot->{overhead}   += $name_overhead;
        $slot->{total}      += $content_tokens + $call_tokens + $reason_tokens + $name_overhead;

        $out{overhead} += $name_overhead;
        $out{total}    += $content_tokens + $call_tokens + $reason_tokens + $name_overhead;
    }

    return \%out;
}

=head2 estimate_tools_tokens

Estimate the prompt cost of the tool definitions sent with every request.

Tool schemas are part of the prompt on every call, so they reduce the
budget available to messages. Centralised here so the validator (which
subtracts them) and the projection (which must not plan to fill budget
the tools already occupy) use the same number.

Arguments:
- $tools: ArrayRef of tool definition hashes (OpenAI function-calling shape)

Returns: Integer estimated tokens

=cut

sub estimate_tools_tokens {
    my ($tools) = @_;
    return 0 unless $tools && ref($tools) eq 'ARRAY' && @$tools;

    require CLIO::Util::JSON;
    my $ratio = get_effective_ratio();
    my $total = 0;
    for my $tool (@$tools) {
        my $json = CLIO::Util::JSON::safe_encode_json($tool);
        $total += defined $json ? int(length($json) / $ratio) : 600;
    }
    return $total;
}

=head2 compute_prompt_budget($caps)

Compute the prompt budget for a model from its capabilities.

The prompt budget is the maximum number of tokens the conversation
(messages + tools + system prompt) may consume before trimming. It is
the model's context window minus the reserve for the model's actual
output, minus a small estimation buffer.

NO hard cap is applied to the output reserve - we use whatever the
model actually supports. This is a deliberate departure from the
previous SAFE_CONTEXT_PERCENT heuristic, which reserved a flat 25%
(or 50% post-trim) of context for output regardless of the model's
real output cap. For 1M-context models with 128K output (MiniMax-M3,
Z.AI GLM-5), the previous behavior reserved 500K for output (50%);
this function reserves 128K, leaving 822K for prompt (172K more
usable context).

For 1M-context models with 16K output (NVIDIA Nemotron 3 Ultra, Llama
4), the reserve is just 16K, leaving ~934K for prompt.

The one exception: a reported reserve that fills the context window is
treated as missing. Some providers publish their context length in the
output field, which would leave the prompt nothing and collapse the
budget to the floor. Those resolve to min(DEFAULT_MAX_OUTPUT_TOKENS,
context_window / 2).

Arguments:
    $caps - Hashref from ModelCapabilitiesManager::get_capabilities or
            APIManager::get_model_capabilities. Recognized keys:
              - max_context_window_tokens (or context_window)
              - max_prompt_tokens          (used as context_window when set)
              - max_output_tokens
              - provider_input_limit       (input cap a provider reported in
                                            a rejection; caps the budget)

Returns:
    Integer prompt budget in tokens. Always >= 1000 to keep a usable
    floor for even tiny-context local models.

=cut

sub compute_prompt_budget {
    my ($caps) = @_;

    require CLIO::Core::Defaults;

    # When caps is undef (e.g. MCM couldn't resolve the model), use
    # DEFAULT_CONTEXT_WINDOW (128K) as the baseline. Previously this
    # returned 1000, which caused the proactive trim path to
    # aggressively lop off 50%+ of conversation history even though
    # the model could safely handle far more. The 1000-token floor is
    # preserved below for the case where computed budget < 1000, but
    # an undef caps should not itself force a 1000-token budget.
    if (ref($caps) ne 'HASH') {
        $caps = {};
    }

    # Resolve context window. Prefer max_context_window_tokens (the
    # model's true context window), fall back to max_prompt_tokens
    # (which MCM populates from context_window for most paths anyway),
    # and ultimately to DEFAULT_CONTEXT_WINDOW.
    my $context_window = $caps->{max_context_window_tokens}
                      || $caps->{context_window}
                      || $caps->{max_prompt_tokens}
                      || CLIO::Core::Defaults::DEFAULT_CONTEXT_WINDOW();
    $context_window = CLIO::Core::Defaults::DEFAULT_CONTEXT_WINDOW() if $context_window <= 0;

    # Resolve output reserve. Use the model's actual max_output_tokens,
    # clamped to MAX_MODEL_OUTPUT_TOKENS (131072) and to the context
    # window itself. Some providers report implausible output caps
    # (e.g. 943717 on a 1M-context model), which would starve the
    # prompt budget. Fall back to min(MAX_MODEL_OUTPUT_TOKENS,
    # context_window) when the model has no reported output cap
    # (e.g. local models, unmapped providers) - a small-context model
    # reserves only what it can hold.
    my $output_reserve = $caps->{max_output_tokens}
                      || CLIO::Core::Defaults::DEFAULT_MAX_OUTPUT_TOKENS();
    my $output_cap = CLIO::Core::Defaults::MAX_MODEL_OUTPUT_TOKENS();
    $output_reserve = CLIO::Core::Defaults::DEFAULT_MAX_OUTPUT_TOKENS() if $output_reserve <= 0;
    $output_reserve = $output_cap if $output_reserve > $output_cap;
    $output_reserve = $context_window if $context_window < $output_reserve;
    # A reserve filling the whole window is not a real output cap - it is a
    # provider publishing its context length in the output field. Fall back
    # to DEFAULT_MAX_OUTPUT_TOKENS, or half the window for models too small
    # to hold that. Keeps the prompt budget above its 1000-token floor.
    if ($output_reserve >= $context_window) {
        my $fallback = int($context_window / 2);
        $fallback = CLIO::Core::Defaults::DEFAULT_MAX_OUTPUT_TOKENS()
            if $fallback > CLIO::Core::Defaults::DEFAULT_MAX_OUTPUT_TOKENS();
        $output_reserve = $fallback;
    }

    # Estimation buffer: constant + proportional, capped. Covers
    # token estimation error, per-message overhead not captured by the
    # character heuristic, and provider-specific formatting tokens.
    #   32k ctx  -> 8192 + 160 = 9792
    #   128k ctx -> 8192 + 640 = 14592
    #   200k ctx -> 8192 + 10000 = 18192
    #   1M ctx   -> 8192 + 50000 = 58192, capped at 51200
    my $est_buffer = CLIO::Core::Defaults::OUTPUT_ESTIMATION_BUFFER()
                   + int($context_window * CLIO::Core::Defaults::OUTPUT_ESTIMATION_BUFFER_PCT());
    my $buffer_cap = CLIO::Core::Defaults::OUTPUT_ESTIMATION_BUFFER_MAX();
    $est_buffer = $buffer_cap if $est_buffer > $buffer_cap;

    my $budget = $context_window - $output_reserve - $est_buffer;

    # A provider that rejected a request named its real input limit. Honor
    # it directly: the listing describes the model, not the endpoint that
    # served it, and tokenizers differ enough that a prompt can mirror the
    # listing's window and still be too large upstream. The cap applies to
    # the prompt, so it is compared against the budget (which is already
    # net of the output reserve) rather than against the window.
    if (defined $caps->{provider_input_limit}
        && $caps->{provider_input_limit} > 0
        && $budget > $caps->{provider_input_limit}) {
        $budget = $caps->{provider_input_limit};
    }

    $budget = 1000 if $budget < 1000;

    return $budget;
}

1;

=head1 AUTHOR

CLIO Project

=head1 LICENSE

GPL-3.0

=cut

1;
