package CLIO::Core::API::MessageValidator;

# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

use strict;
use warnings;
use utf8;
use CLIO::Core::Logger qw(log_debug log_warning);
use CLIO::Memory::TokenEstimator qw(estimate_tokens compute_prompt_budget);
use CLIO::Core::Defaults ();
use CLIO::Util::JSON qw(safe_encode_json);
use CLIO::Core::MessageFingerprinter qw(trace_context_transition);


=encoding UTF-8

=head1 NAME

CLIO::Core::API::MessageValidator - Message validation and truncation for API requests

=head1 DESCRIPTION

Extracted from APIManager.pm to handle message validation, tool-call pairing,
and conversation truncation. These operations ensure that message arrays sent
to AI providers conform to their requirements (no orphaned tool calls/results,
within token limits, etc.)

=head1 SYNOPSIS

    use CLIO::Core::API::MessageValidator;
    
    my $validated = CLIO::Core::API::MessageValidator::validate_tool_message_pairs($messages);
    my $errors = CLIO::Core::API::MessageValidator::preflight_validate($messages);
    my $truncated = CLIO::Core::API::MessageValidator::validate_and_truncate(
        messages           => $messages,
        model_capabilities => $caps,
        tools              => $tools,
        token_ratio        => $ratio,
        config             => $config,
        api_base           => $api_base,
        debug              => $debug,
    );

=cut

use Exporter 'import';
our @EXPORT_OK = qw(
    validate_and_truncate
    validate_tool_message_pairs
    preflight_validate
    remove_existing_thread_summaries
    _validate_or_passthrough
);

=head2 validate_and_truncate

Validate messages and truncate to fit within token limits. Groups messages
into units (assistant+tool_calls+tool_results) to prevent orphaned pairs.
Uses YaRN compression for dropped messages when available.

Arguments (hash):
    messages           => ArrayRef of message objects (required)
    model_capabilities => HashRef from get_model_capabilities (optional)
    tools              => ArrayRef of tool definitions (optional)
    token_ratio        => Learned chars/token ratio (default: the
                           TokenEstimator's effective ratio, 4.0 until a
                           real observation is learned)
    config             => Config object (optional, for provider fallbacks)
    api_base           => API base URL (optional, for local model detection)
    debug              => Debug flag (optional)
    active_task        => Scalar active task text (optional; used to seed
                           a thread_summary for proactively-dropped messages
                           so they are not permanently lost)
    context_plan       => HashRef (optional). Populated in place with the
                           budget decision for this request: context window,
                           prompt budget, tool tokens, effective limit, trim
                           target, estimate before/after, and what the trim
                           dropped. The caller records it for /context and
                           diagnostics, so the reported budget is the budget
                           that was enforced.

Returns: ArrayRef of validated/truncated messages

=cut

