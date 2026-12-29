# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Providers::Anthropic;

use strict;
use warnings;
use utf8;
use parent 'CLIO::Providers::Base';
use CLIO::Util::JSON qw(encode_json decode_json);
use CLIO::Core::Logger qw(log_debug log_warning);
use CLIO::Core::AnthropicAuth;
# JSON::PP is loaded for the boolean constant (JSON::PP::true) which
# CLIO::Util::JSON::encode_json serializes as JSON `true` (a plain Perl
# 1 is serialized as `1`, not `true`). Use the empty import list to avoid
# a prototype-mismatch conflict with CLIO::Util::JSON's encode_json.
use JSON::PP ();

=head1 NAME

CLIO::Providers::Anthropic - Native Anthropic Messages API provider

=head1 DESCRIPTION

Implements the Anthropic Messages API for Claude models.
Handles the translation between CLIO's OpenAI-compatible format
and Anthropic's native API format.

Supports:
- Anthropic Messages API (POST /v1/messages)
- SSE streaming with content_block_delta events
- Tool calling (tool_use/tool_result content blocks)
- Extended thinking (thinking content blocks)
- Vision (image input)
- API key, OAuth bearer token, and Workload Identity Federation auth
- Custom headers via ANTHROPIC_CUSTOM_HEADERS config
- Proxy endpoints via ANTHROPIC_BASE_URL config

=head1 SYNOPSIS

    use CLIO::Providers::Anthropic;
    
    my $provider = CLIO::Providers::Anthropic->new(
        api_key => 'sk-ant-...',
        model => 'claude-sonnet-5-5',
    );
    
    my $request = $provider->build_request($messages, $tools, $options);

=head1 API DIFFERENCES

Anthropic's Messages API differs from OpenAI in several ways:

1. System prompt is a top-level field, not a message
2. Tool definitions use 'input_schema' instead of 'parameters'
3. Tool calls are 'tool_use' content blocks in the response
4. Tool results are 'tool_result' content blocks in user messages
5. Streaming uses different event types (content_block_start/delta/stop)
6. Auth uses 'x-api-key' (legacy) or 'Authorization: Bearer' - see
   CLIO::Core::AnthropicAuth for the credential precedence
7. Requires 'anthropic-version' header

=cut

# Default values
use constant DEFAULT_MODEL => 'claude-sonnet-5-5';
use constant DEFAULT_MAX_TOKENS => 16384;
use constant DEFAULT_API_BASE => 'https://api.anthropic.com/v1/messages';

sub new {
    my ($class, %opts) = @_;
    
    my $self = $class->SUPER::new(%opts);

    # Provider name matters for custom aliases (e.g. an Azure AI Foundry
    # proxy registered as 'anthropic_azure'): the credential lookup uses the
    # per-provider key, not the anthropic default.
    $self->{provider_name} = $opts{provider_name} // 'anthropic';
    
    # Allow environment variable overrides for proxy/custom setups.
    # ANTHROPIC_BASE_URL overrides the configured api_base of the built-in
    # provider only: a custom alias (say an Azure AI Foundry deployment)
    # has its own endpoint, and a globally exported base URL must not
    # redirect its traffic. Credential resolution follows the same rule.
    # ANTHROPIC_CUSTOM_HEADERS is a JSON string of additional headers.
    if ($ENV{ANTHROPIC_BASE_URL} && $self->{provider_name} eq 'anthropic') {
        $self->{api_base} = $ENV{ANTHROPIC_BASE_URL};
    } else {
        $self->{api_base} //= DEFAULT_API_BASE;
    }
    
    # Normalize api_base so a host, a host with a trailing slash, and a
    # bare version prefix all resolve to the messages endpoint. Proxies
    # are commonly pasted either way (Azure AI Foundry's full path, a
    # gateway root, or .../v1), and a trailing slash or missing path
    # produces a 404 that looks like a provider failure.
    if (defined $self->{api_base} && length $self->{api_base}) {
        $self->{api_base} =~ s{/+$}{};
        if ($self->{api_base} =~ m{/v\d+$}) {
            $self->{api_base} .= '/messages';
            log_debug('Anthropic', "Normalized api_base to: $self->{api_base}");
        }
        elsif ($self->{api_base} !~ m{/v\d+/}) {
            $self->{api_base} .= '/v1/messages';
            log_debug('Anthropic', "Normalized api_base to: $self->{api_base}");
        }
    }

    # Credential + protocol-version resolution. Auth precedence lives in
    # CLIO::Core::AnthropicAuth: ANTHROPIC_AUTH_TOKEN, ANTHROPIC_API_KEY,
    # the provider key, then Workload Identity Federation.
    $self->{auth} = CLIO::Core::AnthropicAuth->new(
        config        => $opts{config},
        api_base      => $self->{api_base},
        api_key       => $opts{api_key} // $self->{api_key},
        provider_name => $self->{provider_name},
    );
    
    $self->{model} //= DEFAULT_MODEL;
    $self->{max_tokens} = $opts{max_tokens} // DEFAULT_MAX_TOKENS;

    # Custom headers: merge provider config headers with environment variable headers
    my %all_custom_headers;
    if ($opts{custom_headers} && ref($opts{custom_headers}) eq 'HASH') {
        %all_custom_headers = %{$opts{custom_headers}};
    }
    # ANTHROPIC_CUSTOM_HEADERS is a first-party escape hatch. It can carry
    # a credential, so it is not applied to a custom alias: that request
    # goes to a different operator's endpoint, whose own headers are
    # configured on the provider entry.
    if ($ENV{ANTHROPIC_CUSTOM_HEADERS} && $self->{provider_name} eq 'anthropic') {
        eval {
            my $env_headers = decode_json($ENV{ANTHROPIC_CUSTOM_HEADERS});
            if (ref($env_headers) eq 'HASH') {
                %all_custom_headers = (%all_custom_headers, %$env_headers);
            }
        };
        if ($@) {
            # Fallback: try newline-separated "key: value" format
            my %parsed;
            for my $line (split /\\n|\n/, $ENV{ANTHROPIC_CUSTOM_HEADERS}) {
                if ($line =~ /^([^:]+):\s*(.*)$/) {
                    $parsed{$1} = $2;
                }
            }
            if (%parsed) {
                %all_custom_headers = (%all_custom_headers, %parsed);
            } else {
                log_debug('Anthropic', "Failed to parse ANTHROPIC_CUSTOM_HEADERS: $@");
            }
        }
    }
    $self->{custom_headers} = \%all_custom_headers;
    
    # Track current tool call being streamed
    $self->{_current_tool_call} = undef;
    $self->{_accumulated_json} = '';
    # Track current thinking block being streamed (signature captured here)
    $self->{_current_thinking} = undef;
    # Accumulated thinking blocks (with signature + redacted_thinking data) for round-trip
    $self->{_thinking_blocks} = [];

    return $self;
}

