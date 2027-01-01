# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::APIManager;

=encoding UTF-8

=head1 NAME

CLIO::Core::APIManager - AI provider API communication and request orchestration

=head1 DESCRIPTION

Manages communication with AI model providers (GitHub Copilot, Google, MiniMax, etc.).
Handles streaming responses, tool call extraction, retry logic with exponential
backoff, and token usage tracking. Central hub for all AI API interactions.

=head1 SYNOPSIS

    use CLIO::Core::APIManager;
    
    my $api = CLIO::Core::APIManager->new(config => $config);
    my $response = $api->send_message(\@messages, tools => \@tools);

=cut

use strict;
use warnings;
use utf8;
use CLIO::Core::Logger qw(should_log log_debug log_warning);
use CLIO::Core::ErrorContext qw(classify_error format_error);
use CLIO::Core::Defaults ();
use CLIO::Core::API::RetryPolicy ();
use CLIO::Util::ConfigPath qw(get_config_dir);
use CLIO::Providers qw(get_provider list_providers provider_from_url);
use POSIX ":sys_wait_h"; # For WNOHANG
use Time::HiRes qw(time sleep);  # High resolution time and sleep
use CLIO::Util::JSON qw(encode_json decode_json safe_decode_json safe_encode_json);
use Carp qw(croak);
use CLIO::Compat::HTTP;
BEGIN { require CLIO::Compat::HTTP; CLIO::Compat::HTTP->import(); }
use Scalar::Util qw(blessed looks_like_number);
use CLIO::Core::PerformanceMonitor;
use CLIO::Core::API::MessageValidator qw(
    validate_and_truncate
    validate_tool_message_pairs
    preflight_validate
);
use CLIO::Core::API::PayloadSanitizer qw(sanitize_payload);
use CLIO::Core::API::ResponseHandler;
use CLIO::Util::TextSanitizer qw(sanitize_text);
use CLIO::Security::SecretRedactor qw(find_known_secrets redact_known_secrets);
use CLIO::UI::Terminal qw(ui_char);
use CLIO::Core::RateLimiter;
use CLIO::Util::CABundle;
use CLIO::Util::UUID qw(uuid_v4);
use CLIO::Core::ReasoningLoopDetector;
# GitHub Copilot editor identification headers (matches vscode-copilot-chat reference)
use CLIO::Core::Defaults qw(
    COPILOT_EDITOR_VERSION
    COPILOT_PLUGIN_VERSION
    COPILOT_LS_VERSION
    COPILOT_API_VERSION
);
use CLIO::Core::Defaults qw(DEFAULT_MAX_OUTPUT_TOKENS DEFAULT_CONTEXT_WINDOW DEFAULT_LOCAL_CONTEXT_WINDOW DEFAULT_MAX_RESPONSE_TOKENS);

# Digest::SHA for cache diagnostic fingerprints (SHA-256 of stable prefix
# components). Only computed when debugging is enabled — never on hot path.
use Digest::SHA qw(sha256_hex);

# Digest::SHA is byte-oriented and dies on decoded wide characters, which
# prompt content routinely contains. encode_utf8 normalizes before hashing.
use Encode qw(encode_utf8);

# Define request states
use constant {
    REQUEST_NONE => 0,
    REQUEST_PENDING => 1,
    REQUEST_COMPLETE => 2,
    REQUEST_ERROR => 3,
};

# Default endpoints
use constant {
    DEFAULT_ENDPOINT => 'https://api.openai.com/v1',
};

# Keys CLIO attaches to a tool_call hash for its own bookkeeping. They are not
# part of any provider's schema, so they are stripped from the payload in
# _build_payload. Add a key here when adding one to a tool_call elsewhere.
our @INTERNAL_TOOL_CALL_KEYS = qw(_name_complete _emitted_name _display_name _parsed_args _dispatch_name _mangled_key);

# Sampling parameters CLIO forwards. Wire names match the OpenAI-compatible
# schema; provider-native modules map what they support (Anthropic: temperature,
# top_p, top_k; Google: temperature, topP, topK, presencePenalty).
our @SAMPLING_PARAMS = qw(
    temperature
    top_p
    top_k
    min_p
    presence_penalty
    repetition_penalty
);

# No external dependencies, only core Perl

# Create an HTTP client with proxy config from CLIO config
sub _create_http_client {
    my ($self, %opts) = @_;
    my $proxy = $self->{config} ? ($self->{config}->get('http_proxy') || '') : '';
    $opts{proxy} = $proxy if $proxy;
    $opts{connect_timeout} = $self->_http_connect_timeout() unless defined $opts{connect_timeout};
    $opts{stall_timeout}   = $self->_http_stall_timeout()   unless defined $opts{stall_timeout};
    return CLIO::Compat::HTTP->new(%opts);
}

=head2 _http_connect_timeout (Internal)

Returns how long one attempt may spend opening a socket, in seconds.

This is separate from the request ceiling on purpose. When the network is
down, the connect wait is the entire cost of an attempt: with only a
request ceiling, every retry burns the full ceiling before the backoff
even starts.

=cut

sub _http_connect_timeout {
    my ($self) = @_;
    my $cfg = $self->{config};
    return $cfg->get_http_connect_timeout()
        if $cfg && $cfg->can('get_http_connect_timeout');
    return CLIO::Core::API::RetryPolicy::DEFAULT_CONNECT_TIMEOUT();
}

=head2 _http_stall_timeout (Internal)

Returns the idle-transfer ceiling in seconds, or 0 when disabled.

0 is the default: a reasoning model can legitimately sit silent for a long
time before its first token, and cutting that off would break working
requests to catch broken ones.

=cut

sub _http_stall_timeout {
    my ($self) = @_;
    my $cfg = $self->{config};
    return $cfg->get_http_stall_timeout()
        if $cfg && $cfg->can('get_http_stall_timeout');
    return CLIO::Core::API::RetryPolicy::DEFAULT_STALL_TIMEOUT();
}

# Get or create a shared HTTP client for connection pooling
# Reuses the same client for multiple requests to enable keep-alive
sub _get_shared_http_client {
    my ($self, %opts) = @_;
    
    $opts{connect_timeout} = $self->_http_connect_timeout() unless defined $opts{connect_timeout};
    $opts{stall_timeout}   = $self->_http_stall_timeout()   unless defined $opts{stall_timeout};

    # Create a cache key based on options that affect connection behavior
    my $cache_key = join('|', 
        $opts{timeout} || 300,
        $opts{connect_timeout} // 10,
        $opts{stall_timeout} // 0,
        $opts{proxy} || '',
        $opts{agent} || '',
        $opts{ssl_opts} ? _ssl_opts_key($opts{ssl_opts}) : 'no_ssl'
    );
    
    $self->{_http_client_cache} ||= {};
    
    unless ($self->{_http_client_cache}{$cache_key}) {
        my $proxy = $self->{config} ? ($self->{config}->get('http_proxy') || '') : '';
        $opts{proxy} = $proxy if $proxy && !$opts{proxy};
        $self->{_http_client_cache}{$cache_key} = CLIO::Compat::HTTP->new(%opts);
        log_debug('APIManager', "Created new shared HTTP client (cache_key=$cache_key)");
    }
    
    return $self->{_http_client_cache}{$cache_key};
}

=head2 _provider_http_timeout (Internal)

Arguments:
  slow_api      - provider definition flag: local / CPU-bound inference
  route_timeout - provider definition flag: request routes through an extra hop
  max_tokens    - output ceiling for THIS request (optional)
  provider_name - for the debug log (optional)

Returns: integer seconds to pass to curl C<--max-time>.

The ceiling must exceed the longest legitimate response, not the average
one. A cloud provider answers or gives up quickly, so a flat 300s is right
there. Local inference has no such guarantee: a model that legitimately
emits its full 16k-token output at 17 tokens/s needs ~950s, and the old
flat 900s ceiling cut exactly that case off mid-stream while curl reported
exit 28 - which the streaming layer then misread as a provider-side drop
and retried forever. The slow tier is therefore derived from the request's
own output budget and a conservative decode-rate floor, so a full-length
response can never be mistaken for a dead connection.

=cut

sub _provider_http_timeout {
    my ($self, %opts) = @_;

    # Historical cloud ceiling. Kept: a cloud call that runs this long is
    # already lost, and the retry is cheaper than waiting.
    my $cloud_timeout = 300;

    # Route-based providers add a hop but are still expected to answer fast.
    my $route_timeout = 300;

    # Lowest decode rate treated as legitimate. 4 tokens/s is well under
    # any observed local backend (17-20 tokens/s in practice, see
    # docs/PERFORMANCE.md) and only exists to keep the ceiling finite.
    my $slow_decode_floor_tps = 4;

    # Never shrink below the previous flat ceiling: this changes where the
    # deadline lands, it does not make long local generations fail sooner.
    my $slow_min_timeout = 900;
    my $slow_max_timeout = 7200;

    my $timeout;
    if ($opts{slow_api}) {
        my $max_tokens = $opts{max_tokens};
        $timeout = $slow_min_timeout;
        if (defined $max_tokens && $max_tokens > 0) {
            my $derived = int($max_tokens / $slow_decode_floor_tps);
            $timeout = $derived if $derived > $timeout;
            $timeout = $slow_max_timeout if $timeout > $slow_max_timeout;
        }
    }
    elsif ($opts{route_timeout}) {
        $timeout = $route_timeout;
    }
    else {
        $timeout = $cloud_timeout;
    }

    log_debug('APIManager',
        "HTTP ceiling for " . ($opts{provider_name} // 'provider')
        . ": ${timeout}s (slow_api=" . ($opts{slow_api} ? 1 : 0)
        . ($opts{route_timeout} ? ", route_timeout=1" : '')
        . ", max_tokens=" . (defined $opts{max_tokens} ? $opts{max_tokens} : 'undef')
        . ")");

    return $timeout;
}

# Build a stable cache key from ssl_opts hashref. Keys are sorted so the
# key is order-independent. Used to differentiate HTTP clients configured
# with different TLS verification settings.
sub _ssl_opts_key {
    my ($opts) = @_;
    return 'ssl:empty' unless ref($opts) eq 'HASH' && keys %$opts;
    my @pairs;
    for my $k (sort keys %$opts) {
        my $v = $opts->{$k};
        $v = defined $v ? $v : '\undef';
        push @pairs, "$k=$v";
    }
    return 'ssl:' . join(',', @pairs);
}

# Check if a model supports reasoning/thinking parameters via models API
# Falls back to pattern matching if API data unavailable
sub _model_supports_reasoning {
    my ($self, $model) = @_;
    return 0 unless $model;

    # Use get_model_capabilities which applies user overrides and caches raw caps
    my $caps = $self->get_model_capabilities($model);
    if ($caps && defined $caps->{supports_reasoning}) {
        return $caps->{supports_reasoning};
    }

    # Pattern-based fallback for known reasoning models
    # MiniMax M2.x and M3 models support interleaved thinking natively
    if ($model =~ /^MiniMax-M[23]/i) {
        return 1;
    }
    # Check provider registry for reasoning support (via endpoint_config if available on self)
    # This is a last-resort fallback - prefer endpoint_config->{supports_reasoning} in callers
    if ($self->{_current_endpoint_config} && $self->{_current_endpoint_config}{supports_reasoning}) {
        return 1;
    }

    # Default: don't send reasoning params for unknown models
    return 0;
}

=head2 _get_reasoning_mode($model)

Get the reasoning mode from model capabilities.
Returns 'effort', 'enabled', 'adaptive', or undef.

=cut

sub _get_reasoning_mode {
    my ($self, $model) = @_;
    return undef unless $model;
    
    my $caps = $self->get_model_capabilities($model);
    return undef unless $caps && $caps->{supports_reasoning};
    return $caps->{reasoning_mode};
}

# Recursive sanitization of data structures before JSON encoding
# Configuration validation and display
sub validate_configuration {
    my ($class, $config) = @_;
    
    print "Current Configuration:\n";
    print "==================================\n";
    
    # Check GitHub Copilot authentication
    eval {
        require CLIO::Core::GitHubAuth;
        my $auth = CLIO::Core::GitHubAuth->new();
        if ($auth->is_authenticated()) {
            my $username = $auth->get_username() || 'unknown';
            print "[" . ui_char("check") . "] GitHub Copilot: Authenticated as $username\n";
        } else {
            print "[" . ui_char("cross_mark") . "] GitHub Copilot: Not authenticated (use /login)\n";
        }
    };
    
    # API configuration from Config object
    if ($config && $config->can('get')) {
        my $provider = $config->get('provider') || 'openai';
        my $api_base = $config->get('api_base') || '(not set)';
        my $model = $config->get('model') || '(not set)';
        my $api_key = $config->get('api_key');
        
        print "[" . ui_char("check") . "] Provider: $provider\n";
        print "[" . ui_char("check") . "] API Base: $api_base\n";
        print "[" . ui_char("check") . "] Model: $model\n";
        
        if ($api_key) {
            my $key_display = substr($api_key, 0, 8) . '...' . substr($api_key, -4);
            print "[" . ui_char("check") . "] API Key: $key_display\n";
        } else {
            print "[ ] API Key: NOT SET (required unless using GitHub auth)\n";
        }
    } else {
        print "[" . ui_char("check") . "] Config object not available\n";
    }
    
    print "\nSupported Providers:\n";
    for my $name (list_providers()) {
        my $provider = get_provider($name);
        print "  $name: $provider->{api_base}\n";
    }
    print "\n";
}

sub new {
    my ($class, %args) = @_;
    
    # Config object MUST be provided - it's the authority for all settings
    my $config = $args{config};
    unless ($config && blessed($config) && $config->can('get')) {
        croak "APIManager requires Config object (got: " . (ref($config) // 'undef') . ")";
    }
    
    # Get settings from Config (NOT from ENV vars)
    my $api_base = $config->get('api_base');
    my $model = $config->get('model');
    
    # Validate the URL format
    unless ($api_base && $api_base =~ m{^https?://}) {
        croak "Invalid API base URL from config: " . ($api_base || '(not set)') . " (must start with http:// or https://)";
    }
    
    # Print debug info
    if ($args{debug}) {
        log_debug('APIManager', "Initializing:");
        log_debug('APIManager', "api_base: $api_base");
        log_debug('APIManager', "model: $model");
    }
    
    # Initialize async request state
    my $self = {
        api_base         => $api_base,
        request_state    => REQUEST_NONE,
        response         => undef,
        error            => undef,
        start_time       => 0,
        api_key          => '',  # Will be set by _get_api_key()
        config           => $config,  # Config for dynamic model lookup
        debug            => $args{debug} // 0,
        config_dir       => get_config_dir(),
        rate_limit_until => 0,  # Rate limiting support
        session          => $args{session},  # Session for statefulMarker
        broker_client    => $args{broker_client},  # Broker client for multi-agent rate limit coordination
        performance_monitor => CLIO::Core::PerformanceMonitor->new(debug => $args{debug} // 0),
        
        # Token estimation with adaptive learning
        learned_token_ratio => 2.5,  # Start with 2.5, learn from API responses
        
        # Rate limiter for concurrent request limiting
        rate_limiter => CLIO::Core::RateLimiter->get_instance(),

        # Cache diagnostics: request sequence counter (monotonic per
        # APIManager instance, survives retries/continuations within a
        # workflow). Used by _cache_diagnostics for traceability.
        _request_seq           => 0,
        _pending_cache_diag    => undef,
        _last_system_hash      => undef,
        _last_first_nonsys_hash => undef,
        _last_nonsys_is_first   => 1,
        _last_retry_reason     => undef,

        %args,
    };
    bless $self, $class;

    # Configure RateLimiter with provider-specific model concurrency limits
    # (e.g. DeepSeek's 500 concurrent for v4-pro, 2500 for v4-flash).
    # Must run AFTER the RateLimiter singleton is created and BEFORE the
    # first request so model-specific caps are in place.
    eval {
        CLIO::Providers::configure_rate_limiter($self->{rate_limiter});
    };
    if ($@) {
        log_debug('APIManager', "configure_rate_limiter failed: $@");
    }

    # Initialize response handler for rate limiting, error handling, quota tracking
    $self->{response_handler} = CLIO::Core::API::ResponseHandler->new(
        session       => $args{session},
        broker_client => $args{broker_client},
        debug         => $args{debug} // 0,
    );
    # Give ResponseHandler a reference back to us for throttle learning
    # triggers (e.g. OpenAI "Slow Down" 503 -> report_rate_limit_for_model).
    $self->{response_handler}->set_apimanager($self);
    
    # Initialize API key (check GitHub auth first, then config).
    # Ignore session-only overrides here: this field is the configured
    # provider's credential, and request paths consult _effective_api_key()
    # for the session override. Baking an override in would leave the field
    # pointing at the wrong provider after the override is cleared.
    $self->{api_key} = $self->_get_api_key({ ignore_session => 1 });
    
    # Sync initial token ratio to the global TokenEstimator so ALL estimation
    # (MessageValidator, ConversationManager, etc.) uses the same ratio from the start.
    # Without this, TokenEstimator defaults to 4.0 chars/token while APIManager starts
    # at 2.5 - causing proactive trim to underestimate by ~40%.
    require CLIO::Memory::TokenEstimator;
    CLIO::Memory::TokenEstimator::set_learned_ratio($self->{learned_token_ratio});

    # Initialize persistent Copilot editor-identification IDs.
    # VScode-MachineId is a stable per-installation identifier; VScode-SessionId
    # is a per-conversation identifier used by the Copilot backend for request
    # correlation.  Both match the vscode-copilot-chat reference implementation.
    $self->{_copilot_machine_id} = $self->_load_or_create_machine_id();
    $self->{_copilot_session_id} = uuid_v4();
    
    return $self;
}

=head2 set_session($session)

Set or change the session object for billing continuity tracking.

Arguments:
- $session: Session object (must support session_id accessor)

=cut

sub set_session {
    my ($self, $session) = @_;
    
    $self->{session} = $session;
    
    # Propagate to response handler
    if ($self->{response_handler}) {
        $self->{response_handler}->set_session($session);
    }
    
    # Clear the "warned once" flag so we log the first session association
    delete $self->{_warned_no_session_streaming};

    # Reset cache-diagnostics state so fingerprints don't carry stale
    # values from the previous session into the new one.
    $self->{_last_system_hash}         = undef;
    $self->{_last_first_nonsys_hash}   = undef;
    $self->{_last_nonsys_is_first}     = 1;
    $self->{_pending_cache_diag}       = undef;
    $self->{_request_seq}              = 0;

    if ($self->{debug}) {
        my $sid = $session && $session->can('session_id') 
            ? $session->session_id 
            : (ref($session) eq 'HASH' ? $session->{session_id} : 'unknown');
        log_debug('APIManager', "Session set: $sid");
    }
    
    return 1;
}

#==========================================================================
# Cache Contract: Workflow Session Identity
#
# CLIO sessions have a stable identity (a UUID) that survives for the
# lifetime of the workflow. OpenRouter uses a top-level `session_id` field
# as its sticky-routing key for prompt caching. Without it, OpenRouter
# derives the conversation identity by hashing the first system message
# + first non-system message, which can change between turns (after
# trimming, resume, or projection shifts), causing cache affinity loss.
#
# This method provides the stable identity. The CLIO session UUID is
# namespaced with a 'clio:' prefix to avoid collisions and to make
# CLIO-generated session IDs self-identifying in provider dashboards.
# The total length (41 chars) is well within OpenRouter's 256-char limit.
#
# The identity is NOT regenerated per request. It is NOT derived from the
# current prompt or projection. It survives retries, tool loops,
# continuation, context trimming, and session resume.
#==========================================================================

=head2 _get_workflow_session_id

Extract the stable CLIO workflow session identity from the session object.

The session object may be a CLIO::Session::Manager (has session_id() method,
or {session_id} hash key), a CLIO::Session::State (has {session_id} hash key),
or a plain hashref with {session_id}. This helper handles all variants.

Returns: 'clio:<uuid>' or undef (when no session is available — the
caller should skip session_id entirely in that case).

=cut

sub _get_workflow_session_id {
    my ($self) = @_;

    my $session = $self->{session};
    return unless $session;

    my $raw_id;

    # Handle blessed objects (CLIO::Session::Manager, Session::State, etc.)
    if (blessed($session)) {
        if ($session->can('session_id')) {
            $raw_id = $session->session_id();
        } elsif (exists $session->{session_id}) {
            $raw_id = $session->{session_id};
        }
    } elsif (ref($session) eq 'HASH' && exists $session->{session_id}) {
        # Plain hashref (e.g. State struct)
        $raw_id = $session->{session_id};
    }

    return unless $raw_id;

    # Namespace with 'clio:' prefix. OpenRouter's max is 256 chars; a
    # UUID is 36 chars, so 'clio:' + 36 = 41 chars. Well within limits.
    return "clio:$raw_id";
}

=head2 _diag_fingerprint

SHA-256 fingerprint of diagnostic text, truncated to 16 hex chars.

Arguments: $text (decoded or byte string, undef treated as empty)
Returns: 16 hex character string

=cut

sub _diag_fingerprint {
    my ($text) = @_;
    $text //= '';
    my $bytes = utf8::is_utf8($text) ? encode_utf8($text) : $text;
    return substr(sha256_hex($bytes), 0, 16);
}

=head2 _cache_diagnostics

Compute and log SHA-256 fingerprints of the stable request prefix
components, plus request sequencing metadata.  These fingerprints let
a developer answer — without exposing sensitive content — whether:

- The stable system prompt changed between requests (it should NOT)
- The first non-system message changed (it should NOT, within a session)
- The tool definitions changed (they should NOT unless tools were registered)
- The OpenRouter session_id changed (it MUST NOT, within a workflow)
- The provider/model changed (can happen on fallback)

The computed info is stored on $self->{_pending_cache_diag} so the
response handler can enrich it with observed cached_tokens and
finish_reason.

Arguments:
- $opts: hashref of the original _build_payload %opts (for stream flag)
- $payload: the final sanitized payload hashref
- $model: the model string
- $endpoint_config: the endpoint config hashref

=cut

sub _cache_diagnostics {
    my ($self, $opts, $payload, $model, $endpoint_config) = @_;

    my $messages = $payload->{messages} || [];

    # --- Identify the stable prefix components ---

    # System prompt: first message with role => 'system'
    my $system_msg;
    for my $m (@$messages) {
        if (ref($m) eq 'HASH' && ($m->{role} // '') eq 'system') {
            $system_msg = $m;
            last;
        }
    }
    my $system_content = $system_msg ? ($system_msg->{content} // '') : '';
    my $system_str = ref($system_content) eq 'ARRAY'
        ? join('', map { ref($_) eq 'HASH' ? ($_->{text} // '') : $_ } @$system_content)
        : $system_content;

    # First non-system message: the first message with role != 'system'
    my $first_nonsys;
    for my $m (@$messages) {
        if (ref($m) eq 'HASH' && ($m->{role} // '') ne 'system') {
            $first_nonsys = $m;
            last;
        }
    }
    my $first_nonsys_content = $first_nonsys
        ? ($first_nonsys->{content} // '')
        : '';
    my $first_nonsys_str = ref($first_nonsys_content) eq 'ARRAY'
        ? join('', map { ref($_) eq 'HASH' ? ($_->{text} // '') : $_ } @$first_nonsys_content)
        : $first_nonsys_content;

    # Tools: serialized to a canonical string for deterministic hashing
    my $tools = $payload->{tools} || [];
    my $tools_str = safe_encode_json($tools);

    # --- Compute fingerprints (SHA-256, truncated to 16 hex chars) ---
    # Prompt text is decoded Perl text: box-drawing, accents, and emoji all
    # set the UTF-8 flag, and sha256_hex() dies on those. Encoding first is
    # what MessageFingerprinter and ContextBuilder already do. ASCII-only
    # input is unaffected, so existing fingerprints stay identical.
    my $system_hash       = _diag_fingerprint($system_str);
    my $first_nonsys_hash = _diag_fingerprint($first_nonsys_str);
    my $tools_hash        = _diag_fingerprint($tools_str);

    # --- Request sequence number (incremented in _build_payload) ---
    my $seq = $self->{_request_seq};

    # --- Provider label and session identity ---
    my $provider_label = $endpoint_config->{name} || 'unknown';
    my $workflow_sid   = $self->_get_workflow_session_id() // '(none)';

    # --- Stable prefix fingerprint: system + first non-system + tools ---
    my $prefix_hash = _diag_fingerprint($system_hash . $first_nonsys_hash . $tools_hash);

    # --- Store on $self for response handler enrichment ---
    $self->{_pending_cache_diag} = {
        request_seq         => $seq,
        system_prompt_hash  => $system_hash,
        first_nonsys_hash   => $first_nonsys_hash,
        tools_hash          => $tools_hash,
        request_prefix_hash => $prefix_hash,
        workflow_session_id => $workflow_sid,
        provider            => $provider_label,
        model               => $model,
        message_count       => scalar(@$messages),
        tool_count          => scalar(@$tools),
        streaming           => $opts->{stream} ? 1 : 0,
        retry_reason        => $self->{_last_retry_reason} // 'none',
    };

    # --- Log (debug level — never logs content, only hashes) ---
    log_debug('CacheDiag', sprintf(
        "req_seq=%d provider=%s model=%s stream=%d msgs=%d tools=%d | " .
        "session_id=%s system=%s first_nonsys=%s tools=%s prefix=%s retry=%s",
        $seq, $provider_label, $model, $opts->{stream} ? 1 : 0,
        scalar(@$messages), scalar(@$tools),
        $workflow_sid, $system_hash, $first_nonsys_hash, $tools_hash,
        $prefix_hash, $self->{_last_retry_reason} // 'none'
    ));

    # Warn if the system prompt hash changed from the previous request.
    # This is a correctness violation — the system prompt should be stable
    # within a workflow. Log at WARNING level so it's visible.
    if (defined $self->{_last_system_hash}) {
        if ($self->{_last_system_hash} ne $system_hash) {
            log_warning('CacheDiag', sprintf(
                "SYSTEM PROMPT HASH CHANGED (was %s, now %s) — cache invalidation occurred " .
                "between req_seq %d and %d. Check for profile/tool/skill changes.",
                $self->{_last_system_hash}, $system_hash, $seq - 1, $seq
            ));
        }
        if ($self->{_last_first_nonsys_hash} ne $first_nonsys_hash
            && $self->{_last_nonsys_is_first} == 0) {
            # The first non-system message changed — this is EXPECTED for
            # OpenRouter with session_id (the dynamic UC is in later messages,
            # not the first). But if the anchor changed, that indicates
            # trimming or resume boundary issues. Log at DEBUG.
            log_debug('CacheDiag', sprintf(
                "FIRST NON-SYSTEM MESSAGE HASH CHANGED (was %s, now %s) — " .
                "may indicate trimming or resume boundary (expected with session_id).",
                $self->{_last_first_nonsys_hash}, $first_nonsys_hash
            ));
        }
    }
    $self->{_last_system_hash}         = $system_hash;
    $self->{_last_first_nonsys_hash}   = $first_nonsys_hash;
    $self->{_last_nonsys_is_first}     = 0;
}

=head2 _log_cache_response_diag

Log a cache diagnostic message from the response side (cached_tokens,
cache_write_tokens, finish_reason).  Called by both the streaming and
non-streaming response paths.

Arguments:
- $msg : pre-formatted diagnostic string

=cut

sub _log_cache_response_diag {
    my ($self, $msg) = @_;
    return unless $self->{debug};
    return unless $self->{_pending_cache_diag};
    my $diag = $self->{_pending_cache_diag};
    log_debug('CacheDiag', sprintf(
        "req_seq=%d provider=%s model=%s | %s",
        $diag->{request_seq}, $diag->{provider}, $diag->{model}, $msg
    ));
}

=head2 _load_or_create_machine_id

Load the persistent Copilot machine ID from disk, or create and cache one.

The machine ID is stable across sessions (like VS Code's machineId).  It
identifies this CLIO installation to the Copilot backend.  Stored in the
config directory so it survives process restarts.

=cut

sub _load_or_create_machine_id {
    my ($self) = @_;

    my $cache_file = $self->{config_dir} . '/.copilot_machine_id';
    if (-e $cache_file) {
        my $fh;
        # Raw bytes are fine for UUID (ASCII only).
        if (open $fh, '<:raw', $cache_file) {
            my $id = <$fh>;
            close $fh;
            $id =~ s/\s+$//;
            return $id if $id;
        }
    }

    my $id = uuid_v4();
    my $fh;
    # UUID is ASCII; raw mode avoids unnecessary encoding layer.
    if (open $fh, '>:raw', $cache_file) {
        print $fh $id;
        close $fh;
    }
    return $id;
}

=head2 refresh_api_key

Re-fetch the API key from the auth system. Called when:
- Token appears expired (401/403 from API)
- Copilot session token needs rotation (~30 min TTL)
- GitHub token has been re-authenticated

Returns: 1 if key was refreshed successfully, 0 if no new key available.

=cut

sub refresh_api_key {
    my ($self) = @_;
    
    my $old_key = $self->{api_key} || '';
    my $old_key_prefix = substr($old_key, 0, 10) . '...';
    
    log_debug('APIManager', "Refreshing API key (current: $old_key_prefix)");
    
    my $new_key = $self->_get_api_key();
    
    if ($new_key && $new_key ne $old_key) {
        # A session-only provider/key override owns the effective credential.
        # Do not copy it into the configured-provider field: clearing the
        # override would then leave the wrong provider's key behind.
        my $session_active = defined $self->session_config_value('api_key')
                          || defined $self->session_config_value('provider');
        $self->{api_key} = $new_key unless $session_active;
        my $new_key_prefix = substr($new_key, 0, 10) . '...';
        log_debug('APIManager', "API key refreshed successfully ($old_key_prefix -> $new_key_prefix)");
        return 1;
    }
    
    if ($new_key) {
        # Same key returned - no change needed but still valid
        log_debug('APIManager', "API key unchanged after refresh");
        return 1;
    }
    
    # No key available at all
    log_debug('APIManager', "API key refresh failed - no key available");
    return 0;
}

=head2 set_reauth_callback($callback)

Set a callback function that will be called when automatic re-authentication
is needed (e.g., GitHub token expired/revoked). The callback should initiate
the login flow and return 1 on success, 0 on failure.

Arguments:
- $callback: Code reference that handles re-authentication

=cut

sub set_reauth_callback {
    my ($self, $callback) = @_;
    $self->{reauth_callback} = $callback;
}

=head2 _attempt_token_recovery

Attempt to recover from an authentication failure:
1. Try refreshing the Copilot session token
2. Try force-refreshing via GitHubAuth
3. If all else fails, invoke the reauth callback (interactive login)

Returns: 1 if recovery succeeded, 0 if failed.

=cut

sub _attempt_token_recovery {
    my ($self) = @_;
    
    # Prevent re-entrant recovery attempts
    return 0 if $self->{_recovering_token};
    $self->{_recovering_token} = 1;
    
    log_debug('APIManager', "Attempting token recovery after auth failure");
    
    # Determine if this is a GitHub Copilot provider (check both api_base URL and provider name)
    my $is_copilot_provider = 0;
    my $detected = provider_from_url($self->_effective_api_base() // '');
    if ($detected && $detected eq 'github_copilot') {
        $is_copilot_provider = 1;
    }
    if (!$is_copilot_provider) {
        my $provider = $self->_effective_provider();
        require CLIO::Providers;
        my $pdef = CLIO::Providers::get_provider_resolved($provider, $self->{config});
        $is_copilot_provider = 1 if $pdef && $pdef->{requires_auth} && $pdef->{requires_auth} eq 'copilot';
    }
    
    # Step 1: Try a simple refresh (re-exchange existing GitHub token)
    if ($is_copilot_provider) {
        my $step1_success = 0;
        eval {
            require CLIO::Core::GitHubAuth;
            my $auth = CLIO::Core::GitHubAuth->new(debug => $self->{debug});
            
            my $fresh_token = $auth->force_refresh_copilot_token();
            if ($fresh_token) {
                $self->{api_key} = $fresh_token;
                $self->{using_exchanged_token} = $auth->{using_exchanged_token} || 0;
                log_debug('APIManager', "Token recovery succeeded via Copilot refresh");
                $step1_success = 1;
            }
        };
        if ($step1_success) {
            $self->{_recovering_token} = 0;
            return 1;
        }
        # If force refresh failed, the GitHub token itself may be invalid
        if ($@) {
            log_debug('APIManager', "Copilot refresh failed: $@");
        }
        
        # Step 2: Validate the underlying GitHub token and try re-auth
        my $step2_success = 0;
        eval {
            require CLIO::Core::GitHubAuth;
            my $auth = CLIO::Core::GitHubAuth->new(debug => $self->{debug});
            my $validation = $auth->validate_github_token();
            
            if (!$validation->{valid}) {
                log_debug('APIManager', "GitHub token invalid: $validation->{error}");
                
                # GitHub token is bad - need full re-authentication
                if ($self->{reauth_callback}) {
                    log_debug('APIManager', "Invoking re-authentication callback");
                    my $result = eval { $self->{reauth_callback}->() };
                    if ($result) {
                        # Callback succeeded - refresh our key
                        $self->{api_key} = $self->_get_api_key();
                        log_debug('APIManager', "Token recovery succeeded via re-authentication");
                        $step2_success = 1;
                    }
                }
            }
        };
        if ($step2_success) {
            $self->{_recovering_token} = 0;
            return 1;
        }
    }
    
    # Step 3: Last resort - try generic key refresh
    my $refreshed = $self->refresh_api_key();
    $self->{_recovering_token} = 0;
    
    return $refreshed ? 1 : 0;
}

=head2 _session_api_config

Return the session's API override namespace, or an empty hashref.

`/api set ... --session` writes model, provider, api_base, and api_key into
C<state->{api_config}>. The config object must stay untouched so the override
is not persisted globally, which means APIManager has to read those values
itself. The caps/forces/max_iterations entries in the same namespace are
already read in C<_apply_capability_overrides>.

=cut

sub _session_api_config {
    my ($self) = @_;

    my $session = $self->{session};
    return {} unless $session;

    my $state = (blessed($session) && $session->can('state'))
        ? eval { $session->state() }
        : $session;
    return {} unless $state && ref($state->{api_config}) eq 'HASH';

    return $state->{api_config};
}

=head2 session_config_value($key)

Return a session-only override for C<$key>, or undef when none is set.
Empty strings are treated as unset; clearing an override deletes the key,
but an older session may have persisted an empty value.

=cut

sub session_config_value {
    my ($self, $key) = @_;

    my $api_config = $self->_session_api_config();
    return undef unless exists $api_config->{$key};

    my $value = $api_config->{$key};
    return undef unless defined $value;
    return undef if !ref($value) && $value eq '';

    return $value;
}

=head2 _resolved_sampling_params($opts)

Effective sampling values for the next request, one hash entry per
parameter that has a value. Priority, highest first:

    caller opts   ($opts->{$param}, e.g. a classifier forcing temperature=0)
    CLI flag      (run-only Config transient override, e.g. --temperature)
    session       (/api set ... --session, state->{api_config}{sampling_*})
    config        (saved /api set sampling_* in config.json)
    (provider sampling_defaults are applied by the caller of this helper)

Zero is a valid value for every parameter (temperature=0, presence_penalty=0),
so defined-ness - not truthiness - decides whether an override exists.

Arguments: $opts (hashref, optional)
Returns: hashref of param => value

=cut

sub _resolved_sampling_params {
    my ($self, $opts) = @_;

    my %resolved;
    for my $param (@SAMPLING_PARAMS) {
        if ($opts && ref($opts) eq 'HASH' && defined $opts->{$param}) {
            $resolved{$param} = $opts->{$param};
            next;
        }

        if ($self->{config} && $self->{config}->can('transient_value')) {
            my $transient = $self->{config}->transient_value("sampling_$param");
            if (defined $transient) {
                $resolved{$param} = $transient;
                next;
            }
        }

        my $session = $self->session_config_value("sampling_$param");
        if (defined $session) {
            $resolved{$param} = $session;
            next;
        }

        if ($self->{config}) {
            my $saved = $self->{config}->get("sampling_$param");
            if (defined $saved && $saved ne '') {
                $resolved{$param} = $saved;
                next;
            }
        }
    }

    return \%resolved;
}

=head2 _effective_provider

Provider in effect for the next request: session override first, then the
configured provider. Used anywhere request routing or capability lookup
previously read C<config->{provider}> directly.

=cut

sub _effective_provider {
    my ($self) = @_;

    my $override = $self->session_config_value('provider');
    return $override if defined $override;

    return $self->{config} ? ($self->{config}->get('provider') || '') : '';
}

=head2 _effective_api_base

API base URL in effect for the next request. A session-only api_base
override wins over the configured value.

=cut

sub _effective_api_base {
    my ($self) = @_;

    my $override = $self->session_config_value('api_base');
    return $override if defined $override;

    return $self->{api_base};
}

=head2 _effective_api_key

API key in effect for the next request. A session-only key wins; when a
session provider override is active without its own key, resolve the new
provider's credential instead of reusing the previous provider's key.

=cut

sub _effective_api_key {
    my ($self) = @_;

    my $override = $self->session_config_value('api_key');
    return $override if defined $override;

    # A session provider switch needs the destination provider's key. The
    # instance field still holds the key loaded for the startup provider,
    # and sending it to a different host is a credential leak.
    if (defined $self->session_config_value('provider')) {
        return $self->_get_api_key();
    }

    return $self->{api_key};
}

=head2 _get_api_key

Get API key with priority: GitHub Copilot token > Config api_key

No ENV variable fallback - config is the authority.

=cut

sub _get_api_key {
    my ($self, $opts) = @_;

    # $opts->{ignore_session} is used by the constructor to load the
    # configured provider's key into the instance field. Every request path
    # uses the session-aware default.
    my $ignore_session = ref($opts) eq 'HASH' && $opts->{ignore_session};

    # Session-only credential/provider overrides apply here too. The key is
    # returned before any lookup: the user explicitly selected it.
    my $session_key = $ignore_session ? undef : $self->session_config_value('api_key');
    return $session_key if defined $session_key;

    my $provider = $ignore_session
        ? ($self->{config} ? ($self->{config}->get('provider') || '') : '')
        : $self->_effective_provider();
    my $effective_base = $ignore_session ? $self->{api_base} : $self->_effective_api_base();

    # Priority 1: Check for GitHub Copilot authentication
    # Must check BOTH api_base URL AND provider name because users may override
    # api_base to a proxy (e.g. http://flip:9090) while still using GitHub auth.
    my $is_copilot_provider = 0;
    my $detected_provider = provider_from_url($effective_base // '');
    if ($detected_provider && $detected_provider eq 'github_copilot') {
        $is_copilot_provider = 1;
    }
    # Also check by provider name (handles custom api_base proxies)
    if (!$is_copilot_provider && $provider) {
        require CLIO::Providers;
        my $pdef = CLIO::Providers::get_provider_resolved($provider, $self->{config});
        $is_copilot_provider = 1 if $pdef && $pdef->{requires_auth} && $pdef->{requires_auth} eq 'copilot';
    }
    
    if ($is_copilot_provider) {
        my $github_token;
        eval {
            require CLIO::Core::GitHubAuth;
            my $auth = CLIO::Core::GitHubAuth->new(debug => $self->{debug});
            
            # get_copilot_token() returns GitHub token if no Copilot token available
            $github_token = $auth->get_copilot_token();
            
            # Check if we're using an exchanged token (requires Editor-Version header)
            $self->{using_exchanged_token} = $auth->{using_exchanged_token} || 0;
        };
        
        if ($@) {
            log_debug('APIManager', "Failed to get GitHub token: $@");
            return '';
        }
        
        if ($github_token) {
            log_debug('APIManager', "Using GitHub Copilot/GitHub token");
            return $github_token;
        }
        
        # GitHub Copilot not authenticated via GitHub - will fall through to check static key
        log_debug('APIManager', "GitHub Copilot not authenticated via GitHub, checking for static key");
    }
    
    # Priority 2: Check per-provider stored API key for the effective provider.
    # Custom providers (e.g., 'anthropic_test') store their keys via
    # set_provider_key('anthropic_test', ...). Also check for built-in per-provider keys.
    if ($self->{config} && $self->{config}->can('get') && $self->{config}->can('get_provider_key')) {
        my $per_provider_key = $self->{config}->get_provider_key($provider);
        if ($per_provider_key && length($per_provider_key) > 0) {
            log_debug('APIManager', "Using per-provider API key for '$provider'");
            $self->{using_exchanged_token} = 1 if $is_copilot_provider;
            return $per_provider_key;
        }
    }

    # Priority 3: Config api_key (fallback for GitHub Copilot or primary for
    # other providers). Skip it when a session provider override is active:
    # config->{api_key} was loaded for the startup provider, so returning it
    # would send that provider's credential to the overridden one.
    if (($ignore_session || !defined $self->session_config_value('provider'))
        && $self->{config} && $self->{config}->can('get')) {
        my $key = $self->{config}->get('api_key');
        if ($key && length($key) > 0) {
            log_debug('APIManager', "Using API key from Config");
            $self->{using_exchanged_token} = 1 if $is_copilot_provider;
            return $key;
        }
    }
    
    # Priority 4: Environment variable (for remote execution and CI/CD)
    if ($ENV{CLIO_API_KEY} && length($ENV{CLIO_API_KEY}) > 0) {
        log_debug('APIManager', "Using API key from CLIO_API_KEY environment variable");
        $self->{using_exchanged_token} = 1 if $is_copilot_provider;
        return $ENV{CLIO_API_KEY};
    }
    
    # No API key available - only warn if provider actually requires one
    if ($provider) {
        require CLIO::Providers;
        my $provider_def = CLIO::Providers::get_provider_resolved($provider, $self->{config});
        if ($provider_def && (!$provider_def->{requires_auth} || $provider_def->{requires_auth} eq 'none')) {
            log_debug('APIManager', "No API key set (provider '$provider' does not require auth)");
            return '';
        }
    }
    log_debug('APIManager', "No API key available (not set in config)");
    return '';
}

# Get current model - reads from Config (PUBLIC method)
sub get_current_model {
    my ($self) = @_;
    
    # Priority 1: Explicit model set on this instance (e.g., sub-agent model)
    # This takes precedence over Config, which may contain the parent session's model.
    if ($self->{model}) {
        return $self->{model};
    }
    
    # Priority 2: Session-only override from /api set model ... --session.
    # It must win over config without mutating it, so the global value is
    # preserved when the override is cleared or the session ends.
    my $session_model = $self->session_config_value('model');
    if (defined $session_model && length $session_model) {
        return $session_model;
    }

    # Priority 3: Config is the authority for the main session
    if ($self->{config} && $self->{config}->can('get')) {
       my $model = $self->{config}->get('model');
       if ($model) {
            # If model is just a provider name (no "/"), resolve it to a real model
            if ($model !~ m{/}) {
                my $resolved = $self->_resolve_model_placeholder($model);
                if ($resolved && $resolved ne $model) {
                    $model = $resolved;
                    $self->{config}->set('model', $model, 0);
                    eval { $self->{config}->save(); };
                    log_debug('APIManager', "Failed to persist resolved model '$model' to config: $@") if $@;
                }
            }
           return $model;
       }
    }
    
    # Fallback (should never happen if config is properly initialized)
   log_debug('APIManager', "No model in config, using default");
   require CLIO::Providers;
   return CLIO::Providers::DEFAULT_MODEL();
}

# Resolve a model placeholder (provider name only, e.g. "deepseek")
# into a real model like "deepseek/deepseek-v4-pro" by querying /v1/models.
sub _resolve_model_placeholder {
    my ($self, $placeholder) = @_;
    
    return $placeholder unless $placeholder;
    
    require CLIO::Providers;
    my $placeholder_def = CLIO::Providers::get_provider_resolved($placeholder, $self->{config});
    return $placeholder unless $placeholder_def;
    
    $self->{_model_placeholder_cache} ||= {};
    return $self->{_model_placeholder_cache}{$placeholder}
        if exists $self->{_model_placeholder_cache}{$placeholder};
    
    my $provider_def = $placeholder_def;
    my $api_base = $provider_def->{api_base};
    
    if ($self->{config}) {
        my $stored_base = $self->{config}->get_provider_base($placeholder);
        $api_base = $stored_base if $stored_base;
    }
    
    my ($api_type, $models_url) = $self->_detect_api_type_and_url($api_base);
    unless ($models_url) {
        log_debug('APIManager', "Cannot resolve model for $placeholder: no models endpoint");
        return $placeholder;
    }
    
   my $needs_auth = $provider_def->{requires_auth} && $provider_def->{requires_auth} ne 'none';
    my $api_key = $needs_auth ? $self->_get_api_key() : '';
   unless (!$needs_auth || $api_key) {
        return $placeholder;
    }
    
    my $ua = $self->_create_http_client(timeout => 10);
    my %headers = ('Authorization' => "Bearer $api_key");
    if ($api_type eq 'github_copilot') {
        %headers = (
            'Authorization'                => "Bearer $api_key",
            'Editor-Version'               => COPILOT_EDITOR_VERSION,
            'Editor-Plugin-Version'        => COPILOT_PLUGIN_VERSION,
            'Copilot-Language-Server-Version' => COPILOT_LS_VERSION,
            'X-GitHub-Api-Version'         => COPILOT_API_VERSION,
            'X-Request-Id'                 => uuid_v4(),
            'User-Agent'                   => 'CLIO/2.0.0',
            'OpenAI-Intent'                => 'model-access',
            'X-Interaction-Type'           => 'model-access',
            'X-Agent-Task-Id'              => uuid_v4(),
            'VScode-SessionId'             => $self->{_copilot_session_id},
            'VScode-MachineId'             => $self->{_copilot_machine_id},
            'Openai-Organization'          => 'github-copilot',
        );
    }
    
    if ($api_type eq 'google') {
        $models_url .= "?key=$api_key";
        delete $headers{'Authorization'};
    }
    
    my $resp = eval { $ua->get($models_url, headers => \%headers) };
    unless ($resp && $resp->is_success) {
        log_debug('APIManager', "Model discovery failed for placeholder '$placeholder' ($models_url): "
            . ($@ ? "eval: $@" : ($resp ? $resp->status_line : 'no response')));
        return $placeholder;
    }
    
    my $data = safe_decode_json($resp->decoded_content);
    return $placeholder if $@ || !$data;
    
    my @model_ids;
    if ($api_type eq 'google' && $data->{models}) {
        @model_ids = map { (my $n = ($_->{name} || '')) =~ s{^models/}{}; $n } @{$data->{models}};
    } elsif ($data->{data}) {
        @model_ids = map { $_->{id} || () } @{$data->{data}};
    }
    
    for my $id (@model_ids) {
        next if $id =~ m{^/} || $id =~ m{\.gguf$}i;
        my $resolved = "$placeholder/$id";
        log_debug('APIManager', "Resolved model $placeholder -> $resolved");
        return $self->{_model_placeholder_cache}{$placeholder} = $resolved;
    }
    
    if (@model_ids) {
        my $id = $model_ids[0];
        $id =~ s{.*/}{};
        $id =~ s{\.gguf$}{}i;
        my $resolved = "$placeholder/$id";
        return $self->{_model_placeholder_cache}{$placeholder} = $resolved;
    }
    
    return $placeholder;
}

# Cycle to the next model in the routing candidates list.
# Used by model routing: when an API error occurs, this switches to the
# next provider/model in the candidates list so the next request uses
# a different upstream. The _prepare_endpoint_config method resolves the
# provider/api_base/api_key from the model's prefix on each call, so
# updating the config model is sufficient for cross-provider routing.
#
# Arguments: none
# Returns: ($new_model, $old_model) or (undef, undef) if no candidates

sub cycle_model {
    my ($self) = @_;

    my $candidates = $self->{config}->get_model_candidates()
        if $self->{config} && $self->{config}->can('get_model_candidates');
    return (undef, undef) unless $candidates && ref($candidates) eq 'ARRAY' && @$candidates > 1;

    my $idx = $self->{config}->get_model_routing_index() // 0;
    $idx = ($idx + 1) % scalar(@$candidates);
    $self->{config}->set_model_routing_index($idx)
        if $self->{config}->can('set_model_routing_index');

    my $old_model = $self->get_current_model();
    my $new_model = $candidates->[$idx];
    $self->{config}->set('model', $new_model, 0);  # 0 = don't mark as user_set (temp override)
    $self->{model} = $new_model;  # Also set on instance for immediate use

    # Reset learned state for the new model
    $self->{_model_capabilities_cache} = undef;

    log_debug('APIManager', "Model routing: switched from '$old_model' to '$new_model' (index $idx)");

    return ($new_model, $old_model);
}

# Check if model routing is active (candidates list has more than 1 model).
# Returns the number of candidates, or 0 if routing is not active.

sub model_routing_active {
    my ($self) = @_;
    return 0 unless $self->{config} && $self->{config}->can('get_model_candidates');
    my $candidates = $self->{config}->get_model_candidates();
    return 0 unless $candidates && ref($candidates) eq 'ARRAY' && @$candidates > 1;
    return scalar(@$candidates);
}

#---------------------------------------------------------------------------
# Role-aware routing support
#----------------------------------------------------------------------------

=head2 get_active_route_config()

Return the normalized route config hash for the currently active route.

Returns undef if no named route is active or the route doesn't exist.
The returned hashref has: strategy, models, roles, default_role, fallbacks.

=cut

sub get_active_route_config {
    my ($self) = @_;
    return undef unless $self->{config};
    my $route_name = $self->{config}->get('route_name');
    return undef unless $route_name && length($route_name);
    return undef unless $self->{config}->can('get_model_route_config');
    return $self->{config}->get_model_route_config($route_name);
}

=head2 get_current_strategy()

Return the routing strategy of the active route, or 'sequential' if no
role-aware route is active.

=cut

sub get_current_strategy {
    my ($self) = @_;
    if ($self->{config} && $self->{config}->can('get_route_strategy')) {
        my $route_name = $self->{config}->get('route_name');
        if ($route_name && length($route_name)) {
            my $s = $self->{config}->get_route_strategy($route_name);
            return $s if defined $s;
        }
    }
    return 'sequential';
}

=head2 get_current_role()

Return the currently active work role (set by prepare_routing_for_turn),
or the route's default_role, or undef for sequential routes.

=cut

sub get_current_role {
    my ($self) = @_;
    if ($self->{config} && $self->{config}->can('get_route_active_role')) {
        my $role = $self->{config}->get_route_active_role();
        return $role if $role && length($role);
    }
    # Fall back to route default
    if ($self->{config}) {
        my $route_cfg = $self->get_active_route_config();
        if ($route_cfg && ref($route_cfg) eq 'HASH') {
            return $route_cfg->{default_role} || 'reasoning';
        }
    }
    return undef;
}

=head2 prepare_routing_for_turn($user_input)

Determine the work role for the current turn and set up the runtime
candidate list. Called at the start of each turn by the WorkflowOrchestrator.

For sequential routes: no-op (candidates are already set).
For role-aware/intelligent routes: uses RouteManager to resolve the role,
builds the candidate list (primary + fallbacks), and updates
model_candidates and model_routing_index.

Arguments:
  $user_input - The user's input message (string)

Returns: The resolved role name, or undef for sequential routes.

=cut

sub prepare_routing_for_turn {
    my ($self, $user_input) = @_;

    return undef unless $self->{config} && $self->{config}->can('get_route_active_role');

    my $route_cfg = $self->get_active_route_config();
    return undef unless $route_cfg && ref($route_cfg) eq 'HASH';

    my $strategy = $route_cfg->{strategy} || 'sequential';
    return undef if $strategy eq 'sequential';

    require CLIO::Core::RouteManager;
    my $rm = CLIO::Core::RouteManager->new();

    # Determine the role for this turn
    my $task_hint = $user_input // '';
    my $role = $rm->resolve_role($route_cfg, $task_hint, $self);

    # Set the active role (transient, not persisted)
    $self->{config}->set_route_active_role($role) if $self->{config}->can('set_route_active_role');

    # Build the candidate list for this role (primary + fallbacks, deduplicated)
    my $candidates = $rm->get_route_candidates($route_cfg, $role);
    if ($candidates && @$candidates) {
        $self->{config}->set_model_candidates($candidates) if $self->{config}->can('set_model_candidates');
        $self->{config}->set_model_routing_index(0) if $self->{config}->can('set_model_routing_index');
        $self->{config}->set('model', $candidates->[0], 0) if $self->{config}->can('set');
        log_debug('APIManager', "Role-aware routing: role='$role', candidates=" .
            scalar(@$candidates) . ", primary=" . $candidates->[0]);
    }

    return $role;
}

=head2 get_role_candidates($role)

Get the candidate model list for a specific role from the active route.

Returns: Arrayref of model strings, or undef if no role-aware route is active.

=cut

sub get_role_candidates {
    my ($self, $role) = @_;

    my $route_cfg = $self->get_active_route_config();
    return undef unless $route_cfg;

    require CLIO::Core::RouteManager;
    my $rm = CLIO::Core::RouteManager->new();
    return $rm->get_route_candidates($route_cfg, $role);
}

# Get current provider - reads from Config (PUBLIC method)
sub get_current_provider {
    my ($self) = @_;

    # Session-only provider override wins over config. Read it through the
    # same precedence used for the request path.
    my $session_provider = $self->session_config_value('provider');
    if (defined $session_provider && length $session_provider) {
        return $session_provider;
    }

    # Config is the authority (set_provider configures this correctly)
    if ($self->{config} && $self->{config}->can('get')) {
        my $provider = $self->{config}->get('provider');
        if ($provider) {
            return $provider;
        }
    }
    
    # Fallback: infer provider from model prefix (e.g., "minimax/MiniMax-M3")
    if ($self->{model} && $self->{model} =~ m{^([a-z][a-z0-9_.-]*)/}i) {
        require CLIO::Providers;
        if (CLIO::Providers::provider_exists($1)) {
            return $1;
        }
    }
    
    # Fallback
    log_debug('APIManager', "No provider in config, using default");
    return 'openai';
}

=head2 provider_for_model($model)

Resolve the provider name from a specific model string by checking its
prefix against the known provider list. This is the per-model analogue
of get_current_provider(), which reads from config — useful for the model
router which needs to know the provider for an arbitrary candidate without
mutating config state.

Arguments:
  $model - Model string (e.g. "openrouter/foo", "kilo/bar")

Returns: Provider name (lowercased), or undef if the model has no known
provider prefix.

=cut

sub provider_for_model {
    my ($self, $model) = @_;
    my ($provider) = $self->_parse_model_provider($model);
    return $provider ? lc($provider) : undef;
}

# Endpoint-specific configuration
sub get_endpoint_config {
    my ($self) = @_;

    my $provider_name = $self->_effective_provider() || 'openai';
    my $api_key = $self->_effective_api_key();

    require CLIO::Providers;
    return CLIO::Providers::build_endpoint_config($provider_name, $api_key);
}

# Per-model proactive request throttle.
#
# Tracks request timestamps per model in a 60-second sliding window.
# When the count approaches the inferred rate limit, adds a pre-emptive delay
# to avoid hitting the rate limit in the first place.
#
# Limits are learned: when a rate limit fires, we record how many requests
# were in the window as the model's effective limit.

sub _model_throttle_record {
    my ($self, $model) = @_;
    return unless $model;

    $self->{_model_request_times} //= {};
    my $times = $self->{_model_request_times}{$model} //= [];

    # Prune entries older than 60 seconds
    my $now = time();
    @$times = grep { $_ > $now - 60 } @$times;

    push @$times, $now;
}

sub _model_throttle_learn {
    my ($self, $model, $count) = @_;
    return unless $model && $count && $count > 0;

    # Only lower the limit (never raise from a rate limit event - the actual limit
    # may be higher than what triggered this particular hit, but we know count-1
    # was acceptable and count was not)
    my $learned = $self->{_model_rate_limits}{$model};
    my $new_limit = ($count > 1) ? $count - 1 : 1;
    if (!defined $learned || $new_limit < $learned) {
        $self->{_model_rate_limits}{$model} = $new_limit;
        log_debug('APIManager', "Learned rate limit for $model: $new_limit req/60s (was " . ($learned // 'unknown') . ")");
    }
}

sub report_rate_limit_for_model {
    my ($self, $model) = @_;
    $model ||= $self->get_current_model();
    return unless $model;
    my $times = $self->{_model_request_times}{$model} // [];
    my $now   = time();
    my $count = scalar grep { $_ > $now - 60 } @$times;
    $self->_model_throttle_learn($model, $count) if $count > 0;
}

sub _model_throttle_check {
    my ($self, $model) = @_;
    return 0 unless $model;
    return 0 if $self->{broker_client};  # Broker handles throttling centrally

    $self->{_model_request_times} //= {};
    $self->{_model_rate_limits}   //= {};

    my $times = $self->{_model_request_times}{$model} //= [];
    my $now   = time();

    # Prune to 60-second window
    @$times = grep { $_ > $now - 60 } @$times;

    my $count  = scalar @$times;
    my $limit  = $self->{_model_rate_limits}{$model};

    # No learned limit yet - no proactive throttle
    return 0 unless defined $limit && $limit > 0;

    # At 70%+ of inferred limit, add delay proportional to how close we are
    my $pct = $count / $limit;
    return 0 if $pct < 0.7;

    # Find oldest timestamp in window to estimate time-to-window-reset
    my $oldest = $times->[0] // $now;
    my $window_age = $now - $oldest;  # How old is the oldest request?
    my $window_remaining = 60 - $window_age;  # How many seconds until oldest expires?

    if ($pct >= 1.0) {
        # At or over limit - wait for the oldest request to fall out of the window
        return ($window_remaining > 0) ? $window_remaining + 1 : 2;
    }

    # 70-99%: add a proportional fractional delay to spread requests out
    # At 70%: ~1s delay. At 90%: ~3s. At 99%: spread over remaining window.
    my $spread_delay = ($pct - 0.7) / 0.3 * ($window_remaining / ($limit - $count + 1));
    $spread_delay = 1.0 if $spread_delay < 1.0;
    $spread_delay = 10.0 if $spread_delay > 10.0;
    return $spread_delay;
}

# Token-aware throttling for Anthropic ITPM/OTPM.
#
# Anthropic enforces per-model per-minute token caps in addition to RPM
# (ITPM = input tokens per minute, OTPM = output tokens per minute). The
# request-count throttle above is unchanged, but it can ship a small number
# of large requests that still blow ITPM. Track a sliding 60-second window
# of input tokens consumed per model so the preflight delay grows as we
# approach the ITPM bucket's limit.
#
# Two layers:
#   1. Snapshot - last seen `anthropic-ratelimit-input-tokens-*` values.
#      Used to compute an exact delay against the API-reported remaining
#      capacity and reset window. Most precise signal; resets after the
#      bucket refills.
#   2. Learned limit - the model's ITPM observed at the moment of a 429.
#      Used as fallback when we don't yet have a fresh snapshot.
#
# Both layers feed `_model_input_token_throttle_check($model, $pending)`,
# which returns seconds to wait before sending the next request.

sub _model_input_token_throttle_record {
    my ($self, $model, $tokens) = @_;
    return unless defined $model && length $model;
    return unless defined $tokens && $tokens > 0;

    $self->{_model_input_token_window} //= {};
    my $window = $self->{_model_input_token_window}{$model} //= [];
    my $now = time();
    @$window = grep { $_->{t} > $now - 60 } @$window;
    push @$window, { t => $now, tokens => int($tokens) };
}

sub _model_input_token_throttle_check {
    my ($self, $model, $pending_tokens) = @_;
    return 0 unless $model;
    return 0 if $self->{broker_client};

    $pending_tokens //= 0;
    $self->{_model_input_token_window} //= {};
    $self->{_model_input_token_limits} //= {};
    my $window = $self->{_model_input_token_window}{$model} //= [];
    my $now    = time();
    @$window   = grep { $_->{t} > $now - 60 } @$window;
    my $used   = 0;
    $used += $_->{tokens} for @$window;

    # Layer 1: API-reported snapshot. Most accurate when fresh.
    my $snap = $self->{_anthropic_rate_limits}{$model};
    my $snap_delay;
    if ($snap && $snap->{input_tokens} && $snap->{input_tokens}{limit} > 0) {
        my $itpm = $snap->{input_tokens};
        if (($now - ($itpm->{observed_at} // 0)) <= 90) {
            my $would = $used + $pending_tokens;
            my $ratio = $would / $itpm->{limit};
            if ($ratio >= 1.0) {
                # The snapshot's reset_in is computed relative to its observed_at.
                # Adjust for elapsed time since the header was received so we don't
                # wait longer than the bucket actually needs to refill.
                my $elapsed        = $now - ($itpm->{observed_at} // $now);
                my $effective_reset = ($itpm->{reset_in} // 0) - $elapsed;
                $effective_reset   = 0 if $effective_reset < 0;
                $snap_delay = $effective_reset > 0 ? ($effective_reset + 1) : 0.5;
            }
            elsif ($ratio >= 0.7) {
                my $gap = $would - 0.7 * $itpm->{limit};
                # Same elapsed-time adjustment as the >= 1.0 branch.
                my $elapsed        = $now - ($itpm->{observed_at} // $now);
                my $reset_in       = (($itpm->{reset_in} // 60) - $elapsed);
                $reset_in          = 0 if $reset_in < 0;
                my $refill_per_sec = $itpm->{limit} / 60;
                my $delay = ($gap > 0 && $refill_per_sec > 0)
                    ? ($gap / $refill_per_sec)
                    : 0;
                $delay = 0.5 if $delay > 0 && $delay < 0.5;
                $delay = $reset_in if $delay > $reset_in;
                $delay = 10    if $delay > 10;
                $snap_delay = $delay;
            }
        }
    }

    # Layer 2: learned ITPM. Used when we have no snapshot, or it is stale.
    my $learned_delay;
    my $limit = $self->{_model_input_token_limits}{$model};
    if (defined $limit && $limit > 0) {
        my $would = $used + $pending_tokens;
        my $pct = $would / $limit;
        if ($pct >= 1.0) {
            my $oldest = $window->[0]{t} // $now;
            my $window_remaining = 60 - ($now - $oldest);
            $learned_delay = ($window_remaining > 0) ? ($window_remaining + 1) : 2;
        }
        elsif ($pct >= 0.7) {
            my $oldest = $window->[0]{t} // $now;
            my $window_remaining = 60 - ($now - $oldest);
            my $gap = $would - 0.7 * $limit;
            my $refill_per_sec = $limit / 60;
            my $delay = ($gap > 0 && $refill_per_sec > 0)
                ? ($gap / $refill_per_sec)
                : 0;
            $delay = 0.5 if $delay > 0 && $delay < 0.5;
            $delay = $window_remaining + 1 if $delay > $window_remaining + 1;
            $learned_delay = $delay;
        }
    }

    return $snap_delay    if defined $snap_delay    && defined $learned_delay && $snap_delay >= $learned_delay;
    return $learned_delay if defined $learned_delay;
    return $snap_delay    if defined $snap_delay;
    return 0;
}

sub _apply_anthropic_rate_limit_headers {
    my ($self, $model, $rl_info) = @_;
    return unless ref($rl_info) eq 'HASH' && $model;

    $self->{_anthropic_rate_limits} //= {};
    my $snapshot = $self->{_anthropic_rate_limits}{$model} = {};
    my $any;
    my $now = time();

    require CLIO::Util::RateLimit;

    for my $bucket (qw(requests tokens input_tokens output_tokens)) {
        my $limit_key = "anthropic_${bucket}_limit";
        my $rem_key   = "anthropic_${bucket}_remaining";
        my $reset_key = "anthropic_${bucket}_reset";
        next unless defined $rl_info->{$limit_key} && defined $rl_info->{$rem_key};
        my $limit     = 0 + ($rl_info->{$limit_key} // 0);
        my $remaining = 0 + ($rl_info->{$rem_key}   // 0);
        my $reset_in  = CLIO::Util::RateLimit::parse_anthropic_reset_timestamp($rl_info->{$reset_key});
        $snapshot->{$bucket} = {
            limit       => $limit,
            remaining   => $remaining,
            reset_in    => $reset_in,
            observed_at => $now,
        };
        $any++;
    }

    if ($snapshot->{input_tokens} && $snapshot->{input_tokens}{limit} > 0) {
        $self->_learn_input_token_limit($model, undef, $snapshot->{input_tokens}{limit});
    }

    delete $self->{_anthropic_rate_limits}{$model} unless $any;
}

sub _learn_input_token_limit {
    my ($self, $model, $observed_tokens, $explicit_limit) = @_;
    return unless $model;

    $self->{_model_input_token_limits} //= {};
    my $existing = $self->{_model_input_token_limits}{$model};

    if (defined $explicit_limit && $explicit_limit > 0) {
        if (!defined $existing || $explicit_limit < $existing) {
            $self->{_model_input_token_limits}{$model} = int($explicit_limit);
            log_debug('APIManager', sprintf(
                "Anthropic ITPM limit for %s seeded from headers: %d tokens/60s (was %s)",
                $model, int($explicit_limit), $existing // 'unknown'));
        }
        return;
    }

    return unless defined $observed_tokens && $observed_tokens > 0;
    my $new_limit = $observed_tokens > 1 ? int($observed_tokens - 1) : 1;
    if (!defined $existing || $new_limit < $existing) {
        $self->{_model_input_token_limits}{$model} = $new_limit;
        log_debug('APIManager', "Learned input token limit for $model: $new_limit tokens/60s (was " . ($existing // 'unknown') . ")");
    }
}

sub _sliding_window_input_tokens {
    my ($self, $model) = @_;
    return 0 unless $model;
    my $window = $self->{_model_input_token_window}{$model} // return 0;
    my $now = time();
    my $sum = 0;
    $sum += $_->{tokens} for grep { $_->{t} > $now - 60 } @$window;
    return $sum;
}

# Validate and adapt request parameters for specific endpoints
sub adapt_request_for_endpoint {
    my ($self, $payload, $endpoint_config) = @_;
    
    # Convert system messages to user messages for providers that don't support role=system
    # Flag: no_system_role in endpoint config
    if ($endpoint_config->{no_system_role} && $payload->{messages} && ref($payload->{messages}) eq 'ARRAY') {
        $payload->{messages} = _convert_system_to_user($payload->{messages});
    }
    
    # Clamp temperature to endpoint's supported range
    if (exists $payload->{temperature} && $endpoint_config->{temperature_range}) {
        my ($min_temp, $max_temp) = @{$endpoint_config->{temperature_range}};
        if ($payload->{temperature} < $min_temp) {
            $payload->{temperature} = $min_temp;
        } elsif ($payload->{temperature} > $max_temp) {
            $payload->{temperature} = $max_temp;
        }
    }
    
    # Remove tools if not supported
    if (!$endpoint_config->{supports_tools} && exists $payload->{tools}) {
        delete $payload->{tools};
        log_debug('APIManager', "Removed tools: endpoint doesn't support them");
    }
    
    # Per-model tool support check (more granular than provider-level)
    if (exists $payload->{tools} && $payload->{model}) {
        my $model = $payload->{model};
        # Use model_supports_tools (goes through get_model_capabilities which
        # applies user overrides from /api set tools).
        if (!$self->model_supports_tools($model)) {
            delete $payload->{tools};
            log_debug('APIManager', "Removed tools: model '$model' does not support function calling");
        }
    }
    
    # Remove GitHub Copilot-specific fields for non-Copilot endpoints
    if (!$endpoint_config->{requires_copilot_headers}) {
        delete $payload->{copilot_thread_id};
        delete $payload->{previous_response_id};
    }

    # Data-driven reasoning parameter injection via reasoning_schema.
    # Handles all provider-specific thinking formats (OpenAI/DeepSeek/NVIDIA
    # effort, OpenRouter nested, MiniMax think_object, Z.AI mixed) without
    # per-provider if-blocks. The reasoning_schema is propagated from
    # the provider registry by build_endpoint_config(). See
    # _inject_reasoning_params() for the full dispatch.
    $self->_inject_reasoning_params($payload, $endpoint_config);

    # Sampling parameter priority (highest to lowest):
    #   1. Caller opts (already in $payload from _build_payload)
    #   2. CLI flag (run-only transient override)
    #   3. /api set sampling_* --session (session state api_config)
    #   4. User /api set sampling_* config (saved)
    #   5. Provider endpoint sampling_defaults (registry-recommended values)
    # User values must run BEFORE provider defaults so the
    # `next if exists $payload->{$param}` skip doesn't drop user values
    # that the provider default would otherwise have filled in.
    my $sampling = $self->_resolved_sampling_params();
    for my $param (sort keys %$sampling) {
        next if exists $payload->{$param};  # caller opts win
        $payload->{$param} = $sampling->{$param};
    }

    # Provider-recommended sampling defaults fill in any param the caller
    # and user values both left unset.
    if (my $sd = $endpoint_config->{sampling_defaults}) {
        for my $param (@SAMPLING_PARAMS) {
            next unless defined $sd->{$param};
            next if exists $payload->{$param};
            $payload->{$param} = $sd->{$param};
        }
    }

    # Arm llama.cpp in-flight reasoning control. Used by the streaming
    # reasoning loop detector to force exit from runaway thinking via
    # POST /v1/chat/completions/control {action: reasoning_end}. The
    # value must be a JSON boolean (the server's json_value() warns and
    # falls back to false on a number). Safe to send to llama.cpp
    # servers: the field is dropped when the chat template declares no
    # thinking tags, and the reasoning-budget sampler stays IDLE (pure
    # passthrough) when reasoning never starts. LM Studio has no control
    # endpoint, so the registry's reasoning_control flag
    # gates this alongside exposes_props.
    if ($endpoint_config->{exposes_props} && $endpoint_config->{reasoning_control}
        && !$payload->{reasoning_control}
        && (!$self->{config} || ($self->{config}->get('llamacpp_reasoning_control') // 1))) {
        $payload->{reasoning_control} = \1;
    }

    # Strip cache_control fields from messages and tools for providers that
    # don't support it. Most providers handle caching automatically (OpenAI,
    # Google, DeepSeek, Grok, Moonshot, Groq, OpenRouter), so they don't
    # need explicit cache_control markers. Only Anthropic (via its native
    # provider module), Vercel, Orca, and Kilo (which set supports_cache_control)
    # use explicit cache_control. Defensive: prevents invalid fields from
    # reaching providers that would reject them.
    unless ($endpoint_config->{supports_cache_control}) {
        if ($payload->{messages}) {
            for my $msg (@{$payload->{messages}}) {
                delete $msg->{cache_control} if exists $msg->{cache_control};
                if (defined $msg->{content} && ref($msg->{content}) eq 'ARRAY') {
                    for my $block (@{$msg->{content}}) {
                        delete $block->{cache_control} if ref($block) eq 'HASH' && exists $block->{cache_control};
                    }
                }
            }
        }
        if ($payload->{tools}) {
            for my $tool (@{$payload->{tools}}) {
                delete $tool->{cache_control} if exists $tool->{cache_control};
            }
        }
    }

    return $payload;
}

=head2 _inject_reasoning_params($payload, $endpoint_config)

Data-driven reasoning parameter injection.

Reads reasoning_schema from endpoint_config (propagated from
the provider registry via build_endpoint_config) and injects the
appropriate thinking/reasoning parameters into $payload.

Schema modes:
  disabled     - Never send reasoning params (llama.cpp, LM Studio,
                 Ollama). Models that support reasoning think
                 automatically; no param is needed.
  native       - Handled by provider's native API (Anthropic, Google).
                 Skip OpenAI-compat injection here.
  effort       - Top-level string param (OpenAI, DeepSeek, NVIDIA,
                 GitHub Copilot). Sets $payload->{reasoning_effort}.
  nested       - Nested object (OpenRouter). Sets
                 $payload->{reasoning} = {enabled, effort}.
  think_object - MiniMax-style thinking object. Sets
                 $payload->{thinking} = {type, budget_tokens}.
                 Always sends a thinking param when the model
                 supports reasoning (type=disabled when the user
                 hasn't opted in).
  mixed        - Z.AI-style: thinking object + top-level effort. Sets
                 $payload->{thinking} = {type: enabled} and
                 $payload->{reasoning_effort} = value.

Side-effect flags (always applied regardless of thinking gate):
  delete_stream_options  - Remove stream_options from payload
  max_tokens_rename       - Rename max_tokens to specified param
  reasoning_split         - Add reasoning_split => true
  message_transform       - Apply message format transform (e.g. "minimax")
  coding_plan_peak        - Track Z.AI peak-hour pricing multiplier

=cut

sub _inject_reasoning_params {
    my ($self, $payload, $endpoint_config) = @_;

    my $schema = $endpoint_config->{reasoning_schema};
    return unless $schema && ref($schema) eq 'HASH';

    # Consume the per-call thinking override (set by the orchestrator on
    # continuation retries after API truncation). Always delete here so
    # it never leaks to subsequent API calls — even when thinking is
    # disabled for this request, the flag is consumed so it doesn't
    # accidentally affect the next call.
    my $reduce_thinking = delete $self->{_reduce_thinking_override};

    my $mode = $schema->{mode} || 'disabled';

    # --- Side-effect adaptations (always applied) ---

    if ($schema->{delete_stream_options}) {
        delete $payload->{stream_options};
    }

    if ($schema->{max_tokens_rename} && exists $payload->{max_tokens}) {
        $payload->{$schema->{max_tokens_rename}} = delete $payload->{max_tokens};
    }

    if ($schema->{reasoning_split}) {
        $payload->{reasoning_split} = \1;
    }

    if ($schema->{message_transform} && $schema->{message_transform} eq 'minimax') {
        if ($payload->{messages} && ref($payload->{messages}) eq 'ARRAY') {
            $payload->{messages} = _transform_messages_for_minimax($payload->{messages});
        }
    }

    # Peak-hour tracking for Z.AI Coding Plan (GLM-5.x costs 3x
    # 14:00-18:00 CST / 06:00-10:00 UTC)
    if ($schema->{coding_plan_peak} && $endpoint_config->{coding_plan} && $payload->{model}) {
        my $model_lc = lc($payload->{model});
        if ($model_lc =~ /^glm-5/) {
            my @now = gmtime(time());
            my $utc_hour = $now[2];
            my $cst_hour = ($utc_hour + 8) % 24;
            if ($self->{session}) {
                my $state = $self->{session}->can('state') ? $self->{session}->state() : $self->{session};
                if ($cst_hour >= 14 && $cst_hour < 18) {
                    $state->{zai_peak_hour} = 1;
                    $state->{zai_peak_multiplier} = 3;
                    log_debug('APIManager', "Z.AI Coding Plan: Peak hours active (CST 14:00-18:00), GLM-5.x costs 3x quota");
                } else {
                    $state->{zai_peak_hour} = 0;
                    $state->{zai_peak_multiplier} = 2;
                }
            }
        }
    }

    # --- Param injection (gated on mode + user config) ---

    # Skip param injection for providers that opt out or use native API
    return if $mode eq 'disabled' || $mode eq 'native';
    return if $endpoint_config->{requires_no_reasoning};

    # Read user config for thinking control
    my $show_thinking = $self->{config} ? $self->{config}->get('show_thinking') : 0;
    my $thinking_mode = $self->{config} ? ($self->{config}->get('thinking_mode') // 'auto') : 'auto';
    my $model = $payload->{model} // '';

    # Determine if the model supports reasoning. Use the payload model
    # (the model that will actually receive the params) rather than
    # get_current_model(), which may differ in routing/sub-agent scenarios.
    my $reasoning_mode = $model ? $self->_get_reasoning_mode($model) : undef;
    my $model_supports;
    if ($mode eq 'nested') {
        # OpenRouter: endpoint-level supports_reasoning OR model-level
        $model_supports = $endpoint_config->{supports_reasoning}
            || ($model && $self->_model_supports_reasoning($model));
    } else {
        # effort / think_object / mixed: check model-level reasoning_mode
        $model_supports = $reasoning_mode ? 1 : 0;
    }

    # Unified gate (same for all modes):
    # thinking_mode=enabled: force ON (requires model support)
    # thinking_mode=auto:    gate on show_thinking (requires model support)
    # thinking_mode=disabled: never send reasoning params
    my $send = ($thinking_mode eq 'enabled' && $model_supports)
        || ($thinking_mode eq 'auto' && $show_thinking && $model_supports);

    # For think_object mode, the model always expects a thinking param
    # (even type=disabled) when it supports reasoning. The unified
    # $send gate above is the user-intent check; model_supports gates
    # whether we send at all.
    if ($mode eq 'think_object' && $model_supports && !$send) {
        $payload->{$schema->{think_param}} = { type => $schema->{disabled_type} // 'disabled' };
        log_debug('APIManager', "Added $schema->{think_param}={type:disabled} (thinking off, model supports it)");
        return;
    }

    # Some effort-mode servers think by default when the parameter is
    # absent, so "not sending" does not turn reasoning off - it leaves the
    # model's own default in place. That is true of gufo, where omitting
    # reasoning_effort leaves thinking enabled at the model default. A
    # provider that reports the value meaning "off" (off_value) needs it
    # sent explicitly so thinking_mode=disabled and hidden thinking
    # actually disable thinking instead of silently thinking anyway.
    if ($mode eq 'effort' && $model_supports && !$send && $schema->{off_value}) {
        my $off = $schema->{off_value};
        $off = $schema->{value_map}{$off}
            if $schema->{value_map} && exists $schema->{value_map}{$off};
        $payload->{$schema->{param}} = $off;
        log_debug('APIManager', "Added $schema->{param}=$off (thinking off) for $model");
        return;
    }

    return unless $send;

    # Resolve and validate the effort value
    my $effort = $self->{config}
        ? ($self->{config}->get('thinking_effort') // $schema->{default_effort})
        : $schema->{default_effort};

    # Apply value mapping (e.g. Z.AI xhigh -> max, turbo -> high)
    if ($schema->{value_map} && exists $schema->{value_map}{$effort}) {
        $effort = $schema->{value_map}{$effort};
    }

    # Validate against allowed values
    if ($schema->{values} && ref($schema->{values}) eq 'ARRAY') {
        my %valid = map { $_ => 1 } @{$schema->{values}};
        unless ($valid{$effort}) {
            $effort = $schema->{invalid_effort_default} || $schema->{default_effort};
        }
    }

    # On continuation retries after API truncation (finish_reason=length),
    # reduce thinking effort to the lowest level to free output tokens
    # for actual response content. The flag was consumed (deleted) at the
    # top of this method. Only applies when thinking is active ($send)
    # — if thinking is off, there's nothing to reduce.
    if ($reduce_thinking && $send) {
        $effort = 'low';
        if ($schema->{values} && ref($schema->{values}) eq 'ARRAY') {
            my %valid = map { $_ => 1 } @{$schema->{values}};
            $effort = $schema->{invalid_effort_default} || $schema->{default_effort}
                unless $valid{$effort};
        }
        log_debug('APIManager', sprintf(
            "Truncation retry: reduced reasoning effort to '%s' for %s to conserve output tokens",
            $effort, $model));
    }

    # Dispatch on mode for param injection
    if ($mode eq 'effort') {
        $payload->{$schema->{param}} = $effort;
        log_debug('APIManager', "Added $schema->{param}=$effort for $model");
    }
    elsif ($mode eq 'nested') {
        $payload->{$schema->{param}} = {
            $schema->{enabled_field} => \1,
            $schema->{effort_field}  => $effort,
        };
        log_debug('APIManager', "Added $schema->{param}={$schema->{enabled_field}:true, $schema->{effort_field}:$effort}");
    }
    elsif ($mode eq 'think_object') {
        # MiniMax: thinking.type depends on reasoning_mode
        my $thinking_type;
        if ($thinking_mode eq 'enabled') {
            $thinking_type = ($reasoning_mode eq 'adaptive') ? 'adaptive' : 'enabled';
        } elsif ($reasoning_mode eq 'adaptive') {
            $thinking_type = 'adaptive';
        } else {
            $thinking_type = 'enabled';
        }

        # MiniMax thinking object: type only, no budget_tokens.
        # The model uses its default thinking budget when type=adaptive.
        # budget_tokens can be re-enabled per-model by adding
        # send_budget_tokens => 1 to the schema when a specific model
        # requires an explicit thinking budget.
        my $thinking = { type => $thinking_type };
        if ($schema->{send_budget_tokens}) {
            my $budget_map = $schema->{budget_map} || {};
            $thinking->{budget_tokens} = $budget_map->{lc($effort)} // $schema->{default_budget};
        }
        $payload->{$schema->{think_param}} = $thinking;
        log_debug('APIManager', "Added $schema->{think_param}={type:$thinking_type}");
    }
    elsif ($mode eq 'mixed') {
        # Z.AI: thinking object + reasoning_effort
        # Build thinking object from schema's think_value (data-driven)
        my $thinking = {};
        if ($schema->{think_value} && ref($schema->{think_value}) eq 'HASH') {
            for my $k (keys %{$schema->{think_value}}) {
                $thinking->{$k} = $schema->{think_value}{$k};
            }
        } else {
            $thinking->{type} = 'enabled';
        }
        $payload->{$schema->{think_param}} = $thinking;
        $payload->{$schema->{effort_param}} = $effort;
        log_debug('APIManager', "Added $schema->{think_param}={type:enabled}, $schema->{effort_param}=$effort");
    }

    return;
}
# Handles <think>, <thinking>, [think], [thinking] and their partial
# forms (e.g. <, <t, <th, <thi, <thin, <think, <thinki, <thinkin,
# <thinking and the [ bracket variants).
# Does NOT match arbitrary < or [ followed by other characters
# (e.g. <a, <b, <div).
sub _has_partial_open_think_suffix {
    my ($text) = @_;
    return 0 unless length($text);
    return $text =~ /(?:<think(?:ing|in|i)?|<thin|<thi|<th|<t|<|\[think(?:ing|in|i)?|\[thin|\[thi|\[th|\[t|\[)$/;
}

# Check if string ends with a valid partial think-tag close prefix.
# Handles </think>, </thinking>, [/think], [/thinking] and their
# partial forms (e.g. <, </, </t, </th, </thi, </thin, </think, </thinki,
# </thinkin, </thinking and the [ bracket variants).
sub _has_partial_close_think_suffix {
    my ($text) = @_;
    return 0 unless length($text);
    return $text =~ /(?:<\/think(?:ing|in|i)?|<\/thin|<\/thi|<\/th|<\/t|<\/|<|\[\/think(?:ing|in|i)?|\[\/thin|\[\/thi|\[\/th|\[\/t|\[\/|\[)$/;
}

# Return the index of the rightmost '<' or '[' in a string. Used to find
# the start of a partial think-tag prefix for buffering across chunks.
sub _last_tag_marker_index {
    my ($text) = @_;
    my $lt = rindex($text, '<');
    my $br = rindex($text, '[');
    return $lt > $br ? $lt : $br;
}


# Convert role=system messages to role=user for providers that don't support system role.
# The first system message (system prompt) gets a [System Instructions] wrapper.
# Mid-conversation system messages (error recovery, context summaries) get [System Note].
# Also merges resulting consecutive user messages to maintain alternation.
sub _convert_system_to_user {
    my ($messages) = @_;
    return $messages unless $messages && @$messages;

    my $seen_system = 0;
    my @result;
    for my $msg (@$messages) {
        if ($msg->{role} eq 'system') {
            my $prefix = $seen_system ? '[System Note]' : '[System Instructions]';
            $seen_system++;
            my $converted = {
                role => 'user',
                content => "$prefix\n$msg->{content}",
            };
            # Merge into previous user message if consecutive
            if (@result && $result[-1]{role} eq 'user' && !$result[-1]{tool_call_id}) {
                $result[-1]{content} .= "\n\n$converted->{content}";
            } else {
                push @result, $converted;
            }
        } else {
            push @result, $msg;
        }
    }

    log_debug('APIManager', "Converted $seen_system system message(s) to user role (no_system_role)");
    return \@result;
}

# Transform messages to MiniMax-compatible format
# MiniMax requires different tool message formatting:
# - Tool results: content is array of [{name => "func", type => "text", text => "result"}]
# - Assistant with tool_calls: content must be "" (empty string, not undef)
sub _transform_messages_for_minimax {
    my ($messages) = @_;
    
    # First pass: collect tool_call_id -> function_name mappings
    my %tc_id_to_name;
    for my $msg (@$messages) {
        next unless $msg->{role} eq 'assistant' && $msg->{tool_calls};
        for my $tc (@{$msg->{tool_calls}}) {
            $tc_id_to_name{$tc->{id}} = $tc->{function}{name} if $tc->{id};
        }
    }
    
    # Second pass: transform messages
    my @result;
    for my $msg (@$messages) {
        if ($msg->{role} eq 'tool') {
            # MiniMax tool message format: content is array of {name, type, text}
            my $func_name = 'unknown';
            if ($msg->{tool_call_id} && $tc_id_to_name{$msg->{tool_call_id}}) {
                $func_name = $tc_id_to_name{$msg->{tool_call_id}};
            }
            
            push @result, {
                role => 'tool',
                tool_call_id => $msg->{tool_call_id} // '',
                content => [{
                    name => $func_name,
                    type => 'text',
                    text => $msg->{content} // '',
                }],
            };
        }
        elsif ($msg->{role} eq 'assistant' && $msg->{tool_calls} && @{$msg->{tool_calls}}) {
            # Assistant with tool_calls: ensure content is empty string
            my %transformed = %$msg;
            $transformed{content} = '';
            push @result, \%transformed;
        }
        else {
            push @result, $msg;
        }
    }
    
    return \@result;
}

=head2 get_model_capabilities

Get model capabilities (token limits) from the models API.
Caches result to avoid repeated API calls.

Returns:
- Hashref with: max_prompt_tokens, max_output_tokens, max_context_window_tokens
- Returns undef if unable to fetch or model not found

=cut

sub model_supports_tools {
    my ($self, $model) = @_;
    $model ||= $self->get_current_model();

    # Use get_model_capabilities which applies user overrides and caches raw caps
    my $caps = $self->get_model_capabilities($model);
    if ($caps && defined $caps->{supports_tools}) {
        return $caps->{supports_tools};
    }

    # Default: assume tools are supported (don't break existing behavior)
    return 1;
}

sub model_supports_vision {
    my ($self, $model) = @_;
    $model ||= $self->get_current_model();

    # Use get_model_capabilities which applies user overrides and caches raw caps
    my $caps = $self->get_model_capabilities($model);
    if ($caps && defined $caps->{supports_vision}) {
        return $caps->{supports_vision};
    }
    
    # Default: assume no vision support (safe fallback)
    return 0;
}

sub get_model_capabilities {
    my ($self, $model) = @_;

    $model ||= $self->get_current_model();

    # Parse provider prefix from model name
    my ($target_provider, $api_model) = $self->_parse_model_provider($model);
    my $eff_provider = $target_provider || $self->_effective_provider();

    # Determine API base for the model's provider — needed before MCM
    # so we can resolve the local_model sentinel to the actual model name.
    my $api_base;
    if ($target_provider) {
        my $current_provider = $self->_effective_provider();
        if ($target_provider eq $current_provider) {
            $api_base = $self->_effective_api_base();
        } else {
            my $stored_base = $self->{config} ? $self->{config}->get_provider_base($target_provider) : undef;
            if ($stored_base) {
                $api_base = $stored_base;
            } else {
                require CLIO::Providers;
                my $provider_def = CLIO::Providers::get_provider_resolved($target_provider, $self->{config});
                $api_base = $provider_def ? $provider_def->{api_base} : $self->_effective_api_base();
            }
        }
    } else {
        $api_base = $self->_effective_api_base();
    }

    # Resolve local_model/local-model sentinel to the actual model name
    # before capability lookup. _resolve_local_model queries /v1/models
    # on the running server to get the real model id. This lets MCM
    # match the actual model name (for static maps, heuristics, and
    # /v1/models matching) instead of passing the literal sentinel that
    # nothing recognizes. Cache the resolution to avoid re-querying
    # on every call when the result is already cached.
    if ($api_model =~ /^local[-_]model$/i && $api_base) {
        if ($self->{_local_model_resolution} && exists $self->{_local_model_resolution}{$api_base}) {
            $api_model = $self->{_local_model_resolution}{$api_base} if $self->{_local_model_resolution}{$api_base};
        } elsif ($self->{_local_model_resolution}{$api_base} = $self->_resolve_local_model($api_base, $api_model)) {
            $api_model = $self->{_local_model_resolution}{$api_base};
        }
    }
    # Update cache key to use resolved model name if sentinel was resolved
    if ($eff_provider && $api_model !~ /^local[-_]model$/i) {
        $model = "$eff_provider/$api_model";
    }

    # Check cache first (cache by full model name including provider prefix).
    # Placed AFTER sentinel resolution so the cache key is the resolved name.
    if ($self->{_model_capabilities_cache} &&
        $self->{_model_capabilities_cache}{$model}) {
        log_debug('APIManager', "Model caps for $model (cached): prompt=" . ($self->{_model_capabilities_cache}{$model}{max_prompt_tokens} // 'undef') . ", ctx_window=" . ($self->{_model_capabilities_cache}{$model}{max_context_window_tokens} // 'undef'));
        return $self->_caps_with_overrides($self->{_model_capabilities_cache}{$model}, $model);
    }

    # Use MCM for all providers — it handles native APIs (Anthropic, Google),
    # static maps/local fetchers (llama.cpp, LM Studio), openai-compatible
    # /models fetches (OpenAI, OpenRouter, Vercel, KiloCode, OrcaRouter), and
    # heuristics for unknown models.
    # Resolve custom provider aliases (e.g. "nimo" -> "llama.cpp") so MCM
    # can look up the provider in its registry. Without this, get_provider
    # returns undef for custom aliases, $use_mcm stays 0, and the context
    # window falls back to DEFAULT_CONTEXT_WINDOW (128K) instead of the
    # actual runtime value from the server (e.g. 196K). This was the root
    # cause of premature trimming on custom llama.cpp providers.
    my $mcm_provider = $eff_provider;
    if ($eff_provider && $self->{config} && $self->{config}->can('resolve_custom_provider')) {
        my $base = $self->{config}->resolve_custom_provider($eff_provider);
        if ($base && $base ne $eff_provider) {
            $mcm_provider = $base;
            log_debug('APIManager', "Resolved custom provider '$eff_provider' -> '$mcm_provider' for MCM lookup");
        }
    }

    my $use_mcm = 0;
    if ($mcm_provider) {
        eval {
            require CLIO::Providers;
            my $pdef = CLIO::Providers::get_provider($mcm_provider);
            # Use MCM for: native APIs, providers with a dedicated
            # capability fetcher, local inference servers, OR any
            # apikey-based provider (the latter covers OpenAI, OpenRouter,
            # Vercel, Ollama Cloud, OrcaRouter, and KiloCode — all of
            # which expose an OpenAI-compatible /v1/models endpoint that
            # MCM's _fetch_openai_compatible_capabilities queries for
            # per-model context windows). Without this, these providers
            # skip MCM entirely and fall back to the generic provider-level
            # default (e.g. 128K), causing premature trimming on models
            # with larger windows (e.g. Vercel poolside/laguna-s-2.1 at 262K).
            $use_mcm = ($pdef && ($pdef->{native_api} || $pdef->{capability_fetcher} || $pdef->{local_inference} || ($pdef->{requires_auth} && $pdef->{requires_auth} eq 'apikey'))) ? 1 : 0;
        };
    }

    if ($use_mcm) {
        my $normalized = eval {
            require CLIO::Core::ModelCapabilitiesManager;
            my $mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => $self->{debug});
            # Pass the resolved base provider and the actual api_base so MCM
            # can query the correct server (critical for custom provider aliases
            # like "nimo" where the api_base differs from the base provider's).
            # Pass the original provider name, not the resolved base: MCM
            # resolves aliases itself, and the alias is what selects the
            # credential and the endpoint. Passing the base name here made
            # an Anthropic alias ('anthropic_azure' -> 'anthropic') resolve
            # the base provider's key (or ANTHROPIC_AUTH_TOKEN) and send it
            # to the alias's host - a credential leak into the proxy.
            my $caps = $mcm->get_capabilities($eff_provider, $api_model, $api_base);
            log_debug('APIManager', "MCM get_capabilities for $eff_provider/$api_model (api_base=$api_base): " . ($caps ? "found" : "undef"));
            if ($caps) {
                # Cache stores RAW caps (without overrides). Overrides applied
                # at get_model_capabilities return point so runtime changes
                # to overrides are reflected immediately without cache
                # invalidation.
                my $n = {
                    max_prompt_tokens          => $caps->{max_prompt_tokens} || $caps->{context_window},
                    max_output_tokens          => $caps->{max_output_tokens},
                    max_context_window_tokens  => $caps->{context_window},
                    supports_tools              => $caps->{supports_tools},
                    supports_streaming          => $caps->{supports_streaming},
                    supports_vision             => $caps->{supports_vision},
                    supports_reasoning          => $caps->{supports_reasoning},
                    reasoning_mode              => $caps->{reasoning_mode},
                };
                $self->{_model_capabilities_cache} ||= {};
                $self->{_model_capabilities_cache}{$model} = $n;
                log_debug('APIManager', "MCM capability for $model: ctx=" . ($caps->{context_window} // 'undef')
                    . ", tools=" . ($caps->{supports_tools} // 'undef'));
                return $self->_caps_with_overrides($n, $model);
            }
            return undef;
        };
        if ($@) {
            log_debug('APIManager', "MCM failed for $model: $@");
        }
        return $normalized if defined $normalized && ref $normalized eq 'HASH';
    }

    # Final fallback: use provider-level default context window.
    # No more /models endpoint re-query or hardcoded per-provider
    # max_context_tokens values — default_context_window() resolves
    # through JSON defaults and then DEFAULT_CONTEXT_WINDOW /
    # DEFAULT_LOCAL_CONTEXT_WINDOW constants based on whether the
    # provider is a local inference server.
    require CLIO::Providers;
    my $eff_ctx = CLIO::Providers::default_context_window($mcm_provider);
    if ($eff_ctx && $eff_ctx > 0) {
        require CLIO::Core::Defaults;
        my $capabilities = {
            max_prompt_tokens          => $eff_ctx,
            max_output_tokens          => CLIO::Core::Defaults::DEFAULT_MAX_OUTPUT_TOKENS(),
            max_context_window_tokens  => $eff_ctx,
        };
        $self->{_model_capabilities_cache} ||= {};
        $self->{_model_capabilities_cache}{$model} = $capabilities;
        log_debug('APIManager', "Using default context window for $model: $eff_ctx");
        return $self->_caps_with_overrides($capabilities, $model);
    }

    log_debug('APIManager', "get_model_capabilities returning undef for $model");
    return undef;
}


=head2 _apply_capability_overrides($caps)

Apply user-configured capability overrides from config to a caps hashref.
Modifies $caps in place.

Numeric caps (cap_context_window, cap_max_output, cap_max_prompt) cap the
model's reported value: effective = min(model_value, override) when override > 0.
cap_context_window additionally caps max_prompt_tokens so the prompt budget
enforced by MessageValidator honors the user's intent (otherwise the cap
only affects max_prompt_tokens via max_context_window_tokens and the
validator still uses the uncapped model value).
When the model's value is undef (provider did not report it, or the
ModelCapabilitiesManager lookup failed) and the override is > 0, the override
is used as the value rather than allowing the chain of DEFAULT_* fallbacks to
win below.

Boolean forces (force_tools, force_vision, force_reasoning) replace the
model's reported value when set to 'on' or 'off'.

Session-only overrides (state->{api_config}{cap_*}) take precedence over
global config values.

=cut

sub _apply_capability_overrides {
    my ($self, $caps, $model) = @_;
    return $caps unless ref($caps) eq 'HASH';

    # Provider-reported input cap. Set when a provider rejected a request
    # with its real limit; applies to this model for the rest of the
    # session and (through ModelCapabilitiesManager) across sessions.
    # compute_prompt_budget caps the prompt budget to it.
    my $learned_limit;
    if (defined $model) {
        $learned_limit = $self->{_learned_input_limits}{$model};
    }
    if ($learned_limit && $learned_limit > 0) {
        my $current = $caps->{provider_input_limit};
        if (!defined $current || $learned_limit < $current) {
            $caps->{provider_input_limit} = $learned_limit;
        }
    }

    # Resolve effective values (session override > global config).
    # _session_api_config handles both shapes APIManager receives in
    # production and tests: the Session::State object directly (from
    # clio/Auth) and a wrapper exposing state(). The old code only
    # handled the wrapper, so in production --session caps and forces
    # were silently ignored.
    my %effective;
    my $session_overrides = $self->_session_api_config();
    for my $key (qw(cap_context_window cap_max_output cap_max_prompt
                    force_tools force_vision force_reasoning)) {
        my $val;
        if (exists $session_overrides->{$key}) {
            my $candidate = $session_overrides->{$key};
            $val = $candidate if defined $candidate;
        }
        unless (defined $val) {
            $val = $self->{config} ? $self->{config}->get($key) : undef;
        }
        $effective{$key} = $val;
    }

    # Apply numeric caps (also act as fallbacks when provider value is undef)
    if ($effective{cap_context_window} && $effective{cap_context_window} > 0) {
        my $cap = $effective{cap_context_window};
        my $current = $caps->{max_context_window_tokens};
        if (!defined $current) {
            log_debug('APIManager', sprintf(
                "Applying context_window fallback (no provider value): undef -> %d", $cap
            ));
            $caps->{max_context_window_tokens} = $cap;
        }
        elsif ($current > $cap) {
            log_debug('APIManager', sprintf(
                "Capping context_window: %d -> %d", $current, $cap
            ));
            $caps->{max_context_window_tokens} = $cap;
        }
        # Also cap max_prompt_tokens so MessageValidator's budget honors the cap.
        # max_prompt_tokens is what the validator actually uses; if the cap only
        # touches max_prompt_tokens (the field the proactive trim reads),
        # the user's intent is half-honored and prompts balloon back to model max.
        if (!defined $caps->{max_prompt_tokens} || $caps->{max_prompt_tokens} > $cap) {
            log_debug('APIManager', sprintf(
                "Capping max_prompt (from context_window cap): %s -> %d",
                defined $caps->{max_prompt_tokens} ? $caps->{max_prompt_tokens} : 'undef',
                $cap
            ));
            $caps->{max_prompt_tokens} = $cap;
        }
    }

    if ($effective{cap_max_output} && $effective{cap_max_output} > 0) {
        my $cap = $effective{cap_max_output};
        my $current = $caps->{max_output_tokens};
        if (!defined $current) {
            log_debug('APIManager', sprintf(
                "Applying max_output fallback (no provider value): undef -> %d", $cap
            ));
            $caps->{max_output_tokens} = $cap;
        }
        elsif ($current > $cap) {
            log_debug('APIManager', sprintf(
                "Capping max_output: %d -> %d", $current, $cap
            ));
            $caps->{max_output_tokens} = $cap;
        }
    }

    if ($effective{cap_max_prompt} && $effective{cap_max_prompt} > 0) {
        my $cap = $effective{cap_max_prompt};
        my $current = $caps->{max_prompt_tokens};
        if (!defined $current) {
            log_debug('APIManager', sprintf(
                "Applying max_prompt fallback (no provider value): undef -> %d", $cap
            ));
            $caps->{max_prompt_tokens} = $cap;
        }
        elsif ($current > $cap) {
            log_debug('APIManager', sprintf(
                "Capping max_prompt: %d -> %d", $current, $cap
            ));
            $caps->{max_prompt_tokens} = $cap;
        }
    }

    # Apply boolean forces
    for my $cap_name (qw(tools vision reasoning)) {
        my $force = $effective{"force_$cap_name"};
        next unless defined $force && $force ne '';

        my $forced_bool = ($force eq 'on') ? 1 : 0;
        my $key = "supports_$cap_name";
        if (defined $caps->{$key} && $caps->{$key} != $forced_bool) {
            log_debug('APIManager', sprintf(
                "Forcing %s: %s -> %s",
                $cap_name,
                $caps->{$key} ? 'on' : 'off',
                $force
            ));
        }
        $caps->{$key} = $forced_bool;
    }

    return $caps;
}

=head2 _caps_with_overrides($caps)

Return a copy of $caps with user-configured capability overrides applied.
Used to ensure all callers see the post-override values consistently even
when overrides change at runtime. Cache stores raw caps; this method applies
overrides on every read.

=cut

sub _caps_with_overrides {
    my ($self, $caps, $model) = @_;
    return undef unless ref($caps) eq 'HASH';
    my $copy = { %$caps };
    return $self->_apply_capability_overrides($copy, $model);
}

=head2 _resolve_local_model($api_base, $api_id)

Query /v1/models from a local llama.cpp server to resolve the actual
model name from the local_model/local-model sentinel.

When the user specifies C<llama.cpp/local_model> (or C<local-model>), the
real model name is unknown until the server is queried. This method hits
C</v1/models> and returns the first model's ID, stripping the C<.gguf>
extension if present.

Only queries localhost addresses to avoid hitting remote servers.

Returns: resolved model name string, or undef if resolution fails.

=cut

sub _resolve_local_model {
    my ($self, $api_base, $api_id) = @_;

    # No localhost guard: the local_model sentinel only matches llama.cpp and
    # LM Studio defaults, so resolution is only triggered for local-style
    # providers. LAN-hosted llama.cpp servers (e.g.
    # http://192.168.1.50:9090) work the same as localhost for
    # capability lookup.
    return undef unless $api_base;

    my $models_url = $api_base;
    $models_url =~ s{/+$}{};
    $models_url =~ s{/chat/completions/?$}{};
    $models_url =~ s{/chat/?$}{};
    $models_url .= '/models';

    my $ua = $self->_get_shared_http_client(timeout => 5);
    my $resp = eval { $ua->get($models_url) };
    unless ($resp && $resp->is_success) {
        log_debug('APIManager', "_resolve_local_model fetch failed ($models_url): "
            . ($@ ? "eval: $@" : ($resp ? $resp->status_line : 'no response')));
        return undef;
    }

    my $data = safe_decode_json($resp->decoded_content);
    return undef unless $data;

    my $models = $data->{data} || [];
    return undef unless @$models;

    # Prefer a non-path-shaped id (basename only) so we can match it against
    # the /v1/models response during capability lookup. llama.cpp returns the
    # full filesystem path as the model id; using the basename lets us match
    # the same path-stripped value in get_model_capabilities.
    my $model_name = $models->[0]{id};
    return undef unless $model_name;

    $model_name =~ s/\.gguf$//i;
    $model_name =~ s{.*/}{};  # Strip any directory path (llama.cpp quirk)

    log_debug('APIManager', "Resolved local_model to: $model_name");
    return $model_name;
}

=head2 _detect_api_type_and_url

Internal method to detect API type and models URL from base URL

=cut

sub _detect_api_type_and_url {
    my ($self, $api_base) = @_;
    
    # Map of logical names to (type, models_url)
    my %api_configs = (
        'github_copilot' => ['github_copilot', 'https://api.githubcopilot.com/models'],
        'openai'         => ['openai', 'https://api.openai.com/v1/models'],
        'dashscope-cn'   => ['dashscope', 'https://dashscope.aliyuncs.com/compatible-mode/v1/models'],
        'dashscope-intl' => ['dashscope', 'https://dashscope-intl.aliyuncs.com/compatible-mode/v1/models'],
        'llama.cpp'      => ['llama.cpp', 'http://localhost:8080/v1/models'],
        'lmstudio'       => ['lmstudio', 'http://localhost:1234/v1/models'],
        'ollama_cloud'   => ['ollama_cloud', 'https://ollama.com/v1/models'],
        'openrouter'     => ['openrouter', 'https://openrouter.ai/api/v1/models'],
        'orca'           => ['orca', 'https://api.orcarouter.ai/v1/models'],
        'kilo'           => ['kilo', 'https://api.kilo.ai/api/gateway/models'],
    );
    
    # Check if it's a known logical name
    if (exists $api_configs{$api_base}) {
        return @{$api_configs{$api_base}};
    }
    
    # Try to detect provider from URL pattern using centralized registry
    my $provider_name = provider_from_url($api_base);

    # Map provider names to (api_type, models_url). Note: the models_url here
    # is only used as a fallback when the api_base supplied by the user lacks
    # a discernible URL pattern. For LAN-local llama.cpp/LM Studio deployments the
    # user-supplied api_base (e.g. http://max:8080/...) takes precedence and
    # these localhost URLs are not used.
    my %provider_models_urls = (
        'github_copilot' => ['github_copilot', 'https://api.githubcopilot.com/models'],
        'openai'         => ['openai', 'https://api.openai.com/v1/models'],
        'google'         => ['google', 'https://generativelanguage.googleapis.com/v1beta/models'],
        'openrouter'     => ['openrouter', 'https://openrouter.ai/api/v1/models'],
        'orca'           => ['orca', 'https://api.orcarouter.ai/v1/models'],
        'kilo'           => ['kilo', 'https://api.kilo.ai/api/gateway/models'],
        'minimax'        => ['minimax', 'https://api.minimax.io/v1/models'],
        'ollama_cloud'   => ['ollama_cloud', 'https://ollama.com/v1/models'],
        'lmstudio'       => ['lmstudio', 'http://localhost:1234/v1/models'],
        'llama.cpp'      => ['llama.cpp', 'http://localhost:8080/v1/models'],
    );

    if ($provider_name && exists $provider_models_urls{$provider_name}) {
        return @{$provider_models_urls{$provider_name}};
    }

    # Handle DashScope variants (unified under 'dashscope' provider)
    if ($api_base =~ m{dashscope.*\.aliyuncs\.com}i) {
        my $base_url = $api_base;
        $base_url =~ s{/+$}{};
        $base_url =~ s{/compatible-mode/v1.*$}{};
        return ('dashscope', "$base_url/compatible-mode/v1/models");
    }
    
    # Generic OpenAI-compatible API
    if ($api_base =~ m{^https?://}) {
        my $models_url = $api_base;
        $models_url =~ s{/+$}{};
        # Strip known chat/completions suffixes to get the base
        $models_url =~ s{/chat/completions$}{};
        $models_url =~ s{/completions$}{};
        if ($models_url =~ m{/v1$}) {
            $models_url .= "/models";
        } elsif ($models_url !~ m{/models$}) {
            $models_url .= "/models";
        }
        return ('generic', $models_url);
    }
    
    return (undef, undef);
}

=head2 validate_and_truncate_messages

Validates messages and truncates to fit within model token limits.
Delegates to CLIO::Core::API::MessageValidator.

=cut

sub validate_and_truncate_messages {
    my ($self, $messages, $model, $tools, %opts) = @_;
    
    $model ||= $self->get_current_model();
    my $caps = $self->get_model_capabilities($model);

    # Character count of the tool definitions in this request. The
    # chars/token ratio learned from the response has to describe the whole
    # prompt, tools included, or every message estimate is inflated by the
    # tool share. One encode of the same array the request already carries,
    # against a request measured in seconds.
    my $tool_chars = 0;
    if ($tools && ref($tools) eq 'ARRAY' && @$tools) {
        for my $tool (@$tools) {
            my $json = safe_encode_json($tool);
            $tool_chars += length($json) if defined $json;
        }
    }
    $self->{_request_tool_chars} = $tool_chars;

    # Trim inputs carried from the caller so a trim here compresses with the
    # same state the orchestrator's trim would: the active task, the active
    # todos, the unresolved items and the relevant LTM entries. Without them
    # this path built a thread summary whose "Current task:" line was empty.
    my $trim_context = (ref($opts{trim_context}) eq 'HASH') ? $opts{trim_context} : {};

    # Budget record for this request. validate_and_truncate fills it in
    # place, so the numbers reported by /context and the diagnostics are
    # the ones that were actually enforced here.
    my $plan = (ref($opts{context_plan}) eq 'HASH') ? $opts{context_plan} : {};

    my $result;
    if ($opts{already_validated} && %$plan) {
        # The caller already ran validate_and_truncate on this exact array
        # (the orchestrator trims before every API call, and alternation left
        # the array unchanged). Re-running it here was a second full token
        # estimate of the same bytes; the plan the caller enforced is reused.
        $result = $messages;
        log_debug('APIManager',
            "validate_and_truncate_messages: reusing caller-validated plan ("
            . scalar(@$result) . " messages, estimate "
            . ($plan->{estimated_after} // '?') . ")");
    } else {
        $result = validate_and_truncate(
            messages           => $messages,
            model_capabilities => $caps,
            tools              => $tools,
            token_ratio        => $self->{learned_token_ratio},
            config             => $self->{config},
            api_base           => $self->_effective_api_base(),
            debug              => $self->{debug},
            model              => $model,
            active_task        => $trim_context->{active_task}
                               // $self->{_active_task_for_trim} // '',
            active_todos       => $trim_context->{active_todos} || [],
            unresolved         => $trim_context->{unresolved}   || [],
            ltm_entries        => $trim_context->{ltm_entries}  || [],
            context_plan       => $plan,
        );
    }

    $plan->{tool_chars} = $tool_chars;

    # At-request composition of the array that will be serialized. The
    # trim plan describes the budget; this describes what filled it.
    require CLIO::Memory::TokenEstimator;
    $plan->{breakdown} = CLIO::Memory::TokenEstimator::estimate_messages_breakdown($result);
    $plan->{provider_input_limit} = $caps->{provider_input_limit}
        if $caps && $caps->{provider_input_limit};

    $self->{last_context_plan} = $plan;
    $self->{_last_trimmed_messages} = ($plan->{trimmed} ? $result : undef);

    return $result;
}

=head2 get_last_context_plan

Return the budget record for the most recent API request: context window,
prompt budget, tool tokens, effective limit, trim target, token estimate
before and after any proactive trim, and what the trim dropped.

Returns: HashRef, or an empty hashref before the first request.

=cut

sub get_last_context_plan {
    my ($self) = @_;
    return $self->{last_context_plan} || {};
}

=head2 record_payload_stats

Attach the serialized request size to the last context plan. Called once
the payload is built, so the record carries both the budgeted estimate and
what was actually serialized.

Arguments:
- $payload_chars: Character length of the serialized request body

=cut

sub record_payload_stats {
    my ($self, $payload_chars) = @_;
    return unless $self->{last_context_plan};
    $self->{last_context_plan}{payload_chars} = $payload_chars;
    return;
}

=head2 note_provider_input_limit($model, $limit)

Record the input limit a provider reported when it rejected a request.

Three effects, so the next request does not repeat the failure:
  1. the current session's capability cache for the model carries
     C<provider_input_limit>, which compute_prompt_budget caps the prompt
     budget to;
  2. the limit is remembered per model in C<_learned_input_limits> so it
     survives a capability cache refresh;
  3. it is persisted through ModelCapabilitiesManager, so a new session
     starts with the correct budget instead of rediscovering the limit.

Arguments:
- $model: model identifier (optional; defaults to the current model)
- $limit: input token limit reported by the provider

Returns: 1 if recorded, 0 otherwise

=cut

sub note_provider_input_limit {
    my ($self, $model, $limit) = @_;

    $model ||= $self->get_current_model();
    return 0 unless $model;
    return 0 unless $limit && $limit =~ /^\d+$/ && $limit > 0;

    # Monotonic within a session: nothing in a response proves the limit
    # went up, so a later larger report is a different route, not an
    # upgrade.
    my $known = $self->{_learned_input_limits}{$model};
    return 0 if defined $known && $known <= $limit;

    $self->{_learned_input_limits} ||= {};
    $self->{_learned_input_limits}{$model} = $limit;

    if ($self->{_model_capabilities_cache}{$model}) {
        $self->{_model_capabilities_cache}{$model}{provider_input_limit} = $limit;
    }

    # Persist through MCM using the same provider/model split the
    # capability lookup uses, so the disk entry is the one that will be
    # read next session.
    my ($provider, $api_model) = $self->_parse_model_provider($model);
    $provider ||= $self->_effective_provider();
    $api_model ||= $model;
    if ($provider) {
        eval {
            require CLIO::Core::ModelCapabilitiesManager;
            my $mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => $self->{debug});
            $mcm->set_provider_input_limit($provider, $api_model, $limit);
        };
        log_debug('APIManager', "Persisting provider input limit failed: $@") if $@;
    }

    log_debug('APIManager',
        "Provider input limit for $model capped to $limit tokens; "
        . "next request plans against it");
    return 1;
}

=head2 get_last_trimmed_messages

Returns the messages array from the most recent proactive trim, or undef
if no trimming occurred on the last API call. Used by WorkflowOrchestrator
to sync its @messages array with the trimmed version, preventing unbounded
growth that leads to aggressive reactive trimming.

=cut

sub get_last_trimmed_messages {
    my ($self) = @_;
    return $self->{_last_trimmed_messages};
}

=head2 _validate_tool_message_pairs

Validates tool call/result pairing. Delegates to MessageValidator.

=cut

sub _validate_tool_message_pairs {
    my ($self, $messages) = @_;
    return validate_tool_message_pairs($messages);
}

=head2 _preflight_validate_messages

Lightweight pre-flight validation. Delegates to MessageValidator.

=cut

sub _preflight_validate_messages {
    my ($self, $messages) = @_;
    return preflight_validate($messages);
}


sub _learn_from_api_response {
    my ($self, $usage, $messages, $tool_chars) = @_;
    
    return unless $usage && $messages;
    return unless $usage->{prompt_tokens};
    
    my $actual_tokens = $usage->{prompt_tokens};
    
    # Calculate total character count of messages
    my $total_chars = 0;
    for my $msg (@$messages) {
        $total_chars += CLIO::Memory::TokenEstimator::message_character_count($msg->{content});
        
        # Include tool_calls size
        if ($msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY') {
            for my $tc (@{$msg->{tool_calls}}) {
                my $json = encode_json($tc);
                $total_chars += length($json);
            }
        }
    }

    # Tool definitions count toward prompt_tokens but are not part of
    # $messages. Leaving them out makes the ratio read low by the tool
    # share of the prompt, and every later estimate inflated by that share.
    # The count must belong to the same request as $messages and $usage,
    # which is why the streaming path passes the value captured with its
    # context instead of reading the instance field.
    $total_chars += $tool_chars // $self->{_request_tool_chars} // 0;
    
    return if $total_chars == 0;  # Avoid division by zero
    
    # Calculate actual char/token ratio from this response
    my $actual_ratio = $total_chars / $actual_tokens;

    # Weight the observation by its size. A 200-token reply says almost
    # nothing about how this model tokenizes a 100K-token prompt; a full
    # prompt says almost everything. A fixed 20% step needed roughly
    # fifteen requests to converge, so a session spent its first turns
    # estimating with a ratio from a different model.
    my $old_ratio = $self->{learned_token_ratio};
    my $weight = $actual_tokens / ($actual_tokens + CLIO::Core::Defaults::TOKEN_RATIO_PRIOR_SAMPLE());
    my $new_ratio = ($old_ratio * (1 - $weight)) + ($actual_ratio * $weight);

    # Clamp only to reject a corrupt measurement. A ceiling below the
    # model's real ratio (it was 4.0; local models measure well above
    # that) is not conservative protection, it is a permanent
    # over-estimate that trims the conversation far too early.
    $new_ratio = CLIO::Core::Defaults::TOKEN_RATIO_MIN() if $new_ratio < CLIO::Core::Defaults::TOKEN_RATIO_MIN();
    $new_ratio = CLIO::Core::Defaults::TOKEN_RATIO_MAX() if $new_ratio > CLIO::Core::Defaults::TOKEN_RATIO_MAX();
    
    if ($self->{debug}) {
        printf STDERR "[DEBUG][APIManager] Token learning: actual=%d, chars=%d, ratio=%.2f, weight=%.2f, old_learned=%.2f, new_learned=%.2f\n",
            $actual_tokens, $total_chars, $actual_ratio, $weight, $old_ratio, $new_ratio;
    }
    
    $self->{learned_token_ratio} = $new_ratio;
    
    # Propagate learned ratio to TokenEstimator so ALL token estimation
    # across the codebase (ConversationManager trim, State trim, etc.)
    # benefits from the API feedback, not just MessageValidator
    require CLIO::Memory::TokenEstimator;
    CLIO::Memory::TokenEstimator::set_learned_ratio($new_ratio);
    
    return $new_ratio;
}

=head2 _model_uses_responses_api($model)

Check if a model should use the OpenAI Responses API (/responses) instead of
Chat Completions API (/chat/completions).

Uses the supported_endpoints data from the GitHub Copilot /models API.
Results are cached for efficiency.

Returns 1 if model uses Responses API, 0 otherwise.

=cut

sub _model_uses_responses_api {
    my ($self, $model) = @_;
    return 0 unless $model;
    
    # Only applies to GitHub Copilot provider
    my $provider = $self->_effective_provider();
    return 0 unless $provider;
    require CLIO::Providers;
    my $pdef = CLIO::Providers::get_provider_resolved($provider, $self->{config});
    return 0 unless $pdef && $pdef->{requires_auth} && $pdef->{requires_auth} eq 'copilot';
    
    # Cache the result per model to avoid repeated API lookups
    $self->{_responses_api_cache} ||= {};
    if (exists $self->{_responses_api_cache}{$model}) {
        return $self->{_responses_api_cache}{$model};
    }
    
    my $result = 0;
    eval {
        require CLIO::Core::GitHubCopilotModelsAPI;
        # Cache the models API instance for efficiency
        $self->{_copilot_models_api} ||= CLIO::Core::GitHubCopilotModelsAPI->new(
            api_key => $self->{api_key},
            debug => $self->{debug}
        );
        $result = $self->{_copilot_models_api}->model_uses_responses_api($model) ? 1 : 0;
    };
    if ($@) {
        log_debug('APIManager', "Failed to check Responses API support for $model: $@");
        $result = 0;
    }
    
    $self->{_responses_api_cache}{$model} = $result;
    log_debug('APIManager', "Model $model uses " . ($result ? "Responses" : "Chat Completions") . " API");
    return $result;
}

# Get max output tokens for a model from capabilities, with sensible fallback.
# NOTE: Uses $self->get_current_model() (full model with provider prefix) to
# avoid the prefix-collision bug where a stripped model name like
# "minimax/minimax-m2.7" gets mis-parsed as the CLIO "minimax" provider
# instead of the intended "openrouter" provider. Callers passing a raw
# $model should use _compute_budget_aware_max_output_tokens instead, which
# does the right thing.
sub _get_max_output_tokens {
    my ($self, $model) = @_;
    my $full_model = $self->get_current_model() || $model;
    my $caps = $self->get_model_capabilities($full_model);
    require CLIO::Core::Defaults;
    my $max = ($caps && $caps->{max_output_tokens}) ? $caps->{max_output_tokens} : CLIO::Core::Defaults::DEFAULT_MAX_OUTPUT_TOKENS();
    # Force numeric context with +0 so JSON::XS encodes as integer (not string)
    # when the value came from a JSON-decoded cache file.
    return $max + 0;
}

# Compute a budget-aware max_tokens/max_output_tokens that accounts for the
# actual input size, preventing the input_tokens + output_tokens from
# exceeding the model's context window.
#
# Returns: min(model_max_output, context_window - estimated_input_tokens - safety_buffer)
#
# This is the safety net for context overflow: even if the trimming
# (validate_and_truncate) leaves more input than expected, this caps the
# output budget so input + output <= context_window - buffer.
#
# Uses $self->get_current_model() (full model name) for capability lookup
# to avoid the prefix-collision bug (see _get_max_output_tokens).
sub _compute_budget_aware_max_output_tokens {
    my ($self, $messages) = @_;

    my $full_model = $self->get_current_model();
    return $self->_get_max_output_tokens($full_model) unless $full_model;

    my $caps = $self->get_model_capabilities($full_model);
    require CLIO::Core::Defaults;

    # If we have no caps at all, fall back to the default (which itself
    # falls back to DEFAULT_MAX_OUTPUT_TOKENS when caps are missing).
    my $max_output = ($caps && $caps->{max_output_tokens})
        ? $caps->{max_output_tokens} : CLIO::Core::Defaults::DEFAULT_MAX_OUTPUT_TOKENS();
    my $context_window = ($caps && ($caps->{max_context_window_tokens}
                                 || $caps->{context_window}
                                 || $caps->{max_prompt_tokens}))
        || CLIO::Core::Defaults::DEFAULT_CONTEXT_WINDOW();

    return $max_output + 0 unless $context_window > 0 && $max_output > 0;

    # Estimate the actual input token count from the messages we are about
    # to send. This is the key difference from _get_max_output_tokens: we
    # reserve space for the actual prompt, not just the model's theoretical
    # max output.
    my $input_tokens = 0;
    eval {
        require CLIO::Memory::TokenEstimator;
        $input_tokens = CLIO::Memory::TokenEstimator::estimate_messages_tokens($messages);
    };
    if ($@) {
        log_debug('APIManager',
            "_compute_budget_aware_max_output_tokens: TokenEstimator failed: $@, falling back to raw max_output");
        return $max_output + 0;
    }

    # Estimation buffer: same formula as compute_prompt_budget. Covers token
    # estimation error, per-message overhead not captured by the char
    # heuristic, and provider-specific formatting tokens.
    my $est_buffer = CLIO::Core::Defaults::OUTPUT_ESTIMATION_BUFFER()
                   + int($context_window * CLIO::Core::Defaults::OUTPUT_ESTIMATION_BUFFER_PCT());
    my $buffer_cap = CLIO::Core::Defaults::OUTPUT_ESTIMATION_BUFFER_MAX();
    $est_buffer = $buffer_cap if $est_buffer > $buffer_cap;

    # Available for output = context - input - buffer
    my $available_for_output = $context_window - $input_tokens - $est_buffer;

    # If the budget is already very tight (input nearly fills context), don't
    # shrink the output below a reasonable minimum — the trimming path
    # (validate_and_truncate) should have handled that. Return the raw
    # max_output so we at least get *some* response.
    my $budget_aware = $available_for_output < $max_output ? $available_for_output : $max_output;

    if ($budget_aware < 1000) {
        log_debug('APIManager',
            sprintf("Budget-aware max_tokens very low ($budget_aware) for %s; input=%d ctx=%d max_out=%d — returning raw max_output",
                $full_model, $input_tokens, $context_window, $max_output));
        return $max_output + 0;
    }

    log_debug('APIManager',
        sprintf("Budget-aware max_tokens for %s: min(%d, %d - %d - %d) = %d",
            $full_model, $max_output, $context_window, $input_tokens, $est_buffer, $budget_aware));

    return $budget_aware + 0;
}

=head2 _build_responses_api_payload($messages, $model, $endpoint_config, %opts)

Build a payload for the OpenAI Responses API format.
This is fundamentally different from the Chat Completions API:
- Uses 'input' array instead of 'messages'
- System messages become role 'developer'
- Tool results use 'function_call_output' type
- Assistant tool calls use 'function_call' type
- Uses max_output_tokens instead of max_tokens
- Includes reasoning, truncation, store, include fields

=cut

sub _build_responses_api_payload {
    my ($self, $messages, $model, $endpoint_config, %opts) = @_;
    
    my $stream = $opts{stream} || 0;
    
    # Convert messages to Responses API input format
    my @input = ();
    my @pending_tc = ();

    my $flush_tc = sub {
        push @input, map {{
            type => 'function_call', name => $_->{function}{name},
            arguments => $_->{function}{arguments} // '{}', call_id => $_->{id},
        }} @pending_tc;
        @pending_tc = ();
    };

    for my $msg (@$messages) {
        my $role = $msg->{role} || 'user';
        my $content = $msg->{content} || '';

        if ($role eq 'system') {
            push @input, { role => 'developer', content => [{ type => 'input_text', text => $content }] };
        }
        elsif ($role eq 'user') {
            my @parts;
            if (ref($content) eq 'ARRAY') {
                # Multimodal content: array of text/image parts
                for my $part (@$content) {
                    if ($part->{type} eq 'text') {
                        push @parts, { type => 'input_text', text => $part->{text} };
                    }
                    elsif ($part->{type} eq 'image_url') {
                        push @parts, { type => 'input_image', image_url => $part->{image_url}{url} };
                    }
                }
            } else {
                push @parts, { type => 'input_text', text => $content };
            }
            push @input, { role => 'user', content => \@parts };
        }
        elsif ($role eq 'assistant') {
            $flush_tc->() if @pending_tc;
            @pending_tc = @{$msg->{tool_calls}} if $msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY';

            # Round-trip reasoning items. The Responses API requires the
            # complete reasoning item (with encrypted_content) be sent back
            # as input on the next turn so the model can resume from the same
            # reasoning state. We accept two shapes on the assistant message:
            #   1. reasoning_blocks (arrayref of native provider blocks -
            #      Anthropic thinking, Google thought, etc.)
            #   2. responses_reasoning_items (arrayref of pre-shaped Responses
            #      API items captured from response.output_item.done)
            if ($msg->{responses_reasoning_items} && ref($msg->{responses_reasoning_items}) eq 'ARRAY') {
                for my $ri (@{$msg->{responses_reasoning_items}}) {
                    next unless ref($ri) eq 'HASH';
                    next unless ($ri->{type} // '') eq 'reasoning';
                    next unless defined $ri->{encrypted_content};
                    # Phase field (commentary/final_answer) must be preserved
                    # verbatim. This is what the Responses API uses to
                    # distinguish preambles before tool calls from final
                    # answers after the last tool result.
                    my $item = {
                        type              => 'reasoning',
                        encrypted_content => $ri->{encrypted_content},
                    };
                    $item->{id}      = $ri->{id}      if $ri->{id};
                    $item->{summary} = $ri->{summary} if $ri->{summary};
                    $item->{phase}   = $ri->{phase}   if defined $ri->{phase};
                    push @input, $item;
                }
            }
            elsif ($msg->{reasoning_blocks} && ref($msg->{reasoning_blocks}) eq 'ARRAY') {
                # If the model returns thinking blocks from a native provider
                # (Anthropic, Google), we don't have an encrypted_content
                # blob to send back, so we skip them for Responses API. The
                # reasoning.effort setting will be re-instructed on the next
                # turn via the reasoning param.
            }

            if (defined $content && length($content)) {
                push @input, {
                    role => 'assistant', type => 'message', id => 'msg_placeholder', status => 'completed',
                    content => [{ type => 'output_text', text => $content, annotations => [] }],
                };
            }
        }
        elsif ($role eq 'tool') {
            $flush_tc->() if @pending_tc;
            push @input, { type => 'function_call_output', call_id => $msg->{tool_call_id} || '', output => $content };
        }
    }
    $flush_tc->() if @pending_tc;
    
    # Build the Responses API payload.
    # Use budget-aware max_output_tokens so input + output never exceeds
    # the context window. _compute_budget_aware_max_output_tokens uses
    # get_current_model() internally, avoiding the prefix-collision bug.
    my $budget_limit = $self->_compute_budget_aware_max_output_tokens($messages);
    my $max_out = $opts{max_output_tokens} || $budget_limit;
    $max_out = $budget_limit if $max_out > $budget_limit;
    # Apply per-call override (set by the orchestrator on continuation retries
    # after API truncation). See _build_payload for the same pattern.
    if ($self->{_max_output_tokens_override} && $self->{_max_output_tokens_override} < $max_out) {
        $max_out = $self->{_max_output_tokens_override};
        log_debug('APIManager', sprintf(
            "Truncation retry: capping max_output_tokens to %d (override) for %s",
            $max_out, $model));
    }
    delete $self->{_max_output_tokens_override};

    my $payload = {
        model => $model,
        input => \@input,
        stream => $stream ? \1 : \0,
        max_output_tokens => $max_out,
        store => \0,
        truncation => 'disabled',
        include => ['reasoning.encrypted_content'],
    };
    
    # Configure reasoning - only for models that support it
    # ResponseHandler flags _no_reasoning when model rejects reasoning params
    if (!$self->{response_handler}{_no_reasoning}) {
        my $show_thinking = $self->{config} ? $self->{config}->get('show_thinking') : 0;
        my $thinking_mode = $self->{config} ? ($self->{config}->get('thinking_mode') // 'auto') : 'auto';
        # thinking_mode=auto: gate on show_thinking (legacy).
        # thinking_mode=enabled: force ON.
        # thinking_mode=disabled: skip the reasoning parameter entirely.
        if ($thinking_mode eq 'disabled') {
            # Skip - Responses API has no "disabled" type, only "enabled"
            # with effort. Omitting reasoning means no reasoning happens.
        }
        elsif ($thinking_mode eq 'enabled'
            || ($thinking_mode eq 'auto' && $show_thinking)) {
            my $thinking_effort = $self->{config} ? ($self->{config}->get('thinking_effort') // 'medium') : 'medium';
            # On truncation-retry continuations, reduce thinking effort to the
            # lowest level to free output tokens for actual response content.
            my $reduce = delete $self->{_reduce_thinking_override};
            if ($reduce) {
                $thinking_effort = 'low';
                log_debug('APIManager', "Truncation retry: reduced reasoning effort to 'low' (Responses API)");
            }
            my $reasoning_config = { effort => $thinking_effort };
            # summary: auto makes the model return reasoning text; only set
            # when the user actually wants to see it. With thinking_mode=auto
            # and show_thinking=0, or thinking_mode=enabled, we still
            # configure effort but skip the visible summary.
            if ($show_thinking) {
                $reasoning_config->{summary} = 'auto';
            }
            $payload->{reasoning} = $reasoning_config;
        }
    }
    
    # Add tools if provided - convert to Responses API format
    if ($opts{tools} && ref($opts{tools}) eq 'ARRAY' && @{$opts{tools}}) {
        my @resp_tools = ();
        for my $tool (@{$opts{tools}}) {
            if ($tool->{type} eq 'function') {
                push @resp_tools, {
                    type => 'function',
                    name => $tool->{function}{name},
                    description => $tool->{function}{description},
                    strict => \0,
                    parameters => $tool->{function}{parameters} || {},
                };
            }
        }
        $payload->{tools} = \@resp_tools if @resp_tools;
        log_debug('APIManager', "Responses API: Adding " . scalar(@resp_tools) . " tools");
    }
    
    # Responses API uses previous_response_id from the stateful marker (response.id)
    # Billing continuity - subsequent turns not re-charged
    # Skip if model has rejected previous_response_id (flagged by ResponseHandler)
    if (!$self->{response_handler}{_no_previous_response_id}) {
        my $prev_resp_id = $self->{response_handler}->get_stateful_marker_for_model($model);
        if (!$prev_resp_id && $self->{session} && $self->{session}{lastGitHubCopilotResponseId}) {
            $prev_resp_id = $self->{session}{lastGitHubCopilotResponseId};
        }
        if ($prev_resp_id) {
            $payload->{previous_response_id} = $prev_resp_id;
            log_debug('APIManager', "Responses API: previous_response_id=" . substr($prev_resp_id, 0, 30) . "...");
        }
    }
    
    # Sanitize the payload
    $payload = sanitize_payload($payload);
    
    log_debug('APIManager', "Responses API payload: model=$model, input_items=" . scalar(@input) . ", stream=$stream");
    
    return $payload;
}

# Helper: Prepare endpoint configuration and model
sub _prepare_endpoint_config {
    my ($self, %opts) = @_;
    
    my $model = $opts{model} // $self->get_current_model();
    
    # Parse provider prefix from model name (e.g., "github_copilot/gpt-4.1")
    my ($target_provider, $api_model) = $self->_parse_model_provider($model);
    
    my $endpoint_config;
    my $endpoint;

    my $current_provider = $self->_effective_provider();
    my $effective_base = $self->_effective_api_base();

    if ($target_provider && $target_provider ne $current_provider) {
        # Model specifies a different provider - resolve its config
        $endpoint_config = $self->_get_endpoint_config_for_provider($target_provider);
        
        # Check per-provider stored base, then provider default
        my $stored_base = $self->{config} ? $self->{config}->get_provider_base($target_provider) : undef;
        if ($stored_base) {
            $endpoint = $stored_base;
        } else {
            require CLIO::Providers;
            # Resolve custom provider to base type for default api_base lookup
            my $base_provider = $target_provider;
            if ($self->{config} && $self->{config}->can('resolve_custom_provider')) {
                $base_provider = $self->{config}->resolve_custom_provider($target_provider);
            }
            my $provider_def = CLIO::Providers::get_provider($base_provider);
            $endpoint = $provider_def ? $provider_def->{api_base} : $effective_base;
        }
    } else {
        # Use current provider config (session override wins when present)
        $endpoint_config = $self->get_endpoint_config();
        $endpoint = $effective_base;
    }
    
    # Resolve local_model/local-model sentinel for llama.cpp and LM Studio providers.
    # These providers use a placeholder model name; the real name comes from /v1/models.
    if ($target_provider && $api_model =~ /^local[-_]model$/i) {
        my $resolved = $self->_resolve_local_model($endpoint, $api_model);
        if ($resolved) {
            $api_model = $resolved;
            my $full_resolved = "$target_provider/$resolved";
            # Update config so get_current_model() returns the resolved name
            # Do NOT mark as user-set: the resolved name is dynamic and should
            # re-resolve if the server restarts with a different model.
            if ($self->{config} && $self->{config}->can('set')) {
                $self->{config}->set('model', $full_resolved, 0);
            }
            # Update session for persistence across restarts
            if ($self->{session}) {
                $self->{session}{selected_model} = $full_resolved;
            }
            log_debug('APIManager', "Resolved local_model to: $full_resolved");
        }
    }
    
    return {
        config => $endpoint_config,
        endpoint => $endpoint,
        model => $api_model,
        target_provider => $target_provider // $current_provider,
    };
}

=head2 _parse_model_provider($model)

Parse provider prefix from a model name.

Handles formats:
  - "github_copilot/gpt-4.1" -> ("github_copilot", "gpt-4.1")
  - "openrouter/deepseek/deepseek-r1" -> ("openrouter", "deepseek/deepseek-r1")
  - "gpt-4.1" -> (undef, "gpt-4.1")

Returns: ($provider, $api_model_name)

=cut

sub _parse_model_provider {
    my ($self, $model) = @_;
    
    return (undef, $model) unless $model;
    
    # Check if model starts with a known CLIO provider name
    require CLIO::Providers;
    
    if ($model =~ m{^([a-z][a-z0-9_.-]*)/(.+)$}i) {
       my ($prefix, $rest) = ($1, $2);
       
       if (CLIO::Providers::provider_exists($prefix)) {
            # Some providers (NVIDIA NIM) use the provider name as part of the
            # genuine model ID namespace (e.g., "nvidia/llama-3.1-nemotron-nano-8b-v1").
            # For these providers, don't strip the prefix - return the full model name.
            my $provider_def = CLIO::Providers::get_provider($prefix);
            if ($provider_def && $provider_def->{keep_model_prefix}) {
                return ($prefix, $model);
            }
           return ($prefix, $rest);
       }
       
       # Check if it's a custom provider alias (e.g., 'anthropic_test')
       if ($self->{config} && $self->{config}->can('is_custom_provider') && 
           $self->{config}->is_custom_provider($prefix)) {
           return ($prefix, $rest);
       }
   }
    
    # No explicit provider prefix - caller uses current provider
    return (undef, $model);
}

=head2 _get_endpoint_config_for_provider($provider_name)

Get endpoint configuration for a specific provider (used for cross-provider routing).

=cut

sub _get_endpoint_config_for_provider {
    my ($self, $provider_name) = @_;
    
    # Resolve custom provider aliases to their base provider type
    # for endpoint config lookup (custom providers share the base
    # provider's endpoint structure but have their own API key/base).
    my $base_provider = $provider_name;
    if ($self->{config} && $self->{config}->can('resolve_custom_provider')) {
        $base_provider = $self->{config}->resolve_custom_provider($provider_name);
    }
    
    # Resolve API key for the target provider.
    # Custom providers store their key under their own name in api_keys.
    # When the target is the provider selected with --session, the session
    # key (set by the provider switch) takes precedence.
    my $api_key;
    my $session_provider = $self->session_config_value('provider');
    if (defined $session_provider && $session_provider eq $provider_name) {
        $api_key = $self->session_config_value('api_key');
    }
    $api_key = $self->{config}->get_provider_key($provider_name)
        unless defined $api_key && length $api_key;
    
    # For copilot auth providers, use OAuth token
    require CLIO::Providers;
    my $provider_def = CLIO::Providers::get_provider($base_provider);
    if ($provider_def && $provider_def->{requires_auth} && $provider_def->{requires_auth} eq 'copilot' && !$api_key) {
        eval {
            require CLIO::Core::GitHubAuth;
            my $auth = CLIO::Core::GitHubAuth->new(debug => $self->{debug});
            $api_key = $auth->get_copilot_token();
            # Track if using exchanged token for header requirements
            $self->{using_exchanged_token} = $auth->{using_exchanged_token};
        };
    }
    
    $api_key ||= '';
    
    require CLIO::Providers;
    return CLIO::Providers::build_endpoint_config($base_provider, $api_key);
}

# Helper: Prepare and trim messages
sub _prepare_messages {
    my ($self, $input, %opts) = @_;
    
    # Accept messages array override
    my $messages = $opts{messages};
    if (!$messages) {
        $messages = [ { role => 'user', content => $input } ];
    }
    
    # Trim message content (GitHub Copilot requirement)
    if ($messages && ref($messages) eq 'ARRAY') {
        for my $msg (@$messages) {
            if ($msg->{content}) {
                $msg->{content} =~ s/\s+$//;  # Remove trailing whitespace
            }
        }
    }
    
    return $messages;
}

# Helper: Build request payload
sub _build_payload {
    my ($self, $messages, $model, $endpoint_config, %opts) = @_;
    
    # Extract stream parameter (default false for non-streaming)
    my $stream = $opts{stream} || 0;
    
    # Determine max_tokens from capabilities or provider config.
    # Use budget-aware calculation so input + output never exceeds the
    # model's context window, even if trimming left more input than expected.
    my $budget_limit = $self->_compute_budget_aware_max_output_tokens($messages);
    my $max_tokens = $opts{max_tokens} || $budget_limit;
    $max_tokens = $budget_limit if $max_tokens > $budget_limit;
    # Apply per-call override (set by the orchestrator on continuation retries
    # after API truncation). Halves the output budget so the model has room
    # to produce remaining content without hitting the same token ceiling.
    if ($self->{_max_output_tokens_override} && $self->{_max_output_tokens_override} < $max_tokens) {
        $max_tokens = $self->{_max_output_tokens_override};
        log_debug('APIManager', sprintf(
            "Truncation retry: capping max_tokens to %d (override) for %s",
            $max_tokens, $model));
    }
    # Clear the override after applying so it doesn't persist across calls
    delete $self->{_max_output_tokens_override};
    
    # Build base payload.
    # CRITICAL: clone messages before assigning to payload. Provider-specific
    # transforms in adapt_request_for_endpoint (delete cache_control,
    # convert system->user) mutate message hashes IN PLACE. Without this
    # clone, those mutations corrupt the original @messages array held by
    # WorkflowOrchestrator — which is reused across iterations in the same
    # turn and can leak into the next turn's request. The clone is
    # shallow-deep: each message hash is copied, and nested arrayrefs that
    # provider transforms touch (tool_calls, content arrayref, reasoning
    # arrays) are copied too; string values are immutable and need no copy.
    my @cloned_messages;
    if ($messages && ref($messages) eq 'ARRAY') {
        # Reasoning echo policy, decided once for the request.
        #
        # reasoning_details carries continuity material for the reasoning
        # models that need it: signed blocks (Anthropic/Google through an
        # OpenAI-compatible gateway) and encrypted payloads are the model's
        # own state and must be echoed back verbatim, or tool-call
        # continuity breaks.
        #
        # A plain text block ({"type":"reasoning.text","text":"..."}) is
        # not that. It is the model's private thinking for a call that
        # already happened, it carries no signature, and echoing it bills
        # it as prompt tokens on every request. Measured: 54,338 tokens of
        # a 160,280-token prompt estimate (34%) in one session, 219,386
        # characters in a single request, 7.3M characters persisted in the
        # session file.
        #
        # Providers that require interleaved reasoning inside a tool loop
        # (MiniMax M2/M3) keep the plain text blocks; for everything else
        # only continuity-carrying blocks stay.
        my $echo_text_reasoning = ($endpoint_config && $endpoint_config->{minimax}) ? 1 : 0;
        my ($reasoning_blocks_dropped, $reasoning_blocks_kept) = (0, 0);
        for my $msg (@$messages) {
            next unless ref($msg) eq 'HASH';
            my $clone = { %$msg };
            # Clone nested arrays that provider transforms may mutate
            for my $key (qw(tool_calls reasoning_details reasoning_blocks responses_reasoning_items)) {
                if (ref($clone->{$key}) eq 'ARRAY') {
                    $clone->{$key} = [ @{$clone->{$key}} ];
                    # Clone nested hashes in tool_calls (function args)
                    if ($key eq 'tool_calls') {
                        for my $tc (@{$clone->{tool_calls}}) {
                            if (ref($tc) eq 'HASH') {
                                $tc = { %$tc };
                                # Drop CLIO's bookkeeping. This loop is the
                                # choke point every Chat Completions message
                                # passes through on its way into the request,
                                # so a key added to a tool_call hash anywhere
                                # upstream cannot reach the provider.
                                # @INTERNAL_TOOL_CALL_KEYS is the single list;
                                # add to it rather than to this loop.
                                delete @{$tc}{
                                    grep { exists $tc->{$_} } @INTERNAL_TOOL_CALL_KEYS
                                };
                                if (ref($tc->{function}) eq 'HASH') {
                                    $tc->{function} = { %{$tc->{function}} };
                                }
                            }
                        }
                    }
                }
            }
            # Clone content arrayref blocks (multimodal content parts)
            if (ref($clone->{content}) eq 'ARRAY') {
                $clone->{content} = [ map { ref($_) eq 'HASH' ? { %$_ } : $_ } @{$clone->{content}} ];
            }

            # reasoning_content is the model's private thinking for a call
            # that already happened. It is retained in session history for
            # display, but it must not be echoed back: DeepSeek documents
            # that it is rejected on input, and every provider bills it as
            # prompt tokens. Within a single turn this grew to 365,730
            # characters (~120k tokens) across 188 assistant messages in
            # one measured session, because history stripping only covered
            # messages loaded from disk, not the ones added during the
            # turn.
            #
            # reasoning_details holds the same thinking in block form; see
            # the echo policy above for which blocks survive.
            if (($clone->{role} // '') eq 'assistant') {
                delete $clone->{reasoning_content};

                if (ref($clone->{reasoning_details}) eq 'ARRAY' && @{$clone->{reasoning_details}}) {
                    my @kept;
                    for my $block (@{$clone->{reasoning_details}}) {
                        next unless ref($block) eq 'HASH';
                        my $load_bearing = $echo_text_reasoning
                            || (defined $block->{signature}         && length $block->{signature})
                            || (defined $block->{data}              && length $block->{data})
                            || (defined $block->{encrypted_content} && length $block->{encrypted_content});
                        if ($load_bearing) {
                            push @kept, $block;
                            $reasoning_blocks_kept++;
                        } else {
                            $reasoning_blocks_dropped++;
                        }
                    }
                    if (@kept) {
                        $clone->{reasoning_details} = \@kept;
                    } else {
                        delete $clone->{reasoning_details};
                    }
                }
            }

            push @cloned_messages, $clone;
        }

        if ($reasoning_blocks_dropped || $reasoning_blocks_kept) {
            log_debug('APIManager', 'reasoning_details: kept '
                . $reasoning_blocks_kept . ' continuity block(s), dropped '
                . $reasoning_blocks_dropped . ' text block(s)'
                . ($echo_text_reasoning ? ' (provider requires interleaved reasoning)' : ''));
        }
    }

    my $payload = {
        model => $model,
        messages => \@cloned_messages,
        max_tokens => $max_tokens,
    };

    # Only include sampling parameters when explicitly set. Letting the
    # provider (or the user via sampling_* config) decide avoids sending
    # unsolicited defaults like temperature=0.2 to APIs that reject them.
    for my $param (@SAMPLING_PARAMS) {
        $payload->{$param} = $opts{$param} if defined $opts{$param};
    }
    
    # Add stream flag if streaming
    if ($stream) {
        $payload->{stream} = \1;  # JSON true
        $payload->{stream_options} = { include_usage => \1 };
    }
    
    # Save currently used model to session for persistence
    # Use the full prefixed model (e.g., "minimax/MiniMax-M2.7") so that
    # --resume correctly routes to the right provider, not the stripped
    # API model name which loses the provider prefix.
    my $full_model = $self->get_current_model() || $model;
    if ($self->{session} && (!$self->{session}{selected_model} || $self->{session}{selected_model} ne $full_model)) {
        $self->{session}{selected_model} = $full_model;
        log_debug('APIManager', "Saving model to session: $full_model");
    }
    
    # Add copilot_thread_id for session continuity (GitHub Copilot requirement)
    if ($endpoint_config->{requires_copilot_headers}) {
        # copilot_thread_id and previous_response_id are GitHub Copilot
        # billing fields, only required for Copilot. adapt_request_for_endpoint
        # strips them for non-Copilot providers.
        if ($self->{session} && $self->{session}{session_id}) {
            $payload->{copilot_thread_id} = $self->{session}{session_id};
            log_debug('APIManager', "Including copilot_thread_id: $payload->{copilot_thread_id}");
        } else {
            log_debug('APIManager', "NO copilot_thread_id - session will be treated as NEW (charges AI Credits!)");
            log_debug('APIManager', "session=" . (defined $self->{session} ? "defined" : "undef") .
                         ", session_id=" . (defined $self->{session}{session_id} ? $self->{session}{session_id} : "undef"));
        }
    }

    # Add session_id for OpenRouter sticky routing / prompt-cache affinity.
    # When session_id is present, OpenRouter uses it directly as the sticky
    # routing key instead of deriving one from hashing the first system +
    # first non-system message. This preserves cache affinity across turns
    # where the message prefix varies (after trimming, resume, or projection
    # shifts). The CLIO session UUID provides a stable workflow identity
    # that survives retries, tool loops, continuation, and context trimming.
    # Only sent to OpenRouter-compatible endpoints — other providers do not
    # accept this top-level field.
    if ($endpoint_config->{openrouter}) {
        my $workflow_sid = $self->_get_workflow_session_id();
        if ($workflow_sid) {
            $payload->{session_id} = $workflow_sid;
            log_debug('APIManager', "Including OpenRouter session_id: $workflow_sid");
        }
    }

    # Add previous_response_id for GitHub Copilot billing continuity
    # Skip if model has rejected previous_response_id (flagged by ResponseHandler)
    if ($endpoint_config->{requires_copilot_headers} && !$self->{response_handler}{_no_previous_response_id}) {
        my $previous_response_id = $self->{response_handler}->get_stateful_marker_for_model($model);
        
        if ($previous_response_id) {
            $payload->{previous_response_id} = $previous_response_id;
            log_debug('APIManager', "Including previous_response_id (stateful_marker): " . substr($previous_response_id, 0, 20) . "...");
        } else {
            # FALLBACK: Try old lastGitHubCopilotResponseId if stateful_marker not found
            if ($self->{session} && $self->{session}{lastGitHubCopilotResponseId}) {
                $previous_response_id = $self->{session}{lastGitHubCopilotResponseId};
                $payload->{previous_response_id} = $previous_response_id;
                log_debug('APIManager', "Using response_id (lastGitHubCopilotResponseId): " . substr($previous_response_id, 0, 30) . "...");
            } else {
                # Only warn if this is NOT the first request AND we have no fallback
                my $is_first_request = scalar(grep { $_->{role} ne 'system' } @$messages) <= 1;
                if (!$is_first_request) {
                    log_debug('APIManager', "NO previous_response_id on turn 2+ - this will be charged as NEW request");
                    log_debug('APIManager', "FALLBACK not available: session=" . (defined $self->{session} ? "defined" : "undef") .
                                 ", lastGitHubCopilotResponseId=" .
                                 (defined $self->{session}{lastGitHubCopilotResponseId} ? $self->{session}{lastGitHubCopilotResponseId} : "undef") . "\n");
                }
            }
        }
    }
    # Add tools if provided
    if ($opts{tools} && ref($opts{tools}) eq 'ARRAY' && @{$opts{tools}}) {
        $payload->{tools} = $opts{tools};
        log_debug('APIManager', "Adding " . scalar(@{$opts{tools}}) . " tools to request");
    }
    
    # Adapt payload for specific endpoint
    $payload = $self->adapt_request_for_endpoint($payload, $endpoint_config);
    
    # Sanitize entire payload to remove problematic UTF-8 characters
    $payload = sanitize_payload($payload);
    
    # Log session continuity fields for billing tracking
    if ($self->{debug}) {
        log_debug('APIManager', "BILLING CONTINUITY CHECK:");
        log_debug('APIManager', "copilot_thread_id: " . ($payload->{copilot_thread_id} || "NOT SET"));
        log_debug('APIManager', "previous_response_id: " . ($payload->{previous_response_id} || "NOT SET"));
        if (!$payload->{previous_response_id}) {
            log_debug('APIManager', "session ref: " . (ref($self->{session}) || "NOT AN OBJECT"));
            log_debug('APIManager', "lastGitHubCopilotResponseId: " . ($self->{session} ? ($self->{session}{lastGitHubCopilotResponseId} || "NOT SET") : "NO SESSION"));
        }
    }
    
    # DEBUG: Log last few messages
    if ($self->{debug} && $payload->{messages}) {
        my $msg_count = scalar(@{$payload->{messages}});
        my $stream_label = $stream ? "Streaming" : "Non-streaming";
        log_debug('APIManager', "$stream_label: Sending $msg_count messages");
        my $start = $msg_count > 4 ? $msg_count - 4 : 0;
        for (my $i = $start; $i < $msg_count; $i++) {
            my $msg = $payload->{messages}[$i];
            my $preview;
            if (ref($msg->{content}) eq 'ARRAY') {
                # Multimodal content: show text parts + image count
                my @text_parts = grep { $_->{type} eq 'text' } @{$msg->{content}};
                my $image_count = scalar(grep { $_->{type} eq 'image_url' } @{$msg->{content}});
                $preview = join(' ', map { $_->{text} // '' } @text_parts);
                $preview .= " [$image_count image(s)]" if $image_count > 0;
            } else {
                $preview = $msg->{content} // '';
            }
            $preview = substr($preview, 0, 60);
            $preview =~ s/\n/ /g;
            log_debug('APIManager', sprintf("  [%d] %s: %s%s",
                $i, $msg->{role}, $preview,
                (length($preview) >= 60 ? '...' : '')));
            if ($msg->{tool_calls}) {
                log_debug('APIManager', sprintf("       HAS %d tool_calls", scalar(@{$msg->{tool_calls}})));
            }
            if ($msg->{tool_call_id}) {
                log_debug('APIManager', sprintf("       tool_call_id=%s", substr($msg->{tool_call_id}, 0, 20)));
            }
        }
    }

    # Increment request sequence counter (always, for traceability).
    # The counter is monotonic per APIManager instance and survives
    # retries/continuations within a workflow. It is reset by set_session().
    $self->{_request_seq}++;

    # Cache diagnostics: compute and log fingerprints of the stable
    # request prefix components. Only runs when debugging is enabled —
    # SHA-256 of the system prompt (often ~50KB) is O(n) and we avoid
    # it on the hot path. Fingerprints are stored on $self so the
    # streaming/non-streaming response handler can enrich them with
    # cached_tokens and finish_reason.
    if ($self->{debug} && $payload->{messages}) {
        $self->_cache_diagnostics(\%opts, $payload, $model, $endpoint_config);
    }

    return $payload;
}

# Helper: Build HTTP request with headers
sub _build_request {
    my ($self, $endpoint, $endpoint_config, $json, $is_streaming, $opts) = @_;
    $opts ||= {};
    
    # Construct final endpoint URL
    my $final_endpoint = $endpoint;
    
    # GitHub Copilot: Route to correct API endpoint based on model capabilities
    if ($endpoint_config->{requires_copilot_headers}) {
        # Check if model uses Responses API (codex models, etc.)
        my $use_responses = $self->{_current_request_uses_responses} || 0;
        my $path = $use_responses ? '/responses' : '/chat/completions';
        $final_endpoint =~ s{/$}{};
        $final_endpoint .= $path;
        
        if ($self->{debug}) {
            my $stream_label = $is_streaming ? "streaming" : "non-streaming";
            my $api_type = $use_responses ? "Responses API" : "Chat Completions";
            log_debug('APIManager', "GitHub Copilot $stream_label $api_type endpoint: $final_endpoint");
        }
    } elsif ($endpoint_config->{path_suffix} && 
             $endpoint !~ m{\Q$endpoint_config->{path_suffix}\E$}) {
        $final_endpoint .= $endpoint_config->{path_suffix};
    }
    
    my $req = HTTP::Request->new('POST', $final_endpoint);
    
    # Set authentication header using endpoint-specific configuration
    $req->header($endpoint_config->{auth_header} => $endpoint_config->{auth_value});
    $req->header('Content-Type' => 'application/json');
    
    # Streaming requests need Accept header
    if ($is_streaming) {
        $req->header('Accept' => '*/*');
    }
    
    # Add GitHub Copilot-specific headers
    if ($endpoint_config->{requires_copilot_headers}) {
        my $tool_call_iteration = $opts->{tool_call_iteration} || 1;
        my $initiator = $tool_call_iteration <= 1 ? 'user' : 'agent';
        
        # Generate per-request UUID for tracking
        my $request_id = uuid_v4();
        
        # Required headers per VS Code Copilot Chat reference
        $req->header('X-GitHub-Api-Version'  => COPILOT_API_VERSION);
        $req->header('X-Request-Id'          => $request_id);
        $req->header('User-Agent'            => 'CLIO/2.0.0');
        $req->header('OpenAI-Intent'         => 'conversation-agent');
        $req->header('X-Interaction-Type'    => 'conversation-agent');
        $req->header('X-Agent-Task-Id'       => $request_id);
        $req->header('X-Initiator'           => $initiator);

        # Editor identification headers (always required per reference)
        $req->header('Editor-Version'               => COPILOT_EDITOR_VERSION);
        $req->header('Editor-Plugin-Version'        => COPILOT_PLUGIN_VERSION);
        $req->header('Copilot-Language-Server-Version' => COPILOT_LS_VERSION);
        $req->header('VScode-SessionId'             => $self->{_copilot_session_id});
        $req->header('VScode-MachineId'             => $self->{_copilot_machine_id});
        $req->header('Openai-Organization'          => 'github-copilot');
        
        log_debug('APIManager', "Copilot headers: initiator=$initiator, request_id=$request_id");
    }
    
    # Add OpenRouter-specific headers
    # Required for app identification (prevents 401 errors)
    if ($final_endpoint =~ m{openrouter\.ai}i) {
        $req->header('HTTP-Referer' => 'https://github.com/SyntheticAutonomicMind/CLIO');
        $req->header('X-Title' => 'CLIO');

        # x-session-id header mirrors the top-level session_id in the
        # request body. Per OpenRouter docs: "If both are provided, the body
        # value takes precedence." The header is supplementary and covers
        # non-Chat Completions endpoints (embeddings, TTS, etc.) that
        # don't accept a body field. The value is stable per CLIO workflow.
        my $or_session = $self->_get_workflow_session_id();
        if ($or_session) {
            $req->header('x-session-id' => $or_session);
        }
    }
    
    # Apply provider extra headers (e.g., anthropic-version for Anthropic-compatible proxies)
    if ($endpoint_config && $endpoint_config->{extra_headers} && ref($endpoint_config->{extra_headers}) eq 'HASH') {
        for my $header (keys %{$endpoint_config->{extra_headers}}) {
            $req->header($header => $endpoint_config->{extra_headers}{$header});
        }
    }
    
    $req->content($json);
    
    return ($req, $final_endpoint);
}

=head2 _interruptible_rate_wait($self, $seconds, $label)

Sleep for up to C<$seconds>, checking for a user interrupt (ESC) on every
1-second chunk. Used by the pre-request rate-limiter wait path so that
long rate-limit waits remain responsive to user input.

Arguments:
  $self    - APIManager instance
  $seconds - Total seconds to sleep (0 or negative = no-op)
  $label   - Short string for log lines ("rate limit", "model switch", etc.)

Returns: nothing.

=cut

sub _interruptible_rate_wait {
    my ($self, $seconds, $label) = @_;

    return unless $seconds && $seconds > 0;

    log_debug('APIManager', "Waiting ${seconds}s before $label...");
    my $remaining = $seconds;
    while ($remaining > 0) {
        my $chunk = ($remaining > 1) ? 1 : $remaining;
        sleep($chunk);
        $remaining -= $chunk;

        # Check for user interrupt during the wait. The Interrupt module's
        # ALRM handler sets a flag every 250ms; checking here between 1s
        # chunks keeps rate-limit waits responsive to ESC.
        if (eval { CLIO::Core::Interrupt::pending(session => $self->{session}) }
            || eval { CLIO::Core::Interrupt::check(session => $self->{session}) }) {
            log_debug('APIManager', "$label wait interrupted by user");
            last;
        }
    }
    log_debug('APIManager', "$label delay complete");
}

# Apply rate limiting: broker coordination, local delay, and cooldown.
#
# Shared preamble for send_request and send_request_streaming.
# Handles broker slot acquisition, inter-request delay, and rate limit cooldown.
# Sets response_handler broker_request_id for later release.
#
sub _apply_rate_limiting {
    my ($self) = @_;

    # Broker-based rate limiting coordination (for multi-agent scenarios)
    my $broker_request_id;
    if ($self->{broker_client}) {
        local $SIG{PIPE} = 'IGNORE';
        # Pass the resolved model + estimated pending input tokens so the
        # broker's per-model ITPM sliding window (aggregated across all
        # connected agents) can gate this slot. Without model/pending the
        # broker only sees RPM-style pressure and cannot prevent
        # UserByModelByMinuteUncachedInputTokens errors when multiple
        # agents share an account.
        my $pending_for_broker = 0;
        eval {
            require CLIO::Memory::TokenEstimator;
            $pending_for_broker = CLIO::Memory::TokenEstimator::estimate_messages_tokens($self->{_pending_messages_for_broker} // []);
        };
        my $model_for_broker = $self->{_pending_model_for_broker};
        my %slot_opts;
        $slot_opts{model}          = $model_for_broker if defined $model_for_broker;
        $slot_opts{pending_tokens} = $pending_for_broker if $pending_for_broker > 0;
        $slot_opts{provider}       = $self->{_pending_provider_for_broker} if defined $self->{_pending_provider_for_broker};
        my $slot_result = $self->{broker_client}->wait_for_api_slot(120, %slot_opts);
        $broker_request_id = $slot_result->{request_id};

        if (!$slot_result->{success}) {
            log_debug('APIManager', "Broker rate limit timeout after $slot_result->{waited}s, proceeding anyway");
        } elsif ($slot_result->{waited} > 0) {
            log_debug('APIManager', "Broker granted API slot after waiting " . sprintf("%.2f", $slot_result->{waited}) . "s");
        }
    }

    # Local rate limit prevention when broker not available
    if (!$self->{broker_client} && defined $self->{last_request_time}) {
        my $now = Time::HiRes::time();
        my $elapsed = $now - $self->{last_request_time};
        my $min_delay = $self->{response_handler}{_dynamic_min_delay} // 1.0;

        if ($elapsed < $min_delay) {
            my $wait = $min_delay - $elapsed;
            log_debug('APIManager', "Rate limit prevention: waiting " . sprintf("%.3f", $wait) . "s");
            Time::HiRes::sleep($wait);
        }
    }

    # Record timestamp BEFORE request
    $self->{last_request_time} = Time::HiRes::time();

    # Store broker_request_id for later release
    $self->{response_handler}->set_broker_request_id($broker_request_id);

    # Local rate limit cooldown (only when NOT using broker)
    if (!$self->{broker_client} && time() < ($self->{response_handler}{rate_limit_until} // 0)) {
        my $wait = int($self->{response_handler}{rate_limit_until} - time()) + 1;
        log_debug('APIManager', "Rate limited. Waiting ${wait}s before retry...");
        for (my $i = $wait; $i > 0; $i--) {
            log_debug('APIManager', "Retrying in ${i}s...") if !($i % 5);
            sleep(1);
        }
        log_debug('APIManager', "Rate limit cleared. Sending request...");
    }
}

# Shared pre-request pipeline for send_request and send_request_streaming.
#
# Handles: rate limiting, endpoint config, throttling, message preparation,
# validation/truncation, native provider dispatch, payload building, JSON
# encoding, preflight validation, and HTTP request construction.
#
# Args:
#   $input   - User input text
#   %opts    - Request options (messages, tools, model, etc.)
#              is_streaming => 1/0 (required)
#              on_chunk, on_tool_call, on_thinking => callbacks (streaming only)
#
# Returns hashref:
#   On native provider dispatch: { native_result => $result }
#   On error: { error_result => $result }
#   On success: { req, final_endpoint, endpoint_config, model, messages,
#                 json, payload, provider_label, use_responses_api }
#
sub _prepare_api_request {
    my ($self, $input, %opts) = @_;

    my $is_streaming = delete $opts{is_streaming} || 0;

    # Get endpoint-specific configuration
    my $ep = $self->_prepare_endpoint_config(%opts);
    my $endpoint_config = $ep->{config};
    my $endpoint = $ep->{endpoint};
    my $model = $ep->{model};
    my $target_provider = $ep->{target_provider};

    # Prepare and trim messages so the broker ITPM check sees a realistic
    # pending token estimate (post-trim, not the raw user input).
    my $messages = $self->_prepare_messages($input, %opts);

    # Expose context for _apply_rate_limiting -> broker wait_for_api_slot.
    # The broker uses these to compute ITPM-aware slot delay across all
    # connected agents (prevents sub-agent fanout from blowing
    # UserByModelByMinuteUncachedInputTokens).
    $self->{_pending_messages_for_broker} = $messages;
    $self->{_pending_model_for_broker}    = $model;
    # Pass the target provider so the broker can check per-provider rate
    # limit cooldowns (for multi-provider routing scenarios).
    $self->{_pending_provider_for_broker} = $target_provider
        ? lc($target_provider)
        : (defined $model ? ($self->provider_for_model($model) // undef) : undef);

    eval { $self->_apply_rate_limiting(); };
    if ($@) {
        log_debug('APIManager', "_apply_rate_limiting failed: $@");
    }
    # Record the resolved model so release_broker_slot can forward
    # anthropic-ratelimit-* headers to the broker's per-model snapshot.
    $self->{response_handler}->set_last_request_model($model) if $self->{response_handler};

    # Proactive per-model throttle
    if (my $throttle_delay = $self->_model_throttle_check($model)) {
        log_debug('APIManager', sprintf("Proactive rate throttle for %s: %.1fs", $model, $throttle_delay));
        for (my $i = int($throttle_delay); $i > 0; $i--) { sleep(1); }
    }
    $self->_model_throttle_record($model);

    # Token-aware throttle (Anthropic ITPM/OTPM). Estimate the input tokens
    # for the upcoming request and let the input-token layer pace it.
    # Composes with the request-count throttle above - whichever wants the
    # bigger delay wins. Estimate is intentionally conservative; TokenEstimator
    # uses learned ratios fed from real API responses, and we leave a 70%
    # safety margin in `_model_input_token_throttle_check`.
    {
        my $pending_tokens = 0;
        eval {
            require CLIO::Memory::TokenEstimator;
            $pending_tokens = CLIO::Memory::TokenEstimator::estimate_messages_tokens($messages);
        };
        if ($@) {
            log_debug('APIManager', "TokenEstimator unavailable for input-token throttle check: $@");
            $pending_tokens = 0;
        }
        if (my $token_delay = $self->_model_input_token_throttle_check($model, $pending_tokens)) {
            log_debug('APIManager', sprintf("Proactive token throttle for %s: %.1fs (pending~%d tokens)",
                $model, $token_delay, $pending_tokens));
            for (my $i = int($token_delay); $i > 0; $i--) { sleep(1); }
        }
    }

    # Check for native provider (non-OpenAI-compatible API)
    my $native_provider = $self->_get_native_provider($target_provider);
    if ($native_provider) {
        my $result = $self->_send_native_streaming(
            $native_provider,
            $messages,
            $opts{tools},
            on_chunk     => $opts{_on_chunk},
            on_tool_call => $opts{_on_tool_call},
            on_thinking  => $opts{_on_thinking},
            model        => $model,
            %opts
        );
        return { native_result => $result };
    }

    # Strip non-standard 'name' field from tool messages (OpenAI rejects it)
    for my $msg (@$messages) {
        delete $msg->{name} if $msg->{role} && $msg->{role} eq 'tool' && exists $msg->{name};
    }

    if ($self->{debug}) {
        my $label = $is_streaming ? "Streaming to" : "Sending request to";
        log_debug('APIManager', "$label $endpoint");
        log_debug('APIManager', "Model: $model");
    }

    # A missing credential is permanent for providers that require one: no
    # retry, backoff, or provider rotation produces a key that was never
    # configured. With neither retryable nor error_type set, this fell
    # through to the generic retry path and consumed the entire session
    # error budget (12 attempts) before finally reporting, which then told
    # the user to start a new session because the counter was exhausted.
    #
    # Providers with requires_auth => 'none' (local inference) legitimately
    # have no key. Checking only $self->{api_key} made a session provider
    # override look unauthenticated because the field still held the
    # startup provider's credential.
    my $effective_provider = $self->_effective_provider();
    my $requires_key = 1;
    if ($effective_provider) {
        require CLIO::Providers;
        my $pdef = CLIO::Providers::get_provider_resolved($effective_provider, $self->{config});
        $requires_key = 0
            if $pdef && defined $pdef->{requires_auth} && $pdef->{requires_auth} eq 'none';
    }
    if ($requires_key && !$self->_effective_api_key()) {
        return { error_result => {
            success => 0,
            error => "Missing API key. Please configure a provider with /api provider <name> or set key with /api key <value>",
            retryable => 0,
            error_type => 'auth_failed'
        }};
    }

    # Validate and truncate messages against model token limits. The
    # orchestrator has already validated this array; when alternation left
    # the message count unchanged the caller's plan is reused instead of
    # re-estimating the same bytes (see validate_and_truncate_messages).
    my $full_model_for_caps = $self->get_current_model();
    my $pre_trim_count = scalar(@$messages);
    $messages = $self->validate_and_truncate_messages(
        $messages, $full_model_for_caps, $opts{tools},
        already_validated => $opts{already_validated},
        context_plan      => $opts{context_plan},
        trim_context      => $opts{trim_context},
    );

    # Store trimmed messages for orchestrator sync
    my $post_trim_count = scalar(@$messages);
    if ($post_trim_count < $pre_trim_count) {
        $self->{_last_trimmed_messages} = $messages;
        log_debug('APIManager', "Proactive trim: $pre_trim_count -> $post_trim_count messages");
    } else {
        $self->{_last_trimmed_messages} = undef;
    }

    # Strip non-standard 'name' field again (truncation may re-introduce messages)
    for my $msg (@$messages) {
        delete $msg->{name} if $msg->{role} && $msg->{role} eq 'tool' && exists $msg->{name};
    }

    # Check if model uses Responses API (codex models, etc.)
    my $use_responses_api = $self->_model_uses_responses_api($model);
    $self->{_current_request_uses_responses} = $use_responses_api;

    # Build request payload
    my $payload;
    if ($use_responses_api) {
        log_debug('APIManager', ($is_streaming ? "Streaming: " : "") . "Using Responses API for model: $model");
        $payload = $self->_build_responses_api_payload($messages, $model, $endpoint_config, %opts, stream => ($is_streaming ? 1 : 0));
    } else {
        $payload = $self->_build_payload($messages, $model, $endpoint_config, %opts, stream => ($is_streaming ? 1 : 0));
    }

    # Debug: dump payload summary
    if ($self->{debug}) {
        my $msg_key = $use_responses_api ? 'input' : 'messages';
        my $msg_count = scalar(@{$payload->{$msg_key} || []});
        my $tool_count = $payload->{tools} ? scalar(@{$payload->{tools}}) : 0;
        log_debug('APIManager', sprintf("Payload: %s %s, %d %s, %d tools -> %s",
            $payload->{model}, ($use_responses_api ? 'Responses' : 'ChatCompletions'),
            $msg_count, $msg_key, $tool_count, $endpoint));
    }

    # CLIO's internal tool_call keys are stripped in _build_payload's clone
    # loop, which every Chat Completions message passes through. The Responses
    # API path never copies them: _build_responses_api_payload constructs
    # fresh function_call items from name/arguments/call_id only.
    #
    # Pre-flight validation (Chat Completions only)
    if (!$use_responses_api) {
        my $preflight_errors = $self->_preflight_validate_messages($payload->{messages});
        if ($preflight_errors && @$preflight_errors) {
            my $error_summary = join('; ', @$preflight_errors);
            log_debug('APIManager', "Pre-flight validation failed: $error_summary");

            log_debug('APIManager', "Attempting auto-repair of message structure");
            $payload->{messages} = $self->_validate_tool_message_pairs($payload->{messages});

            my $post_repair_errors = $self->_preflight_validate_messages($payload->{messages});
            if ($post_repair_errors && @$post_repair_errors) {
                return { error_result => {
                    success => 0,
                    error => "Message structure validation failed after repair: " . join('; ', @$post_repair_errors),
                    retryable => 1,
                    retry_after => 0,
                    error_type => 'message_structure_error'
                }};
            }
            log_debug('APIManager', "Message structure repaired successfully");
        }
    }

    # Debug: dump tool_calls in payload
    if ($self->{debug} && $payload->{messages}) {
        for my $i (0 .. $#{$payload->{messages}}) {
            if ($payload->{messages}[$i]{tool_calls}) {
                require Data::Dumper;
                log_debug('APIManager', "Message $i tool_calls: " . Data::Dumper::Dumper($payload->{messages}[$i]{tool_calls}));
            }
        }
    }

    # Encode and validate JSON payload
    my $json = $self->_encode_payload_json($payload, $is_streaming);
    return { error_result => $json } if ref($json) eq 'HASH' && !$json->{success};

    # Last look before the body leaves the process. A 'scrub' result has
    # already been approved by the user and carries the replacement body.
    my $egress = $self->_credential_egress_review($json, 'chat request');
    if ($egress->{action} eq 'deny') {
        return { error_result => {
            success   => 0,
            error     => $egress->{error},
            retryable => 0,
            error_type => 'credential_egress_blocked',
            credential_labels => $egress->{labels},
        } };
    }
    $json = $egress->{body} if $egress->{action} eq 'scrub';

    # Create HTTP client with appropriate timeout for the provider tier.
    # The slow tier is derived from this request's output budget, so a local
    # model that legitimately runs for 15+ minutes is not cut off and
    # misreported as a provider drop. See _provider_http_timeout.
    # Use shared client for connection pooling (keep-alive)
    my $ua_timeout = $self->_provider_http_timeout(
        slow_api      => $endpoint_config->{slow_api},
        route_timeout => $endpoint_config->{route_timeout},
        max_tokens    => $payload->{max_tokens} // $payload->{max_completion_tokens}
                         // $payload->{max_output_tokens},
        provider_name => $endpoint_config->{name},
    );
    my $ua = $self->_get_shared_http_client(
        timeout  => $ua_timeout,
        agent    => 'GitHubCopilotChat/0.22.4',
        ssl_opts => { verify_hostname => 1 }
    );

    # Build HTTP request with headers
    my ($req, $final_endpoint) = $self->_build_request($endpoint, $endpoint_config, $json, $is_streaming, \%opts);

    # Determine provider label for logging
    my $provider_label = $endpoint_config->{minimax} ? 'MiniMax' :
                         $endpoint_config->{requires_copilot_headers} ? 'GitHub Copilot' :
                         $endpoint_config->{openrouter} ? 'OpenRouter' :
                         $endpoint_config->{google} ? 'Google' :
                         $endpoint_config->{anthropic} ? 'Anthropic' :
                         $endpoint_config->{nvidia} ? 'NVIDIA' : 'API';

    # Log full request to debug log
    $self->_log_api_request($req, $final_endpoint, $provider_label, $model, $json, $is_streaming, $use_responses_api);

    return {
        req              => $req,
        ua               => $ua,
        final_endpoint   => $final_endpoint,
        endpoint_config  => $endpoint_config,
        model            => $model,
        messages         => $messages,
        # Captured with the request. The ratio measurement pairs these tool
        # characters with this request's prompt_tokens, so reading the
        # instance field at learn time could pair them with a later request
        # in a streaming session.
        tool_chars       => $self->{_request_tool_chars} // 0,
        json             => $json,
        payload          => $payload,
        provider_label   => $provider_label,
        use_responses_api => $use_responses_api,
        timeout          => $ua_timeout,
    };
}

# Log JSON encoding/validation errors to /tmp/clio_json_errors.log
=head2 _encode_payload_json($payload, $is_streaming)

Encode payload hash to JSON, validate round-trip. Returns JSON string on success
or error hashref on failure.

=cut

sub _encode_payload_json {
    my ($self, $payload, $is_streaming) = @_;

    my $json;
    eval { $json = encode_json($payload); };
    if ($@) {
        $self->_log_json_error("JSON Encoding Failure", $@, $payload);
        my $err = "Failed to encode request as JSON: $@";
        return $is_streaming ? { success => 0, error => $err }
                             : $self->_error($err);
    }

    eval { decode_json($json); };
    if ($@) {
        $self->_log_json_error("JSON Validation Failure", $@, undef, $json);
        my $err = "Generated invalid JSON: $@";
        return $is_streaming ? { success => 0, error => $err }
                             : $self->_error($err);
    }

    # Record the serialized size with the budget record for this request.
    # Free here: the body has just been encoded.
    $self->record_payload_stats(length($json));

    return $json;
}

=head2 set_credential_egress_decider($coderef)

Install a callback that decides what to do when an outbound body carries a
configured credential. The callback receives C<< (\@labels, $what) >> and
returns C<'once'> to scrub this request, C<'all'> to scrub this and later
requests in the conversation, or C<'deny'> to refuse.

APIManager sits below the UI layer and has no way to prompt. The
orchestrator owns the terminal, so it installs the decider. Without one,
the guard denies, which is the safe default for sub-agents, C<--input>
runs, and embedded callers.

=cut

sub set_credential_egress_decider {
    my ($self, $decider) = @_;
    $self->{credential_egress_decider} = $decider;
    return 1;
}

=head2 _credential_egress_review($body, $what)

Decide what to do about configured credentials in a serialized request
body. Returns a hashref:

    { action => 'send',  body => $body }
    { action => 'scrub', body => $scrubbed, labels => [...] }
    { action => 'deny',  error => $message, labels => [...] }

A credential belongs in a header. When one appears in a body it arrived
there by accident - copied from a config dump, echoed by a tool result
that is now part of the conversation, or interpolated into a message.
Sending it transmits the key to whatever endpoint is configured, and that
endpoint records prompts. For a hosted aggregator the recipient is a third
party rather than the provider the key belongs to; for a local inference
server it is a log file on the same machine. Both are reasons not to send
it, so the check does not need to know which kind of endpoint it is.

Detection never rewrites on its own. By this point the body is the exact
bytes about to be transmitted; substituting inside it silently would send
a payload that differs from the one the caller assembled. When a decider
approves C<'once'>, the rewrite is explicit and the caller sends the
returned body.

C<block_credential_egress> is on by default. Set to 0 to log and send.
The scan is a handful of literal substring searches over a string that was
just built in memory, so it costs nothing measurable and needs no
allowlist: no provider puts an API key in a request body.

=cut

sub _credential_egress_review {
    my ($self, $body, $what) = @_;

    my $pass = { action => 'send', body => $body };
    return $pass unless defined $body && length $body;
    return $pass unless $self->{config};

    my %secrets = eval { $self->{config}->credential_values };
    return $pass unless %secrets;

    my @leaking = eval { find_known_secrets($body, secrets => \%secrets) };
    return $pass unless @leaking;

    my @labels = sort @leaking;
    my $labels = join(', ', @labels);
    my $block  = $self->{config}->get('block_credential_egress');
    $block = 1 unless defined $block;

    if (!$block) {
        log_warning('APIManager',
            "Credential(s) present in outgoing $what body but block_credential_egress is off: $labels");
        return $pass;
    }

    my $err = $self->_credential_egress_message($what, $labels);

    # A conversation that already approved scrubbing for every matched
    # label does not need to be asked again. Scrubbing is the only granted
    # action, so remembering it cannot widen what leaves the process.
    my $granted = $self->{_credential_scrub_grant} || {};
    my @ungranted = grep { !$granted->{$_} } @labels;
    if (!@ungranted) {
        my ($scrubbed, $hits) = redact_known_secrets($body, secrets => \%secrets);
        log_warning('APIManager',
            "Scrubbed $hits occurrence(s) of credential(s) previously approved for this conversation from $what: $labels");
        return { action => 'scrub', body => $scrubbed, labels => [@labels] };
    }

    # No decider means no way to ask. Deny, which is the pre-consent behavior.
    my $decider = $self->{credential_egress_decider};
    if ($decider) {
        my $decision = eval { $decider->([@labels], $what) };
        if ($@) {
            log_warning('APIManager', "Credential egress decider failed: $@");
            $decision = 'deny';
        }

        if (defined $decision && ($decision eq 'once' || $decision eq 'all')) {
            if ($decision eq 'all') {
                $self->{_credential_scrub_grant}{$_} = 1 for @labels;
                log_debug('APIManager',
                    "Scrub approved for this conversation: $labels");
            }
            my ($scrubbed, $hits) = redact_known_secrets($body, secrets => \%secrets);
            log_warning('APIManager',
                "Scrubbed $hits occurrence(s) of configured credential(s) from approved $what: $labels");
            return { action => 'scrub', body => $scrubbed, labels => [@labels] };
        }

        log_debug('APIManager', "User denied credential egress for $what: $labels");
        return { action => 'deny', error => $err, labels => [@labels] };
    }

    log_warning('APIManager',
        "Blocked $what containing configured credential(s): $labels");
    return { action => 'deny', error => $err, labels => [@labels] };
}

=head2 _credential_egress_message($what, $labels)

Build the user-facing refusal. Names the matched labels and the opt-out,
and says plainly that nothing was transmitted.

=cut

sub _credential_egress_message {
    my ($self, $what, $labels) = @_;
    return "Refusing to send $what: its body contains what looks like a "
         . "configured API key ($labels). Credentials belong in a request "
         . "header, so this is almost certainly accidental. Nothing was "
         . "sent. A tool result that echoed the environment or read a "
         . "config file is the usual source. Approving the request "
         . "replaces these values with [REDACTED:label] before it leaves "
         . "the process; to disable the check entirely, set "
         . "block_credential_egress to 0.";
}

=head2 _credential_egress_guard($body, $what)

Compatibility wrapper over L</_credential_egress_review> for callers that
only need the refusal message. Returns the error string (or undef when the
request may proceed), and in list context also the matched labels. A body
approved for scrubbing reports undef here; callers that must send the
scrubbed bytes use the review method directly.

=cut

sub _credential_egress_guard {
    my ($self, $body, $what) = @_;
    my $review = $self->_credential_egress_review($body, $what);
    return undef unless $review->{action} eq 'deny';
    return wantarray ? ($review->{error}, $review->{labels}) : $review->{error};
}

# Log JSON encoding/validation errors to /tmp/clio_json_errors.log
sub _log_json_error {
    my ($self, $label, $error, $payload, $json_str) = @_;
    if (open my $fh, '>>', '/tmp/clio_json_errors.log') {
        print $fh "\n" . "=" x 80 . "\n";
        print $fh "[" . scalar(localtime) . "] $label\n";
        print $fh "Error: $error\n";
        if ($payload) {
            require Data::Dumper;
            print $fh "Payload structure:\n";
            print $fh Data::Dumper::Dumper($payload);
        }
        if ($json_str) {
            print $fh "Generated JSON:\n$json_str\n";
        }
        close $fh;
    }
}

# Log full API request to debug log (and /tmp/clio_api_debug.log when --debug)

# Maximum size of the debug log file before we stop appending.
# Prevents unbounded growth of sensitive data on disk.
use constant DEBUG_LOG_MAX_SIZE => 1_048_576;  # 1MB

# Open the debug log with restrictive permissions (0600) and enforce a size cap.
# Returns a writable filehandle or undef (if capped or unopenable).
sub _open_debug_log {
    my ($self) = @_;
    my $file = '/tmp/clio_api_debug.log';

    # Enforce maximum file size: stop writing if the log has grown too large.
    if (-f $file) {
        my $size = -s $file;
        if (defined $size && $size >= DEBUG_LOG_MAX_SIZE) {
            log_debug('APIManager', "Debug log exceeds " . DEBUG_LOG_MAX_SIZE . " bytes — skipping write to prevent unbounded growth.");
            return;
        }
    }

    # Use sysopen with 0600 permissions so the debug log is not world/group-readable.
    # This protects potentially sensitive request/response data captured in --debug mode.
    my $fh;
    unless (sysopen($fh, $file, &POSIX::O_CREAT | &POSIX::O_WRONLY | &POSIX::O_APPEND, 0600)) {
        log_debug('APIManager', "Failed to open debug log $file: $!");
        return;
    }

    # If the file was just created (empty), write a security notice.
    if (-s $file == 0) {
        print $fh "# CLIO API debug log\n";
        print $fh "# WARNING: Contains API request/response data in --debug mode.\n";
        print $fh "# Delete this file after debugging. Permissions: 0600 (owner-only).\n";
        print $fh "# Max size: " . DEBUG_LOG_MAX_SIZE . " bytes.\n\n";
    }

    return $fh;
}
sub _log_api_request {
    my ($self, $req, $final_endpoint, $provider_label, $model, $json, $is_streaming, $use_responses_api) = @_;
    my $stream_label = $is_streaming ? "STREAMING " : "";

    log_debug('APIManager', "=" x 80);
    log_debug('APIManager', "[$provider_label ${stream_label}REQUEST] Endpoint: $final_endpoint");
    log_debug('APIManager', "[$provider_label ${stream_label}REQUEST] Model: $model");
    if ($self->{debug}) {
        eval {
            my $p = decode_json($json);
            log_debug('APIManager', "[$provider_label ${stream_label}REQUEST] max_tokens: " . ($p->{max_tokens} || 'NOT SET'));
            log_debug('APIManager', "[$provider_label ${stream_label}REQUEST] tools: " . (ref($p->{tools}) eq 'ARRAY' ? scalar(@{$p->{tools}}) . " tools" : 'none'));
            log_debug('APIManager', "[$provider_label ${stream_label}REQUEST] messages: " . (ref($p->{messages}) eq 'ARRAY' ? scalar(@{$p->{messages}}) . " messages" : 'none'));
            # Per-message summary: role, content size, first ~100 chars of text content
            if (ref($p->{messages}) eq 'ARRAY') {
                for (my $i = 0; $i < @{$p->{messages}}; $i++) {
                    my $msg = $p->{messages}[$i];
                    my $role = $msg->{role} // 'unknown';
                    my $size_info = '';
                    my $preview = '';
                    if (ref($msg->{content}) eq 'ARRAY') {
                        # Multimodal content: count text/image parts
                        my @text_parts = grep { ref($_) eq 'HASH' && ($_->{type} // '') eq 'text' } @{$msg->{content}};
                        my $image_count = scalar(grep { ref($_) eq 'HASH' && ($_->{type} // '') eq 'image_url' } @{$msg->{content}});
                        my $text_bytes = 0;
                        for my $part (@text_parts) {
                            $text_bytes += length($part->{text} // '');
                        }
                        $size_info = "multimodal: " . scalar(@text_parts) . " text + $image_count image ($text_bytes text bytes)";
                        $preview = $text_parts[0]{text} // '';
                    } elsif (defined $msg->{content}) {
                        $size_info = length($msg->{content}) . " chars";
                        $preview = $msg->{content};
                    }
                    # Tool call summary for assistant messages
                    my $tc_info = '';
                    if ($msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY' && @{$msg->{tool_calls}}) {
                        my @tc_names = map { $_->{function}{name} // 'unknown' } @{$msg->{tool_calls}};
                        $tc_info = ", tool_calls=[" . join(',', @tc_names) . "]";
                    }
                    # Tool result summary
                    my $tr_info = '';
                    if ($msg->{role} && $msg->{role} eq 'tool' && $msg->{name}) {
                        $tr_info = ", tool_name=$msg->{name}";
                    }
                    my $preview_trim = $preview;
                    $preview_trim =~ s/\s+/ /g;
                    $preview_trim = substr($preview_trim, 0, 100);
                    $preview_trim .= '...' if length($preview) > 100;
                    log_debug('APIManager', sprintf("[%s %sREQUEST]   msg[%d] %s (%s)%s%s%s",
                        $provider_label, $stream_label, $i, $role, $size_info, $tc_info, $tr_info,
                        $preview_trim ? ": \"$preview_trim\"" : ''));
                }
            }
            # Tool definitions being sent
            if (ref($p->{tools}) eq 'ARRAY') {
                my @tool_names = map { $_->{function}{name} // $_->{name} // 'unknown' } @{$p->{tools}};
                log_debug('APIManager', "[$provider_label ${stream_label}REQUEST] tool_names: " . join(', ', @tool_names));
            }
            # Input items for Responses API (alternative to messages)
            if (ref($p->{input}) eq 'ARRAY') {
                log_debug('APIManager', "[$provider_label ${stream_label}REQUEST] input_items: " . scalar(@{$p->{input}}));
                for (my $i = 0; $i < @{$p->{input}}; $i++) {
                    my $item = $p->{input}[$i];
                    my $type = $item->{type} // 'unknown';
                    my $role = $item->{role} // '';
                    my $content = $item->{content};
                    my $size_info = '';
                    my $preview = '';
                    if (ref($content) eq 'ARRAY') {
                        my @text_parts = grep { ref($_) eq 'HASH' && ($_->{type} // '') eq 'input_text' } @$content;
                        $size_info = scalar(@text_parts) . " text parts";
                        $preview = $text_parts[0]{text} // '' if @text_parts;
                    } elsif (defined $content) {
                        $size_info = length($content) . " chars";
                        $preview = $content;
                    }
                    my $preview_trim = $preview;
                    $preview_trim =~ s/\s+/ /g;
                    $preview_trim = substr($preview_trim, 0, 100);
                    $preview_trim .= '...' if length($preview) > 100;
                    my $role_str = $role ? " $role" : '';
                    log_debug('APIManager', sprintf("[%s %sREQUEST]   input[%d]%s %s (%s)%s",
                        $provider_label, $stream_label, $i, $role_str, $type, $size_info,
                        $preview_trim ? ": \"$preview_trim\"" : ''));
                }
            }
            # Total payload size for capacity planning
            log_debug('APIManager', "[$provider_label ${stream_label}REQUEST] payload_size: " . length($json) . " bytes");
        };
    }
    if ($self->{debug}) {
        my $fh = $self->_open_debug_log();
        if ($fh) {
            print $fh "\n" . "=" x 80 . "\n";
            print $fh "[" . scalar(localtime) . "] $provider_label ${stream_label}REQUEST\n";
            print $fh "Endpoint: $final_endpoint\n";
            print $fh "Model: $model\n";
            # Structured summary (NO raw body — the summary above already
            # contains message previews; writing the full JSON body would
            # expose all user data in the debug log without redaction)
            eval {
                my $p = decode_json($json);
                print $fh "Payload size: " . length($json) . " bytes\n";
                if (ref($p->{messages}) eq 'ARRAY') {
                    print $fh "Messages (" . scalar(@{$p->{messages}}) . "):\n";
                    for (my $i = 0; $i < @{$p->{messages}}; $i++) {
                        my $msg = $p->{messages}[$i];
                        my $role = $msg->{role} // 'unknown';
                        my $content_len = 0;
                        if (ref($msg->{content}) eq 'ARRAY') {
                            for my $part (@{$msg->{content}}) {
                                $content_len += length($part->{text} // '') if ref($part) eq 'HASH';
                            }
                        } else {
                            $content_len = length($msg->{content} // '');
                        }
                        my $tc_str = '';
                        if ($msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY' && @{$msg->{tool_calls}}) {
                            my @tc_names = map { my $n = $_->{function}{name}; $n //= '?'; $n } @{$msg->{tool_calls}};
                            $tc_str = " tool_calls=[" . join(',', @tc_names) . "]";
                        }
                        printf $fh "  [%d] %s (%d chars)%s\n", $i, $role, $content_len, $tc_str;
                    }
                }
                if (ref($p->{tools}) eq 'ARRAY') {
                    print $fh "Tools (" . scalar(@{$p->{tools}}) . "):\n";
                    for my $t (@{$p->{tools}}) {
                        print $fh "  - " . ($t->{function}{name} // $t->{name} // 'unknown') . "\n";
                    }
                }
                if (ref($p->{input}) eq 'ARRAY') {
                    print $fh "Input items (" . scalar(@{$p->{input}}) . "):\n";
                    for (my $i = 0; $i < @{$p->{input}}; $i++) {
                        my $item = $p->{input}[$i];
                        my $type = $item->{type} // '?';
                        my $role = $item->{role} // '';
                        print $fh "  [$i] $role $type\n";
                    }
                }
            };
            # Headers (Bearer tokens redacted)
            print $fh "Headers:\n";
            for my $h ($req->headers->header_field_names) {
                my $val = $req->header($h);
                $val =~ s/(Bearer\s+).{8}/$1XXXX.../i if $h =~ /auth/i;
                print $fh "  $h: $val\n";
            }
            close $fh;
        }
    }
    log_debug('APIManager', "=" x 80);
}

# Log API response to debug log and file
sub _log_api_response {
    my ($self, $resp, $provider_label, $is_error) = @_;
    my $status = $resp->status_line;
    my $body = $resp->decoded_content // '';
    my $label = $is_error ? "RESPONSE ERROR" : "RESPONSE";

    log_debug('APIManager', "[$provider_label $label] Status: $status");
    log_debug('APIManager', "[$provider_label $label] Body: " . substr($body, 0, 1500)) unless $is_error;

    if ($self->{debug}) {
        my $fh = $self->_open_debug_log();
        if ($fh) {
            print $fh "\n" . "-" x 80 . "\n";
            print $fh "[" . scalar(localtime) . "] $provider_label $label\n";
            print $fh "Status: $status\n";

            # Headers (Bearer tokens redacted)
            print $fh "Headers:\n";
            for my $h ($resp->headers->header_field_names) {
                my $val = $resp->header($h);
                $val =~ s/(Bearer\s+).{8}/$1XXXX.../i if $h =~ /auth/i;
                print $fh "  $h: $val\n";
            }

            # Body: truncated to 2000 chars to limit sensitive output exposure
            my $truncated_body = $is_error ? substr($body, 0, 2000) : substr($body, 0, 2000);
            print $fh "\nBody (truncated to 2000 chars):\n" . $truncated_body . "\n";
            close $fh;
        }
    }
}

sub send_request {
    my ($self, $input, %opts) = @_;

    # Extract per-call truncation-recovery overrides (set by the orchestrator
    # on continuation retries after finish_reason=length). Stored on $self so
    # the payload-building pipeline (_build_payload / _build_responses_api_payload
    # / _inject_reasoning_params) can read them without plumbing opts through
    # every intermediate method. Both are consumed during payload building.
    delete $self->{_reduce_thinking_override};
    delete $self->{_max_output_tokens_override};
    my $reduce_thinking = delete $opts{reduce_thinking};
    my $max_out_override = delete $opts{max_output_tokens_override};
    if ($reduce_thinking) {
        $self->{_reduce_thinking_override} = 1;
        log_debug('APIManager', "reduce_thinking override activated (truncation-retry path)");
    }
    if ($max_out_override && $max_out_override > 0) {
        $self->{_max_output_tokens_override} = $max_out_override;
        log_debug('APIManager', "max_output_tokens override activated: $max_out_override (truncation-retry path)");
    }

    my $ctx = $self->_prepare_api_request($input, %opts, is_streaming => 0);
    
    # Check rate limiter before making request (provider_label may be undefined for early returns).
    # Pass model so model-specific concurrency limits (e.g. DeepSeek's 500
    # concurrent for v4-pro) are enforced proactively, not just reactively
    # in acquire().
    my $provider = lc($ctx->{provider_label} // 'unknown');
    my $wait = $self->{rate_limiter}->check_and_wait($provider, $ctx->{model});
    if ($wait > 0) {
        log_debug('APIManager', "Rate limited by $provider, waiting ${wait}s...");
        # Interruptible sleep so ESC works during rate-limit waits.
        _interruptible_rate_wait($self, $wait, 'rate limit');
    }
    
    # Acquire slot in rate limiter
    unless ($self->{rate_limiter}->acquire($provider, $ctx->{model})) {
        return { 
            success => 0, 
            error => "Concurrency limit reached for $provider, please try again",
            retryable => 1,
            retry_after => 1,
            error_type => 'concurrency_limit'
        };
    }
    
    # Release slot and return early for cached/pre-computed results (no HTTP request needed)
    if ($ctx->{native_result}) {
        $self->{rate_limiter}->release($provider);
        return $ctx->{native_result};
    }
    if ($ctx->{error_result}) {
        $self->{rate_limiter}->release($provider);
        return $ctx->{error_result};
    }

    my $perf_start_time = time();

    my $resp;
    eval {
        $resp = $ctx->{ua}->request($ctx->{req});
        if ($self->{debug}) {
            log_debug('APIManager', sprintf("Response status: %s", $resp->status_line));
            log_debug('APIManager', sprintf("Error response: %s", $resp->decoded_content)) if !$resp->is_success;
        }
    };

    return $self->_process_non_streaming_response($resp, $@, $perf_start_time, $ctx, \%opts);
}

=head2 _process_non_streaming_response($resp, $eval_error, $perf_start_time, $ctx, $opts)

Process the HTTP response from a non-streaming API request.
Handles error detection, JSON decoding, content extraction (Chat Completions,
Responses API, and fallback formats), stateful marker tracking, performance
recording, and result construction.

Returns the final result hashref suitable for the caller.

=cut

sub _process_non_streaming_response {
    my ($self, $resp, $eval_error, $perf_start_time, $ctx, $opts) = @_;

    my $model           = $ctx->{model};
    my $endpoint_config = $ctx->{endpoint_config};
    my $provider_label  = $ctx->{provider_label};
    my $messages        = $ctx->{messages};
    my $json            = $ctx->{json};
    my $use_responses_api = $ctx->{use_responses_api};

    # Handle request-level failure ($@ from eval around ua->request)
    if ($eval_error) {
        $self->{performance_monitor}->record_api_call($self->{api_base}, $model,
            { start_time => $perf_start_time, end_time => time(), success => 0, error => "Request failed: $eval_error" });
        $self->{response_handler}->release_broker_slot(undef, 599);
        $self->{rate_limiter}->release(lc($provider_label // 'unknown'));
        return { success => 0, error => "Request failed: $eval_error", retryable => 1, retry_after => 2, error_type => 'server_error' };
    }

    # Handle HTTP error status
    if (!$resp->is_success) {
        $self->_log_api_response($resp, $provider_label, 1);
        $self->{response_handler}->release_broker_slot($resp, $resp->code);
        $self->{rate_limiter}->release(lc($provider_label));
        # Slot is already released above, so this only overrides the
        # classification: a deadline CLIO imposed must not be retried as if
        # the provider had dropped the connection (see _deadline_failure_result).
        if (my $deadline = $self->_deadline_failure_result($resp, timeout => $ctx->{timeout})) {
            return $deadline;
        }
        return $self->{response_handler}->handle_error_response($resp, $json, 0,
            attempt_token_recovery => sub { $self->_attempt_token_recovery() },
            headers => $resp->headers);
    }

    # Successful response
    my $rate_limit_info = $self->{response_handler}->process_rate_limit_headers($resp->headers);
    if (ref($rate_limit_info) eq 'HASH' && ref($rate_limit_info->{rate_limit_info}) eq 'HASH') {
        # Feed Anthropic headers (when present) into the token-bucket
        # throttle. Without this the input-token layer stays ignorant of
        # the API's declared ITPM/OTPM/RPM and falls back to learner-only.
        $self->_apply_anthropic_rate_limit_headers($model, $rate_limit_info->{rate_limit_info});
    }
    $self->{rate_limiter}->update_from_headers(lc($provider_label), $resp->headers);
    $self->{rate_limiter}->release(lc($provider_label));
    $self->_log_api_response($resp, $provider_label, 0);

    my $data = safe_decode_json($resp->decoded_content);
    if ($@) {
        log_debug('APIManager', "[$provider_label] Invalid response: $@");
        # Release the broker slot for this request before returning the
        # error. A malformed response still consumed a granted slot
        # (release_broker_slot was only called on the success / HTTP-error
        # paths above); omitting it here leaks the slot -- under load the
        # broker's in_flight cap is never recovered and subsequent agents
        # stall waiting for a slot that will never be released.
        $self->{response_handler}->release_broker_slot($resp, 599);
        return $self->_error("Invalid response format: $@");
    }

    # Log key fields
    eval {
        my $c = $data->{choices}[0] || {};
        require CLIO::Memory::TokenEstimator;
        log_debug('APIManager', sprintf("[$provider_label] finish=%s tools=%d content=%d usage=%d/%d",
            $c->{finish_reason} || '?', ($c->{message}{tool_calls} ? scalar @{$c->{message}{tool_calls}} : 0),
            CLIO::Memory::TokenEstimator::message_character_count($c->{message}{content}), $data->{usage}{prompt_tokens} || 0, $data->{usage}{completion_tokens} || 0));
    };

    $self->_extract_stateful_markers($data, $opts);
    $self->{response_handler}->process_quota_headers($resp->headers, $data->{id}) if $endpoint_config->{requires_copilot_headers};

    # Parse copilot_usage from response body (June 2026+ AI Credit billing)
    if ($endpoint_config->{requires_copilot_headers} && $data->{copilot_usage}) {
        $self->_process_copilot_usage($data->{copilot_usage}, $data->{model});
    }

    # Extract content
    my ($content, $tool_calls, $reasoning_details, $responses_reasoning_items) =
        $self->_extract_response_content($data, $use_responses_api, $opts);
    my ($tokens_in, $tokens_out) = $self->_extract_usage_tokens($data, $use_responses_api);

    # Extract finish_reason / stop_reason so the WorkflowCompletion gate can
    # distinguish a legitimate turn-end (finish_reason=stop) from a
    # token-limit truncation (finish_reason=length / content_filter) without
    # duplicating provider-specific streaming logic. APIManager already
    # surfaces stream-level truncation (no finish_reason at all) as an error;
    # this field fills the gap for deterministic truncation (finish_reason=length).
    my $finish_reason;
    if ($use_responses_api) {
        # Responses API exposes completion via the top-level `status` field.
        # A completed response maps to 'stop'; an incomplete one maps through
        # so the completion gate can detect non-terminal states.
        my $resp_status = $data->{status} || '';
        $finish_reason = $resp_status eq 'completed' ? 'stop' : $resp_status if length $resp_status;
    } elsif ($data->{choices} && ref($data->{choices}) eq 'ARRAY' && @{$data->{choices}} && $data->{choices}[0]{message}) {
        $finish_reason = $data->{choices}[0]{finish_reason};
    }

    # Post-process content
    if (defined $content && length($content)) {
        # Strip inline thinking tags from any provider's non-streaming
        # response. Mirrors the provider-agnostic streaming extraction in
        # _process_think_tags: any chat template that emits thinking inline
        # (llama.cpp + Qwen3, DeepSeek-R1 distills, MiniMax M2.x) hits this
        # path. Providers using a separate reasoning_content field never put
        # think tags in their content, so this is a no-op for them. Accepts
        # all known tag variants: <think>, <thinking>, [think], [thinking]
        # and their matching closes.
        if ($content =~ /(?:<think>|<thinking>|\[think\]|\[thinking\])/) {
            $content =~ s{(?:<think>|<thinking>|\[think\]|\[thinking\])(.*?)(?:</think>|</thinking>|\[/think\]|\[/thinking\])\n*}{}sg;
            $content =~ s{(?:</?think>|</?thinking>|\[/?think\]|\[/?thinking\])}{}g;
            $content =~ s/^\n+//;
        }
        $content = "[conversation]$content\[/conversation]" unless $content =~ m{\[conversation\].*?\[/conversation\]}s;

        if ($data->{usage}) {
            $tokens_in  ||= $data->{usage}{prompt_tokens} || $data->{usage}{input_tokens} || 0;
            $tokens_out ||= $data->{usage}{completion_tokens} || $data->{usage}{output_tokens} || 0;
            $self->_learn_from_api_response($data->{usage}, $messages);

            # Extract and log OpenRouter prompt-cache metrics from the
            # response usage object for diagnostics. These are separate
            # from the token counts: cached_tokens = cache hit tokens,
            # cache_write_tokens = cache write tokens.
            my $pts = $data->{usage}{prompt_tokens_details};
            my $cached = (ref($pts) eq 'HASH' && exists $pts->{cached_tokens})
                ? $pts->{cached_tokens} : undef;
            my $cw     = (ref($pts) eq 'HASH' && exists $pts->{cache_write_tokens})
                ? $pts->{cache_write_tokens} : undef;
            if (defined $cached || defined $cw) {
                my $diag = "Non-streaming cache: cached=" . ($cached // 0);
                $diag .= ", cache_write=" . ($cw // 0) if defined $cw;
                $diag .= ", finish_reason=" . ($finish_reason // 'undef');
                $self->_log_cache_response_diag($diag);
            }
        }

        $self->{performance_monitor}->record_api_call($self->{api_base}, $model,
            { start_time => $perf_start_time, end_time => time(), success => 1, tokens_in => $tokens_in, tokens_out => $tokens_out });

        my $result = { content => $content, usage => $data->{usage} };
        $result->{tool_calls} = $tool_calls if $tool_calls;
        $result->{reasoning_details} = $reasoning_details if $reasoning_details;
        $result->{responses_reasoning_items} = $responses_reasoning_items if $responses_reasoning_items;
        $result->{finish_reason} = $finish_reason if defined $finish_reason;
        $self->{response_handler}->release_broker_slot($resp, 200);
        return $result;
    }

    # Tool-calls-only (no text)
    if ($tool_calls && @$tool_calls) {
        $self->{response_handler}->release_broker_slot($resp, 200);
        my $tc_result = { content => '', tool_calls => $tool_calls, usage => $data->{usage} };
        $tc_result->{responses_reasoning_items} = $responses_reasoning_items if $responses_reasoning_items;
        $tc_result->{finish_reason} = $finish_reason if defined $finish_reason;
        return $tc_result;
    }

    log_debug('APIManager', "No message content in response") if $self->{debug};
    $self->{response_handler}->release_broker_slot($resp, 200);
    return $self->_error("No message content in response");
}

=head2 send_request_streaming

Send a streaming request to the AI API and receive chunks progressively.

Arguments:
- $input: User input text (optional if messages provided)
- %opts: Options hash
  - messages: Array of message hashes
  - on_chunk: Callback function called for each content chunk
  - model: Model name override
  - temperature: Temperature setting
  - top_p: Top P setting
  - tools: Array of tool definitions

Returns: Hash with:
- success: 1 if successful, 0 if error
- content: Complete accumulated response
- metrics: Performance metrics hash
  - ttft: Time to first token (seconds)
  - tps: Tokens per second
  - tokens: Total token count
  - duration: Total request duration (seconds)
- error: Error message if failed

=cut

sub send_request_streaming {
    my ($self, $input, %opts) = @_;

    log_debug('APIManager', "Starting streaming request");

    # Extract callbacks before passing opts to _prepare_api_request
    my $on_chunk     = delete $opts{on_chunk};
    my $on_tool_call = delete $opts{on_tool_call};
    my $on_thinking  = delete $opts{on_thinking};

    # Extract per-call truncation-recovery overrides (set by the orchestrator
    # on continuation retries after finish_reason=length). Stored on $self so
    # the payload-building pipeline can read them without plumbing opts through
    # every intermediate method. Both are consumed during payload building.
    delete $self->{_reduce_thinking_override};
    delete $self->{_max_output_tokens_override};
    my $reduce_thinking = delete $opts{reduce_thinking};
    my $max_out_override = delete $opts{max_output_tokens_override};
    if ($reduce_thinking) {
        $self->{_reduce_thinking_override} = 1;
        log_debug('APIManager', "reduce_thinking override activated (truncation-retry path)");
    }
    if ($max_out_override && $max_out_override > 0) {
        $self->{_max_output_tokens_override} = $max_out_override;
        log_debug('APIManager', "max_output_tokens override activated: $max_out_override (truncation-retry path)");
    }

    my $ctx = $self->_prepare_api_request($input, %opts,
        is_streaming => 1,
        _on_chunk     => $on_chunk,
        _on_tool_call => $on_tool_call,
        _on_thinking  => $on_thinking,
    );
    
    # Check rate limiter before making request (provider_label may be undefined for early returns).
    # Pass model so model-specific concurrency limits (e.g. DeepSeek's 500
    # concurrent for v4-pro) are enforced proactively, not just reactively
    # in acquire().
    my $provider = lc($ctx->{provider_label} // 'unknown');
    my $wait = $self->{rate_limiter}->check_and_wait($provider, $ctx->{model});
    if ($wait > 0) {
        log_debug('APIManager', "Rate limited by $provider, waiting ${wait}s...");
        # Interruptible sleep so ESC works during rate-limit waits.
        _interruptible_rate_wait($self, $wait, 'rate limit');
    }
    
    # Acquire slot in rate limiter
    unless ($self->{rate_limiter}->acquire($provider, $ctx->{model})) {
        return { 
            success => 0, 
            error => "Concurrency limit reached for $provider, please try again",
            retryable => 1,
            retry_after => 1,
            error_type => 'concurrency_limit'
        };
    }
    
    # Release slot and return early for cached/pre-computed results (no HTTP request needed)
    if ($ctx->{native_result}) {
        $self->{rate_limiter}->release($provider);
        return $ctx->{native_result};
    }
    if ($ctx->{error_result}) {
        $self->{rate_limiter}->release($provider);
        return $ctx->{error_result};
    }
    
    my $model             = $ctx->{model};
    my $endpoint_config   = $ctx->{endpoint_config};
    my $provider_label    = $ctx->{provider_label};
    my $messages          = $ctx->{messages};
    my $json              = $ctx->{json};
    my $use_responses_api = $ctx->{use_responses_api};

    # Streaming state - shared between callback and post-processing
    my $ss = {
        accum_content    => '',
        accum_reasoning  => '',
        tool_calls_acc   => {},
        streaming_usage  => undef,
        token_count      => 0,
        first_token_time => undef,
        start_time       => time(),
        reasoning_active => 0,
        in_think_tag     => 0,
        think_buffer     => '',
        cmpl_id          => undef,   # llama.cpp-family control endpoint: completion id
        loop_check_len   => 0,       # reasoning chars at last loop-detector check
        loop_detector    => undef,   # lazy CLIO::Core::ReasoningLoopDetector
        loop_action_taken => 0,     # one control call per completion max
        control_url      => undef,  # llama.cpp-family: /v1/chat/completions/control
        control_auth_header => undef,
        control_auth_value  => undef,
        use_responses_api => $use_responses_api,
        model            => $model,
        timeout          => $ctx->{timeout},   # curl --max-time in force for this request
        on_chunk         => $on_chunk,
        on_tool_call     => $on_tool_call,
        on_thinking      => $on_thinking,
        opts             => \%opts,
    };

    # llama.cpp-family in-flight reasoning loop recovery plumbing.
    # exposes_props marks the llama.cpp/LM Studio family - the only
    # endpoints with /v1/chat/completions/control. The control URL is
    # the streaming endpoint with the trailing path component swapped.
    if ($ctx->{endpoint_config}{exposes_props}
        && (!$self->{config} || ($self->{config}->get('llamacpp_reasoning_control') // 1))) {
        my $control_url = $ctx->{final_endpoint};
        if ($control_url && $control_url =~ s{/chat/completions$}{/chat/completions/control}) {
            $ss->{control_url} = $control_url;
            $ss->{control_auth_header} = $ctx->{endpoint_config}{auth_header};
            $ss->{control_auth_value}  = $ctx->{endpoint_config}{auth_value};
        }
    }

    my $buffer = '';
    my $raw_response_body = '';
    my $resp;
    my $streaming_headers;

    log_debug('APIManager', "send_request_streaming: HTTP client " . ref($ctx->{ua}));

    eval {
        $resp = $ctx->{ua}->request($ctx->{req}, sub {
            my ($chunk, $response, $protocol) = @_;

            # Capture headers on first chunk
            if (!$streaming_headers && $response) {
                $streaming_headers = $response->headers->clone;
                log_debug('APIManager', "Streaming response HTTP status: " . $response->code . " " . ($response->message // ''));
            }

            $raw_response_body .= $chunk;
            $buffer .= $chunk;
            $buffer =~ s/\r\n/\n/g;

            # Process complete SSE lines (ending with \n\n)
            while ($buffer =~ s/^(.*?)\n\n//s) {
                my $sse_chunk = $1;
                next unless $sse_chunk =~ /\S/;

                # Check for user interrupt (ESC) after each SSE event.
                # This is the PRIMARY interrupt detection point for streaming.
                # It's called from regular code (not signal context), so
                # Interrupt::check() can safely do the 50ms escape-sequence
                # disambiguation. Checking here - between SSE events, not
                # just between HTTP chunks - ensures we catch interrupts
                # even when the ALRM handler hasn't fired yet or when
                # chunks are large and infrequent.
                if (eval { CLIO::Core::Interrupt::pending(session => $self->{session}) }
                    || eval { CLIO::Core::Interrupt::check(session => $self->{session}) }) {
                    log_debug('APIManager', "Interrupt detected in SSE stream, aborting");
                    $ss->{_user_interrupted} = 1;
                    # Throw to break out of HTTP::Tiny/curl streaming loop.
                    # For HTTP::Tiny this propagates through data_callback;
                    # for curl the exception is caught by _request_via_curl_streaming's
                    # own eval{}. Both cases set _interrupt_pending via the
                    # orchestrator's on_chunk chain, and the post-streaming
                    # check in send_request_streaming detects the abort.
                    die "__CLIO_INTERRUPT_ABORT__\n";
                }

                my $event_type = '';
                for my $line (split /\n/, $sse_chunk) {
                    if ($line =~ /^event:\s*(.+)$/) {
                        $event_type = $1;
                        next;
                    }
                    next unless $line =~ /^data:\s*(.+)$/;
                    my $data_json = $1;
                    next if $data_json eq '[DONE]';

                    my $data = safe_decode_json($data_json);
                    if ($@) {
                        log_debug('APIManager', "Failed to parse SSE chunk: $@");
                        next;
                    }
                    # Skip null/non-object payloads (e.g. JSON `null`, scalar) - they
                    # have no fields to dispatch on and would crash _process_sse_data
                    # which dereferences $data unconditionally.
                    next unless ref($data) eq 'HASH';

                   $event_type = $data->{type} if !$event_type && $data->{type};
                    $self->_process_sse_data($data, $event_type, $ss);
                }
            }
        });
    };
    
    # Check if the user interrupted streaming. Two paths can trigger this:
    # 1. The HTTP::Tiny data_callback threw __CLIO_INTERRUPT_ABORT__ when
    #    Interrupt::pending() was true (HTTP::Tiny path, no curl).
    # 2. The curl streaming loop killed the curl process and broke when
    #    Interrupt::pending() was true (curl path, native + fallback).
    # In both cases the ALRM handler set the global flag, and the SSE
    # processing callback's on_chunk chain set _interrupt_pending on the
    # orchestrator. Release rate-limiter/broker slots and return early
    # with interrupted=1 so the orchestrator goes straight to _handle_interrupt.
    my $http_error = $@;
    my $user_interrupted = ($http_error && $http_error =~ /__CLIO_INTERRUPT_ABORT__/)
        || (eval { CLIO::Core::Interrupt::pending(session => $self->{session}) });
    if ($user_interrupted) {
        log_debug('APIManager', "Streaming interrupted by user (ESC)");
        $self->{rate_limiter}->release($provider) if $provider && $provider ne 'unknown';
        if ($self->{response_handler}) {
            $self->{response_handler}->release_broker_slot($resp, 200);
        }
        # Do NOT clear the interrupt flag here - the orchestrator's
        # _handle_interrupt / _check_and_handle_interrupt will detect it
        # via Interrupt::pending() and clear it when the user is prompted.
        # Clearing early would cause the flag to be missed by the
        # orchestrator's post-API-check, and the ESC byte was already
        # consumed by the ALRM handler, so check() could not re-detect it.
        return {
            success => 0,
            error => 'Interrupted by user',
            interrupted => 1,
            retryable => 0,       # Do not auto-retry an interrupt
            error_type => 'user_interrupt',
            # Return any content streamed so far so the UI can show partial output
            content => $ss->{accum_content},
            ($ss->{tool_calls_acc} && keys(%{$ss->{tool_calls_acc}}) ? (tool_calls => [sort { $a <=> $b } values %{$ss->{tool_calls_acc}}]) : ()),
        };
    }
    
    # Restore $@ so _finalize_streaming_response sees the original HTTP error
    # (if any). The eval{ pending() } above may have cleared $@ on success.
    $@ = $http_error;
    
    # Post-streaming cleanup
    $self->_cleanup_streaming_state($ss);

    # Ensure streaming_headers is populated from $resp if not captured in callback
    # (needed for curl streaming where headers are parsed after streaming completes)
    unless ($streaming_headers && ref($streaming_headers) && $streaming_headers->can('header')) {
        if ($resp && ref($resp) && $resp->can('headers')) {
            $streaming_headers = $resp->headers;
            log_debug('APIManager', "Using headers from response object (callback didn't capture)");
        }
    }

    return $self->_finalize_streaming_response(
        resp                  => $resp,
        error                 => $@,
        buffer                => $buffer,
        raw_response_body     => $raw_response_body,
        accumulated_content   => $ss->{accum_content},
        accumulated_reasoning => $ss->{accum_reasoning},
        streaming_usage       => $ss->{streaming_usage},
        streaming_headers     => $streaming_headers,
        token_count           => $ss->{token_count},
        start_time            => $ss->{start_time},
        first_token_time      => $ss->{first_token_time},
        tool_calls_accumulator => $ss->{tool_calls_acc},
        endpoint_config       => $endpoint_config,
        provider_label        => $provider_label,
        messages              => $messages,
        tool_chars            => $ctx->{tool_chars} // 0,
        input                 => $input,
        json                  => $json,
        timeout               => $ss->{timeout},
        _finish_reason        => $ss->{_finish_reason},
        _sse_error            => $ss->{_sse_error},
    );
}

=head2 _process_sse_data($data, $event_type, $ss)

Process a single parsed SSE data chunk during streaming.
Updates the streaming state hash ($ss) with accumulated content,
tool calls, reasoning, usage, and stateful markers.

=cut

sub _process_sse_data {
    my ($self, $data, $event_type, $ss) = @_;

    if (should_log('DEBUG')) {
        my @fields = keys %$data;
        log_debug('APIManager', "SSE chunk fields: " . join(', ', @fields));
        log_debug('APIManager', "Chunk has id: " . substr($data->{id}, 0, 30) . "...") if $data->{id};
    }

    # Capture SSE error-only chunks. Two patterns to handle:
    #   1. Chat Completions / OpenAI-compat: {"error":{"message":"...","code":"..."}}
    #      (no `choices` field - NVIDIA NIM hits this when upstream provider fails)
    #   2. Responses API: {"type":"error","message":"...","code":"..."}
    #      (delivered as an SSE event with `type: error`)
    # Both end up with no content or tool_calls produced. Without this, the error
    # is silently swallowed and the workflow exits with an empty response.
    # Stash on streaming state so _finalize_streaming_response can surface it as
    # a retryable error.
    my $_err_hash;
    if (ref($data->{error}) eq 'HASH') {
        $_err_hash = $data->{error};
    } elsif ($event_type eq 'error' || (defined $data->{type} && $data->{type} eq 'error')) {
        $_err_hash = $data;
    }
    if ($_err_hash) {
        my $msg = $_err_hash->{message} // $_err_hash->{msg} // 'unknown';
        my $code = $_err_hash->{code} // $_err_hash->{type} // '';
        # Logged at debug: the error is stashed on $ss->{_sse_error} and
        # surfaced as a retryable error by _finalize_streaming_response, which
        # triggers model rerouting. Logging WARN here is a smell — the system
        # handles this condition, so it should not produce console noise at INFO.
        log_debug('APIManager', "SSE error chunk: code=$code message=$msg");
        $ss->{_sse_error} = { message => $msg, code => $code };
        return;  # No content/tool_calls to extract from this chunk
    }

    # Extract stateful_marker for billing session continuity
    if ($data->{stateful_marker}) {
        my $iteration = ($ss->{opts} && $ss->{opts}{tool_call_iteration}) || 1;
        $self->{response_handler}->store_stateful_marker($data->{stateful_marker}, $ss->{model}, $iteration);
    }
    # llama.cpp-family: remember the completion id so the reasoning loop
    # detector can address the control endpoint mid-stream.
    $ss->{cmpl_id} = $data->{id} if $data->{id} && !defined($ss->{cmpl_id});

    # Only store response_id when it changes (not every chunk)
    if ($data->{id} && $self->{session} &&
        (!defined($self->{session}{lastGitHubCopilotResponseId}) ||
         $self->{session}{lastGitHubCopilotResponseId} ne $data->{id})) {
        $self->{session}{lastGitHubCopilotResponseId} = $data->{id};
        if (should_log('DEBUG')) {
            log_debug('APIManager', "Stored response_id fallback: " . substr($data->{id}, 0, 30) . "...");
        }
    }

    # Capture real usage from final streaming chunk
    if ($data->{usage}) {
        $ss->{streaming_usage} = {
            prompt_tokens     => $data->{usage}{prompt_tokens} || $data->{usage}{input_tokens} || 0,
            completion_tokens => $data->{usage}{completion_tokens} || $data->{usage}{output_tokens} || 0,
            total_tokens      => $data->{usage}{total_tokens} || 0,
        };
        $ss->{streaming_usage}{total_tokens} ||=
            $ss->{streaming_usage}{prompt_tokens} + $ss->{streaming_usage}{completion_tokens};

        # Extract OpenRouter prompt-cache metrics from prompt_tokens_details.
        # These are separate from the token counts and report cache reuse
        # (cached_tokens = cache hit tokens, cache_write_tokens = cache write
        # tokens). Not all providers report these; guard each field.
        my $pts = $data->{usage}{prompt_tokens_details};
        if (ref($pts) eq 'HASH') {
            $ss->{streaming_usage}{cached_tokens}      = $pts->{cached_tokens}      || 0
                if exists $pts->{cached_tokens};
            $ss->{streaming_usage}{cache_write_tokens}  = $pts->{cache_write_tokens}  || 0
                if exists $pts->{cache_write_tokens};
        }

        log_debug('APIManager', "Streaming usage: prompt=$ss->{streaming_usage}{prompt_tokens}, completion=$ss->{streaming_usage}{completion_tokens}"
            . (exists $ss->{streaming_usage}{cached_tokens}
                ? ", cached=$ss->{streaming_usage}{cached_tokens}" : "")
            . (exists $ss->{streaming_usage}{cache_write_tokens}
                ? ", cache_write=$ss->{streaming_usage}{cache_write_tokens}" : ""));
    }

    # Capture copilot_usage from final streaming chunk (June 2026+ AI Credit billing)
    if ($data->{copilot_usage}) {
        $ss->{copilot_usage} = $data->{copilot_usage};
        $ss->{model} //= $data->{model};
    }

    # Extract content delta and tool_calls delta
    my ($content_delta, $tool_calls_delta);

    if ($ss->{use_responses_api} && $event_type) {
        ($content_delta, $tool_calls_delta) = $self->_process_responses_api_event($data, $event_type, $ss);
    }
    elsif ($data->{choices} && @{$data->{choices}}) {
        ($content_delta, $tool_calls_delta) = $self->_process_chat_completions_delta($data, $ss);
    }

    # Accumulate tool_calls
    $self->_accumulate_tool_calls_delta($tool_calls_delta, $ss) if $tool_calls_delta;

    # Track metrics and invoke chunk callback
    if (defined($content_delta) && length($content_delta)) {
        $ss->{first_token_time} //= time();
        $ss->{token_count} += int(length($content_delta) / 4) || 1;
        $ss->{accum_content} .= $content_delta;

        if ($ss->{on_chunk}) {
            my $duration = time() - $ss->{start_time};
            my $ttft = $ss->{first_token_time} ? ($ss->{first_token_time} - $ss->{start_time}) : undef;
            my $tps  = ($duration > 0 && $ss->{token_count} > 0) ? ($ss->{token_count} / $duration) : 0;
            $ss->{on_chunk}->($content_delta, {
                token_count => $ss->{token_count},
                ttft        => $ttft,
                tps         => $tps,
                duration    => $duration,
            });
        }
    }
}

=head2 _process_responses_api_event($data, $event_type, $ss)

Process a Responses API streaming event (codex models, etc.).
Returns ($content_delta, $tool_calls_delta).

=cut

sub _process_responses_api_event {
    my ($self, $data, $event_type, $ss) = @_;

    my $content_delta = undef;

    if ($event_type eq 'response.output_text.delta') {
        $content_delta = $data->{delta} if defined $data->{delta};
        if ($ss->{reasoning_active} && $ss->{on_thinking}) {
            $ss->{on_thinking}->(undef, 'end');
            $ss->{reasoning_active} = 0;
        }
    }
    elsif ($event_type eq 'response.output_item.added') {
        my $item = $data->{item} || {};
        my $item_type = $item->{type} || '';

        if ($item_type eq 'function_call') {
            my $idx = $data->{output_index} // 0;
            $ss->{tool_calls_acc}{$idx} = {
                id       => $item->{call_id} || '',
                type     => 'function',
                function => { name => $item->{name} || '', arguments => '' },
                _name_complete => 0,
            };
            if ($ss->{on_tool_call} && $item->{name}) {
                $ss->{tool_calls_acc}{$idx}{_name_complete} = 1;
                $ss->{on_tool_call}->($item->{name});
            }
            log_debug('APIManager', "Responses API: function_call started: " . ($item->{name} || '?'));
        }
        elsif ($item_type eq 'reasoning') {
            $ss->{reasoning_active} = 1;
            # Capture the reasoning item id so we can correlate subsequent
            # encrypted_content/phase fields to the same item.
            $ss->{_last_reasoning_idx} = $data->{output_index};
            log_debug('APIManager', "Responses API: reasoning started (idx=" . $data->{output_index} . ")");
        }
    }
    elsif ($event_type eq 'response.function_call_arguments.delta') {
        my $idx = $data->{output_index} // 0;
        if ($ss->{tool_calls_acc}{$idx}) {
            $ss->{tool_calls_acc}{$idx}{function}{arguments} .= ($data->{delta} // '');
        }
    }
    elsif ($event_type eq 'response.reasoning.delta') {
        # Raw reasoning text delta. Responses API streams reasoning text
        # in this event for models without summary mode, or alongside
        # summary for verbose models. We accumulate it and surface it
        # to on_thinking so the UI displays it like summary deltas.
        if ($ss->{on_thinking} && defined $data->{delta} && length $data->{delta}) {
            $ss->{reasoning_active} = 1;
            $ss->{on_thinking}->($data->{delta});
            $ss->{accum_reasoning} .= $data->{delta};
        }
    }
    elsif ($event_type eq 'response.output_item.done') {
        my $item = $data->{item} || {};
        my $item_type = $item->{type} || '';

        if ($item_type eq 'function_call') {
            my $idx = $data->{output_index} // 0;
            if ($ss->{tool_calls_acc}{$idx}) {
                $ss->{tool_calls_acc}{$idx}{id} = $item->{call_id} || $ss->{tool_calls_acc}{$idx}{id};
                $ss->{tool_calls_acc}{$idx}{function}{name} = $item->{name} || $ss->{tool_calls_acc}{$idx}{function}{name};
                my $final_args = $item->{arguments} // $ss->{tool_calls_acc}{$idx}{function}{arguments};
                $final_args = safe_encode_json($final_args, '{}') if ref($final_args);
                $ss->{tool_calls_acc}{$idx}{function}{arguments} = $final_args;
            }
            log_debug('APIManager', "Responses API: function_call completed: " . ($item->{name} || '?'));
        }
        elsif ($item_type eq 'reasoning') {
            if ($ss->{on_thinking} && $ss->{reasoning_active}) {
                $ss->{on_thinking}->(undef, 'end');
            }
            $ss->{reasoning_active} = 0;
            # Capture encrypted_content + summary + phase for round-trip on the
            # next turn. Per Responses API docs, the complete reasoning item
            # (including encrypted_content) must be sent back as input so the
            # model can resume from the same reasoning state. The phase field
            # distinguishes 'commentary' (preamble) from 'final_answer' parts.
            if (defined $item->{encrypted_content} && length $item->{encrypted_content}) {
                $ss->{_reasoning_items} ||= [];
                push @{$ss->{_reasoning_items}}, {
                    type              => 'reasoning',
                    id                => $item->{id},
                    encrypted_content => $item->{encrypted_content},
                    summary           => $item->{summary} || [],
                    phase             => $item->{phase} // 'commentary',
                };
            }
        }
    }
    elsif ($event_type eq 'response.reasoning_summary_text.delta') {
        if ($ss->{on_thinking} && defined $data->{delta}) {
            $ss->{reasoning_active} = 1;
            $ss->{on_thinking}->($data->{delta});
            $ss->{accum_reasoning} .= $data->{delta};
        }
    }
    elsif ($event_type eq 'response.completed') {
        my $resp_data = $data->{response} || {};
        if ($resp_data->{id} && $self->{session}) {
            my $iteration = ($ss->{opts} && $ss->{opts}{tool_call_iteration}) || 1;
            $self->{response_handler}->store_stateful_marker($resp_data->{id}, $ss->{model}, $iteration);
            $self->{session}{lastGitHubCopilotResponseId} = $resp_data->{id};
        }
        if ($resp_data->{usage}) {
            $ss->{streaming_usage} = {
                prompt_tokens     => $resp_data->{usage}{input_tokens} || 0,
                completion_tokens => $resp_data->{usage}{output_tokens} || 0,
                total_tokens      => ($resp_data->{usage}{input_tokens} || 0) + ($resp_data->{usage}{output_tokens} || 0),
            };
        }
        # Track completion so _finalize_streaming_response can distinguish a
        # legitimate stream end (response.completed -> finish_reason=stop or
        # tool_calls) from a mid-stream truncation. Mirror of the
        # choices[].finish_reason capture in _process_chat_completions_delta.
        my $status = $resp_data->{status} // '';
        if ($status eq 'completed') {
            $ss->{_finish_reason} = 'stop';
        } elsif (length $status) {
            $ss->{_finish_reason} = $status;
        }
        log_debug('APIManager', "Responses API: stream completed, status=" . ($resp_data->{status} || '?'));
    }
    elsif ($event_type eq 'error') {
        log_debug('APIManager', "Responses API error: [" . ($data->{code} || 'unknown') . "] " . ($data->{message} || 'Unknown'));
    }

    return ($content_delta, undef);
}

=head2 _process_chat_completions_delta($data, $ss)

Process a Chat Completions streaming delta (OpenAI/GitHub Copilot format).
Handles content, tool_calls, reasoning (multiple formats), and MiniMax think tags.
Returns ($content_delta, $tool_calls_delta).

=cut

sub _process_chat_completions_delta {
    my ($self, $data, $ss) = @_;

    my $choice = $data->{choices}[0];
    my $delta  = $choice->{delta} || return (undef, undef);

    # Capture finish_reason / stop_reason from the choice so
    # _finalize_streaming_response can distinguish a legitimate stream end
    # (`"stop"` or `"tool_calls"`) from a mid-stream SSE error chunk. Without
    # this the finalizer cannot tell "the model finished its turn" apart from
    # "the connection died halfway through" - both look like an empty
    # choices[].finish_reason on the next-to-last delta.
    # MiniMax and similar OpenAI-compat providers emit finish_reason on the
    # same delta as the last tool_call/content fragment, then send a final
    # [DONE] marker; some skip the [DONE] when the stream truncates.
    if (defined $choice->{finish_reason} && length $choice->{finish_reason}) {
        $ss->{_finish_reason} = $choice->{finish_reason};
    }

    my $content_delta    = undef;
    my $tool_calls_delta = undef;

    if ($delta->{stateful_marker}) {
        my $iteration = ($ss->{opts} && $ss->{opts}{tool_call_iteration}) || 1;
        $self->{response_handler}->store_stateful_marker($delta->{stateful_marker}, $ss->{model}, $iteration);
    }

    # Content extraction
    if (defined($delta->{content}) && length($delta->{content})) {
        $content_delta = $delta->{content};

        # Inline thinking-tag extraction. Provider-agnostic: models running
        # through llama.cpp (Qwen3, DeepSeek-R1 distills), MiniMax M2.x,
        # and any other chat template that emits thinking inline in
        # delta.content all hit this path. Providers that use a separate
        # reasoning_content field (DeepSeek API, OpenRouter, NVIDIA) never
        # put think tags in delta.content, so this is a no-op for them.
        if (defined $content_delta) {
            $content_delta = $self->_process_think_tags($content_delta, $ss);
            $content_delta = undef unless defined($content_delta) && length($content_delta);
        }

        # Signal end of reasoning when regular content starts
        if (defined($content_delta) && length($content_delta) && $ss->{reasoning_active} && $ss->{on_thinking}) {
            $ss->{on_thinking}->(undef, 'end');
            $ss->{reasoning_active} = 0;
        }
    }

    # Reasoning content extraction (multiple formats, emit once per chunk)
    my $emitted = 0;

    # 1. reasoning_content (DeepSeek, some OpenAI-compat)
    #
    # NOTE: this guard must test defined+length, never truthiness. Reasoning
    # streams one token per delta, so a digit arrives on its own as the string
    # "0" - which is FALSE in Perl. A plain `if ($delta->{reasoning_content})`
    # therefore silently drops every zero the model thinks, while all other
    # digits pass through.
    if (!$emitted && defined($delta->{reasoning_content})
        && length($delta->{reasoning_content}) && $ss->{on_thinking}) {
        $ss->{reasoning_active} = 1;
        $ss->{accum_reasoning} .= $delta->{reasoning_content};
        $ss->{on_thinking}->($delta->{reasoning_content});
        $emitted = 1;
    }

    # 2. reasoning_details array (OpenRouter, MiniMax)
    if (!$emitted && $delta->{reasoning_details} && ref($delta->{reasoning_details}) eq 'ARRAY' && $ss->{on_thinking}) {
        for my $detail (@{$delta->{reasoning_details}}) {
            next unless ref($detail) eq 'HASH';
            my $type = $detail->{type} || '';
            my $text = ($type eq 'reasoning.summary') ? $detail->{summary}
                     : $detail->{text};
            if (defined $text && (!$type || $type =~ /^reasoning\.(text|summary)$/ || !$type)) {
                $ss->{reasoning_active} = 1;
                $ss->{accum_reasoning} .= $text;
                $ss->{on_thinking}->($text);
                $emitted = 1;
            }
        }
    }

    # 3. Legacy reasoning string. Same "0"-is-false hazard as above: a delta
    # of exactly "0" must still be accumulated and displayed.
    if (!$emitted && defined($delta->{reasoning}) && !ref($delta->{reasoning})
        && length($delta->{reasoning}) && $ss->{on_thinking}) {
        $ss->{reasoning_active} = 1;
        $ss->{accum_reasoning} .= $delta->{reasoning};
        $ss->{on_thinking}->($delta->{reasoning});
    }

    # Reasoning loop detection (llama.cpp family). All reasoning extraction
    # paths converge into accum_reasoning (separate reasoning fields and
    # inline think tags), so this single check covers every format.
    # Throttled: run the detector at most once per 128 new reasoning
    # characters. On detection, force the server's reasoning-budget sampler
    # to emit the thinking end tag mid-stream (POST /v1/chat/completions/
    # control). The stream continues into the answer - no abort, no retry.
    if ($ss->{reasoning_active} && $ss->{control_url} && !$ss->{loop_action_taken}
        && defined($ss->{cmpl_id})) {
        my $reasoning_len = length($ss->{accum_reasoning});
        if ($reasoning_len - $ss->{loop_check_len} >= 128) {
            $ss->{loop_check_len} = $reasoning_len;
            $ss->{loop_detector} ||= CLIO::Core::ReasoningLoopDetector->new();
            my $cycle_len = $ss->{loop_detector}->check(\$ss->{accum_reasoning});
            if ($cycle_len) {
                $ss->{loop_action_taken} = 1;
                $self->_force_reasoning_end($ss, $cycle_len);
            }
        }
    }

    $tool_calls_delta = $delta->{tool_calls} if $delta->{tool_calls} && ref($delta->{tool_calls}) eq 'ARRAY';

    return ($content_delta, $tool_calls_delta);
}

=head2 _force_reasoning_end($ss, $cycle_len)

Force a llama.cpp-family server out of a reasoning repetition loop by
POSTing to the /v1/chat/completions/control endpoint with
{action: "reasoning_end"} and the streaming completion id. The server's
reasoning-budget sampler emits the thinking end tag immediately, and the
stream continues into the answer - no abort and no retry needed.

Arguments: $ss (streaming state hashref), $cycle_len (detected cycle
length, used only for logging).

Returns: 1 when the control call was accepted, 0 otherwise. The control
URL is invalidated on failure so the stream never re-fires it.

=cut

sub _force_reasoning_end {
    my ($self, $ss, $cycle_len) = @_;

    return 0 unless $ss->{control_url} && defined($ss->{cmpl_id});

    my $id = $ss->{cmpl_id};
    log_debug('APIManager', "Reasoning loop detected (cycle=$cycle_len chars, id=$id) - forcing reasoning_end");

    my $creq = HTTP::Request->new('POST', $ss->{control_url});
    $creq->header('Content-Type' => 'application/json');
    $creq->header($ss->{control_auth_header} => $ss->{control_auth_value})
        if $ss->{control_auth_header} && $ss->{control_auth_value};
    $creq->content(encode_json({ id => $id, action => 'reasoning_end' }));

    # Short-lived client: this is a localhost call on a path that was
    # streaming fine a moment ago. Don't block the stream longer than
    # the server needs to answer.
    my $ua = CLIO::Compat::HTTP->new(timeout => 10);
    my $resp = eval { $ua->request($creq) };
    if ($@ || !$resp || !$resp->is_success) {
        my $err = $@ ? $@ : ($resp ? $resp->status_line : 'no response');
        chomp($err = $err // '');
        log_debug('APIManager', "reasoning_end control call failed: $err");
        $ss->{control_url} = undef;
        return 0;
    }

    log_debug('APIManager', "reasoning_end accepted - model exiting thinking");
    # Surface the intervention in the thinking panel so the user can see
    # why the runaway reasoning stopped instead of trailing off naturally.
    $ss->{on_thinking}->("\n[CLIO: reasoning repetition loop detected - forcing end of thinking]\n")
        if $ss->{on_thinking};
    return 1;
}

=head2 _accumulate_tool_calls_delta($deltas, $ss)

Accumulate incremental tool_calls deltas into the streaming state accumulator.

=cut

sub _accumulate_tool_calls_delta {
    my ($self, $deltas, $ss) = @_;

    for my $tc_delta (@$deltas) {
        my $index = $tc_delta->{index} // 0;

        if (!$ss->{tool_calls_acc}{$index}) {
            my $raw_id = $tc_delta->{id} // '';
            my $norm_id = ($raw_id =~ /^function-call-(\d+)$/)
                ? 'call_' . substr($1, -24)
                : $raw_id;
            $ss->{tool_calls_acc}{$index} = {
                id       => $norm_id,
                type     => $tc_delta->{type} // 'function',
                function => { name => '', arguments => '' },
                _name_complete => 0,
            };
        }

        if ($tc_delta->{function}) {
            if ($tc_delta->{function}{name} && !$ss->{tool_calls_acc}{$index}{function}{name}) {
                $ss->{tool_calls_acc}{$index}{function}{name} = $tc_delta->{function}{name};
            }
            if (!$ss->{tool_calls_acc}{$index}{_name_complete} &&
                $ss->{tool_calls_acc}{$index}{function}{name} =~ /\w/) {
                $ss->{tool_calls_acc}{$index}{_name_complete} = 1;
                $ss->{on_tool_call}->($ss->{tool_calls_acc}{$index}{function}{name}) if $ss->{on_tool_call};
            }
            if (defined $tc_delta->{function}{arguments}) {
                my $args_chunk = $tc_delta->{function}{arguments};
                # Some servers send arguments as a parsed object; re-encode
                $args_chunk = safe_encode_json($args_chunk, '')
                    if ref($args_chunk);
                $ss->{tool_calls_acc}{$index}{function}{arguments} .= $args_chunk;
            }
        }

        log_debug('APIManager', "Tool call delta: index=$index, name=" .
            ($tc_delta->{function}{name} // '') . ", args_chunk=" .
            length($tc_delta->{function}{arguments} // '') . " bytes");
    }
}

=head2 _process_think_tags($content_delta, $ss)

Provider-agnostic thinking-tag state machine. Strips think tags from content
and routes thinking content to the on_thinking callback. Used by MiniMax
M2.x, llama.cpp servers running Qwen3 / DeepSeek-R1 distills, and any other
chat template that emits thinking inline in delta.content.

Models are inconsistent about the exact tag spelling. We accept all known
variants for the open tag - <think>, <thinking>, [think], [thinking] - and
their matching closes - </think>, </thinking>, [/think], [/thinking]. In
particular Qwen3.6 frequently closes with </thinking> or [/thinking] instead
of </think>, which would otherwise leave the state machine stuck in thinking
mode and swallow the real response into the thinking channel.

Returns the filtered content_delta (may be empty string).

=cut

sub _process_think_tags {
    my ($self, $content_delta, $ss) = @_;

    # Default undef fields - callers that exercise _finalize_streaming_response
    # with a synthetic $ss (e.g. tests/unit/test_sse_error_surfacing.pl
    # test 10) do not populate every key, so unguarded concatenation here
    # would emit "Use of uninitialized value in concatenation (.) or string"
    # under `perl -W`.
    my $think_buffer = $ss->{think_buffer} // '';
    my $delta        = $content_delta // '';

    my $work = $think_buffer . $delta;
    $ss->{think_buffer} = '';
    my $output = '';

    while (length($work)) {
        if ($ss->{in_think_tag}) {
            if ($work =~ s{^(.*?)(?:</think>|</thinking>|\[/think\]|\[/thinking\])}{}s) {
                my $think_text = $1;
                if (length($think_text) && $ss->{on_thinking}) {
                    $ss->{reasoning_active} = 1;
                    $ss->{accum_reasoning} .= $think_text;
                    $ss->{on_thinking}->($think_text);
                }
                $ss->{in_think_tag} = 0;
                $work =~ s/^\n+//;
            }
            elsif (_has_partial_close_think_suffix($work)) {
                my $idx = _last_tag_marker_index($work);
                my $before = substr($work, 0, $idx);
                if (length($before) && $ss->{on_thinking}) {
                    $ss->{reasoning_active} = 1;
                    $ss->{accum_reasoning} .= $before;
                    $ss->{on_thinking}->($before);
                }
                $ss->{think_buffer} = substr($work, $idx);
                $work = '';
            }
            else {
                if ($ss->{on_thinking}) {
                    $ss->{reasoning_active} = 1;
                    $ss->{accum_reasoning} .= $work;
                    $ss->{on_thinking}->($work);
                }
                $work = '';
            }
        }
        else {
            if ($work =~ s{^(.*?)(?:<think>|<thinking>|\[think\]|\[thinking\])}{}s) {
                $output .= $1;
                $ss->{in_think_tag} = 1;
            }
            elsif (_has_partial_open_think_suffix($work)) {
                my $idx = _last_tag_marker_index($work);
                $output .= substr($work, 0, $idx);
                $ss->{think_buffer} = substr($work, $idx);
                $work = '';
            }
            else {
                # Strip stale close tags without matching open tags
                $work =~ s{(?:</think>|</thinking>|\[/think\]|\[/thinking\])}{}g;
                $output .= $work;
                $work = '';
            }
        }
    }

    return $output;
}

=head2 _cleanup_streaming_state($ss)

Post-streaming cleanup: signal end of reasoning, flush think buffers,
strip residual think tags from accumulated content.

=cut

sub _cleanup_streaming_state {
    my ($self, $ss) = @_;

    # Signal end of reasoning if still active
    if ($ss->{reasoning_active} && $ss->{on_thinking}) {
        $ss->{on_thinking}->(undef, 'end');
        $ss->{reasoning_active} = 0;
    }

    # Strip residual think tags from accumulated content. Mirrors the
    # provider-agnostic think-tag extraction in _process_think_tags -
    # any provider whose chat template emits inline think tags may leave
    # a partial residue here if the stream ends inside a tag. Accepts all
    # known tag variants: <think>, <thinking>, [think], [thinking] and
    # their matching closes.
    if (length($ss->{accum_content}) && $ss->{accum_content} =~ /(?:<\/?think>|<\/?thinking>|\[\/?think\]|\[\/?thinking\])/) {
        while ($ss->{accum_content} =~ s{(?:<think>|<thinking>|\[think\]|\[thinking\])(.*?)(?:</think>|</thinking>|\[/think\]|\[/thinking\])\n*}{}sg) {
            my $residual = $1;
            if (length($residual)) {
                $ss->{accum_reasoning} .= $residual;
                $ss->{on_thinking}->($residual) if $ss->{on_thinking};
            }
        }
        $ss->{accum_content} =~ s{(?:</?think>|</?thinking>|\[/?think\]|\[/?thinking\])}{}g;
        $ss->{accum_content} =~ s/^\n+//;
        log_debug('APIManager', "Cleaned residual think tags from streaming content");
    }

    # Flush remaining think_buffer (provider-agnostic; see _process_think_tags).
    if (length($ss->{think_buffer})) {
        if (!$ss->{in_think_tag}) {
            $ss->{accum_content} .= $ss->{think_buffer};
        }
        elsif ($ss->{on_thinking}) {
            $ss->{accum_reasoning} .= $ss->{think_buffer};
            $ss->{on_thinking}->($ss->{think_buffer});
            $ss->{on_thinking}->(undef, 'end');
        }
        $ss->{think_buffer} = '';
    }
}


# Classify a 599 response as "CLIO's own deadline expired" when curl says so.
#
# Both a deadline CLIO imposed and a connection the network killed surface as
# status 599. Telling them apart needs curl's exit code: 28 means curl stopped
# the transfer itself because --max-time or --connect-timeout expired, i.e.
# the peer was still sending and CLIO chose to stop listening.
#
# Without this distinction a slow-but-healthy local model that outran the
# request ceiling arrives at the truncation guard as "no finish_reason" and is
# reported, retried and re-reported as if the provider had dropped the
# connection - an infinite loop, because a response that needs longer than the
# ceiling will need longer than the ceiling on every retry.
#
# Args (hash):
#   timeout        => the ceiling in force for this request (undef if unknown)
#   content        => accumulated text that will be discarded
#   tool_calls     => number of accumulated tool calls that will be discarded
#
# Returns: undef unless this response is a CLIO-imposed deadline; otherwise the
#   error result hashref. The caller owns slot release, exactly as it does for
#   the other error results it returns.
#
sub _deadline_failure_result {
    my ($self, $resp, %info) = @_;
    return undef unless $resp && ref $resp;

    my $status = eval { $resp->{status} } // eval { $resp->code } // 0;
    return undef unless defined $status && $status == 599;

    my $curl_exit = eval { $resp->{curl_exit} };
    return undef unless defined $curl_exit && $curl_exit == 28;

    # curl exit 28 covers two different failures. The transport separates
    # them: subtype 'connect_timeout' means the socket never opened, so no
    # request was ever sent and this is an ordinary connection error, not a
    # response that outran CLIO's ceiling. Only the latter is unfixable by
    # retrying, and only the latter belongs here.
    my $subtype = eval { $resp->{connection_subtype} };
    if (defined $subtype && $subtype eq 'connect_timeout') {
        log_debug('APIManager',
            "curl exit 28 with connection_subtype=connect_timeout - classifying as connection error");
        return undef;
    }

    my $reason      = eval { $resp->{reason} } // eval { $resp->message } // 'Connection timed out';
    my $content_len = length($info{content} // '');
    my $tc_count    = $info{tool_calls} // 0;
    my $ceiling     = defined $info{timeout} ? "$info{timeout}s request ceiling" : 'request ceiling';
    my $elapsed     = eval { $resp->{elapsed} };
    my $took        = defined $elapsed ? sprintf('after %.1fs', $elapsed) : '';

    my $arrived = ($content_len && $tc_count) ? "$content_len characters and $tc_count tool call(s) had arrived"
                : $content_len                 ? "$content_len characters had arrived"
                : $tc_count                    ? "$tc_count tool call(s) had arrived"
                :                                'no content had arrived yet';

    log_debug('APIManager',
        "Request deadline expired (curl exit 28, status 599, $ceiling"
        . ($took ? ", $took" : '') . "): "
        . "content=$content_len chars, tool_calls=$tc_count, reason=$reason");

    return {
        success     => 0,
        error       => "CLIO stopped waiting for the model: the $ceiling expired while the response "
                     . "was still streaming ($reason). $arrived and was discarded.",
        user_message => "The model was still streaming when CLIO's $ceiling expired, so the partial "
                      . "response was discarded. Retrying cannot help while a single response takes "
                      . "longer than the ceiling.",
        retryable   => 1,
        retry_after => 2,
        error_type  => 'request_timeout',
        partial_chars => $content_len,
    };
}

# Process the result of a streaming HTTP request: handle errors, build final response.
#
# Called after the SSE streaming callback completes. Handles: network errors,
# HTTP errors, 200-body errors (Google/OpenRouter), metrics calculation,
# session persistence, rate limit headers, usage estimation, tool_calls
# conversion, and response construction.
#
# Args (hash):
#   resp                  => HTTP response object
#   error                 => $@ from eval (undef if no error)
#   buffer                => remaining SSE buffer
#   raw_response_body     => accumulated raw response
#   accumulated_content   => accumulated text content
#   accumulated_reasoning => accumulated reasoning details
#   streaming_usage       => real usage from stream (or undef)
#   streaming_headers     => captured HTTP headers (or undef)
#   token_count           => number of content tokens
#   start_time            => request start time (epoch)
#   first_token_time      => time of first token (epoch or undef)
#   tool_calls_accumulator => hashref of accumulated tool call deltas
#   endpoint_config       => endpoint configuration hash
#   provider_label        => string for logging
#   messages              => messages arrayref (for usage estimation)
#   input                 => original input string (for usage estimation)
#   json                  => encoded request JSON (for error handling)
#
# Returns: response hashref (success/error + content/tool_calls/metrics/usage)
#
sub _finalize_streaming_response {
    my ($self, %s) = @_;

    # Handle request exception ($@ from eval)
    if ($s{error}) {
        log_debug('APIManager', "Streaming request failed: $s{error}");
        $self->{response_handler}->release_broker_slot(undef, 599);
        # Release rate limiter slot - send_request_streaming acquired it before
        # the eval that produced $s{error}, and the success path at the end of
        # this sub is unreachable here. Without this release the slot leaks and
        # every subsequent request to the same provider sees a permanently
        # occupied concurrency slot.
        $self->{rate_limiter}->release(lc($s{provider_label})) if $s{provider_label};
        return {
            success => 0, error => "Streaming request failed: $s{error}",
            retryable => 1, retry_after => 2, error_type => 'server_error',
        };
    }

    my $resp = $s{resp};

    # Determine status - handle both object and hash-style response objects
    my $status = eval { $resp->{status} } // eval { $resp->code } // 0;

    # Check success - use status code directly
    my $is_error = defined($status) && $status !~ /^(2\d{2})$/;

    # Set streaming headers BEFORE error check so rate limit detection can use them
    $s{streaming_headers} //= $resp->headers if $resp->can('headers');

    # Surface SSE error chunks captured during streaming. Three cases:
    #   1. Error on first chunk (no content/tool_calls streamed) - the
    #      previous NVIDIA-style case. Always treat as retryable error.
    #   2. Error mid-stream after content/tool_calls streamed, AND no
    #      finish_reason received - the stream was truncated. Treat as
    #      retryable error (the retry will regenerate the full response).
    #   3. Error mid-stream after content/tool_calls streamed, AND a
    #      finish_reason was received - the response ended legitimately
    #      and the SSE error chunk is spurious noise. Ignore it.
    # Without case (2) the MiniMax-style silent work-stop bug returns: the
    # model streams LTM writes, the connection dies, _finalize returns
    # success with no further content, and the orchestrator hangs waiting
    # for the agent to do something it never gets to. With (2) the broken
    # response is rejected and the orchestrator retries.
    if ($s{_sse_error}
        && (!$s{accumulated_content} && !keys(%{$s{tool_calls_accumulator}})
            || !$s{_finish_reason})) {
        my $sse_err = $s{_sse_error};
        $self->{response_handler}->release_broker_slot($resp, 200);
        # Release the rate limiter slot - the success path below owns
        # the release, but this SSE-error early-return bypasses it.
        $self->{rate_limiter}->release(lc($s{provider_label})) if $s{provider_label};
        my $code = $sse_err->{code} // '';
        my $msg = $sse_err->{message} // '';
        # Default to retryable - upstream errors usually resolve themselves.
        # Explicit non-retryable set is reserved for client-side errors (4xx-class)
        # that we explicitly identify here.
        my $is_retryable = 1;
        my $error_type = 'server_error';
        my $retry_after = 5;
        if ($code =~ /rate.?lim/i || $msg =~ /rate.?lim/i || $msg =~ /ResourceExhausted|Worker.*limit|quota|too many requests/i) {
            $error_type = 'rate_limit';
            $retry_after = 30;  # Longer wait for rate limits - 30s gives the provider time to recover
            # Teach the throttle to learn this model's limit so future requests are paced
            $self->report_rate_limit_for_model($s{model});
        } elsif ($code =~ /timeout/i) {
            $error_type = 'timeout';
        } elsif ($code =~ /overload|busy|throttle/i) {
            $error_type = 'overloaded';
            # Overloaded errors often signal we're pushing the provider too hard.
            # Teach the throttle so future requests proactively slow down.
            $self->report_rate_limit_for_model($s{model});
        } elsif ($code =~ /auth|forbidden|unauthor/i) {
            $is_retryable = 0;
            $error_type = 'auth_error';
        } elsif ($code =~ /invalid|bad.?request/i) {
            $is_retryable = 0;
            $error_type = 'bad_request';
        } elsif ($code =~ /^5\d{2}$/) {
            # Generic 5xx in SSE stream - likely upstream capacity issue.
            # Trigger throttle learning so the next request is paced.
            $self->report_rate_limit_for_model($s{model});
        }
        return {
            success => 0,
            error => "SSE error from provider: " . ($sse_err->{message} // 'unknown') . " (code=$code)",
            retryable => $is_retryable,
            retry_after => $is_retryable ? $retry_after : 0,
            error_type => $error_type,
        };
    }

    # Distinguish a deadline CLIO imposed from a connection the peer dropped.
    # Both reach the truncation guard below as "no finish_reason", but only the
    # latter can be fixed by retrying: a response that outran the ceiling will
    # outrun it on every attempt, so reporting it as a truncation loops forever.
    # A captured finish_reason means the provider declared the response
    # complete, even if the socket then lingered until curl gave up; there is
    # nothing missing in that case and the response must not be discarded.
    if (!$s{_finish_reason}
        && (my $deadline = $self->_deadline_failure_result($resp,
            timeout    => $s{timeout},
            content    => $s{accumulated_content},
            tool_calls => scalar(keys %{$s{tool_calls_accumulator} || {}})))) {
        $self->{response_handler}->release_broker_slot($resp, 200);
        $self->{rate_limiter}->release(lc($s{provider_label})) if $s{provider_label};
        return $deadline;
    }

    # curl stopped at our deadline (`--max-time`) but the provider had already
    # declared the turn complete: only the lingering socket was cut, the answer
    # itself is whole. Retrying would re-generate it for nothing.
    if ($is_error && !$s{_sse_error} && $s{_finish_reason}
        && blessed($resp) && ($resp->{curl_exit} // 0) == 28) {
        log_debug('APIManager',
            "curl exit 28 after finish_reason=$s{_finish_reason} - keeping the completed response");
        $is_error = 0;
    }

    # Detect truncated stream: content/tool_calls were streamed but no
    # finish_reason was ever captured. The OpenAI Chat Completions spec
    # requires `choices[].finish_reason` on the final delta, so its absence
    # means the connection died (or was closed) before the provider could
    # emit the stop marker. Without this guard the finalizer returns
    # success with the partial response, and the orchestrator treats the
    # truncated text as a final answer - the agent then "just stops"
    # mid-workflow, exactly the MiniMax silent-stop bug 62f7976 attempted
    # to fix for the SSE-error case but only addressed when the provider
    # also emitted an explicit `data: {"error":...}` chunk. MiniMax and
    # other OpenAI-compat providers frequently drop the connection
    # without sending an error chunk at all.
    #
    # Only fire when we have something to lose (content or tool_calls
    # accumulated) - a stream that produced nothing yet has no
    # `finish_reason` and is left for the WorkflowCompletion gate to
    # decide whether to nudge the model.
    if (!$s{_finish_reason}
        && (length($s{accumulated_content}) || keys(%{$s{tool_calls_accumulator}}))) {
        my $content_len = length($s{accumulated_content} // '');
        my $tc_count    = scalar keys %{$s{tool_calls_accumulator}};
        log_debug('APIManager',
            "Truncated stream detected: no finish_reason, content=$content_len chars, "
            . "tool_calls=$tc_count - surfacing as retryable");
        $self->{response_handler}->release_broker_slot($resp, 200);
        $self->{rate_limiter}->release(lc($s{provider_label})) if $s{provider_label};
        return {
            success     => 0,
            error       => "Stream truncated: provider ended response without finish_reason "
                         . "(content=$content_len chars, tool_calls=$tc_count). "
                         . "The connection dropped before the model could complete its turn.",
            retryable   => 1,
            retry_after => 5,
            error_type  => 'truncated',
            # How much arrived before the drop is the only evidence that the
            # retry is worth making: a stream that produced 40k tokens is a
            # provider bug, one that produced 3 is a bad day on the wire.
            tokens_received => $s{token_count} // 0,
        };
    }

    # Handle HTTP error responses based on status code
    if ($is_error) {
        # Pass streaming headers to error handler for rate limit header parsing
        return $self->_handle_streaming_http_error($resp, \%s);
    }

    # Check for API errors returned as HTTP 200 with error body (Google/OpenRouter)
    my $body_error = $self->_check_200_body_error($resp, \%s);
    return $body_error if $body_error;

    # Calculate final metrics
    my $duration = time() - $s{start_time};
    my $ttft = $s{first_token_time} ? ($s{first_token_time} - $s{start_time}) : undef;
    my $tps = ($duration > 0 && $s{token_count} > 0) ? ($s{token_count} / $duration) : 0;

    log_debug('APIManager', sprintf("Streaming complete - TTFT: %.2fs, TPS: %.1f, Tokens: %d, Duration: %.2fs",
        $ttft // 0, $tps, $s{token_count}, $duration));

    # Persist session for response_id continuity
    if ($self->{session} && $self->{session}{lastGitHubCopilotResponseId}) {
        if (ref($self->{session}) && blessed($self->{session}) && $self->{session}->can('save')) {
            $self->{session}->save();
        }
    }

    # Process rate limit and quota headers
    my $headers = $s{streaming_headers} || $resp->headers;
    my $rate_limit_info = $self->{response_handler}->process_rate_limit_headers($headers) if $headers;
    if (ref($rate_limit_info) eq 'HASH' && ref($rate_limit_info->{rate_limit_info}) eq 'HASH' && $s{model}) {
        $self->_apply_anthropic_rate_limit_headers($s{model}, $rate_limit_info->{rate_limit_info});
    }

    if ($s{endpoint_config}{requires_copilot_headers} && $headers) {
        my $response_id = $self->{session}{lastGitHubCopilotResponseId} || 'unknown';
        $self->{response_handler}->process_quota_headers($headers, $response_id);
    }

    # Parse copilot_usage from streaming response body (June 2026+ AI Credit billing)
    if ($s{endpoint_config}{requires_copilot_headers} && $s{copilot_usage}) {
        $self->_process_copilot_usage($s{copilot_usage}, $s{model});
    }

    # Resolve or estimate usage for billing
    my $usage = $self->_resolve_streaming_usage(\%s);

    # Record actual input-token usage against the sliding window so the
    # preflight throttle sees accurate numbers on the next request. Per
    # Anthropic docs the ITPM bucket only sees uncached input tokens
    # (input_tokens + cache_creation_input_tokens) - cache reads do NOT
    # count. Native providers may report cache_creation_input_tokens in
    # the SSE usage event; OpenAI-compatible providers (including some
    # Anthropic proxies) may surface it via streaming_usage. Sum them
    # so any source gets credit for the ITPM-relevant portion of input.
    if ($s{model} && $usage && ($usage->{prompt_tokens} || $usage->{cache_creation_input_tokens})) {
        my $recorded = ($usage->{prompt_tokens}                // 0)
                     + ($usage->{cache_creation_input_tokens} // 0);
        $self->_model_input_token_throttle_record($s{model}, $recorded) if $recorded > 0;
        # Report to broker so its cross-agent ITPM sliding window sees
        # this request. Fire-and-forget so a slow broker can't stall the
        # agent. Broker only does ITPM coordination when broker_client is
        # present (sub-agents), but the call is safe for the parent too
        # - the broker ignores reports that don't match a known agent.
        if ($self->{broker_client} && $recorded > 0) {
            eval {
                local $SIG{PIPE} = 'IGNORE';
                $self->{broker_client}->report_api_tokens(
                    model                        => $s{model},
                    input_tokens                 => ($usage->{prompt_tokens}                  // 0),
                    cache_creation_input_tokens  => ($usage->{cache_creation_input_tokens}   // 0),
                );
            };
        }
    }

    # Convert accumulated tool_calls hash to sorted array
    my $tool_calls;
    if (keys %{$s{tool_calls_accumulator}}) {
        $tool_calls = [ map { $s{tool_calls_accumulator}{$_} }
                        sort { $a <=> $b } keys %{$s{tool_calls_accumulator}} ];
        log_debug('APIManager', "Accumulated " . scalar(@$tool_calls) . " tool calls");
    }

    # Build response
    my $response = {
        success => 1,
        content => $s{accumulated_content},
        metrics => { ttft => $ttft, tps => $tps, tokens => $s{token_count}, duration => $duration },
        usage   => $usage,
    };

    $response->{tool_calls} = $tool_calls if $tool_calls;

    # Surface finish_reason so the WorkflowCompletion gate can distinguish
    # a legitimate turn-end (stop / tool_calls) from deterministic token-limit
    # truncation (length / content_filter) without re-implementing provider
    # streaming logic. APIManager already surfaces stream-level truncation
    # (no finish_reason at all) as a retryable error; this field fills the
    # gap for finish_reason=length which completes cleanly but is still
    # a truncated turn.
    if (defined $s{_finish_reason} && length $s{_finish_reason}) {
        $response->{finish_reason} = $s{_finish_reason};
    }

    if (length($s{accumulated_reasoning} // '')) {
        $response->{reasoning_details} = [{ type => 'reasoning.text', text => $s{accumulated_reasoning} }];
        # Also set reasoning_content for DeepSeek API compatibility
        # Also set reasoning_content (DeepSeek API format)
        $response->{reasoning_content} = $s{accumulated_reasoning};
        # Also pass accumulated_reasoning as a string for easier downstream handling
        # (ConversationManager and other consumers can use whichever format they prefer)
        $response->{accumulated_reasoning} = $s{accumulated_reasoning};
    }

    # Persist captured Responses API reasoning items (with encrypted_content
    # + phase) so they can be round-tripped on the next turn. The caller
    # should attach this to the assistant message and pass it back through
    # _build_responses_api_payload on the following request.
    if ($s{_reasoning_items} && ref($s{_reasoning_items}) eq 'ARRAY' && @{$s{_reasoning_items}}) {
        $response->{responses_reasoning_items} = $s{_reasoning_items};
    }

    $self->_log_streaming_response($response, $s{provider_label}, $tool_calls);

    # Cache diagnostics: log observed cache metrics from the response
    if ($self->{debug} && $self->{_pending_cache_diag}) {
        my $diag = $self->{_pending_cache_diag};
        my $cached = $usage->{cached_tokens} // 0;
        my $cw     = $usage->{cache_write_tokens} // 0;
        my $fr     = $response->{finish_reason} // 'undef';
        log_debug('CacheDiag', sprintf(
            "req_seq=%d provider=%s model=%s | cached_tokens=%d cache_write_tokens=%d finish_reason=%s",
            $diag->{request_seq}, $diag->{provider}, $diag->{model},
            $cached, $cw, $fr
        ));
    }

    $self->{response_handler}->release_broker_slot($resp, 200);
    
    # Update rate limit state and release slot (use lowercase for consistency with acquire)
    my $rl_headers = $s{streaming_headers};
    unless (defined $rl_headers) {
        $rl_headers = $resp->headers if $resp->can('headers');
    }
    my $rate_limiter_provider = lc($s{provider_label});
    $self->{rate_limiter}->update_from_headers($rate_limiter_provider, $rl_headers) if $rl_headers;
    $self->{rate_limiter}->release($rate_limiter_provider);

    return $response;
}

=head2 _handle_streaming_http_error($resp, $s)

Handle HTTP error responses from streaming requests.

=cut

sub _handle_streaming_http_error {
    my ($self, $resp, $s) = @_;

    $self->{response_handler}->release_broker_slot($resp, $resp->code);
    
    # Release rate limiter slot on error
    $self->{rate_limiter}->release(lc($s->{provider_label}));

    # For streaming errors, the body may be in accumulated_content (captured by SSE callback)
    # or in raw_response_body/buffer (raw HTTP response)
    my $body = $resp->decoded_content;
    $body = $s->{accumulated_content} unless $body && $body =~ /\S/;
    $body = $s->{raw_response_body} unless $body && $body =~ /\S/;
    $body = $s->{buffer} unless $body && $body =~ /\S/;
    $body //= '';

    log_debug('APIManager', "[$s->{provider_label} STREAMING ERROR] " . $resp->status_line .
        " Body: " . substr($body, 0, 500));

    # Ensure body is available for error handler
    if ($body && $body =~ /\S/ && (!$resp->decoded_content || $resp->decoded_content !~ /\S/)) {
        $resp->{content} = $body;
    }

    # Use streaming headers if available (passed from _finalize_streaming_response)
    my $headers = $s->{streaming_headers} || $resp->headers;

    # Debug: log ALL headers from the response to see what's actually available
    if ($headers && ref($headers) && $headers->can('header')) {
        my @header_names = $headers->header_field_names();
        if (@header_names) {
            my $all_headers_str = join(", ", map { "$_=" . (defined($headers->header($_)) ? "'" . $headers->header($_) . "'" : 'undef') } @header_names);
            log_debug('APIManager', "All response headers (${\scalar(@header_names)}): $all_headers_str");
        } else {
            log_debug('APIManager', "Headers object exists but has NO fields - headers hash dump:");
            # Dump the internal hash directly to see what it actually contains
            if (ref($headers) eq 'CLIO::Compat::HTTP::Headers') {
                my %h = %{$headers->{headers}} if ref($headers->{headers}) eq 'HASH';
                while (my ($k, $v) = each %h) {
                    log_debug('APIManager', "  header[$k] = $v");
                }
            }
        }
    } else {
        log_debug('APIManager', "Headers object: " . (defined($headers) ? (ref($headers) || $headers) : 'undef'));
    }
    
    # Also check what streaming_headers contains
    if ($s->{streaming_headers}) {
        log_debug('APIManager', "streaming_headers ref: " . ref($s->{streaming_headers}));
    } else {
        log_debug('APIManager', "streaming_headers is undef");
    }

    log_debug('APIManager', "handle_error_response returned, sending to error handler");
    my $error_result = eval {
        $self->{response_handler}->handle_error_response($resp, $s->{json}, 1,
            attempt_token_recovery => sub { $self->_attempt_token_recovery() },
            headers => $headers);
    };
    if ($@) {
        log_error('APIManager', "_handle_streaming_http_error: handle_error_response threw: $@");
        warn "_handle_streaming_http_error EXCEPTION: $@\n";  # Force to stderr
        $error_result = { success => 0, error => "Error handler exception: $@", retryable => 0 };
    }
    return $error_result;
}

=head2 _check_200_body_error($resp, $s)

Check for API errors returned as HTTP 200 with error body (Google/OpenRouter).
Returns error hashref if found, undef otherwise.

=cut

sub _check_200_body_error {
    my ($self, $resp, $s) = @_;

    # Only ignore the body-level error if the response is legitimately
    # complete. If the provider sent content/tool_calls but never emitted a
    # finish_reason (e.g. MiniMax truncation case) the error structure in the
    # body IS the truncation - return it so the orchestrator can retry.
    # finish_reason was captured in _process_chat_completions_delta and
    # _process_responses_api_event during streaming.
    return undef if $s->{_finish_reason}
        && ($s->{accumulated_content} || keys(%{$s->{tool_calls_accumulator}}));

    my $body = $s->{raw_response_body} || $s->{buffer} || '';
    $body =~ s/^\s+|\s+$//g;
    return undef unless $body;

    my ($error_msg, $error_code);

    # Provider error bodies sometimes arrive as SSE-framed JSON:
    #   data: {"error":{"message":"...","code":"..."}}\n\n
    # (NVIDIA NIM wraps non-streaming errors in SSE framing even when
    # Content-Type is text/event-stream). Try plain JSON first (Google/OpenRouter),
    # then strip SSE framing and retry.
    my $parsed;
    my @candidates = ($body);
    if ($body =~ /\Adata:|\n\n/m || $body =~ /\Aevent:/) {
        my $clean = $body;
        $clean =~ s/^data:\s*//mg;
        $clean =~ s/^event:\s*\S+\s*$//mg;
        $clean =~ s/\s+\z//;
        push @candidates, $clean if $clean ne $body && length($clean);
    }
    for my $candidate (@candidates) {
        my $p = eval { decode_json($candidate) };
        if (ref($p) eq 'HASH' || (ref($p) eq 'ARRAY' && @$p)) {
            $parsed = $p;
            last;
        }
    }
    return undef unless $parsed;

    my $err = (ref($parsed) eq 'ARRAY' && @$parsed) ? $parsed->[0]{error}
            : (ref($parsed) eq 'HASH')              ? $parsed->{error}
            : undef;
    if ($err) {
        $error_msg  = ref($err) eq 'HASH' ? $err->{message} : $err;
        $error_code = ref($err) eq 'HASH' ? $err->{code}    : undef;
    }
    return undef unless $error_msg;

    log_debug('APIManager', "Error in 200 body: $error_msg");
    $self->{response_handler}->release_broker_slot($resp, 200);

    if ($error_code && $error_code =~ /rate.lim/i) {
        log_debug('APIManager', "Rate limit in 200 body (code=$error_code), treating as 429");
        $self->{response_handler}{rate_limit_until} = time() + 60;
        return { success => 0, error => $error_msg, retryable => 1, retry_after => 60, error_type => 'rate_limit' };
    }

    return { success => 0, error => $error_msg, retryable => 0 };
}

=head2 _resolve_streaming_usage($s)

Resolve real streaming usage or estimate from accumulated data.

=cut

sub _resolve_streaming_usage {
    my ($self, $s) = @_;

    if ($s->{streaming_usage}) {
        log_debug('APIManager', "Real usage: prompt=$s->{streaming_usage}{prompt_tokens}, completion=$s->{streaming_usage}{completion_tokens}");
        $self->_learn_from_api_response($s->{streaming_usage}, $s->{messages}, $s->{tool_chars});
        return $s->{streaming_usage};
    }

    my $prompt_tokens = 0;
    if ($s->{messages} && ref($s->{messages}) eq 'ARRAY') {
        for my $msg (@{$s->{messages}}) {
            my $chars = CLIO::Memory::TokenEstimator::message_character_count($msg->{content});
            $prompt_tokens += int($chars / 4) if $chars > 0;
        }
    } elsif ($s->{input}) {
        require CLIO::Memory::TokenEstimator;
        $prompt_tokens = int(CLIO::Memory::TokenEstimator::message_character_count($s->{input}) / 4);
    }

    log_debug('APIManager', "Estimated usage: prompt~$prompt_tokens, completion~$s->{token_count}");
    return {
        prompt_tokens     => $prompt_tokens,
        completion_tokens => $s->{token_count},
        total_tokens      => $prompt_tokens + $s->{token_count},
    };
}

=head2 _log_streaming_response($response, $provider_label, $tool_calls)

Log streaming response details at debug level.

=cut

sub _log_streaming_response {
    my ($self, $response, $label, $tool_calls) = @_;

    log_debug('APIManager', "[$label COMPLETE] content=" . length($response->{content}) .
        " tool_calls=" . ($tool_calls ? scalar(@$tool_calls) : 0));

    if ($self->{debug} && $tool_calls) {
        for my $tc (@$tool_calls) {
            log_debug('APIManager', "  tool: " . ($tc->{function}{name} || '?') .
                " args=" . length($tc->{function}{arguments} || '') . "b");
        }
    }
}

# Async API methods
sub send_request_async {
    my ($self, $input) = @_;
    
    # Prevent multiple concurrent requests
    if (($self->{request_state} // 0) == REQUEST_PENDING) {
        log_debug('APIManager', "Request already pending");
        return 0;
    }
    
    # Reset state
    $self->{request_state} = REQUEST_PENDING;
    $self->{response} = undef;
    $self->{error} = undef;
    $self->{start_time} = time();
    $self->{input} = $input;
    
    # Create message file (use ConfigPath for writable directory)
    my $message_dir = File::Spec->catdir(get_config_dir(), 'messages');
    mkdir $message_dir unless -d $message_dir;
    
    my $message_file = "$message_dir/$$.msg";
    $self->{message_file} = $message_file;
    
    # Make the request directly in this process
    my $response = eval { $self->send_request($input) };
    if ($@) {
        $self->{error} = $@;
        $self->{request_state} = REQUEST_ERROR;
        log_debug('APIManager', "Request failed: $@");
        return 0;
    }
    
    # Process completed successfully
    if ($response && $response->{content}) {
        $self->{response} = $response;
        $self->{request_state} = REQUEST_COMPLETE;
        log_debug('APIManager', "Request completed with response");
        return 1;
    }
    
    # No valid response
    $self->{error} = "Invalid response format";
    $self->{request_state} = REQUEST_ERROR;
    log_debug('APIManager', "Invalid response format");
    return 0;
}

# Non-blocking event processing
sub process_events {
    my ($self) = @_;
    
    # Process any pending events
    if (($self->{request_state} // 0) == REQUEST_PENDING) {
        # Non-blocking check
        select(undef, undef, undef, 0.1);
        
        # Read response if available
        if ($self->{message_file} && -f $self->{message_file}) {
            eval {
                open(my $fh, '<', $self->{message_file}) or croak "Could not open message file: $!";
                local $/;
                my $json = <$fh>;
                close($fh);
                
                my $result = decode_json($json);
                if ($result->{error}) {
                    $self->{error} = $result->{error};
                    $self->{request_state} = REQUEST_ERROR;
                } else {
                    $self->{response} = $result->{response};
                    $self->{request_state} = REQUEST_COMPLETE;
                }
            };
            if ($@) {
                $self->{error} = "Failed to read response: $@";
                $self->{request_state} = REQUEST_ERROR;
            }
            unlink($self->{message_file});
            $self->{message_file} = undef;
        }
    }
}

sub get_request_state {
    my ($self) = @_;
    
    # Process any pending events
    $self->process_events();
    
    # Return current state
    return $self->{request_state} // REQUEST_NONE;
}

sub get_response {
    my ($self) = @_;
    
    # Update state first
    $self->get_request_state();
    
    # Return response if complete
    return $self->{response} if ($self->{request_state} // 0) == REQUEST_COMPLETE;
    return undef;
}

sub get_error {
    my ($self) = @_;
    
    # Update state first
    $self->get_request_state();
    
    # Return error if any
    return $self->{error} if ($self->{request_state} // 0) == REQUEST_ERROR;
    return undef;
}

sub has_response {
    my ($self) = @_;
    
    # Update state first
    $self->get_request_state();
    
    return ($self->{request_state} // 0) == REQUEST_COMPLETE || 
           ($self->{request_state} // 0) == REQUEST_ERROR;
}

=head2 _extract_stateful_markers($data, $opts)

Extract and store stateful_marker / response_id from the decoded API response
for GitHub Copilot billing session continuity.

=cut

sub _extract_stateful_markers {
    my ($self, $data, $opts) = @_;

    my $model = $self->{model} || '';
    my $iteration = ($opts && $opts->{tool_call_iteration}) || 1;

    # Top-level stateful_marker
    if ($data->{stateful_marker}) {
        $self->{response_handler}->store_stateful_marker($data->{stateful_marker}, $model, $iteration);
    }

    # stateful_marker inside message (SAM approach)
    if ($data->{choices} && @{$data->{choices}} &&
        $data->{choices}[0]{message} &&
        $data->{choices}[0]{message}{stateful_marker}) {
        $self->{response_handler}->store_stateful_marker(
            $data->{choices}[0]{message}{stateful_marker}, $model, $iteration);
    }

    # Fallback: store response id (guard log behind debug check)
    if ($data->{id} && $self->{session}) {
        $self->{session}{lastGitHubCopilotResponseId} = $data->{id};
        if (should_log('DEBUG')) {
            log_debug('APIManager', "Stored response_id fallback: " . substr($data->{id}, 0, 30) . "...");
        }
    }
}

=head2 _extract_response_content($data, $use_responses_api, $opts)

Extract message content, tool_calls, reasoning_details, and Responses API
reasoning items from a decoded API response hash. Handles Responses API,
Chat Completions, text completion, direct content, message array, and
nested response formats.

Returns: ($content, $tool_calls_aref_or_undef, $reasoning_details_aref_or_undef, $responses_reasoning_items_aref_or_undef)
  - $content                          : extracted text
  - $tool_calls                       : arrayref of tool calls (Chat Completions shape)
  - $reasoning_details                : arrayref of OpenRouter/MiniMax reasoning_details
  - $responses_reasoning_items        : arrayref of Responses API reasoning items with
                                        encrypted_content + phase for round-trip

=cut

sub _extract_response_content {
    my ($self, $data, $use_responses_api, $opts) = @_;

    my $content = '';
    my $tool_calls = undef;
    my $reasoning_details = undef;
    my $responses_reasoning_items = undef;

    return ($content, $tool_calls, $reasoning_details, $responses_reasoning_items) unless ref $data eq 'HASH';

    # Responses API format (codex models, etc.)
    if ($use_responses_api && $data->{output} && ref($data->{output}) eq 'ARRAY') {
        log_debug('APIManager', "Parsing Responses API format (output items: " . scalar(@{$data->{output}}) . ")");

        my @text_parts;
        my @resp_tool_calls;
        my @reasoning_items;

        for my $item (@{$data->{output}}) {
            my $type = $item->{type} || '';

            if ($type eq 'message' && $item->{content} && ref($item->{content}) eq 'ARRAY') {
                for my $part (@{$item->{content}}) {
                    push @text_parts, $part->{text}
                        if ($part->{type} || '') eq 'output_text' && defined $part->{text};
                }
            }
            elsif ($type eq 'function_call') {
                my $func_args = $item->{arguments} // '{}';
                $func_args = safe_encode_json($func_args, '{}') if ref($func_args);
                push @resp_tool_calls, {
                    id   => $item->{call_id} || '',
                    type => 'function',
                    function => {
                        name      => $item->{name}      || '',
                        arguments => $func_args,
                    },
                };
            }
            elsif ($type eq 'reasoning') {
                # Per Responses API docs, the model emits reasoning items that
                # may carry encrypted_content (opaque blob representing the
                # model's internal state). When include: ['reasoning.encrypted_content']
                # is set, this is populated and MUST be sent back on the next
                # turn to preserve reasoning continuity. The phase field
                # distinguishes 'commentary' from 'final_answer' parts.
                if (defined $item->{encrypted_content} && length $item->{encrypted_content}) {
                    push @reasoning_items, {
                        type              => 'reasoning',
                        id                => $item->{id},
                        encrypted_content => $item->{encrypted_content},
                        summary           => $item->{summary} || [],
                        phase             => $item->{phase} // 'commentary',
                    };
                }
            }
        }

        $content    = join('', @text_parts)    if @text_parts;
        $tool_calls = \@resp_tool_calls        if @resp_tool_calls;
        my $resp_reasoning_items = \@reasoning_items if @reasoning_items;

        # Store response.id as stateful marker for billing continuity
        if ($data->{id} && $self->{session}) {
            my $iteration = ($opts && $opts->{tool_call_iteration}) || 1;
            $self->{response_handler}->store_stateful_marker($data->{id}, $self->{model} || '', $iteration);
            $self->{session}{lastGitHubCopilotResponseId} = $data->{id};
        }

        log_debug('APIManager', "Responses API: content=" . length($content) . " chars, tool_calls=" . scalar(@{$tool_calls || []}) . ", reasoning_items=" . scalar(@{$resp_reasoning_items || []}));

        return ($content, $tool_calls, undef, $resp_reasoning_items);
    }
    # Chat Completions format
    elsif ($data->{choices} && @{$data->{choices}} && $data->{choices}[0]{message}) {
        my $message = $data->{choices}[0]{message};
        $content = $message->{content};

        if ($message->{tool_calls} && ref($message->{tool_calls}) eq 'ARRAY') {
            $tool_calls = $message->{tool_calls};
            # Normalize tool call IDs and arguments format
            for my $tc (@$tool_calls) {
                if ($tc->{id} && $tc->{id} =~ /^function-call-(\d+)$/) {
                    $tc->{id} = 'call_' . substr($1, -24);
                }
                # Some servers (e.g., llama.cpp) send arguments as a parsed
                # object instead of a JSON string - re-encode if needed
                if ($tc->{function} && ref($tc->{function}{arguments})) {
                    $tc->{function}{arguments} = safe_encode_json($tc->{function}{arguments}, '{}');
                }
            }
        }

        if ($message->{reasoning_details} && ref($message->{reasoning_details}) eq 'ARRAY') {
            $reasoning_details = $message->{reasoning_details};
            log_debug('APIManager', "Extracted " . scalar(@$reasoning_details) . " reasoning_details");
        }
    }
    # Text completion format
    elsif ($data->{choices} && @{$data->{choices}}
        && defined $data->{choices}[0]{text} && length $data->{choices}[0]{text}) {
        $content = $data->{choices}[0]{text};
    }
    # Direct content format
    elsif (defined $data->{content} && length $data->{content}) {
        $content = $data->{content};
    }
    # Message array format
    elsif ($data->{messages} && @{$data->{messages}}) {
        $content = $data->{messages}[-1]{content};
    }
    # Nested response format
    elsif ($data->{response} && defined $data->{response}{content}
        && length $data->{response}{content}) {
        $content = $data->{response}{content};
    }

    return ($content, $tool_calls, $reasoning_details, $responses_reasoning_items);
}

=head2 _extract_usage_tokens($data, $use_responses_api)

Extract input/output token counts from a decoded API response.
Handles both Chat Completions (prompt_tokens/completion_tokens) and
Responses API (input_tokens/output_tokens) formats.

Returns: ($tokens_in, $tokens_out)

=cut

sub _extract_usage_tokens {
    my ($self, $data, $use_responses_api) = @_;

    return (0, 0) unless $data->{usage};

    if ($use_responses_api) {
        return (
            $data->{usage}{input_tokens}  || 0,
            $data->{usage}{output_tokens} || 0,
        );
    }

    return (
        $data->{usage}{prompt_tokens}     || $data->{usage}{input_tokens}  || 0,
        $data->{usage}{completion_tokens} || $data->{usage}{output_tokens} || 0,
    );
}

=head2 _process_copilot_usage

Process copilot_usage from GitHub Copilot response body.
As of June 2026, GitHub Copilot returns per-token billing data in the
response body via the copilot_usage field, replacing the legacy
premium request unit (PRU) quota headers.

Arguments:
- $copilot_usage: Hashref from response body {token_details => [...], total_nano_aiu => int}
- $model: Model identifier string

=cut

sub _process_copilot_usage {
    my ($self, $copilot_usage, $model) = @_;

    return unless $copilot_usage && ref($copilot_usage) eq 'HASH';

    my $total_nano_aiu = $copilot_usage->{total_nano_aiu} || 0;
    my $token_details  = $copilot_usage->{token_details} || [];

    # Convert nano AI units to AI credits and USD
    # 1 nano AIU = 10^-9 AI credits, 1 AI credit = $0.01 USD
    my $ai_credits = $total_nano_aiu / 1_000_000_000.0;
    my $cost_usd   = $ai_credits * 0.01;

    # Parse token details
    my %token_info;
    for my $detail (@$token_details) {
        my $token_type  = $detail->{token_type} || 'unknown';
        my $token_count = $detail->{token_count} || 0;
        my $batch_size  = $detail->{batch_size} || 0;
        my $cost_per_batch = $detail->{cost_per_batch} || 0;

        $token_info{$token_type} = {
            count         => $token_count,
            batch_size    => $batch_size,
            cost_per_batch => $cost_per_batch,
        };

        # Calculate price per million tokens in USD
        if ($batch_size > 0 && $cost_per_batch > 0) {
            my $price_per_m = ($cost_per_batch / 1_000_000_000.0) * 0.01 * (1_000_000.0 / $batch_size);
            $token_info{$token_type}{price_per_m_usd} = $price_per_m;
        }
    }

    my $state = $self->{session}->can('state') ? $self->{session}->state() : $self->{session};

    return unless $state && ref($state);

    # Store in session billing
    if ($state->{billing}) {
        $state->{billing}{copilot_usage} = {
            total_nano_aiu => $total_nano_aiu,
            ai_credits     => $ai_credits,
            cost_usd       => $cost_usd,
            token_details  => \%token_info,
            model          => $model,
            timestamp      => time(),
        };

        # Accumulate session totals
        $state->{billing}{total_ai_credits} //= 0;
        $state->{billing}{total_ai_credits} += $ai_credits;

        $state->{billing}{total_cost_usd} //= 0;
        $state->{billing}{total_cost_usd} += $cost_usd;
    }

    # Log the usage
    my $input_tokens  = $token_info{input}{count}  || 0;
    my $output_tokens = $token_info{output}{count} || 0;
    my $cached_tokens = $token_info{cache_read}{count} || 0;

    log_debug('APIManager', sprintf("Copilot AI Credits [%.6f credits, \$%.6f]: %d in, %d out, %d cached",
        $ai_credits, $cost_usd, $input_tokens, $output_tokens, $cached_tokens));

    # Persist session
    if (blessed($state) && $state->can('save')) {
        $state->save();
    }
}

sub _error {
    my ($self, $msg) = @_;
    log_debug('APIManager', $msg);
    return { error => 1, message => $msg };
}

=head2 _endpoint_supports_thinking()

Check if the current provider endpoint supports thinking/reasoning natively.
Used to decide whether to pass a `thinking` option to the provider's
build_request. Returns true for native providers (Anthropic, Google) that
have first-class thinking support, and for endpoints with the
`supports_reasoning` flag.

=cut

sub _endpoint_supports_thinking {
    my ($self) = @_;

    # The provider lives on the config object, not on $self. Reading
    # $self->{provider} always returned empty and disabled thinking
    # entirely; reading through config matches every other provider
    # check in this file.
    my $provider_name = $self->_effective_provider();

    # Resolve via provider registry. Anthropic, Google, MiniMax, Z.AI,
    # NVIDIA, OpenAI, DeepSeek, GitHub Copilot, OpenRouter - all declare
    # supports_reasoning in Providers.pm when they have any thinking
    # capability. This includes native-API providers (Anthropic, Google,
    # NVIDIA) and OpenAI-compat providers. Adding a new provider with
    # thinking support is a one-flag edit in Providers.pm; no change
    # needed here.
    if ($provider_name) {
        my $provider_config = get_provider($provider_name);
        return 1 if $provider_config && $provider_config->{supports_reasoning};
    }

    # Fall back to endpoint config if available.
    if ($self->{_current_endpoint_config} && $self->{_current_endpoint_config}{supports_reasoning}) {
        return 1;
    }

    return 0;
}

=head2 _get_native_provider($target_provider)

Check if the provider uses a native (non-OpenAI-compatible) API
and return the provider handler instance if so.

Arguments:
  $target_provider - Provider name to use (from _prepare_endpoint_config).
                     Falls back to config provider, then $self->{provider}.

Returns: Provider instance if native, undef if OpenAI-compatible

=cut

sub _get_native_provider {
    my ($self, $target_provider) = @_;

    # Determine which provider to check. Priority:
    # 1. $target_provider from _prepare_endpoint_config (cross-provider routing)
    # 2. Config provider
    # 3. $self->{provider} from sub-agents
    my $provider_name = $target_provider;
    $provider_name //= $self->_effective_provider();
    $provider_name //= $self->{provider};

    # Resolve custom provider aliases (e.g. "anthropic_test" -> "anthropic")
    # so get_provider can find the built-in provider definition. Without this,
    # custom aliases return undef from get_provider and we silently fall back
    # to the OpenAI-compatible path even for native providers like Anthropic.
    my $lookup_name = $provider_name;
    if ($provider_name && $self->{config} && $self->{config}->can('resolve_custom_provider')) {
        $lookup_name = $self->{config}->resolve_custom_provider($provider_name);
    }

    my $provider_config = get_provider($lookup_name);
    
    return undef unless $provider_config;
    return undef unless $provider_config->{native_api};
    
    if ($lookup_name ne $provider_name) {
        log_debug('APIManager', "_get_native_provider: provider=$provider_name (custom alias) -> resolved=$lookup_name, native_api=1");
    } else {
        log_debug('APIManager', "_get_native_provider: provider=$provider_name, native_api=1");
    }
    
    my $module = $provider_config->{provider_module};
    return undef unless $module;
    
    # Load and instantiate the provider module
    eval { (my $f = "$module.pm") =~ s{::}{/}g; require $f };
    if ($@) {
        log_debug('APIManager', "Failed to load native provider $module: $@");
        return undef;
    }
    
    # Use the target provider's default api_base when doing cross-provider routing,
    # otherwise fall back to the user-configured api_base (which may differ from
    # the provider default, e.g., for proxies).
    my $effective_api_base;
    if ($target_provider) {
        # Cross-provider routing: use the target provider's default base,
        # but allow user overrides via per-provider stored base.
        my $stored_base = $self->{config} ? $self->{config}->get_provider_base($target_provider) : undef;
        $effective_api_base = $stored_base // $provider_config->{api_base};
    } else {
        $effective_api_base = $self->_effective_api_base() // $provider_config->{api_base};
    }
    
    # Build custom headers from endpoint config (e.g., Anthropic's anthropic-version)
    my %custom_headers;
    if ($provider_config->{endpoint} && $provider_config->{endpoint}{extra_headers}) {
        %custom_headers = %{$provider_config->{endpoint}{extra_headers}};
    }
    
    log_debug('APIManager', "Creating native provider $module with custom_headers: " . encode_json(\%custom_headers));
    
    # Resolve API key for the native provider. When routing cross-provider
    # (e.g., using a NVIDIA model while the main provider is GitHub Copilot),
    # $self->{api_key} contains the main provider's key, not the target's.
    # Load the target provider's key from config, and never fall back to the
    # main provider's key: that credential belongs to a different endpoint
    # and sending it to the target host is a leak (the target rejects it
    # anyway). An empty key lets the provider module resolve its own
    # credential or report a clear authentication error.
    my $native_api_key = $self->_effective_api_key();
    if ($target_provider) {
        my $effective_provider = $self->_effective_provider();
        if (!defined $effective_provider || $target_provider ne $effective_provider) {
            # Cross-provider routing (e.g. a NVIDIA model while the main
            # provider is GitHub Copilot). $self->{api_key} holds the main
            # provider's key; never send it to a different host.
            $native_api_key = $self->{config}->get_provider_key($target_provider) // '';
        }
    }
    
    my $provider = $module->new(
        api_key => $native_api_key,
        api_base => $effective_api_base,
        model => $self->get_current_model(),
        debug => $self->{debug},
        custom_headers => \%custom_headers,
        # Custom aliases (e.g. an Anthropic-compatible Azure AI Foundry
        # deployment registered as 'anthropic_azure') must resolve
        # credentials and the protocol version against their own
        # provider entry, not the anthropic default.
        provider_name => $provider_name,
    );
    
    log_debug('APIManager', "Using native provider: $module");
    
    return $provider;
}

=head2 _send_native_streaming($provider, $messages, $tools, %opts)

Send a streaming request using a native provider implementation.

Arguments:
- $provider: Native provider instance (e.g., CLIO::Providers::Google)
- $messages: Array of messages in OpenAI format
- $tools: Array of tool definitions in OpenAI format
- %opts: Options including callbacks (on_chunk, on_tool_call)

Returns: Same format as send_request_streaming

=cut

sub _send_native_streaming {
    my ($self, $provider, $messages, $tools, %opts) = @_;

    my $on_chunk = $opts{on_chunk};
    my $on_tool_call = $opts{on_tool_call};
    my $on_thinking = $opts{on_thinking};

    # Hoist thinking_effort to outer scope so the self-correcting retry
    # block (inside the 400 error handler, ~150 lines below) can use it.

    # Hoist thinking_mode (auto|enabled|disabled). Resolved once so both
    # the initial send and the self-correcting retry use the same value.
    my $thinking_mode = $self->{config} ? ($self->{config}->get('thinking_mode') // 'auto') : 'auto';
    my $effort = $self->{config} ? ($self->{config}->get('thinking_effort') // 'medium') : 'medium';

    # Build thinking config for providers that support it. The harness
    # knows the user's preference (show_thinking, thinking_effort) and the
    # endpoint config (which provider we're talking to). The provider's
    # build_request translates this into the native format.
    my $thinking_opt;
    if ($self->_endpoint_supports_thinking()) {
        # If a previous request flagged that reasoning/thinking is not supported
        # by this model, don't send thinking params again.
        my $reasoning_blocked = $self->{response_handler} && $self->{response_handler}{_no_reasoning};
        my $show_thinking = $self->{config} ? $self->{config}->get('show_thinking') : 0;
        my $full_model_for_caps = $opts{model} // $self->{model} // $self->get_current_model();
        my $provider_supports = $self->_model_supports_reasoning($full_model_for_caps);
        my $caps = $full_model_for_caps ? $self->get_model_capabilities($full_model_for_caps) : undef;
        my $requires_adaptive = ($caps && $caps->{requires_adaptive_thinking}) ? 1 : 0;
        # Fallback when MCM has no data (no API key, network failure, brand
        # new model not yet in the cache). Match the well-known families
        # that REQUIRE adaptive - this is the safety net for the Fable 5 /
        # Mythos 5 / Mythos Preview case where the API rejects
        # {type:"disabled"} with HTTP 400. Detection is model-name based,
        # not provider-name based: the Anthropic family naming tokens
        # (fable/mythos) are unique enough to Anthropic that a regex
        # against the model name catches both native Anthropic and any
        # Anthropic-compatible proxy (Azure Foundry, internal deployments)
        # that registers under a different provider name.
        if (!$requires_adaptive && defined $full_model_for_caps) {
            my $bare = $full_model_for_caps;
            $bare =~ s{^[^/]+/}{};  # Strip provider/ prefix if present.
            $requires_adaptive = 1 if $bare =~ /-(?:fable|mythos)-5(?:-|$|\b)/i;
            $requires_adaptive = 1 if $bare =~ /^claude-mythos-preview(?:-|$|\b)/i;
        }

        # Three-way decision via thinking_mode (default: auto).
        # auto:     Anthropic -> send adaptive (recommended by Anthropic;
        #           happens regardless of show_thinking - the model decides
        #           whether to actually think). Other providers: gate on
        #           show_thinking to preserve current behavior.
        # enabled:  Force thinking ON. Uses the model's native mode
        #           (adaptive for current Anthropic, enabled for legacy).
        # disabled: Omit thinking. Overridden to adaptive with a warning
        #           for models that REQUIRE adaptive (Fable 5, Mythos 5,
        #           Mythos Preview) because the API rejects
        #           {type:"disabled"} on those with HTTP 400.
        if ($reasoning_blocked) {
            # Model rejected reasoning params on a previous request - disable.
            $thinking_opt = { enabled => 0 };
        }
        elsif ($thinking_mode eq 'disabled') {
            if ($requires_adaptive) {
                # Override: this model rejects {type:"disabled"} with HTTP 400.
                log_debug('APIManager', "thinking_mode=disabled ignored for $full_model_for_caps: model requires adaptive thinking (API rejects {type:disabled})");
                $thinking_opt = {
                    enabled => 1,
                    effort  => $effort,
                    mode    => 'adaptive',
                };
            }
            else {
                $thinking_opt = { enabled => 0 };
            }
        }
        elsif ($thinking_mode eq 'enabled' && $provider_supports) {
            my $reasoning_mode = $full_model_for_caps ? $self->_get_reasoning_mode($full_model_for_caps) : undef;
            $thinking_opt = {
                enabled => 1,
                effort  => $effort,
                ($reasoning_mode ? (mode => $reasoning_mode) : ()),
            };
        }
        elsif ($thinking_mode eq 'auto') {
            my $provider_name = $self->_effective_provider();
            if ($provider_name eq 'anthropic' && $provider_supports) {
                $thinking_opt = {
                    enabled => 1,
                    effort  => $effort,
                    mode    => 'adaptive',
                };
            }
            elsif ($show_thinking && $provider_supports) {
                my $reasoning_mode = $full_model_for_caps ? $self->_get_reasoning_mode($full_model_for_caps) : undef;
                $thinking_opt = {
                    enabled => 1,
                    effort  => $effort,
                    ($reasoning_mode ? (mode => $reasoning_mode) : ()),
                };
            }
            elsif (!$show_thinking) {
                $thinking_opt = { enabled => 0 };
            }
        }
        # When show_thinking is on but model doesn't support reasoning,
        # don't pass any thinking option (provider will skip it).
    }

    # Build the request using the native provider
    # Use get_current_model() for full model ID with prefix (required by native providers like NVIDIA)
    my $full_model = $self->get_current_model();
    # Effective sampling values (caller opts > CLI flag > session > config).
    # Resolved once for the initial request and the self-correcting retry.
    # Native providers gate on defined-ness and drop what they cannot map.
    my $sampling = $self->_resolved_sampling_params(\%opts);

    my $budget_limit = $self->_compute_budget_aware_max_output_tokens($messages);
    my %build_opts = (
        model => $full_model,
        max_tokens => $opts{max_tokens} // $budget_limit,
        ($thinking_opt ? (thinking => $thinking_opt) : ()),
        %$sampling,
    );
    my $request = $provider->build_request($messages, $tools, \%build_opts);

    # A native provider reports credential failures separately from HTTP
    # errors. Surface the real cause instead of sending the request
    # unauthenticated and reporting an opaque 401.
    if ($request && $request->{credential_error}) {
        my $err = $request->{credential_error};
        $err =~ s/\s+$//;
        log_debug('APIManager', "Native provider credential error: $err");
        return {
            success    => 0,
            error      => $err,
            # Same type ResponseHandler uses for authentication failures.
            # 'authentication' matched no branch in ErrorHandler, so a
            # missing native-provider credential fell through to the
            # generic non-retryable tail and looped.
            error_type => 'auth_failed',
        };
    }

    # Same check as the OpenAI-compatible path: a native body is assembled
    # by the provider module, so it needs its own look before sending.
    if ($request) {
        my $egress = $self->_credential_egress_review($request->{body}, 'native request');
        if ($egress->{action} eq 'deny') {
            return {
                success           => 0,
                error             => $egress->{error},
                retryable         => 0,
                error_type        => 'credential_egress_blocked',
                credential_labels => $egress->{labels},
            };
        }
        $request->{body} = $egress->{body} if $egress->{action} eq 'scrub';
    }
    
    # Initialize tracking
    my $start_time = time();
    my $first_token_time;
    my $accumulated_content = '';
    my @tool_calls;
    my $current_tool_call;
    my $token_count = 0;
    my $buffer = '';
    my %usage_tracking = (
        input_tokens                => 0,
        output_tokens               => 0,
        cache_creation_input_tokens => 0,
    );

    # State hash for native streaming (mirrors $ss in OpenAI-compatible path)
    # Allows stashing SSE errors for proper handling after streaming completes
    my %ns = (
        _sse_error => undef,
        _stop_reason => undef,
        _stop_details => undef,
        model => $full_model,
    );
    
    # Create HTTP client with the same timeout policy as the OpenAI-compatible
    # path (see _provider_http_timeout). Native providers are cloud-tier today,
    # but the flags are honoured so a local or route-based native provider
    # gets the same derived ceiling as any other.
    my $ua_timeout;
    my $native_provider_name;
    {
        ($native_provider_name) = $self->_parse_model_provider($full_model);
        $native_provider_name //= $self->{provider} // $self->_effective_provider();
        require CLIO::Providers;
        my $native_provider_def = CLIO::Providers::get_provider($native_provider_name);
        $ua_timeout = $self->_provider_http_timeout(
            slow_api      => $native_provider_def && $native_provider_def->{slow_api},
            route_timeout => $native_provider_def && $native_provider_def->{route_timeout},
            max_tokens    => $build_opts{max_tokens},
            provider_name => $native_provider_name,
        );
    }
    my $ua = $self->_get_shared_http_client(
        timeout => $ua_timeout,
        agent => 'CLIO/1.0',
        ssl_opts => { verify_hostname => 1 },
    );
    
    log_debug('APIManager', "Native request to: $request->{url}");
    
    # Make streaming request using curl-based streaming (no HTTP::Request dependency)
    my $response;
    eval {
        $response = $ua->_request_via_curl_streaming(
            $request->{method},
            $request->{url},
            $request->{headers},
            $request->{body},
            sub {
                my ($chunk, $resp, $proto) = @_;
                
                $buffer .= $chunk;
            
            # Normalize CRLF to LF for providers that use \r\n line endings
            $buffer =~ s/\r\n/\n/g;
            
            # Process complete SSE events
            while ($buffer =~ s/^(.*?)\n//s) {
                # Check for user interrupt after each SSE event.
                # Uses the same two-tier check as send_request_streaming:
                # pending() fast path (ALRM handler set the flag), then
                # check() with a non-blocking ReadKey for active detection.
                if (eval { CLIO::Core::Interrupt::pending(session => $self->{session}) }
                    || eval { CLIO::Core::Interrupt::check(session => $self->{session}) }) {
                    log_debug('APIManager', "Interrupt detected in native SSE stream, aborting");
                    last;
                }
                my $event = $provider->parse_stream_event($1);
                next unless $event;

                my $type = $event->{type};
                if ($type eq 'text') {
                    $first_token_time //= time();
                    $token_count++;
                    $accumulated_content .= $event->{content};
                    $on_chunk->($event->{content}) if $on_chunk;
                }
                elsif ($type =~ /^thinking/) {
                    if ($on_thinking) {
                        $type eq 'thinking'         ? $on_thinking->($event->{content})
                      : $type eq 'thinking_start'   ? $on_thinking->(undef, 'start')
                      : $type eq 'thinking_end'     ? $on_thinking->(undef, 'end')
                      : $type eq 'thinking_redacted' ? $on_thinking->(undef, 'redacted')
                      :                               $on_thinking->(undef, 'end');
                    }
                }
                elsif ($type eq 'tool_start') {
                    $current_tool_call = { id => $event->{id}, type => 'function',
                        function => { name => $event->{name}, arguments => '' } };
                }
                elsif ($type eq 'tool_args' && $current_tool_call) {
                    $current_tool_call->{function}{arguments} .= $event->{content};
                    # NVIDIA sends finish_reason alongside the last tool_calls delta.
                    # The provider sets also_tool_end to signal that this event
                    # completes the tool call - finalize it immediately.
                    if ($event->{also_tool_end}) {
                        push @tool_calls, $current_tool_call;
                        $on_tool_call->($current_tool_call->{function}{name}) if $on_tool_call;
                        $current_tool_call = undef;
                    }
                }
                elsif ($type eq 'tool_end') {
                    # Google sends complete tool calls as single tool_end (no prior tool_start)
                    if (!$current_tool_call && $event->{name}) {
                        $current_tool_call = { id => $event->{id}, type => 'function',
                            function => { name => $event->{name}, arguments => '' } };
                    }
                    if ($current_tool_call) {
                        $current_tool_call->{function}{arguments} = encode_json($event->{arguments})
                            if $event->{arguments};
                        push @tool_calls, $current_tool_call;
                        $on_tool_call->($current_tool_call->{function}{name}) if $on_tool_call;
                        $current_tool_call = undef;
                    }
                }
                elsif ($type eq 'error') {
                    # Stash SSE error instead of croaking - the eval wrapper
                    # around curl streaming will catch and log it, but we need
                    # to surface it properly via _finalize_streaming_response
                    $ns{_sse_error} = {
                        code    => $event->{code} // $event->{type} // 'overloaded',
                        message => $event->{message} // 'Overloaded',
                    };
                    return;  # No content/tool_calls to extract from this chunk
                }
                elsif ($type eq 'usage') {
                    # Track token usage from native providers (Anthropic, Google)
                    $usage_tracking{input_tokens} += ($event->{input_tokens} // 0);
                    $usage_tracking{output_tokens} += ($event->{output_tokens} // 0);
                    # Anthropic ITPM counts cache_creation_input_tokens as uncached
                    # input. Track it separately so the ITPM record below can
                    # include it. Cache reads are not counted toward ITPM and
                    # don't need to be tracked here.
                    $usage_tracking{cache_creation_input_tokens} += ($event->{cache_creation_input_tokens} // 0);
                }
                elsif ($type eq 'stop') {
                    # Every native provider emits its own stop event with a
                    # normalized stop_reason (Anthropic: end_turn/tool_use/
                    # max_tokens/refusal/..., Google: STOP/MAX_TOKENS/...,
                    # NVIDIA: finish_reason). It used to be dropped here and
                    # the result hardcoded finish_reason='stop', which
                    # reported max_tokens truncation as a clean completion and
                    # skipped the continuation path entirely.
                    $ns{_stop_reason} = $event->{stop_reason}
                        if defined $event->{stop_reason} && length $event->{stop_reason};
                    $ns{_stop_details} = $event->{stop_details}
                        if $event->{stop_details} && ref($event->{stop_details}) eq 'HASH';
                    # Some providers report usage on the stop event.
                    $usage_tracking{input_tokens}  += ($event->{input_tokens} // 0);
                    $usage_tracking{output_tokens} += ($event->{output_tokens} // 0);
                }
            }
        });
    };

    # Check for user interrupt during native streaming. The curl streaming
    # loop in CLIO::Compat::HTTP kills the curl process and breaks when
    # Interrupt::pending() is true (set by the ALRM handler). Detect it
    # here and return an interrupted result instead of treating the
    # killed-process response as an HTTP error.
    if (eval { CLIO::Core::Interrupt::pending(session => $self->{session}) }) {
        log_debug('APIManager', "Native streaming interrupted by user (ESC)");
        my $native_provider_label = undef;
        if ($self->{_current_endpoint_config}) {
            $native_provider_label = $self->{_current_endpoint_config}{requires_copilot_headers} ? 'GitHub Copilot'
                            : $self->{_current_endpoint_config}{google} ? 'Google'
                            : $self->{_current_endpoint_config}{anthropic} ? 'Anthropic'
                            : $self->{_current_endpoint_config}{nvidia} ? 'NVIDIA'
                            : 'API';
        }
        my $np = $native_provider_label ? lc($native_provider_label) : 'unknown';
        $self->{rate_limiter}->release($np) if $self->{rate_limiter};
        if ($self->{response_handler}) {
            $self->{response_handler}->release_broker_slot($response, 200);
        }
        # Do NOT clear the interrupt flag here - let the orchestrator
        # detect it via Interrupt::pending() and handle it.
        return {
            success => 0,
            error => 'Interrupted by user',
            interrupted => 1,
            retryable => 0,
            error_type => 'user_interrupt',
            content => $accumulated_content,
            ( @tool_calls ? (tool_calls => \@tool_calls) : () ),
        };
    }
    
    if ($@) {
        log_debug('APIManager', "Native streaming failed: $@");
        return { success => 0, error => $@ };
    }

    # Check for stashed SSE error (mirrors _finalize_streaming_response pattern)
    if ($ns{_sse_error}) {
        my $sse_err = $ns{_sse_error};
        log_debug('APIManager', "Native streaming SSE error: code=$sse_err->{code} msg=$sse_err->{message}");
        # Teach the throttle the same way the OpenAI-compatible path does.
        # Without this, native providers (Anthropic, Google, NVIDIA-native) miss
        # out on proactive pacing after capacity errors.
        my $error_type = ($sse_err->{code} =~ /rate.?lim/i || $sse_err->{message} =~ /rate.?lim|ResourceExhausted|Worker.*limit|quota|too many requests/i) ? 'rate_limit'
                         : ($sse_err->{code} =~ /overload|busy|throttle/i || $sse_err->{message} =~ /overload|busy|throttle/i) ? 'overloaded'
                         : 'server_error';
        $self->report_rate_limit_for_model($ns{model}) if $error_type eq 'rate_limit'
                                                       || $error_type eq 'overloaded'
                                                       || ($sse_err->{code} =~ /^5\d{2}$/);
        return {
            success => 0,
            error => "SSE error from provider: " . ($sse_err->{message} // 'unknown') . " (code=$sse_err->{code})",
            retryable => 1,
            retry_after => 30,
            error_type => $error_type,
        };
    }

    if (!$response->is_success) {
        my $status = $response->code;
        my $error_body = $response->decoded_content // '';
        log_debug('APIManager', "Native API error $status: $error_body");

        # Hand the broker its slot back before returning: this branch returns
        # its own result and never reaches the success path that normally
        # releases. Under multi-agent coordination a leaked slot stays counted
        # against the provider for the rest of the run.
        $self->{response_handler}->release_broker_slot($response, $status)
            if $self->{response_handler};

        # A 599 with curl exit 28 is CLIO's own deadline expiring, not a
        # provider failure. Reporting it as connection_error retries forever:
        # the response needs longer than the ceiling every single time.
        if (my $deadline = $self->_deadline_failure_result($response,
                timeout    => $ua_timeout,
                content    => $accumulated_content,
                tool_calls => scalar @tool_calls)) {
            return $deadline;
        }

        # Classify the rest of the errors. Genuine 599s (connection reset,
        # TLS failure, DNS) mean the request never completed and a retry can
        # legitimately succeed, so they keep the connection_error budget.
        my $result = {
            success => 0,
            error => "HTTP $status" . ($error_body =~ /\S/ ? ": $error_body" : ''),
            retryable => ($status == 429 || $status >= 500 || $status == 599),
        };
        if ($status == 599) {
            # Connection-level failure. The reason field from the HTTP compat
            # layer carries the curl error description.
            my $reason = eval { $response->message } // 'Connection error';
            my $subtype = eval { $response->{connection_subtype} };
            my $elapsed = eval { $response->{elapsed} };
            if (CLIO::Core::API::ResponseHandler::is_local_write_subtype($subtype)) {
                # Local disk failure: the request payload could not be written
                # to its temp file, or curl could not write/read its scratch
                # files. Nothing reached the network, and retrying cannot free
                # the disk - classify it as a non-retryable local I/O error
                # instead of a connection error with an unbounded budget.
                $result->{error} = "Local disk error: $reason. The request was not sent. "
                                 . "Free space in the temporary directory ("
                                 . (length($ENV{TMPDIR} // '') ? $ENV{TMPDIR} : '/tmp')
                                 . ") and try again.";
                $result->{retryable} = 0;
                $result->{error_type} = 'local_io_error';
                $result->{connection_subtype} = $subtype;
                $result->{elapsed} = $elapsed if defined $elapsed;
            }
            else {
                $result->{error} = "Connection error: $reason";
                $result->{retryable} = 1;
                $result->{retry_after} = 3;
                $result->{error_type} = 'connection_error';
                $result->{connection_subtype} = $subtype if defined $subtype;
                $result->{elapsed} = $elapsed if defined $elapsed;
                $result->{user_message} = defined $subtype && $subtype eq 'connect_timeout'
                    ? "Could not open a connection to the provider in time."
                    : "The connection to the provider failed before a response arrived.";
            }
        }

        if ($status == 429) {
           $result->{error_type} = 'rate_limit';
           # Try to extract retry_after from the error body.
           # Anthropic proxy format: {"error": {"code": "RateLimitReached", "message": "Please wait 38 seconds..."}}
           my $error_obj = safe_decode_json($error_body);
           if ($@ || ref($error_obj) ne 'HASH') {
               $error_obj = undef;
           }
           my $err_msg = '';
           if ($error_obj) {
               # Navigate to the error message (various formats)
               if (ref($error_obj->{error}) eq 'HASH') {
                   $err_msg = $error_obj->{error}{message} // '';
               } else {
                   $err_msg = ($error_obj->{error} // '') . ($error_obj->{message} // '');
               }
           }
            # Check Retry-After header first (authoritative for Azure APIM proxies),
            # then fall back to body text extraction.
            my $resp_headers = $response->can("headers") ? $response->headers : undef;
            my $header_retry;
            if (ref($resp_headers) eq 'HASH') {
                $header_retry = $resp_headers->{'retry-after'};
            } elsif ($resp_headers && $resp_headers->can("header")) {
                $header_retry = $resp_headers->header("Retry-After");
            }
            if ($header_retry && $header_retry =~ /^([\d.]+)$/) {
                $result->{retry_after} = int($1) + 1;
            }
            # Fall back to body text if header didn't provide retry_after
            elsif ($err_msg =~ /(?:please\s+wait|retry\s+in)\s+([\d.]+)\s*s(?:econds?)?/i) {
                $result->{retry_after} = int($1) + 1;
            }
            # Also check Retry-After header via response object (fallback)
            elsif (my $retry_after_header = $response->header('Retry-After')) {
                $result->{retry_after} = int($retry_after_header) + 1;
            }
            else {
                $result->{retry_after} = 60;  # Default backoff
            }
            # Process rate limit headers from 429 responses too
            if ($self->{response_handler} && $resp_headers) {
                my $rate_limit_info = $self->{response_handler}->process_rate_limit_headers($resp_headers);
                # Anthropic 429 surfaces the most-correct ITPM/OTPM/RPM
                # numbers we will see. Seed the throttle snapshot AND the
                # learned limit so future requests throttle proactively.
                if (ref($rate_limit_info) eq 'HASH' && ref($rate_limit_info->{rate_limit_info}) eq 'HASH') {
                    $self->_apply_anthropic_rate_limit_headers($ns{model}, $rate_limit_info->{rate_limit_info});
                }
                # Also report as a rate-limit event so request-count
                # learning still kicks in for proxies that hide the
                # anthropic-ratelimit-* headers.
                $self->report_rate_limit_for_model($ns{model});
            }
        }
        elsif ($status == 400) {
            # Parse 400 errors for structured error info
            my $error_obj = safe_decode_json($error_body);
            if ($@ || ref($error_obj) ne 'HASH') {
                $error_obj = undef;
            }
            my $err_msg = '';
            if ($error_obj) {
                if (ref($error_obj->{error}) eq 'HASH') {
                    $err_msg = $error_obj->{error}{message} // '';
                } else {
                    $err_msg = ($error_obj->{error} // '') . ($error_obj->{message} // '');
                }
            }
            # Use the full error message for better diagnostics
            $result->{error} = $err_msg || "HTTP 400";

            # Check if ResponseHandler detected a self-describing
            # mode-mismatch error and stashed the correct mode. If so,
            # this is NOT a hard failure - we can retry immediately with
            # the corrected mode AND persist the learning so future
            # requests for this model get it right the first time.
            #
            # The API itself tells us the right mode in its error
            # message (e.g. "Use thinking.type.adaptive"). This is
            # naming-convention agnostic: works for any current or
            # future Anthropic model - we never look at the name,
            if ($self->{response_handler} && $self->{response_handler}{_correct_reasoning_mode}) {
                my $correct_mode = delete $self->{response_handler}{_correct_reasoning_mode};
                my $full_model = $opts{model} // $self->{model} // $self->get_current_model();
                my ($provider_name, $api_model) = $self->_parse_model_provider($full_model);
                $provider_name //= $self->_effective_provider();

                # Persist the learning to MCM cache so subsequent
                # requests don't have to repeat the failed round-trip.
                # This is the "self-correcting" part - once learned,
                # always learned (until cache TTL expires).
                if ($provider_name && $api_model) {
                    eval {
                        require CLIO::Core::ModelCapabilitiesManager;
                        my $mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => $self->{debug});
                        $mcm->set_reasoning_mode($provider_name, $api_model, $correct_mode);
                    };
                    if ($@) {
                        log_debug('APIManager', "Failed to persist learned reasoning_mode: $@");
                    }
                }

                # Also clear APIManager's per-request capability cache
                # for this model so the next lookup re-reads from MCM
                # and gets the corrected mode immediately.
                delete $self->{_model_capabilities_cache}{$full_model};

                log_debug('APIManager', "Self-correcting retry with reasoning_mode=$correct_mode for $full_model");

                # Rebuild the request with the corrected mode.
                my $thinking_opt_corrected = {
                    enabled => 1,
                    effort  => $effort,
                    mode    => $correct_mode,
                };
                my $budget_limit_retry = $self->_compute_budget_aware_max_output_tokens($messages);
                my %build_opts_retry = (
                    model      => $full_model,
                    max_tokens => $opts{max_tokens} // $budget_limit_retry,
                    thinking   => $thinking_opt_corrected,
                    %$sampling,
                );
                my $request_retry = $provider->build_request($messages, $tools, \%build_opts_retry);

                # Track second attempt metrics
                my $retry_start_time = time();
                my $retry_first_token_time;
                my $retry_accumulated_content = '';
                my @retry_tool_calls;
                my $retry_current_tool_call;
                my $retry_token_count = 0;
                my $retry_stop_reason;
                my $retry_buffer = '';
                my %retry_usage_tracking = (
                        input_tokens                => 0,
                        output_tokens               => 0,
                        cache_creation_input_tokens => 0,
                    );

                # Rebuilt body, so it gets the same check as the first one.
                my $egress = $self->_credential_egress_review($request_retry->{body}, 'native retry request');
                if ($egress->{action} eq 'deny') {
                    return {
                        success           => 0,
                        error             => $egress->{error},
                        retryable         => 0,
                        error_type        => 'credential_egress_blocked',
                        credential_labels => $egress->{labels},
                    };
                }
                $request_retry->{body} = $egress->{body} if $egress->{action} eq 'scrub';

                my $retry_response;
                eval {
                    $retry_response = $ua->_request_via_curl_streaming(
                        $request_retry->{method},
                        $request_retry->{url},
                        $request_retry->{headers},
                        $request_retry->{body},
                        sub {
                            my ($chunk, $resp, $proto) = @_;

                            $retry_buffer .= $chunk;
                            $retry_buffer =~ s/\r\n/\n/g;

                            while ($retry_buffer =~ s/^(.*?)\n//s) {
                                my $event = $provider->parse_stream_event($1);
                                next unless $event;

                                my $type = $event->{type};
                                if ($type eq 'text') {
                                    $retry_first_token_time //= time();
                                    $retry_token_count++;
                                    $retry_accumulated_content .= $event->{content};
                                    $on_chunk->($event->{content}) if $on_chunk;
                                }
                                elsif ($type =~ /^thinking/) {
                                    if ($on_thinking) {
                                        $type eq 'thinking'         ? $on_thinking->($event->{content})
                                      : $type eq 'thinking_start'   ? $on_thinking->(undef, 'start')
                                      : $type eq 'thinking_end'     ? $on_thinking->(undef, 'end')
                                      : $type eq 'thinking_redacted' ? $on_thinking->(undef, 'redacted')
                                      :                               $on_thinking->(undef, 'end');
                                    }
                                }
                                elsif ($type eq 'tool_start') {
                                    $retry_current_tool_call = { id => $event->{id}, type => 'function',
                                        function => { name => $event->{name}, arguments => '' } };
                                }
                                elsif ($type eq 'tool_args' && $retry_current_tool_call) {
                                    $retry_current_tool_call->{function}{arguments} .= $event->{content};
                                }
                                elsif ($type eq 'tool_end') {
                                    if (!$retry_current_tool_call && $event->{name}) {
                                        $retry_current_tool_call = { id => $event->{id}, type => 'function',
                                            function => { name => $event->{name}, arguments => '' } };
                                    }
                                    if ($retry_current_tool_call) {
                                        $retry_current_tool_call->{function}{arguments} = encode_json($event->{arguments})
                                            if $event->{arguments};
                                        push @retry_tool_calls, $retry_current_tool_call;
                                        $on_tool_call->($retry_current_tool_call->{function}{name}) if $on_tool_call;
                                        $retry_current_tool_call = undef;
                                    }
                                }
                                elsif ($type eq 'error') {
                                    # Stash SSE error instead of croaking - same pattern as initial request
                                    $ns{_sse_error} = {
                                        code    => $event->{code} // $event->{type} // 'overloaded',
                                        message => $event->{message} // 'Overloaded',
                                    };
                                    return;  # No content/tool_calls to extract from this chunk
                                }
                                elsif ($type eq 'stop') {
                                    # Same truncation signal as the primary
                                    # stream - without it a max_tokens retry
                                    # would look like a completed turn.
                                    $retry_stop_reason = $event->{stop_reason}
                                        if defined $event->{stop_reason} && length $event->{stop_reason};
                                }
                                elsif ($type eq 'usage') {
                                    $retry_usage_tracking{input_tokens} += ($event->{input_tokens} // 0);
                                    $retry_usage_tracking{output_tokens} += ($event->{output_tokens} // 0);
                                    $retry_usage_tracking{cache_creation_input_tokens} += ($event->{cache_creation_input_tokens} // 0);
                                }
                            }
                        });
                };

                if ($@) {
                    log_debug('APIManager', "Self-correcting retry failed: $@");
                    return { success => 0, error => "Self-correcting retry failed: $@", retryable => 0 };
                }

                if (!$retry_response->is_success) {
                    my $retry_status = $retry_response->code;
                    my $retry_error_body = $retry_response->decoded_content // '';
                    log_debug('APIManager', "Self-correcting retry still failed: HTTP $retry_status: $retry_error_body");
                    # Surface the original 400 error so the user knows
                    # what happened, plus a note about the retry.
                    return {
                        success => 0,
                        error => "$result->{error} (self-correcting retry with mode=$correct_mode also failed: HTTP $retry_status)",
                        retryable => ($retry_status == 429 || $retry_status >= 500),
                    };
                }

                # Retry succeeded - emit results as if the original request
                # worked, with usage/metrics tracked from the retry.
                my $retry_duration = time() - $retry_start_time;
                my $retry_result = {
                    success => 1,
                    content => $retry_accumulated_content,
                    metrics => {
                        ttft => ($retry_first_token_time ? $retry_first_token_time - $retry_start_time : $retry_duration),
                        tps => ($retry_duration > 0 ? $retry_token_count / $retry_duration : 0),
                        tokens => $retry_token_count,
                        duration => $retry_duration,
                    },
                    usage => {
                        prompt_tokens                => $retry_usage_tracking{input_tokens} || 0,
                        completion_tokens             => $retry_usage_tracking{output_tokens} || $retry_token_count,
                        cache_creation_input_tokens   => $retry_usage_tracking{cache_creation_input_tokens} || 0,
                        total_tokens                  => ($retry_usage_tracking{input_tokens} || 0) + ($retry_usage_tracking{output_tokens} || $retry_token_count),
                    },
                    finish_reason => (@retry_tool_calls ? 'tool_calls' : ($retry_stop_reason // 'stop')),
                    _self_corrected_mode => $correct_mode,  # marker for callers/debugging
                };
                $retry_result->{tool_calls} = \@retry_tool_calls if @retry_tool_calls;

                # Capture thinking blocks from retry
                if ($provider->can('get_thinking_blocks')) {
                    my $blocks = $provider->get_thinking_blocks();
                    if ($blocks && ref($blocks) eq 'ARRAY' && @$blocks) {
                        $retry_result->{reasoning_blocks} = $blocks;
                    }
                    $provider->clear_thinking_blocks() if $provider->can('clear_thinking_blocks');
                }

                return $retry_result;
            }
        }

        return $result;
   }

    # Process rate limit headers on successful responses too (proactive token quota tracking)
    if ($self->{response_handler}) {
        my $resp_headers = $response->can("headers") ? $response->headers : undef;
        my $rate_limit_info = $self->{response_handler}->process_rate_limit_headers($resp_headers) if $resp_headers;
        if (ref($rate_limit_info) eq 'HASH' && ref($rate_limit_info->{rate_limit_info}) eq 'HASH') {
            $self->_apply_anthropic_rate_limit_headers($ns{model}, $rate_limit_info->{rate_limit_info});
        }
    }

    # Record this turn's real input tokens against the sliding window so
    # next request's preflight throttle sees accurate numbers. Without
    # this the window stays empty and we only ever learn from 429 events.
    # Per Anthropic docs, ITPM counts (input_tokens + cache_creation_input_tokens).
    # Cache reads do NOT count, so we don't include them. Without adding
    # cache_creation, the first request of a session (or any request after
    # cache TTL expiry) under-counts its real ITPM consumption by the size
    # of the cached prefix (system prompt + tools, often 30-80K tokens).
    if ($ns{model}) {
        my $recorded_input = ($usage_tracking{input_tokens}                // 0)
                           + ($usage_tracking{cache_creation_input_tokens} // 0);
        $self->_model_input_token_throttle_record($ns{model}, $recorded_input) if $recorded_input > 0;
        # Report to broker (sub-agent case) so cross-agent ITPM tracking
        # sees this request's contribution. Fire-and-forget.
        if ($self->{broker_client} && $recorded_input > 0) {
            eval {
                local $SIG{PIPE} = 'IGNORE';
                $self->{broker_client}->report_api_tokens(
                    model                        => $ns{model},
                    input_tokens                 => ($usage_tracking{input_tokens}                // 0),
                    cache_creation_input_tokens  => ($usage_tracking{cache_creation_input_tokens} // 0),
                );
            };
        }
    }

    # Anthropic may emit stop_reason + usage in a single message_delta event.
    # parse_stream_event only returns one event per call, so the usage is
    # stashed on the provider. Recover it here for accurate billing.
    if ($provider->can('get_final_usage')) {
        my $final_usage = $provider->get_final_usage();
        if ($final_usage && $final_usage->{output_tokens}) {
            if (!$usage_tracking{output_tokens} || $usage_tracking{output_tokens} < $final_usage->{output_tokens}) {
                $usage_tracking{output_tokens} = $final_usage->{output_tokens};
                log_debug('APIManager', sprintf("Recovered final usage from provider: %d output tokens", $final_usage->{output_tokens}));
            }
        }
    }

    # Check for stashed SSE error (mirrors _finalize_streaming_response pattern)
    if ($ns{_sse_error}) {
        my $sse_err = $ns{_sse_error};
        log_debug('APIManager', "Native streaming SSE error: code=$sse_err->{code} msg=$sse_err->{message}");
        # Teach the throttle the same way the OpenAI-compatible path does.
        # Self-correcting retry path - same throttle learning logic.
        my $error_type = ($sse_err->{code} =~ /rate.?lim/i || $sse_err->{message} =~ /rate.?lim|ResourceExhausted|Worker.*limit|quota|too many requests/i) ? 'rate_limit'
                         : ($sse_err->{code} =~ /overload|busy|throttle/i || $sse_err->{message} =~ /overload|busy|throttle/i) ? 'overloaded'
                         : 'server_error';
        $self->report_rate_limit_for_model($ns{model}) if $error_type eq 'rate_limit'
                                                       || $error_type eq 'overloaded'
                                                       || ($sse_err->{code} =~ /^5\d{2}$/);
        return {
            success => 0,
            error => "SSE error from provider: " . ($sse_err->{message} // 'unknown') . " (code=$sse_err->{code})",
            retryable => 1,
            retry_after => 30,
            error_type => $error_type,
        };
    }

    # Build result
    my $duration = time() - $start_time;
    # Tool calls win: a provider can report end_turn on the same turn it
    # emits a tool_use block, and the orchestrator must run the tools.
    my $finish_reason = @tool_calls
        ? 'tool_calls'
        : ($ns{_stop_reason} // 'stop');

    # A refusal arrives as HTTP 200 with empty content. Presenting an empty
    # assistant turn tells the user nothing; name the refusal and the
    # category instead. The explanation text comes from the API and is
    # explicitly unstable, so it is displayed, never parsed.
    if ($finish_reason eq 'refusal'
        && !length($accumulated_content // '')
        && !@tool_calls) {
        my $details = $ns{_stop_details} || {};
        my $category = $details->{category};
        my $explanation = $details->{explanation};
        my $note = '[Claude declined this request';
        $note .= " (category: $category)" if defined $category && length $category;
        $note .= ']';
        $note .= ' ' . $explanation if defined $explanation && length $explanation;
        $note .= ' Retry with a different prompt or another model.' if !$explanation;
        $accumulated_content = $note;
        log_debug('APIManager', "Native refusal: category=" . ($category // 'null')
            . " explanation=" . ($explanation // 'null'));
    }

    my $result = {
        success => 1, content => $accumulated_content,
        metrics => { ttft => ($first_token_time ? $first_token_time - $start_time : $duration),
                     tps => ($duration > 0 ? $token_count / $duration : 0),
                     tokens => $token_count, duration => $duration },
        usage => {
            prompt_tokens                => $usage_tracking{input_tokens} || 0,
            completion_tokens              => $usage_tracking{output_tokens} || $token_count,
            cache_creation_input_tokens    => $usage_tracking{cache_creation_input_tokens} || 0,
            total_tokens                   => ($usage_tracking{input_tokens} || 0) + ($usage_tracking{output_tokens} || $token_count),
        },
        finish_reason => $finish_reason,
    };
    $result->{stop_details} = $ns{_stop_details} if $ns{_stop_details};
    $result->{tool_calls} = \@tool_calls if @tool_calls;

    # Capture thinking blocks (with signature / redacted_thinking / thoughtSignature)
    # from the provider so the caller can persist them to the assistant message
    # for multi-turn round-trip.
    if ($provider->can('get_thinking_blocks')) {
        my $blocks = $provider->get_thinking_blocks();
        if ($blocks && ref($blocks) eq 'ARRAY' && @$blocks) {
            $result->{reasoning_blocks} = $blocks;
        }
        $provider->clear_thinking_blocks() if $provider->can('clear_thinking_blocks');
    }

    return $result;
}

1;