sub validate_and_truncate {
    my (%args) = @_;

    my $messages = $args{messages} || [];
    my $caps = $args{model_capabilities};
    my $tools = $args{tools};
    my $token_ratio = $args{token_ratio};
    my $config = $args{config};
    my $api_base = $args{api_base} || '';
    my $debug = $args{debug};
    my $model = $args{model} || 'unknown';

    # Sanity-check the token_ratio. The ratio is learned from observed
    # token counts and could be wildly off if APIManager picked it up
    # from a different provider/model. A ratio of 0.5 would make
    # _estimate_tokens over-estimate by ~5x; a ratio of 100 would make
    # it under-estimate by ~40x. Either way, the trim walk misjudges
    # budget pressure and either over-trims or under-trims. Clamp to
    # the documented range (1.0..10.0) so a single bad ratio doesn't
    # silently ruin a long session.
    #
    # The regex is `\d+(\.\d+)?` (not `[\d.]+`) so a bare dot, an empty
    # string, or a number with no leading digit (".5") does not match
    # and falls into the else branch without ever triggering Perl's
    # "isn't numeric in numeric lt" warning. Same class of bug Andrew
    # caught in TodoStore in 64de736c.
    if (!defined $token_ratio) {
        # Fall back to the estimator's ratio (4.0 until a real observation
        # is learned), not a hardcoded 2.5. The estimator is the single
        # source for "characters per token"; a lower default here made the
        # validator under-estimate prompt size by ~30% on the first request
        # of every session, which is the unsafe direction - it lets an
        # oversized request reach the provider and come back as a 400.
        $token_ratio = CLIO::Memory::TokenEstimator::get_effective_ratio();
    } elsif ($token_ratio =~ /^\d+(\.\d+)?$/) {
        if ($token_ratio < 1.0 || $token_ratio > 10.0) {
            log_warning('MessageValidator',
                "token_ratio $token_ratio out of range (1.0..10.0) for model $model; "
                . "clamping to " . CLIO::Memory::TokenEstimator::get_effective_ratio());
            $token_ratio = CLIO::Memory::TokenEstimator::get_effective_ratio();
        }
    } else {
        $token_ratio = CLIO::Memory::TokenEstimator::get_effective_ratio();
    }

    # Propagate the clamped ratio to _estimate_tokens so the parameter
    # is actually consumed (previously it was accepted, clamped, then
    # discarded — the global TokenEstimator ratio was used instead).
    # The ratio may differ from the global if a test injects a custom
    # value, and threading it ensures consistent token budget decisions.

    # Load CLIO::Providers before any CLIO::Providers:: calls below.
    # Previously this was deferred until the token-limit block, causing
    # "Undefined subroutine &CLIO::Providers::provider_from_url" when
    # this code path ran before APIManager's `use CLIO::Providers` (e.g.
    # in tests or alternative entry points).
    require CLIO::Providers;

    # Note: thread_summary compaction artifacts are now folded into the
    # last user message for ALL providers (not just local-inference ones).
    # Local-inference providers (llama.cpp, LM Studio) previously
    # needed this because their Jinja chat templates reject mid-conversation
    # role=system messages — but cloud providers also benefit from it
    # because it preserves the OpenRouter prefix cache (a mid-array system
    # message would break the cache-stable prefix on every iteration).

    # Determine max prompt tokens
    my $max_prompt;
    if ($caps && $caps->{max_prompt_tokens}) {
        $max_prompt = $caps->{max_prompt_tokens};
    } else {
        # Fall back to the provider registry: local inference servers
        # use DEFAULT_LOCAL_CONTEXT_WINDOW (smaller) because the model's
        # max context is bounded by host RAM; everything else uses
        # DEFAULT_CONTEXT_WINDOW. CLIO::Providers::default_context_window
        # centralizes this so we don't hardcode provider names here.
        my $provider = ($config && $config->can('get')) ? ($config->get('provider') || '') : '';

        # When the provider config is missing/empty (e.g. early init
        # before Config loads), fall back to the URL heuristic: any
        # HTTP host with an explicit port that isn't a known cloud
        # API base is treated as local inference.
        my $resolved_provider = $provider;
        if (!$resolved_provider && $api_base && $api_base =~ m{^https?://[^/]+:[0-9]+/}i
            && !defined CLIO::Providers::provider_from_url($api_base)) {
            # Unrecognized LAN URL with explicit port - sentinel value;
            # any local_inference provider would work, but we use
            # the local registry value to pick the smaller window.
            $resolved_provider = 'llama.cpp';
        }

        $max_prompt = CLIO::Providers::default_context_window($resolved_provider);

        log_debug('MessageValidator', "Using fallback token limit for $model: $max_prompt");
    }

    # Compute prompt budget from model capabilities. Uses the model's
    # actual max_output_tokens (no hard cap) plus an estimation buffer.
    require CLIO::Memory::TokenEstimator;
    my $prompt_budget = CLIO::Memory::TokenEstimator::compute_prompt_budget($caps);

    # Calculate tool token budget
    my $tool_tokens = _calculate_tool_tokens($tools);

    # Effective limit: prompt budget minus tools. Tool definitions are
    # sent on every request and counted toward the prompt, so they
    # reduce the available budget for messages.
    my $effective_limit = $prompt_budget - $tool_tokens;
    $effective_limit = 1000 if $effective_limit < 1000;

    # Trim down to a target below the limit, not to the limit itself.
    # The walk drops whole messages from the oldest end, so the provider's
    # cached prefix ends at the first dropped message and the next request
    # re-prefills every surviving message. Dropping only enough to fit
    # therefore costs a full re-prefill every few turns: measured on a
    # real session, trims reclaimed a median 0.5% of the window each time
    # and fired every 3 turns, which made 88% of all prefill time a repeat
    # of the same prefix. Dropping to a target pays one larger drop and
    # then many turns of growth before the next one.
    my $trim_target = int($effective_limit * CLIO::Core::Defaults::CONTEXT_TRIM_TARGET());
    # A target at or above the limit would drop messages, re-summarize them,
    # and land back over the limit -- the worst of both policies. Clamp.
    $trim_target = $effective_limit if $trim_target > $effective_limit;

    my $active_task = $args{active_task} // '';
    my $active_todos = $args{active_todos} || [];
    my $unresolved   = $args{unresolved}   || [];
    my $ltm_entries  = $args{ltm_entries}  || [];

    log_debug('MessageValidator', "Token budget: max=$max_prompt, tools=$tool_tokens, budget=$prompt_budget, effective=$effective_limit, trim_target=$trim_target");
    
    # Estimate token usage (use the clamped token_ratio if provided)
    my $estimated_tokens = _estimate_tokens($messages, $token_ratio);

    # The context plan is the record of how this request was budgeted.
    # Callers pass a hashref and read it back; the numbers come from this
    # function rather than being recomputed elsewhere, so the recorded
    # budget cannot drift from the budget that was enforced.
    my $plan = $args{context_plan};
    if (ref($plan) eq 'HASH') {
        %$plan = (
            model            => $model,
            ratio            => $token_ratio,
            context_window   => ($caps && ($caps->{max_context_window_tokens}
                                        || $caps->{context_window}
                                        || $caps->{max_prompt_tokens})) || undef,
            max_prompt       => $max_prompt,
            prompt_budget    => $prompt_budget,
            tool_tokens      => $tool_tokens,
            effective_limit  => $effective_limit,
            trim_target      => $trim_target,
            estimated_before => $estimated_tokens,
            messages_before  => scalar(@$messages),
            trimmed          => 0,
        );
    }

    if ($estimated_tokens <= $effective_limit) {
        log_debug('MessageValidator', "Token validation: $estimated_tokens / $effective_limit tokens (OK)");
        if (ref($plan) eq 'HASH') {
            $plan->{estimated_after}  = $estimated_tokens;
            $plan->{messages_after}   = scalar(@$messages);
        }
        return validate_tool_message_pairs($messages);
    }

    trace_context_transition(
        phase           => 'before-proactive-trim',
        messages        => $messages,
        effective_limit => $effective_limit,
        current_task    => $active_task,
    ) if $debug;

    # Walk from the oldest end and drop messages until we fit,
    # while preserving the first user message (the original task
    # anchor) and keeping tool_call/tool_result pairs together so
    # we never strand an orphan.
    my $ctx_window = $caps->{max_context_window_tokens}
                  || $caps->{context_window}
                  || $caps->{max_prompt_tokens}
                  || 0;
    my $result = _role_based_tail_walk($messages, $trim_target,
        $debug, $active_task, $ctx_window, $active_todos, $unresolved,
        $ltm_entries, $token_ratio, $effective_limit, $plan);

    trace_context_transition(
        phase           => 'after-proactive-trim',
        messages        => $result,
        effective_limit => $effective_limit,
        current_task    => $active_task,
        extra           => {
            original_count => scalar(@$messages),
            trimmed_to     => scalar(@$result),
        },
    ) if $debug;

    # Post-trim budget verification: the trim must not silently return a
    # request that still exceeds the effective budget. The walk has bail-out
    # paths that return the original (untrimmed) array when pinned messages
    # alone exceed the budget — we must NOT hand the provider an oversized
    # request and rely on a 400 to trigger another round of mutation.
    # If pinned messages make the budget impossible, log a warning so the
    # failure is visible instead of silent.
    my $result_tokens = _estimate_tokens($result, $token_ratio);
    if ($result_tokens > $effective_limit) {
        log_warning('MessageValidator',
            "Post-trim verification FAILED: result has $result_tokens tokens "
            . "but effective_limit is $effective_limit (overshoot="
            . ($result_tokens - $effective_limit) . " tokens). "
            . "Pinned messages exceed budget; provider will likely reject.");
    }

    if (ref($plan) eq 'HASH') {
        $plan->{trimmed}         = 1;
        $plan->{estimated_after} = $result_tokens;
        $plan->{messages_after}  = scalar(@$result);
    }

    return $result;
}

=head2 _role_based_tail_walk

Drop messages from the oldest end until the array fits the target.
Preserves the first user message (original task anchor) and keeps
tool_call/tool_result pairs together (never leaves a tool_result
without its call, or vice versa).

When messages are dropped, a YaRN-compressed thread_summary is injected
so the model retains a factual record of what was trimmed. The summary
is folded into the last user message for ALL providers. A separate
mid-array system message is not used: local-inference providers reject
it outright (llama.cpp's Jinja chat templates, e.g. Qwen3, fail with
"System message must be at the beginning"), and for cloud providers it
sat between the recent turns and the user message, changing whenever a
trim dropped a different count of messages and collapsing the prefix
cache at that position. Folding into the last message places the
summary at the end of the array, so the cached prefix extends through
the stable parts.
The projection's compressed_tail only covers turns dropped by the
projection (before the recent window); the proactive trim can also drop
messages from within the recent window (e.g. after a large tool result
pushes the total over budget). Without this re-compression, those
messages are permanently lost — the model forgets what it just did and
resets to earlier tasks.

The walk does not modify the array it is given. Messages it does not
drop keep their identity, so a provider's KV cache stays warm for the
unchanged prefix; the one message that receives the summary is copied
first.

Arguments:
- $messages: ArrayRef of message hashes
- $target: Token budget for the resulting array, normally the trim target
           (a fraction of the effective limit) rather than the limit itself
- $debug: 1 to emit debug logs
- $active_task: Scalar task text to seed the thread_summary (optional)
- $context_window: Model context window in tokens (optional)
- $active_todos: ArrayRef of active todo texts (optional)
- $unresolved: ArrayRef of unresolved state items (optional)
- $ltm_entries: ArrayRef of LTM entries (optional)
- $ratio: Chars-per-token ratio for estimates (optional; defaults to the
          TokenEstimator global)
- $hard_limit: The effective limit the array must not exceed (optional).
               Used when the target is unreachable because the pinned
               messages exceed it on their own.
- $stats: HashRef (optional). When the walk drops messages, filled with
          dropped_messages, dropped_estimated_tokens, and
          thread_summary_chars so the caller can report what was archived.

Returns: Trimmed ArrayRef (possibly with a thread_summary folded into
the last user message for ALL providers)

=cut

sub _role_based_tail_walk {
    my ($messages, $target, $debug, $active_task, $context_window, $active_todos, $unresolved, $ltm_entries, $ratio, $hard_limit, $stats) = @_;

    return $messages unless $messages && @$messages;

    # First, preserve the index of the first user message. We never
    # drop before this point - it carries the original task.
    my $first_user_idx;
    for my $i (0 .. $#$messages) {
        if (ref($messages->[$i]) eq 'HASH' && ($messages->[$i]{role} // '') eq 'user') {
            $first_user_idx = $i;
            last;
        }
    }
    return $messages unless defined $first_user_idx;

    # Identify "pinned" indices - messages that must survive trimming
    # regardless of budget pressure:
    #  - system_prompt at index 0 (cache-stable prefix anchor)
    #  - ALL <thread_summary> system messages (YaRN compressed summaries
    #    from prior trim cycles — dropping them loses cross-cycle carryover)
    #  - the LAST user message (current turn's user_input)
    #
    # The dynamic UC (active_todos, compressed_tail, context_files) is
    # now prepended to the user message (not a separate system message),
    # so it is covered by pinning the last user message.
    my @pinned = ($first_user_idx);
    if ($messages->[0]
        && ($messages->[0]{role} // '') eq 'system'
        && 0 != $first_user_idx) {
        unshift @pinned, 0;
    }
    # Pin all <thread_summary> messages so YaRN compressed
    # summaries survive trimming. The system_prompt (idx 0) is NOT
    # a thread_summary — the regex check avoids pinning it twice.
    # Scanning all roles: local-inference providers fold thread_summary
    # into the user message, so we must pin those too (though the last
    # user message is already pinned above, older user messages carrying
    # a reloaded thread_summary need explicit protection).
    for my $i (0 .. $#$messages) {
        my $msg = $messages->[$i];
        next unless ref($msg) eq 'HASH';
        my $content = $msg->{content} // '';
        if ($content =~ /<thread_summary>/) {
            push @pinned, $i unless grep { $_ == $i } @pinned;
        }
    }
    my $last_user_idx;
    for my $i ($first_user_idx .. $#$messages) {
        my $r = $messages->[$i]{role} // '';
        $last_user_idx = $i if $r eq 'user';
    }
    push @pinned, $last_user_idx if defined $last_user_idx && $last_user_idx != $first_user_idx;
    my %pinned_idx = map { $_ => 1 } @pinned;

    # Reserve walk budget for pinned up front. Without this, the walk
    # accumulates non-pinned content close to (or past) the target,
    # and the pinned inclusion loop has to evict - which has to drop
    # pinned messages, defeating the pin. By reserving pinned tokens
    # from the walk budget, the walk stays within (target -
    # pinned_total) and the pinned loop fits without eviction in
    # typical cases. Fall back to a 0 floor if pinned alone exceeds
    # budget (the bail-out at the end of the function handles that).
    my $pinned_total = 0;
    for my $idx (@pinned) {
        $pinned_total += _estimate_tokens([$messages->[$idx]], $ratio);
    }

    # Hysteresis needs room to work: the walk can only drop content that is
    # not pinned. When the pinned messages alone exceed the target (a system
    # prompt larger than the reduced budget, or a tiny context window),
    # trimming toward the target would keep nothing at all. Fall back to the
    # hard limit so the walk still trims what it can, and let the bail-outs
    # below handle the case where even that is impossible.
    if ($pinned_total > $target && defined $hard_limit && $hard_limit > $target) {
        log_debug('MessageValidator',
            "role-based tail walk: pinned messages ($pinned_total) exceed the trim target ($target); trimming to the limit ($hard_limit) instead");
        $target = $hard_limit;
    }

    my $walk_limit = $target - $pinned_total;
    $walk_limit = 0 if $walk_limit < 0;

    # Walk backwards from newest to oldest, accumulating until budget
    # exhausted. Pair tool_result with its assistant tool_call so we
    # never strand either.
    #
    # @kept_indices stays in ASCENDING order throughout the walk.
    # Each iteration either splices (for tool_pair call_idx, which is
    # older than the current index) or unshifts (for the current
    # index, which is older than everything already in @kept). Both
    # operations preserve ascending order. Without this discipline,
    # duplicates would appear (old code pushed call_idx to the end
    # then unshifted the tool result to the front, scattering the
    # pair out of conversation order).
    my @kept_indices;
    my $kept_tokens = 0;
    for my $i (reverse 0 .. $#$messages) {
        my $msg = $messages->[$i];
        next unless ref($msg) eq 'HASH';
        # Pinned indices are force-included below; skip the walk for
        # them so the budget is reserved for the dynamic context.
        next if $pinned_idx{$i};
        my $msg_tokens = _estimate_tokens([$msg], $ratio);

        # If this is a tool_result, locate its assistant tool_call
        # index and ensure it would also be kept. We make
        # tool_call/tool_result BATCHES atomic: if any tool_result in
        # a batch can't fit (alongside its assistant), the entire
        # batch — the assistant message with ALL its tool_calls and
        # ALL its tool_results — is dropped. This prevents the model
        # from seeing its own tool_calls without results and
        # re-issuing them (the looping bug).
        if (($msg->{role} // '') eq 'tool' && $msg->{tool_call_id}) {
            my $call_idx = _find_assistant_for_tool_call($messages, $msg->{tool_call_id}, $i);
            if (defined $call_idx && $call_idx >= $first_user_idx
                && !(grep { $_ == $call_idx } @kept_indices)) {
                # Assistant not yet in @kept_indices. If we can't fit
                # assistant + this tool_result, drop the entire batch
                # by exiting the walk (all remaining items are older
                # and will be skipped).
                my $call_msg = $messages->[$call_idx];
                my $call_tokens = _estimate_tokens([$call_msg], $ratio);
                if ($kept_tokens + $msg_tokens + $call_tokens <= $walk_limit) {
                    # Splice call_idx into @kept_indices at its
                    # ascending position (call_idx is older than $i
                    # and older than any entry already in @kept).
                    splice(@kept_indices,
                        (scalar grep { $_ < $call_idx } @kept_indices),
                        0,
                        $call_idx);
                    $kept_tokens += $call_tokens;
                } else {
                    # Can't fit the assistant + this tool_result.
                    # Exit the walk — the assistant hasn't been added
                    # yet, and all other items (including remaining
                    # tool_results from this batch) are older and
                    # would be skipped by `last`. The entire batch
                    # stays out of @kept_indices.
                    last;
                }
            } elsif (defined $call_idx && $call_idx >= $first_user_idx
                     && grep { $_ == $call_idx } @kept_indices) {
                # The assistant is ALREADY in @kept_indices (included
                # by an earlier tool_result in the same batch). If
                # this tool_result can't fit, we can't just `last` —
                # that would leave the assistant orphaned with
                # tool_calls whose results are missing. The model
                # would re-issue those tool calls.
                #
                # Fix: remove the assistant from @kept_indices and
                # exit the walk. All tool_results from this batch are
                # older than $i (walk goes newest-to-oldest), so
                # exiting here drops them all too. The entire batch
                # is removed atomically.
                if ($kept_tokens + $msg_tokens > $walk_limit) {
                    # Remove the assistant from @kept_indices.
                    # Its other tool_results (older, not yet walked)
                    # are implicitly dropped by the `last`.
                    @kept_indices = grep { $_ != $call_idx } @kept_indices;
                    $kept_tokens -= _estimate_tokens([$messages->[$call_idx]], $ratio);
                    log_debug('MessageValidator',
                        "role-based tail walk: tool batch at assistant idx "
                        . "$call_idx partially un-fitable (tool_result at $i "
                        . "doesn't fit with $kept_tokens kept); dropping entire "
                        . "batch to prevent orphaned tool_calls");
                    last;
                }
                # Tool result fits — fall through to the normal
                # inclusion path below.
            }
        }

        # Skip if already in @kept_indices - the assistant tool_call
        # might have been spliced in for a later tool_result, and we
        # would otherwise add it twice. Without this check the same
        # assistant message appears twice in the trimmed output -
        # the model sees identical tool_call arrays.
        next if grep { $_ == $i } @kept_indices;

        if ($kept_tokens + $msg_tokens <= $walk_limit) {
            # Splice $i into @kept_indices at its ascending position.
            # Since we walk in descending order, every entry already
            # in @kept has value <= $i - 1; but call_idx splices from
            # the tool_pair branch may have placed entries at value
            # less than $i (older assistant). unshift would put $i at
            # position 0 above those older entries, breaking ascending
            # order and scattering tool_call/tool_result pairs.
            splice(@kept_indices,
                (scalar grep { $_ < $i } @kept_indices),
                0,
                $i);
            $kept_tokens += $msg_tokens;
        } else {
            last;
        }
    }

    # Force-include the pinned indices (system_prompt, dynamic
    # userContext, current user_input). If their tokens push us over
    # budget, evict the oldest non-pinned kept messages until we fit.
    # Pinned indices are force-included, so evicting them is always
    # wrong - bail to return-as-is if they cannot fit alongside the
    # other kept content.
    my %kept_set = map { $_ => 1 } @kept_indices;
    for my $idx (sort { $a <=> $b } @pinned) {
        next if $kept_set{$idx};
        my $msg = $messages->[$idx];
        my $msg_tokens = _estimate_tokens([$msg], $ratio);
        # Evict from the front (oldest non-pinned) until pinned fits.
        while ($kept_tokens + $msg_tokens > $target && @kept_indices) {
            my $front = $kept_indices[0];
            # Pinned indices are force-included; evicting them would
            # defeat the pin. Stop evicting instead - the bail-out
            # below handles the over-budget case.
            last if $pinned_idx{$front};
            $kept_tokens -= _estimate_tokens([$messages->[$front]], $ratio);
            shift @kept_indices;
            delete $kept_set{$front};
        }
        # If we broke out of the eviction loop with over-budget, the
        # pinned message can't fit alongside any kept content. Bail to
        # return-as-is rather than silently dropping the pin.
        if ($kept_tokens + $msg_tokens > $target) {
            log_debug('MessageValidator',
                "role-based tail walk: pinned message at index $idx cannot fit (have $kept_tokens, need +$msg_tokens of $target); returning as-is");
            # Byte stability: only re-validate if there are actual orphans/dupes
            # to fix. If the full array is already clean, return it as-is so
            # provider KV caches aren't invalidated by identical re-serialization.
            return _validate_or_passthrough($messages);
        }
        splice(@kept_indices,
            (scalar grep { $_ < $idx } @kept_indices),
            0,
            $idx);
        $kept_set{$idx} = 1;
        $kept_tokens += $msg_tokens;
    }

    # If we ended up dropping the first user message, drop everything
    # before it and re-emit. This guarantees the original task anchor
    # survives regardless of where the budget cuts off.
    if (@kept_indices && $kept_indices[0] > $first_user_idx) {
        @kept_indices = ($first_user_idx, @kept_indices);
    }

    # If still over budget with only the first user message kept,
    # give up and return as-is (validate_tool_message_pairs will
    # still clean orphans).
    if ($kept_tokens > $target) {
        log_debug('MessageValidator',
            "role-based tail walk: even first user message exceeds budget ($kept_tokens > $target); returning as-is");
        # Byte stability: see comment at the other bail-out path above.
        return _validate_or_passthrough($messages);
    }

    # Build the trimmed set by direct array slicing. This preserves
    # the original message hash references (no re-serialization) so
    # the provider's KV cache stays warm for unchanged messages.
    my @trimmed = @{$messages}[@kept_indices];

    # Collect dropped messages for re-compression.
    my %kept_idx_set = map { $_ => 1 } @kept_indices;
    my @dropped;
    for my $i (0 .. $#$messages) {
        push @dropped, $messages->[$i] unless $kept_idx_set{$i};
    }

    if (@dropped && $debug) {
        log_debug('MessageValidator',
            "role-based tail walk: dropped " . scalar(@dropped) .
            " messages");
    }

    if (ref($stats) eq 'HASH' && @dropped) {
        my $dropped_tokens = 0;
        $dropped_tokens += _estimate_tokens([$_], $ratio) for @dropped;
        $stats->{dropped_messages}         = scalar(@dropped);
        $stats->{dropped_estimated_tokens} = $dropped_tokens;
    }

    # Re-compress dropped messages into a thread_summary system message.
    # The projection's compressed_tail (now rendered as a <thread_summary>
    # system message by WorkflowOrchestrator) covers turns dropped by the
    # projection (before the recent window). The proactive trim can also
    # drop messages from within the recent window — e.g. after a large
    # tool result pushes the total over budget. Without this
    # re-compression, those messages are permanently lost, causing the
    # model to forget recent work and reset to earlier tasks.
    #
    # Canonical compaction invariant: there is at most ONE
    # <thread_summary> system message in the working array. Before
    # injecting a new one we remove all existing ones (the new summary
    # already carries their state via previous_summary extraction). This
    # prevents the accumulation of summary A -> B -> C across
    # proactive -> reactive -> proactive retry cycles.
    # Gate YaRNA compression on @dropped (non-empty) only — NOT on the
    # presence of an active_task. YaRNA's find_substantive_task scans
    # the dropped messages for a substantive user request (>= 50 chars)
    # and falls back gracefully (empty effective_task) when none is
    # found. The old length($active_task) guard suppressed compression
    # entirely when active_task was empty — e.g. during speculative API
    # calls or sessions without explicit task goals — causing dropped
    # messages to be silently lost instead of compressed into the
    # thread_summary.
    if (@dropped) {
        my $summary = eval {
            require CLIO::Memory::YaRN;
            my $yarn = CLIO::Memory::YaRN->new();
            # Extract previous thread_summary from the FULL message array
            # (not just @dropped). The existing summary may be in the kept
            # (pinned) set, so scanning only @dropped would miss it and
            # silently reset the cross-cycle carryover.
            my $prev_summary = $yarn->_extract_thread_summary_from_messages($messages);
            $yarn->compress_for_context_recovery(\@dropped,
               original_task    => $active_task,
               previous_summary => $prev_summary,
               context_window   => $context_window || 0,
               active_todos     => $active_todos,
               unresolved       => $unresolved,
               ltm_entries      => $ltm_entries,
            );
        };
        if ($summary && ref($summary) eq 'HASH'
            && defined $summary->{content}
            && length($summary->{content})
            && ($summary->{content} =~ /<thread_summary>/)) {
            # ENFORCE single-artifact invariant: remove all existing
            # thread_summary artifacts before injecting the new one.
            # The new summary already incorporates the old state via
            # previous_summary, so the old artifact is redundant.
            @trimmed = @{ remove_existing_thread_summaries(\@trimmed) };
            # Find the last USER message for injection placement.
            # (The current user input is pinned by the walk, so it
            # survives trimming and is the correct injection point.)
            my $inject_idx = scalar(@trimmed);
            for my $i (reverse 0 .. $#trimmed) {
                if (ref($trimmed[$i]) eq 'HASH'
                    && ($trimmed[$i]{role} // '') eq 'user') {
                    $inject_idx = $i;
                    last;
                }
            }
            # Fold the thread_summary INTO the last user message for ALL
            # providers. Previously, cloud providers received a separate
            # <thread_summary> system message inserted between the recent
            # turn messages and the user message. That system message was
            # non-deterministic (it changed whenever the proactive trim
            # dropped a different count of messages or the YaRNA content
            # shifted), collapsing OpenRouter's prefix cache at that
            # position. Folding it into the user message (the LAST message
            # in the array) places the summary at the END of the message
            # array, so the cache prefix extends through
            # [system_prompt, recent_turns] — the stable parts.
            #
            # Local-inference providers also use this path: llama.cpp's
            # Jinja chat templates (e.g. Qwen3) require system messages at
            # position 0, so a mid-conversation role=system message
            # triggers "System message must be at the beginning" errors.
            # Folding into the user message avoids that entirely.
            if ($inject_idx < scalar(@trimmed)
                && ref($trimmed[$inject_idx]) eq 'HASH'
                && ($trimmed[$inject_idx]{role} // '') eq 'user') {
                my $content = $trimmed[$inject_idx]{content} // '';
                # Copy before modifying. @trimmed shares hash refs with the
                # caller's array (see the array-slice above), so writing
                # through the ref would fold the summary into a message the
                # caller still owns. That made the walk a function of its own
                # previous output: a second call on the same array saw a
                # <thread_summary> that was not in the input, pinned that
                # message by the summary rule as well as the last-user rule,
                # and cut at a different point (measured 2009 vs 1947 kept on
                # identical input). Copying keeps the walk pure, so the same
                # array always trims to the same result and the provider's
                # cached prefix cannot drift between two validations of one
                # request.
                $trimmed[$inject_idx] = { %{ $trimmed[$inject_idx] } };
                if (ref($content) eq 'ARRAY') {
                    # Multimodal user message - prepend as text part
                    $trimmed[$inject_idx]{content} = [ {
                        type => 'text',
                        text => $summary->{content} . "\n\n",
                    }, @$content ];
                } else {
                    $trimmed[$inject_idx]{content} =
                        $summary->{content} . "\n\n" . $content;
                }
                log_debug('MessageValidator',
                    "Folded thread_summary into user message for " .
                    scalar(@dropped) . " proactively-dropped messages");
                $stats->{thread_summary_chars} = length($summary->{content})
                    if ref($stats) eq 'HASH';
            } else {
                # No user message found; fall back to system message
                # (rare edge case — already invalid for the API, so
                # this is best-effort).
                push @trimmed, {
                    role    => 'system',
                    content => $summary->{content},
                };
                log_debug('MessageValidator',
                    "Injected thread_summary as system message (no user msg found, " .
                    scalar(@dropped) . " proactively-dropped messages)");
            }
        }
    }

    # Filter continuation-only user prompts that survived trim.
    # Without this, sequences like:
    #   user: continue
    #   assistant: ...
    #   user: continue
    #   ...
    # become via alternation:
    #   user: continue\n\ncontinue\n\n...<actual user input>
    # which is confusing to the model. The actual current user
    # input is preserved (filter skips the LAST user message).
    # filter_continuation_prompts preserves original references — byte stable.
    require CLIO::Core::ConversationManager;
    @trimmed = @{ CLIO::Core::ConversationManager::filter_continuation_prompts(\@trimmed) };

    log_debug('MessageValidator',
        "role-based tail walk: " . scalar(@$messages) . " -> " . scalar(@trimmed) . " messages, $kept_tokens tokens") if $debug;
    # Byte stability: only re-serialize if there are actual orphans/dupes
    # to fix. If the trimmed set is already clean, return it as-is so
    # provider KV caches stay warm for unchanged messages.
    return _validate_or_passthrough(\@trimmed);
}

=head2 _validate_or_passthrough

Check whether a message array needs tool-call / tool-result validation
(orphan cleanup or duplicate-id dedup). If the array is already clean,
return it as-is WITHOUT re-serialization — this preserves the original
hash references so provider KV caches stay warm for messages that haven't
changed.

The proactive trim path (_role_based_tail_walk) and the legacy bail-out
paths call this instead of blindly calling validate_tool_message_pairs(),
which always rebuilds the array (new hash refs, potentially reordered
tool_calls) even when there's nothing to fix.

Arguments:
- $messages: ArrayRef of message hashes

Returns: ArrayRef (either the original ref or a validated copy)

=cut

sub _validate_or_passthrough {
    my ($messages) = @_;

    return $messages unless $messages && @$messages;

    # Scan for orphaned tool_calls and duplicates. This is O(n) over
    # the messages array, cheap relative to the API call that follows.
    # Tool call IDs that appear more than once are duplicates.
    # A tool_call_id with no matching tool result is orphaned.
    my %tc_id_to_idx;     # tool_call_id -> assistant msg index
    my %tr_id_to_idx;     # tool_call_id -> tool result msg index
    my %id_count;         # tool_call_id -> occurrence count
    my %result_id_count;  # tool_call_id -> result occurrence count

    for my $i (0 .. $#$messages) {
        my $msg = $messages->[$i];
        next unless ref($msg) eq 'HASH';
        my $role = $msg->{role} // '';

        if ($role eq 'assistant' && ref($msg->{tool_calls}) eq 'ARRAY') {
            for my $tc (@{$msg->{tool_calls}}) {
                my $id = $tc->{id};
                next unless defined $id && length $id;
                $tc_id_to_idx{$id} = $i;
                $id_count{$id}++;
            }
        } elsif ($role eq 'tool') {
            my $id = $msg->{tool_call_id};
            if (defined $id && length $id) {
                $tr_id_to_idx{$id} = $i;
                $result_id_count{$id}++;
            }
        }
    }

    # Check for any orphaned tool_calls (no matching tool result)
    # or duplicate tool_call_ids (more than one occurrence).
    my $has_orphans = 0;
    for my $id (keys %tc_id_to_idx) {
        $has_orphans = 1, last unless exists $tr_id_to_idx{$id};
    }

    my $has_dupes = 0;
    for my $id (keys %id_count) {
        $has_dupes = 1, last if $id_count{$id} > 1;
    }

    # Check for orphaned tool results (no matching tool call)
    my $has_orphan_results = 0;
    for my $id (keys %tr_id_to_idx) {
        $has_orphan_results = 1, last unless exists $tc_id_to_idx{$id};
    }

    # Check for duplicate tool RESULT IDs (more than one result per id)
    my $has_dup_result = 0;
    for my $id (keys %result_id_count) {
        if ($result_id_count{$id} > 1) {
            $has_dup_result = 1;
            last;
        }
    }

    # If nothing needs fixing, return the original array reference.
    unless ($has_orphans || $has_dupes || $has_orphan_results || $has_dup_result) {
        log_debug('MessageValidator',
            "validate_or_passthrough: no orphans/dupes — passing " .
            scalar(@$messages) . " messages through unchanged (byte stable)");
        return $messages;
    }

    # Something needs fixing — re-serialize via the full validation path.
    log_debug('MessageValidator',
        "validate_or_passthrough: orphans=$has_orphans dupes=$has_dupes orphan_results=$has_orphan_results dup_results=$has_dup_result — running validate_tool_message_pairs");
    return validate_tool_message_pairs($messages);
}

=head2 _find_assistant_for_tool_call

Locate the index of the assistant message whose tool_calls include the
given tool_call_id, scanning earlier in the array. Returns undef if not
found.

=cut

sub _find_assistant_for_tool_call {
    my ($messages, $tool_call_id, $before_idx) = @_;
    for my $j (reverse 0 .. ($before_idx - 1)) {
        my $prev = $messages->[$j];
        next unless ref($prev) eq 'HASH';
        next unless ($prev->{role} // '') eq 'assistant';
        next unless ref($prev->{tool_calls}) eq 'ARRAY';
        for my $tc (@{$prev->{tool_calls}}) {
            return $j if ($tc->{id} // '') eq $tool_call_id;
        }
    }
    return undef;
}

=head2 validate_tool_message_pairs

Bidirectional validation of tool_calls and tool_results.
Removes orphaned tool_calls (strips from assistant messages) and
orphaned tool_results (removes entirely).

Also de-duplicates tool_call_ids within the same message (and
across messages) so the OpenAI/Anthropic API doesn't reject the
payload with "Duplicate tool_call_id found". The first occurrence
of each id wins; subsequent ones are dropped. This handles a
recurring failure mode where a long session accumulates the same
tool_call_ids in two adjacent turns (e.g. a duplicate trim /
rebuild cycle or a tool re-invocation on retry).

Arguments:
    $messages - ArrayRef of message objects

Returns: Validated ArrayRef

=cut

sub validate_tool_message_pairs {
    my ($messages) = @_;

    return [] unless $messages && @$messages;

    # Build bidirectional maps: tool_call_id -> assistant index, tool_call_id -> result index
    my %tc_id_to_assistant_idx;   # tool_call_id -> message index of assistant
    my %tr_id_to_result_idx;      # tool_call_id -> message index of tool result

    for (my $i = 0; $i < @$messages; $i++) {
        my $msg = $messages->[$i];
        if ($msg->{role} && $msg->{role} eq 'assistant' &&
            $msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY') {
            for my $tc (@{$msg->{tool_calls}}) {
                $tc_id_to_assistant_idx{$tc->{id}} = $i if $tc->{id};
            }
        }
        if ($msg->{role} && $msg->{role} eq 'tool' && $msg->{tool_call_id}) {
            $tr_id_to_result_idx{$msg->{tool_call_id}} = $i;
        }
    }

    # Detect duplicate tool_result IDs (same id appearing as a tool
    # message more than once). Providers reject duplicate tool_call_ids;
    # duplicate results for the same id are similarly invalid. We keep
    # the FIRST occurrence and mark subsequent ones for removal.
    my %duplicate_tr_ids;
    my %seen_tr_ids;
    for (my $i = 0; $i < @$messages; $i++) {
        my $msg = $messages->[$i];
        next unless $msg->{role} && $msg->{role} eq 'tool' && $msg->{tool_call_id};
        my $id = $msg->{tool_call_id};
        if ($seen_tr_ids{$id}++) {
            $duplicate_tr_ids{$i} = 1;  # key by message index
            log_debug('MessageValidator', "Duplicate tool_result_id: $id at index $i (already seen)");
        }
    }

    # Identify orphaned tool_call IDs (no matching result) and orphaned result IDs (no matching call)
    my %orphaned_tc_ids;
    for my $tc_id (keys %tc_id_to_assistant_idx) {
        unless (exists $tr_id_to_result_idx{$tc_id}) {
            $orphaned_tc_ids{$tc_id} = 1;
            log_debug('MessageValidator', "Orphaned tool_call: $tc_id at message $tc_id_to_assistant_idx{$tc_id}");
        }
    }

    my %orphaned_result_indices;
    for my $tr_id (keys %tr_id_to_result_idx) {
        unless (exists $tc_id_to_assistant_idx{$tr_id}) {
            $orphaned_result_indices{$tr_id_to_result_idx{$tr_id}} = 1;
            log_debug('MessageValidator', "Orphaned tool_result: $tr_id at message $tr_id_to_result_idx{$tr_id}");
        }
    }

    # Identify duplicate tool_call_ids (any id that appears more than
    # once across all tool_calls). OpenAI/Anthropic reject these.
    # We track which ids have been seen so the rebuild pass can
    # keep only the first occurrence and drop the rest.
    my %seen_tc_ids;
    my %duplicate_tc_ids;
    for my $i (0 .. $#$messages) {
        my $msg = $messages->[$i];
        next unless $msg->{role} && $msg->{role} eq 'assistant' &&
            $msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY';
        for my $tc (@{$msg->{tool_calls}}) {
            my $id = $tc->{id} // '';
            next unless length $id;
            if ($seen_tc_ids{$id}++) {
                $duplicate_tc_ids{$id} = 1;
            }
        }
    }

    if (%duplicate_tc_ids) {
        my $dup_count = scalar keys %duplicate_tc_ids;
        log_debug('MessageValidator', "Found $dup_count duplicate tool_call_id(s) - will dedupe");
    }

    # If no orphans and no duplicates, return original. We don't
    # special-case "duplicates only" because the per-message loop
    # below handles dedup as it walks (the %seen_in_output hash
    # tracks ids already added to the rebuilt message stream, and
    # duplicates are dropped on the fly without re-walking the
    # input). So we always take the rebuild path when duplicates
    # exist, which is fine for performance (messages are bounded
    # by the post-trim count, usually <1000).
    if (!keys %orphaned_tc_ids && !keys %orphaned_result_indices && !%duplicate_tc_ids && !%duplicate_tr_ids) {
        log_debug('MessageValidator', "Tool message validation: all pairs valid");
        return $messages;
    }

    # Rebuild: remove orphaned results entirely, strip orphaned OR
    # duplicate tool_calls (keeping the first occurrence only). The
    # dedup pass is the single source of truth for tool_call id
    # uniqueness.
    my @validated;
    my $fixes = 0;
    # We track which ids have been kept in the OUTPUT so far. A
    # tool_call in the input is dropped if its id is already in
    # this set (cross-message duplicate) OR if it's a known
    # duplicate by the %duplicate_tc_ids pre-scan.
    my %kept_ids;
    for (my $i = 0; $i < @$messages; $i++) {
        my $msg = $messages->[$i];

        # Drop orphaned tool results
        if ($orphaned_result_indices{$i}) {
            log_debug('MessageValidator', "Removing orphaned tool_result at index $i");
            $fixes++;
            next;
        }

        # Drop duplicate tool results (keep first occurrence only)
        if (exists $duplicate_tr_ids{$i}) {
            log_debug('MessageValidator', "Removing duplicate tool_result at index $i");
            $fixes++;
            next;
        }

        # For assistant messages with tool_calls, strip orphaned AND
        # duplicate ones (first occurrence wins).
        if ($msg->{role} && $msg->{role} eq 'assistant' &&
            $msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY') {

            my @kept_calls;
            my @dropped_calls;
            for my $tc (@{$msg->{tool_calls}}) {
                my $id = $tc->{id};
                my $already_kept = defined $id && exists $kept_ids{$id};
                my $is_orphan = defined $id && $orphaned_tc_ids{$id};
                # A tool_call is dropped if:
                # 1. It is orphaned - no matching tool_result exists
                #    anywhere in the stream. Providers reject an
                #    assistant tool_call that has no result, so every
                #    occurrence is dropped, including the first. (The
                #    "keep first" dedup rule below only applies when a
                #    result actually exists.) This also covers a
                #    duplicated id whose result was lost during a
                #    history rebuild: with no result to pair against,
                #    keeping any occurrence would emit an orphan.
                # 2. It is a cross-message duplicate of an id we have
                #    already kept (a result exists for it). The
                #    second/third/... occurrences are redundant and
                #    providers reject duplicate tool_call ids.
                if ($is_orphan) {
                    push @dropped_calls, $id;
                } elsif ($already_kept) {
                    push @dropped_calls, $id;
                } else {
                    push @kept_calls, $tc;
                    $kept_ids{$id} = 1 if defined $id;
                }
            }

            if (@kept_calls || @dropped_calls) {
                # We need to emit the message. If it had any kept calls,
                # include them. If all were dropped (orphan or dup),
                # emit a plain assistant with the original content.
                $fixes += scalar(@dropped_calls);
                if (@dropped_calls) {
                    log_debug('MessageValidator', "Stripped " . scalar(@dropped_calls) .
                        " tool_calls from assistant at index $i" .
                        " (kept " . scalar(@kept_calls) . ")");
                }
                if (@kept_calls) {
                    push @validated, {
                        %$msg,
                        tool_calls => \@kept_calls,
                    };
                } else {
                    push @validated, { role => $msg->{role}, content => $msg->{content} || '' };
                }
                next;
            } else {
                # No orphans and no dups within this message. Emit
                # the assistant unchanged so callers don't lose
                # tool_calls metadata. The ids were already added
                # to %kept_ids by the kept_calls branch above.
                push @validated, $msg;
                next;
            }
        }

        push @validated, $msg;
    }

    log_debug('MessageValidator', "Fixed $fixes orphaned tool messages") if $fixes > 0;

    return \@validated;
}

=head2 preflight_validate

Lightweight pre-flight validation. Returns ArrayRef of error strings.

=cut

sub preflight_validate {
    my ($messages) = @_;
    
    return [] unless $messages && @$messages;
    
    my @errors;
    my %tool_call_ids;
    my %tool_result_ids;
    my %seen_result_ids;
    
    for (my $i = 0; $i < @$messages; $i++) {
        my $msg = $messages->[$i];
        my $role = $msg->{role} || '';
        
        if ($role eq 'assistant' && $msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY') {
            for my $tc (@{$msg->{tool_calls}}) {
                my $id = $tc->{id};
                if ($id) {
                    push @errors, "Duplicate tool_call_id: $id" if $tool_call_ids{$id};
                    $tool_call_ids{$id} = $i;
                }
            }
        }
        
        if ($role eq 'tool' && $msg->{tool_call_id}) {
            push @errors, "Duplicate tool_result_id: $msg->{tool_call_id}" if $seen_result_ids{$msg->{tool_call_id}};
            $seen_result_ids{$msg->{tool_call_id}} = $i;
            $tool_result_ids{$msg->{tool_call_id}} = $i;
        }
    }
    
    for my $id (keys %tool_call_ids) {
        push @errors, "Orphaned tool_call: $id" unless exists $tool_result_ids{$id};
    }
    for my $id (keys %tool_result_ids) {
        push @errors, "Orphaned tool_result: $id" unless exists $tool_call_ids{$id};
    }
    
    return \@errors;
}

# ================================================================
# Private helper functions
# ================================================================

sub remove_existing_thread_summaries {
    my ($messages) = @_;
    return [] unless $messages && ref($messages) eq 'ARRAY' && @$messages;

    # Remove the <thread_summary> block from the message array. This
    # enforces the "zero or one canonical compaction artifact" invariant:
    # when a new compaction occurs, the old artifact is removed (its
    # state having already been extracted via previous_summary) rather
    # than left behind to accumulate.
    #
    # Behavior depends on message role:
    # - role => 'user': the <thread_summary> is folded into the user
    #   message content (for ALL providers, not just local inference).
    #   Strip the <thread_summary>...</thread_summary> block from the
    #   content, preserving the rest of the message (user input).
    #   The ENTIRE user message must NOT be removed — it carries the
    #   user's actual input.
    # - role => 'system': the entire message is removed (legacy path —
    #   older code injected thread_summary as a system message; with
    #   the fold-into-user-message fix this path is only hit for
    #   externally-injected or carryover system summaries).
    #
    # The scan covers ALL message roles, not just system messages.
    # The <thread_summary> tags are self-identifying, so the same regex
    # works regardless of which role carries the message.
    my @result;
    for my $msg (@$messages) {
        next unless ref($msg) eq 'HASH';
        my $content = $msg->{content} // '';
        my $role = $msg->{role} // '';

        # Detect whether the message content contains a <thread_summary>
        # block, handling both string and arrayref (multimodal) content.
        my $has_summary = 0;
        if (ref($content) eq 'ARRAY') {
            for my $part (@$content) {
                if (ref($part) eq 'HASH' && (($part->{text} // '') =~ /<thread_summary>/)) {
                    $has_summary = 1;
                    last;
                }
            }
        } elsif (!ref($content)) {
            $has_summary = ($content =~ /<thread_summary>/);
        }

        if ($has_summary && $role eq 'user') {
            # The thread_summary was folded into a user message.
            # Strip the <thread_summary> block from the content,
            # preserving the rest of the message (user input).
            #
            # Copy before modifying: @$messages shares hash refs with the
            # caller's trimmed array, so stripping in place would edit a
            # message the caller still holds and make a repeated call see
            # different input from the first.
            if (ref($content) eq 'ARRAY') {
                my @parts = map {
                    if (ref($_) eq 'HASH' && exists $_->{text}) {
                        (my $t = $_->{text}) =~
                            s/<thread_summary>.*?<\/thread_summary>\s*//s;
                        { %$_, text => $t };
                    } else {
                        $_
                    }
                } @$content;
                push @result, { %$msg, content => \@parts };
            } else {
                $content =~ s/<thread_summary>.*?<\/thread_summary>\s*//s;
                $content =~ s/^\n+//;
                push @result, { %$msg, content => $content };
            }
        } elsif ($has_summary && $role eq 'system') {
            # System messages with thread_summary (legacy/carryover):
            # remove entirely (don't add to @result).
        } else {
            # Messages without thread_summary: preserve unchanged.
            push @result, $msg;
        }
    }

    return \@result;
}

sub _calculate_tool_tokens {
    my ($tools) = @_;
    return 0 unless $tools && ref($tools) eq 'ARRAY' && @$tools;

    # One definition of "tool schema cost", shared with the projection so
    # it cannot plan to fill budget the tools already occupy.
    my $total = CLIO::Memory::TokenEstimator::estimate_tools_tokens($tools);
    log_debug('MessageValidator', "Tool token budget: $total tokens for "
        . scalar(@$tools) . " tools (ratio: "
        . CLIO::Memory::TokenEstimator::get_effective_ratio() . ")");
    return $total;
}

sub _estimate_tokens {
    my ($messages, $ratio) = @_;

    my $total = 0;
    for my $msg (@$messages) {
        # Per-message overhead: role field, message separators, formatting tokens
        # Every message has role + boundary tokens (~4)
        # Tool messages have additional name + tool_call_id fields (~8)
        $total += 4;                                                      # base overhead
        $total += 8 if $msg->{role} && $msg->{role} eq 'tool';           # tool-specific fields

        # When an explicit ratio is passed (from validate_and_truncate's
        # clamped token_ratio parameter), use it instead of the global
        # TokenEstimator ratio. This makes the parameter non-dead and
        # ensures consistent token estimates throughout the validation.
        if (defined $ratio) {
            $total += _estimate_tokens_with_ratio($msg->{content} || '', $ratio);
        } else {
            $total += estimate_tokens($msg->{content} || '');
        }
        if ($msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY') {
            for my $tc (@{$msg->{tool_calls}}) {
                my $json = safe_encode_json($tc);
                if (defined $ratio) {
                    $total += _estimate_tokens_with_ratio($json || '', $ratio);
                } else {
                    $total += estimate_tokens($json || '');
                }
            }
        }

        # Reasoning/thinking fields count toward provider token limits.
        # Without this, trim decisions ignore the token footprint of
        # thinking blocks — the largest component in sessions with
        # extended reasoning — causing under-trimming and incorrect
        # budget calculations.
        if (defined $msg->{reasoning_content}) {
            if (defined $ratio) {
                $total += _estimate_tokens_with_ratio($msg->{reasoning_content}, $ratio);
            } else {
                $total += estimate_tokens($msg->{reasoning_content});
            }
        }
        for my $key (qw(reasoning_details reasoning_blocks responses_reasoning_items)) {
            if (ref($msg->{$key}) eq 'ARRAY') {
                for my $block (@{$msg->{$key}}) {
                    next unless ref($block) eq 'HASH';
                    my $text = $block->{text} // $block->{thinking} // $block->{content} // '';
                    if (length $text) {
                        if (defined $ratio) {
                            $total += _estimate_tokens_with_ratio($text, $ratio);
                        } else {
                            $total += estimate_tokens($text);
                        }
                    }
                }
            }
        }
    }
    return $total;
}

# Estimate tokens using an explicit chars-per-token ratio rather than the
# global TokenEstimator ratio. Used when validate_and_truncate passes a
# clamped token_ratio parameter so that callers can override the global
# ratio for testing or per-model calibration.
#
# Unlike estimate_tokens(), this takes a caller-specified ratio instead
# of the global learned ratio. For arrayref (multimodal) content, text
# parts are summed using the ratio and image_url parts add a fixed
# 85-token estimate (matching TokenEstimator's image handling).
sub _estimate_tokens_with_ratio {
    my ($text, $ratio) = @_;
    return 0 unless defined $text;
    $ratio = 4.0 unless defined $ratio && $ratio > 0;

    # Handle arrayref content (multimodal messages with text + image parts)
    if (ref($text) eq 'ARRAY') {
        my $chars = 0;
        my $image_tokens = 0;
        for my $part (@$text) {
            next unless ref($part) eq 'HASH';
            if (($part->{type} // '') eq 'text' && defined $part->{text}) {
                $chars += length($part->{text});
            } elsif ($part->{type} && $part->{type} =~ /^image/) {
                # 85 tokens per image (low-res estimate, matching TokenEstimator)
                $image_tokens += 85;
            }
        }
        require POSIX;
        my $text_tokens = $chars > 0 ? POSIX::ceil($chars / $ratio) : 0;
        return $text_tokens + $image_tokens;
    }

    return 0 unless length($text) > 0;
    require POSIX;
    return POSIX::ceil(length($text) / $ratio);
}




1;

__END__

=head1 AUTHOR

CLIO Project - Extracted from APIManager.pm

=cut