=head2 build_request($messages, $tools, $options)

Build an HTTP request for Anthropic's Messages API.

Arguments:
  $messages - Arrayref of messages in OpenAI format
  $tools    - Arrayref of tool definitions in OpenAI format
  $options  - Hashref with model, max_tokens, temperature, etc.

Returns: Hashref with url, method, headers, body

=cut

sub build_request {
    my ($self, $messages, $tools, $options) = @_;
    
    $options //= {};
    
    # Resolve the effective model for this request (may differ from instance default)
    my $effective_model = $options->{model} // $self->{model};

    # APIManager passes the fully qualified model ID
    # ("anthropic/claude-sonnet-5-5", "proxy_test/claude-sonnet-5-5"). The
    # first path segment is CLIO's routing prefix, not part of the model
    # ID Anthropic accepts, so drop the active provider's own prefix.
    # Only that exact prefix is removed: a proxy that genuinely names a
    # model "anthropic/..." keeps it, because its CLIO provider name is
    # something else and only that name is stripped.
    if (defined $effective_model && length $effective_model) {
        my $own_prefix = $self->{provider_name} // 'anthropic';
        (my $bare = $effective_model) =~ s{^\Q$own_prefix\E/}{};
        if ($bare ne $effective_model) {
            log_debug('Anthropic', "Stripped provider prefix from model: $effective_model -> $bare");
            $effective_model = $bare;
        }
    }
    
    my ($system_prompt, $conversation) = $self->_separate_system_prompt($messages);
    
    # Convert messages to Anthropic format
    my $anthropic_messages = $self->convert_messages($conversation);
    
    # Build request payload.
    #
    # Prompt caching: Anthropic supports automatic caching via a top-level
    # cache_control field. With automatic caching, Anthropic places the
    # breakpoint at the end of the last cacheable block and advances it
    # forward as the conversation grows. This caches the system prompt +
    # tools + conversation history (the cache-stable prefix [0..N])
    # without needing per-message cache_control markers.
    #
    # The previous per-message cache_control (on system prompt text + last
    # tool) is redundant with automatic caching and can cause unnecessary
    # cache writes. We use top-level automatic mode instead.
    #
    # See: https://docs.anthropic.com/en/docs/about-claude/prompt-caching
    my $payload = {
        model => $effective_model,
        max_tokens => $options->{max_tokens} // $self->{max_tokens},
        stream => JSON::PP::true,
        messages => $anthropic_messages,
        cache_control => { type => 'ephemeral' },
    };
    
    # Add system prompt if present. No per-message cache_control needed —
    # the top-level cache_control enables automatic breakpoint placement.
    if ($system_prompt) {
        $payload->{system} = [{
            type => 'text',
            text => $system_prompt,
        }];
    }
    
    # Add tools if present. No per-message cache_control needed —
    # automatic caching handles breakpoint placement on the last tool.
    if ($tools && @$tools) {
        my @converted_tools = map { $self->convert_tool($_) } @$tools;
        if (@converted_tools) {
            $payload->{tools} = \@converted_tools;
        }
        # Default to auto tool choice
        $payload->{tool_choice} = { type => 'auto' };
    }
    
    # Optional sampling parameters.
    #
    # Two independent gates apply:
    #   1. API version 2026-10-21 rejects temperature/top_p/top_k outright,
    #      even at their default values (migration guide, "Sampling
    #      parameters are removed").
    #   2. Claude 4.7 and later accept only defaults regardless of version.
    # Sending either produces a 400. Both are dropped here rather than at
    # the caller so every code path through this provider is covered.
    my $sampling_allowed = $self->_sampling_params_allowed($effective_model);
    if (!$sampling_allowed && (defined $options->{temperature} || defined $options->{top_p} || defined $options->{top_k})) {
        log_debug('Anthropic', "Dropping temperature/top_p/top_k for $effective_model "
            . "(version=" . $self->_api_version . ", sampling=" . ($sampling_allowed ? 'allowed' : 'model-or-version-defaults-only') . ")");
    }
    elsif ($sampling_allowed) {
        if (defined $options->{temperature}) {
            $payload->{temperature} = $options->{temperature};
        }

        if (defined $options->{top_p}) {
            $payload->{top_p} = $options->{top_p};
        }

        if (defined $options->{top_k}) {
            $payload->{top_k} = $options->{top_k};
        }
    }

    # The Messages API has no min_p / presence_penalty / repetition_penalty.
    # Drop them here rather than letting them produce a 400.
    for my $unsupported (qw(min_p presence_penalty repetition_penalty)) {
        log_debug('Anthropic', "Ignoring $unsupported: Anthropic Messages API has no such parameter")
            if defined $options->{$unsupported};
    }
    
    # Extended thinking support.
    # $options->{thinking} is a hashref built by APIManager describing what thinking
    # configuration the caller wants. Shape:
    #   { enabled => 1, effort => 'low|medium|high', budget_tokens => N, mode => 'enabled|adaptive' }
    # When APIManager passes thinking => { enabled => 0 }, thinking is fully disabled.
# When no thinking option is passed, thinking defaults to disabled. The caller
# (APIManager._send_native_streaming) owns the decision and always passes an
# explicit thinking config when it wants thinking enabled.
    my $thinking = $options->{thinking};
    my $model = $effective_model;
    my $thinking_enabled = 0;

    if ($thinking && ref($thinking) eq 'HASH') {
        # Caller provided explicit thinking config
        if ($thinking->{enabled}) {
            # Fill in defaults for partial configs
            $thinking = $self->_default_thinking_config($model, $thinking);
            $thinking_enabled = 1;
        }
        # else: enabled => 0, thinking is fully disabled
    }
    else {
        # No thinking option passed - default to disabled. The caller should
        # always pass an explicit thinking config when it wants thinking enabled.
        $thinking = { enabled => 0 };
        $thinking_enabled = 0;
    }

    # Apply thinking to payload when enabled
    if ($thinking_enabled && $thinking->{mode}) {
        if ($thinking->{mode} eq 'enabled') {
            # Anthropic requires max_tokens > budget_tokens. Ensure the output
            # budget covers both thinking and response tokens.
            my $budget = $thinking->{budget_tokens};
            my $min_max_tokens = $budget + 4096;  # 4096 minimum response budget
            if ($payload->{max_tokens} <= $budget) {
                log_debug('Anthropic', "Adjusting max_tokens from $payload->{max_tokens} to $min_max_tokens (budget_tokens=$budget + 4096 response)");
                $payload->{max_tokens} = $min_max_tokens;
            }
            $payload->{thinking} = {
                type => 'enabled',
                budget_tokens => $budget,
            };
        }
        elsif ($thinking->{mode} eq 'adaptive') {
            # Adaptive thinking: type goes in the thinking block, effort
            # goes in output_config (TOP-LEVEL field, not inside thinking).
            # Per Anthropic docs:
            #   thinking: { type: "adaptive", display: "summarized" }
            #   output_config: { effort: "low"|"medium"|"high"|"xhigh"|"max" }
            # Sending effort inside the thinking block is silently ignored
            # by the API and produces no behavior change.
            $payload->{thinking} = {
                type   => 'adaptive',
                # display='summarized' makes thinking text visible to CLIO.
                # 'omitted' is the default on Fable 5 / Mythos 5 / Sonnet 5 /
                # Opus 4.8 / Opus 4.7 (returns empty thinking field). We set
                # 'summarized' explicitly so thinking text is available across
                # all adaptive-capable models. No extra cost - charged for
                # original thinking tokens, not the summary.
                display => 'summarized',
            };
            if ($thinking->{effort} && $thinking->{effort} ne 'medium') {
                # Accepted values: low|medium|high|xhigh|max.
                # 'medium' is the default and may be omitted. Other values
                # are forwarded verbatim so future effort levels reach
                # the API without a CLIO update.
                # Clamp to the model's documented ceiling: xhigh is rejected
                # by 4.6 (max is its top level) and no effort parameter
                # exists before 4.6.
                my $effort = $self->_clamp_effort($model, $thinking->{effort});
                $payload->{output_config}{effort} = $effort if defined $effort;
            }
        }
    }

    # When thinking is enabled on API versions that still accept sampling
    # parameters, Anthropic requires temperature=1 and forbids top_k. top_p
    # is allowed but only in the range [0.95, 1]. Remove incompatible
    # sampling parameters to avoid 400 errors.
    #
    # Under 2026-10-21 the parameters are rejected no matter what value they
    # carry, so injecting temperature=1 would itself be the 400. The gate
    # below covers both.
    if ($payload->{thinking} && $self->_sampling_params_allowed($effective_model)) {
        $payload->{temperature} = 1;
        delete $payload->{top_k};
        if (exists $payload->{top_p} && $payload->{top_p} < 0.95) {
            $payload->{top_p} = 0.95;
        }
    }

    $self->debug("Built Anthropic request with " . scalar(@$anthropic_messages) . " messages");

    # Build headers before reading _credential_error: get_headers() is what
    # sets it. Hash-element evaluation order is unspecified, so doing both
    # inside one literal can read the flag from the previous request.
    my $headers = $self->get_headers($effective_model);

    my $request = {
        url     => $self->{api_base},
        method  => 'POST',
        headers => $headers,
        body    => encode_json($payload),
    };

    # Set when credential resolution failed (for example a WIF token
    # exchange error). Callers should surface this instead of sending an
    # unauthenticated request and reporting an opaque 401.
    $request->{credential_error} = $self->{_credential_error}
        if $self->{_credential_error};

    return $request;
}

=head2 get_headers($model)

Get HTTP headers for Anthropic API requests.

Arguments:
  $model - Optional model name override. When provided, used to determine
           whether the interleaved-thinking beta header is needed. Falls
           back to the instance default model.

Returns: Hashref of HTTP headers

=cut

sub get_headers {
    my ($self, $model) = @_;
    
    $model //= $self->{model};

    # Reset the credential error from any previous attempt; it is only
    # meaningful for the request being built now.
    $self->{_credential_error} = undef;

    my %headers = (
        'Content-Type' => 'application/json',
        'anthropic-version' => $self->_api_version,
        'Accept' => 'text/event-stream',
    );

    # Credential header: x-api-key for static keys (compatible with
    # Anthropic proxies and Azure AI Foundry), Authorization: Bearer for
    # OAuth/WIF tokens. Exactly one of the two is ever sent.
    my $auth = $self->{auth};
    if ($auth) {
        # WIF token exchange dies with the HTTP status and body on failure.
        # Catch it here so a credential problem surfaces as a clear message
        # instead of an exception thrown from inside header construction.
        my $cred = eval { $auth->resolve($self->{provider_name}) };
        if ($@) {
            my $err = $@;
            $err =~ s/\s+$//;
            log_warning('Anthropic', "Credential resolution failed: $err");
            $self->{_credential_error} = $err;
        }
        if ($cred) {
            $headers{ $cred->{header} } = $cred->{value};
        }
        else {
            # No credential configured. Leave the header out rather than
            # sending `x-api-key => undef`, which serializes as an empty
            # string and turns into an opaque 401.
            log_debug('Anthropic', 'No Anthropic credential resolved (no env token, key, provider key, or WIF configuration)');
        }
    }
    elsif (defined $self->{api_key} && length $self->{api_key}) {
        # Fallback for callers that construct the provider without the
        # auth helper (tests, direct use of the module).
        $headers{'x-api-key'} = $self->{api_key};
    }

    # Merge custom headers (for proxy endpoints, etc.)
    if ($self->{custom_headers} && keys %{$self->{custom_headers}}) {
        for my $key (keys %{$self->{custom_headers}}) {
            $headers{$key} = $self->{custom_headers}{$key};
        }
    }

    # A proxy's custom headers can carry the credential itself. When they
    # do, send only that form - both auth headers on one request is a 400
    # on the first-party API and undefined behavior on proxies.
    my %custom = map { lc($_) => 1 } keys %{$self->{custom_headers} || {}};
    delete $headers{'x-api-key'}    if $custom{authorization};
    delete $headers{'Authorization'} if $custom{'x-api-key'};

    # Interleaved thinking beta header. Required for Sonnet 4.5 / Opus 4.5 / Opus 4.1
    # (and earlier) to use thinking blocks before tool calls and to round-trip the
    # signature on subsequent turns. 4.6+ models support this without the beta header.
    if ($self->_needs_interleaved_thinking_beta($model)) {
        my $betas = $headers{'anthropic-beta'};
        my @beta_list = $betas ? split(/\s*,\s*/, $betas) : ();
        push @beta_list, 'interleaved-thinking-2025-05-14' unless grep { $_ eq 'interleaved-thinking-2025-05-14' } @beta_list;
        $headers{'anthropic-beta'} = join(',', @beta_list);
    }

    return \%headers;
}

=head2 get_thinking_blocks()

Return the arrayref of thinking blocks (with signature) accumulated during the
current streaming response. Caller should clear them via clear_thinking_blocks
after persisting to the assistant message.

Returns: Arrayref of thinking blocks; each is either:
  { type => 'thinking', signature => '...' }  (text captured via on_thinking)
  { type => 'redacted_thinking', data => '...' }

=cut

sub get_thinking_blocks {
    my ($self) = @_;
    return $self->{_thinking_blocks} || [];
}

sub clear_thinking_blocks {
    my ($self) = @_;
    $self->{_thinking_blocks} = [];
    $self->{_current_thinking} = undef;
    $self->{_final_usage} = undef;
}

=head2 get_final_usage()

Return the final usage data captured from message_delta event, if any.
This is used when message_delta contains both stop_reason and usage,
where only the stop event can be returned from parse_stream_event.

Returns: Hashref with output_tokens, or undef if not available.

=cut

sub get_final_usage {
    my ($self) = @_;
    return $self->{_final_usage};
}

=head2 parse_stream_event($line)

Parse a single line from Anthropic's streaming response.

Anthropic uses Server-Sent Events (SSE) format:
  event: message_start
  data: {"type":"message_start",...}
  
  event: content_block_delta
  data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello"}}

Arguments:
  $line - Raw line from the HTTP stream

Returns: Hashref with event data, or undef for ignorable lines

=cut

sub parse_stream_event {
    my ($self, $line) = @_;
    
    # Skip empty lines
    return undef if !defined $line || $line eq '' || $line =~ /^\s*$/;
    
    # Skip event type lines (we parse from data lines)
    return undef if $line =~ /^event:/;
    
    # Extract data from "data: {...}" lines
    return undef unless $line =~ s/^data:\s*//;
    
    # Skip [DONE] marker
    return { type => 'done' } if $line eq '[DONE]';
    
    # Parse JSON
    my $data;
    eval {
        utf8::encode($line) if utf8::is_utf8($line);
        $data = decode_json($line);
    };
    if ($@) {
        $self->debug("Failed to parse JSON: $@ - Line: $line");
        return undef;
    }
    
    my $event_type = $data->{type} // '';
    
    # Handle different event types
    if ($event_type eq 'message_start') {
        # Extract usage from message_start. Anthropic's ITPM bucket counts
        # (input_tokens + cache_creation_input_tokens); cache reads do NOT
        # count. Expose cache_creation_input_tokens so APIManager can
        # include it in the per-model ITPM sliding window. Without this,
        # the first request of a session (or any request after cache TTL
        # expiry) under-counts its real ITPM consumption by the size of
        # the cached prefix (system prompt + tools, often 30-80K tokens).
        my $usage = $data->{message}{usage};
        if ($usage) {
            return {
                type => 'usage',
                input_tokens                => $usage->{input_tokens} // 0,
                output_tokens               => $usage->{output_tokens} // 0,
                cache_creation_input_tokens => $usage->{cache_creation_input_tokens} // 0,
            };
        }
        return undef;
    }
    elsif ($event_type eq 'content_block_start') {
        my $block = $data->{content_block};
        my $block_type = $block->{type} // '';
        
        if ($block_type eq 'text') {
            # Text block starting - no action needed
            return undef;
        }
        elsif ($block_type eq 'tool_use') {
            # Tool call starting
            $self->{_current_tool_call} = {
                id => $block->{id},
                name => $block->{name},
            };
            $self->{_accumulated_json} = '';
            return {
                type => 'tool_start',
                id => $block->{id},
                name => $block->{name},
            };
        }
        elsif ($block_type eq 'thinking') {
            # Extended thinking block starting. Anthropic may include a 'signature'
            # on the initial content_block_start; if so, capture it for round-trip
            # (the model requires the signature on the previous turn's thinking block
            # when interleaved thinking is enabled).
            # Initialize text => '' so the thinking_delta handler can accumulate into
            # it; without this the text was computed for display but never persisted
            # into _thinking_blocks, and on providers/modes that require the prior
            # turn's thinking text to round-trip with the model, the text was
            # silently lost after being shown once.
            $self->{_current_thinking} = {
                type => 'thinking',
                signature => $block->{signature},
                text      => '',
            };
            log_debug('Anthropic', 'thinking block start (signature=' . ($block->{signature} ? 'yes' : 'no') . ')');
            return {
                type => 'thinking_start',
                content => '',
            };
        }
        elsif ($block_type eq 'redacted_thinking') {
            # Anthropic may redact thinking blocks (when safety filtering trips).
            # The encrypted 'data' blob must be passed back verbatim on subsequent
            # turns, or the API rejects the request.
            my $rb = {
                type => 'redacted_thinking',
                data => $block->{data} // '',
            };
            push @{$self->{_thinking_blocks}}, $rb;
            $self->{_current_thinking} = undef;
            return {
                type => 'thinking_redacted',
                data => $rb->{data},
            };
        }
    }
    elsif ($event_type eq 'content_block_delta') {
        my $delta = $data->{delta};
        my $delta_type = $delta->{type} // '';

        if ($delta_type eq 'text_delta') {
            return {
                type => 'text',
                content => $delta->{text} // '',
            };
        }
        elsif ($delta_type eq 'input_json_delta') {
            # Accumulate partial JSON for tool arguments
            $self->{_accumulated_json} .= $delta->{partial_json} // '';
            return {
                type => 'tool_args',
                content => $delta->{partial_json} // '',
            };
        }
        elsif ($delta_type eq 'thinking_delta') {
            # Extended thinking content. The Anthropic native API uses
            # delta.thinking, but some proxies/variants emit delta.text
            # or delta.reasoning_content for the same event. Check all
            # three so we render thinking content from compatible proxies
            # that diverge from the upstream field name.
            my $thinking_text = $delta->{thinking} // $delta->{text} // $delta->{reasoning_content} // '';
            # Accumulate the text into the current thinking block so it
            # round-trips with the model on the next turn. Without this
            # the text was shown once and then silently dropped.
            if (length $thinking_text) {
                $self->{_current_thinking}{text} .= $thinking_text
                    if $self->{_current_thinking};
            }
            return {
                type => 'thinking',
                content => $thinking_text,
            };
        }
        elsif ($delta_type eq 'signature_delta') {
            # Anthropic streams the signature as a separate delta after the thinking
            # content. Capture it so we can round-trip it.
            $self->{_current_thinking}{signature} = $delta->{signature}
                if $self->{_current_thinking};
            return undef;  # internal bookkeeping only
        }
    }
    elsif ($event_type eq 'content_block_stop') {
        # If we just finished a thinking block, persist it for round-trip.
        if ($self->{_current_thinking} && $self->{_current_thinking}{type} eq 'thinking') {
            log_debug('Anthropic', 'thinking block stop (text_len=' . length($self->{_current_thinking}{text} // '') . ', signature=' . ($self->{_current_thinking}{signature} ? 'yes' : 'no') . ')');
            push @{$self->{_thinking_blocks}}, $self->{_current_thinking};
            $self->{_current_thinking} = undef;
            return {
                type => 'thinking_end',
            };
        }

        # Check if we were accumulating a tool call
        if ($self->{_current_tool_call}) {
            my $tool_call = $self->{_current_tool_call};
            $self->{_current_tool_call} = undef;
            
            # Parse accumulated arguments
            my $arguments = {};
            if ($self->{_accumulated_json}) {
                eval {
                    my $json_str = $self->{_accumulated_json};
                    utf8::encode($json_str) if utf8::is_utf8($json_str);
                    $arguments = decode_json($json_str);
                };
                if ($@) {
                    log_debug('Anthropic', "Failed to parse tool arguments: $@");
                }
            }
            $self->{_accumulated_json} = '';
            
            return {
                type => 'tool_end',
                id => $tool_call->{id},
                name => $tool_call->{name},
                arguments => $arguments,
            };
        }
        return undef;
    }
    elsif ($event_type eq 'message_delta') {
        # May contain stop reason and final usage
        my $delta = $data->{delta};
        my $usage = $data->{usage};
        
        # If both stop_reason and usage are present, we can only return one event
        # per parse_stream_event call. Prioritize stop_reason (critical for stream
        # termination) but store usage for later retrieval via get_final_usage().
        if ($delta && $delta->{stop_reason}) {
            # Store usage if present for later retrieval
            $self->{_final_usage} = $usage if $usage;
            my $stop_event = {
                type => 'stop',
                stop_reason => $self->_map_stop_reason($delta->{stop_reason}),
            };
            # stop_details carries the refusal category, the model that
            # should be tried instead, and the server-tool reason. Pass it
            # through so the caller can explain a refusal instead of
            # presenting an empty turn. The field sits inside `delta` on
            # current streams; top-level is accepted too so a shape change
            # does not silently drop it.
            my $details = $delta->{stop_details};
            $details = $data->{stop_details}
                if !$details && $data->{stop_details} && ref($data->{stop_details}) eq 'HASH';
            if ($details && ref($details) eq 'HASH') {
                $stop_event->{stop_details} = $details;
            }
            return $stop_event;
        }
        
        if ($usage) {
            return {
                type => 'usage',
                output_tokens => $usage->{output_tokens} // 0,
            };
        }
        
        return undef;
    }
    elsif ($event_type eq 'message_stop') {
        return { type => 'done' };
    }
    elsif ($event_type eq 'error') {
        return {
            type => 'error',
            message => $data->{error}{message} // 'Unknown Anthropic API error',
        };
    }
    
    # Unknown event type - ignore
    return undef;
}

=head2 convert_messages($messages)

Convert OpenAI-format messages to Anthropic format.

Anthropic format differences:
- No 'system' role (handled as top-level 'system' field)
- 'assistant' role stays the same
- Tool results are 'tool_result' content blocks in 'user' messages
- Tool calls are 'tool_use' content blocks in 'assistant' messages
- Consecutive same-role messages must be merged

Arguments:
  $messages - Arrayref of messages in OpenAI format

Returns: Arrayref of messages in Anthropic format

=cut

sub convert_messages {
    my ($self, $messages) = @_;
    
    my @anthropic_messages;
    my $last_role = '';
    
    for my $msg (@$messages) {
        my $role = $msg->{role};
        
        # Skip system messages (handled separately as top-level field)
        next if $role eq 'system';
        
        my $converted;
        if ($role eq 'user') {
            $converted = $self->_convert_user_message($msg);
        }
        elsif ($role eq 'assistant') {
            $converted = $self->_convert_assistant_message($msg);
        }
        elsif ($role eq 'tool') {
            $converted = $self->_convert_tool_result_message($msg);
        }
        else {
            next;
        }
        
        # Anthropic requires alternating user/assistant roles.
        # If we get two consecutive same-role messages, merge their content.
        if ($converted->{role} eq $last_role && @anthropic_messages) {
            my $prev = $anthropic_messages[-1];
            # Merge content arrays
            my $prev_content = ref($prev->{content}) eq 'ARRAY'
                ? $prev->{content} : [{ type => 'text', text => $prev->{content} }];
            my $new_content = ref($converted->{content}) eq 'ARRAY'
                ? $converted->{content} : [{ type => 'text', text => $converted->{content} }];
            $prev->{content} = [@$prev_content, @$new_content];
        }
        else {
            push @anthropic_messages, $converted;
        }
        
        $last_role = $converted->{role};
    }
    
    return \@anthropic_messages;
}

=head2 convert_tool($tool)

Convert an OpenAI-format tool definition to Anthropic format.

OpenAI format:
  { type => 'function', function => { name, description, parameters } }

Anthropic format:
  { name, description, input_schema }

=cut

sub convert_tool {
    my ($self, $tool) = @_;
    
    my $function = $tool->{function};
    
    return {
        name => $function->{name},
        description => $function->{description} // '',
        input_schema => $function->{parameters} // { type => 'object', properties => {} },
    };
}

=head2 convert_tool_result($tool_call_id, $result, $is_error)

Convert a tool result to Anthropic format.

In Anthropic's format, tool results are content blocks within a user message:
  { role => 'user', content => [{ type => 'tool_result', tool_use_id => '...', content => '...' }] }

Arguments:
  $tool_call_id - ID of the tool call being responded to
  $result       - Result content (string or structured)
  $is_error     - Boolean, whether this is an error result

Returns: Hashref in Anthropic message format

=cut

sub convert_tool_result {
    my ($self, $tool_call_id, $result, $is_error) = @_;
    
    my $content = ref($result) ? encode_json($result) : ($result // '');
    
    my $tool_result = {
        type => 'tool_result',
        tool_use_id => $tool_call_id,
        content => $content,
    };
    
    if ($is_error) {
        $tool_result->{is_error} = JSON::PP::true;
    }
    
    return {
        role => 'user',
        content => [$tool_result],
    };
}

#
# Private helper methods
#

sub _convert_user_message {
    my ($self, $msg) = @_;
    
    my $content = $msg->{content};
    
    # Simple string content
    if (!ref($content)) {
        return {
            role => 'user',
            content => $content,
        };
    }
    
    # Array of content parts (for images, tool results, etc.)
    if (ref($content) eq 'ARRAY') {
        my @parts;
        for my $part (@$content) {
            if ($part->{type} eq 'text') {
                push @parts, { type => 'text', text => $part->{text} };
            }
            elsif ($part->{type} eq 'image_url') {
                # Convert image URL to Anthropic format
                my $url = $part->{image_url}{url};
                if ($url =~ m{^data:([^;]+);base64,(.+)$}) {
                    push @parts, {
                        type => 'image',
                        source => {
                            type => 'base64',
                            media_type => $1,
                            data => $2,
                        },
                    };
                }
                elsif ($url =~ m{^https?://}) {
                    # Anthropic supports URL images
                    push @parts, {
                        type => 'image',
                        source => {
                            type => 'url',
                            url => $url,
                        },
                    };
                }
            }
            elsif ($part->{type} eq 'tool_result') {
                # Already in Anthropic format
                push @parts, $part;
            }
        }
        return {
            role => 'user',
            content => \@parts,
        };
    }
    
    # Default: wrap as text
    return {
        role => 'user',
        content => $content,
    };
}

sub _convert_assistant_message {
    my ($self, $msg) = @_;

    my @content;

    # Anthropic requires thinking blocks to come FIRST in the content array,
    # in the order they were emitted, with their original signatures preserved.
    # Without the signature the API rejects the request on subsequent turns
    # (when extended thinking + tool use is enabled).
    if ($msg->{reasoning_blocks} && ref($msg->{reasoning_blocks}) eq 'ARRAY') {
        for my $block (@{$msg->{reasoning_blocks}}) {
            next unless ref($block) eq 'HASH';
            if (($block->{type} // '') eq 'redacted_thinking') {
                push @content, {
                    type => 'redacted_thinking',
                    data => $block->{data} // '',
                };
            }
            elsif (($block->{type} // '') eq 'thinking') {
                # Thinking blocks need both the text AND the signature.
                # Text comes from reasoning_content (set by WorkflowOrchestrator)
                # or from the block's own text field.
                my $thinking_text = $block->{text} // $msg->{reasoning_content} // '';
                push @content, {
                    type => 'thinking',
                    thinking => $thinking_text,
                    signature => $block->{signature} // '',
                };
            }
        }
    }
    elsif ($msg->{reasoning_content} && $msg->{reasoning_signature}) {
        # Legacy single-block round-trip (no reasoning_blocks array).
        push @content, {
            type => 'thinking',
            thinking => $msg->{reasoning_content},
            signature => $msg->{reasoning_signature},
        };
    }

    # Add text content. defined+length: a message whose text is exactly "0"
    # must still be sent ("0" is false in Perl).
    if (defined $msg->{content} && length $msg->{content}) {
        push @content, {
            type => 'text',
            text => $msg->{content},
        };
    }

    # Add tool calls (convert from OpenAI to Anthropic format)
    if ($msg->{tool_calls}) {
        for my $tool_call (@{$msg->{tool_calls}}) {
            my $arguments = $tool_call->{function}{arguments};
            # Parse if string
            if (!ref($arguments)) {
                eval {
                    utf8::encode($arguments) if utf8::is_utf8($arguments);
                    $arguments = decode_json($arguments);
                };
                $arguments = {} if $@;
            }

            push @content, {
                type => 'tool_use',
                id => $tool_call->{id},
                name => $tool_call->{function}{name},
                input => $arguments,
            };
        }
    }

    # Anthropic requires content to be an array when tool_use is present,
    # but can be a simple string for text-only responses
    if (@content == 1 && $content[0]{type} eq 'text') {
        return {
            role => 'assistant',
            content => $content[0]{text},
        };
    }

    return {
        role => 'assistant',
        content => \@content,
    };
}

sub _convert_tool_result_message {
    my ($self, $msg) = @_;
    
    # OpenAI format: { role => 'tool', tool_call_id => '...', content => '...' }
    # Anthropic format: { role => 'user', content => [{ type => 'tool_result', ... }] }
    
    my $content = $msg->{content};
    # Ensure content is a string for Anthropic
    if (ref($content)) {
        $content = encode_json($content);
    }
    
    return {
        role => 'user',
        content => [{
            type => 'tool_result',
            tool_use_id => $msg->{tool_call_id},
            content => $content // '',
        }],
    };
}

sub _map_stop_reason {
    my ($self, $anthropic_reason) = @_;

    my %reason_map = (
        'end_turn' => 'stop',
        'stop_sequence' => 'stop',
        'tool_use' => 'tool_calls',
        'max_tokens' => 'length',
        # The response filled the model's context window. Truncated exactly
        # like max_tokens, so it takes the same continuation path instead of
        # looking like a clean turn end.
        'model_context_window_exceeded' => 'length',
        # A server-tool loop hit its iteration limit. Sending the assistant
        # content back resumes it, which the orchestrator does on a
        # 'pause_turn' with no tool calls.
        'pause_turn' => 'pause_turn',
        # Safety classifiers declined the request. Distinct from truncation:
        # retrying the same prompt rarely helps, and a fallback model can.
        'refusal' => 'refusal',
    );

    return 'stop' unless defined $anthropic_reason && length $anthropic_reason;
    return $reason_map{$anthropic_reason} if exists $reason_map{$anthropic_reason};

    # Unknown reasons used to collapse to 'stop', which reported truncation
    # and refusals as clean completions. Preserve the raw value so callers
    # can see what actually happened.
    return $anthropic_reason;
}

=head2 _supports_adaptive_thinking($model)

Returns true if the given Anthropic model supports the adaptive thinking
mode (4.6+ family). Adaptive drops the budget_tokens field and lets the
model decide based on the effort hint.

=cut

sub _supports_adaptive_thinking {
    my ($self, $model) = @_;
    return 0 unless defined $model && length $model;
    # Delegate to MCM._anthropic_model_reasoning_mode so build-time and
    # MCM-time heuristics share a single source of truth. MCM is
    # loaded lazily because Anthropic.pm is used by APIManager which
    # also uses MCM - the module is almost always loaded by the time
    # build_request runs.
    my $mcm;
    eval {
        require CLIO::Core::ModelCapabilitiesManager;
        $mcm = CLIO::Core::ModelCapabilitiesManager->new();
    };
    if ($mcm && !$@) {
        my $mode = $mcm->_anthropic_model_reasoning_mode($model);
        return 0 unless defined $mode;
        return $mode eq 'adaptive' ? 1 : 0;
    }

    # Fallback regex (kept in sync with MCM._anthropic_model_reasoning_mode).
    # Used only when MCM cannot be loaded - the lazy require above
    # normally succeeds.
    return 1 if $model =~ /-(?:opus|sonnet|haiku|fable|mythos)-(?:4-(?!\d{8})(?:[6-9](?:-|$|\b)|\d{2,3}(?:-|$|\b))|5(?:-|$|\b))/i;
    return 1 if $model =~ /^claude-mythos/i;
    return 0;
}

=head2 _api_version()

The anthropic-version header value this provider sends. Resolution order:

  1. An explicit anthropic-version custom header (ANTHROPIC_CUSTOM_HEADERS
     or provider config headers), because that header wins in the final
     request when headers are merged.
  2. CLIO::Core::AnthropicAuth's choice - 2026-10-21 for the first-party
     API, 2023-06-01 for custom base URLs and proxies.
  3. The current API version.

Centralizing the lookup keeps the request-shaping gates (sampling
parameters, thinking) in agreement with the header actually sent.

=cut

sub _api_version {
    my ($self) = @_;

    my $custom = $self->{custom_headers} || {};
    for my $key (keys %$custom) {
        next unless lc($key) eq 'anthropic-version';
        my $value = $custom->{$key};
        return $value if defined $value && length $value;
    }

    if ($self->{auth}) {
        my $version = eval { $self->{auth}->api_version };
        return $version if defined $version && length $version;
    }

    return CLIO::Core::AnthropicAuth::VERSION_CURRENT();
}

=head2 _api_version_at_least($version)

Compare the version this provider sends against a YYYY-MM-DD version.
Returns true when the effective version is the same or newer.

=cut

sub _api_version_at_least {
    my ($self, $version) = @_;
    my $effective = $self->_api_version // '';
    return 0 unless $effective =~ /^\d{4}-\d{2}-\d{2}$/ && $version =~ /^\d{4}-\d{2}-\d{2}$/;
    (my $a = $effective) =~ s/-//g;
    (my $b = $version)   =~ s/-//g;
    return $a >= $b ? 1 : 0;
}

=head2 _sampling_params_allowed($model)

Whether temperature/top_p/top_k may be sent for this model on this
endpoint. Two independent gates apply:

  - API version 2026-10-21 rejects all three parameters, even at their
    defaults (migration guide, "Sampling parameters are removed").
  - Claude 4.7 and later accept only their defaults on any API version.

Returns 1 when the parameters are safe to send, 0 when they must be
dropped. Unknown models on a legacy endpoint return 1 - the parameter is
user-requested and the proxy has not declared a restriction.

=cut

sub _sampling_params_allowed {
    my ($self, $model) = @_;

    return 0 if $self->_api_version_at_least('2026-10-21');

    my $mcm = $self->_mcm;
    if ($mcm) {
        my $supported = $mcm->anthropic_supports_sampling_params($model);
        return 0 if defined $supported && !$supported;
    }

    return 1;
}

=head2 _clamp_effort($model, $effort)

Clamp an output_config.effort level to what the model documents. Returns
undef when the model predates the effort parameter, so the caller omits
output_config entirely instead of sending an argument the API ignores or
rejects.

=cut

sub _clamp_effort {
    my ($self, $model, $effort) = @_;
    return undef unless defined $effort && length $effort;

    my $mcm = $self->_mcm;
    return $effort unless $mcm;

    my $clamped = $mcm->anthropic_clamp_effort($model, $effort);
    return $clamped;
}

=head2 _mcm (Internal)

Lazily load ModelCapabilitiesManager. Every capability question here is
answered by the same table the rest of CLIO uses, so the provider and the
token-budget code cannot drift apart.

Returns: the MCM instance, or undef when the module cannot be loaded.

=cut

sub _mcm {
    my ($self) = @_;
    return $self->{_mcm} if $self->{_mcm};

    my $mcm;
    eval {
        require CLIO::Core::ModelCapabilitiesManager;
        $mcm = CLIO::Core::ModelCapabilitiesManager->new();
    };
    if ($mcm && !$@) {
        $self->{_mcm} = $mcm;
        return $mcm;
    }
    return undef;
}

=head2 _needs_interleaved_thinking_beta($model)

Anthropic's interleaved-thinking beta header is required for Sonnet 4.5,
Opus 4.5, and Opus 4.1 to use extended thinking across tool calls. Models
released after 4.5 accept the parameter natively without the header; for
those models this returns false.

=cut

sub _needs_interleaved_thinking_beta {
    my ($self, $model) = @_;
    return 0 unless defined $model && length $model;
    # 4.6+ family doesn't need the beta header.
    return 0 if $self->_supports_adaptive_thinking($model);
    # 4.5 and earlier (including 4.0, 4.1, 3.x) need it.
    return 1 if $model =~ /-(?:opus|sonnet|haiku)-4-[0-5]$/i;
    return 1 if $model =~ /-(?:opus|sonnet|haiku)-4-\d+-\d{8}$/i;  # dated 4.x
    return 1 if $model =~ /^claude-(?:opus|sonnet|haiku)-3/i;       # 3.x family
    # Unknown - default to requiring the beta header (safer).
    return 1;
}

=head2 _max_thinking_budget_for_model($model)

Returns the maximum thinking budget in tokens for the given model. For
4.6+ (adaptive) this is informational only - the API no longer uses it.

Anthropic spec:
  - 4.5 family (Sonnet/Opus/Haiku): 32k for Sonnet/Opus, 8k for Haiku 4.5
  - 4.0/4.1: 32k
  - 3.7 Sonnet: 64k
  - 3.x (older): 32k recommended

=cut

sub _max_thinking_budget_for_model {
    my ($self, $model) = @_;
    return 32000 unless defined $model && length $model;
    return 8000 if $model =~ /-haiku-4-5$/i;
    return 64000 if $model =~ /-3-7-sonnet/i;
    return 32000;
}

=head2 _default_thinking_config($model, $opts)

Build a default thinking config hashref for the given model and effort.

Inputs:
  $model - Anthropic model name
  $opts  - optional hashref with { enabled => 1, effort => 'low|medium|high' }

Returns a hashref with:
  enabled       - 1/0
  mode          - 'enabled' or 'adaptive' (or undef if disabled)
  effort        - 'low'|'medium'|'high'|'xhigh'|'max' (for adaptive) or for budget sizing
  budget_tokens - integer for 'enabled' mode (clamped to model max)

When called without $opts, returns the default config (enabled, medium effort).

=cut

sub _default_thinking_config {
    my ($self, $model, $opts) = @_;
    $opts //= {};

    my $enabled = exists $opts->{enabled} ? $opts->{enabled} : 1;
    return { enabled => 0 } unless $enabled;

    my $effort = $opts->{effort} // 'medium';
    # Accept any Anthropic-defined effort level. Known values today:
    #   low|medium|high - all adaptive-capable models
    #   xhigh           - Fable 5, Mythos 5, Opus 4.8, Opus 4.7, Sonnet 5
    #   max             - all adaptive-capable models (no depth limit)
    # Future levels (xhighest, etc.) pass through verbatim. Unknown
    # values fall back to 'medium' to avoid sending malformed payloads
    # to the API.
    $effort = 'medium' unless $effort =~ /^(?:low|medium|high|xhigh|max)$/;

    my $max = $self->_max_thinking_budget_for_model($model);

    # Prefer explicit mode from thinking_opt (set by APIManager from capabilities).
    # Fall back to regex-based detection for backward compatibility.
    my $adaptive = exists $opts->{mode}
        ? ($opts->{mode} eq 'adaptive')
        : $self->_supports_adaptive_thinking($model);

    if ($adaptive) {
        return {
            enabled => 1,
            mode    => 'adaptive',
            effort  => $effort,
        };
    }

    # 'enabled' mode: budget maps from effort. Anthropic docs recommend
    # 1024 minimum, 16k+ for complex tasks. We use 4k/10k/20k for
    # low/medium/high (clamped to model max).
    # 'xhigh' maps to 32k - deeper reasoning than 'high', useful for
    # complex agent loops and long-horizon planning tasks.
    # 'max' maps to the model max budget - no soft constraint, only the
    # hard max_tokens ceiling applies. build_request() ensures
    # max_tokens > budget_tokens + 4096 (minimum response budget) as a
    # safety net.
    my %effort_to_budget = (
        low    => 4096,
        medium => 10240,
        high   => 20480,
        xhigh  => 32768,
        max    => 65536,    # highest standard budget; model max clamps if needed
    );
    my $budget = $effort_to_budget{$effort};
    $budget = $max if $budget > $max;
    $budget = 1024 if $budget < 1024;

    return {
        enabled       => 1,
        mode          => 'enabled',
        effort        => $effort,
        budget_tokens => $budget,
    };
}

1;

__END__

=head1 STREAMING PROTOCOL

Anthropic's Messages API uses Server-Sent Events (SSE) with these event types:

=over 4

=item message_start

Initial message metadata and input token count.

=item content_block_start

New content block beginning (text, tool_use, or thinking).

=item content_block_delta

Content being streamed (text_delta, input_json_delta, or thinking_delta).

=item content_block_stop

Content block complete. For tool_use blocks, accumulated JSON is parsed.

=item message_delta

Final message metadata including stop_reason and output token count.

=item message_stop

Stream complete.

=item error

Error occurred.

=back

=head1 AUTHOR

CLIO Project

=head1 LICENSE

GPL-3.0-only

=cut