# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Providers;

use strict;
use warnings;
use utf8;
use Exporter 'import';
use File::Basename qw(dirname);

our @EXPORT_OK = qw(
    get_provider list_providers provider_exists
    build_endpoint_config DEFAULT_MODEL provider_from_url
    resolve_custom_provider list_all_providers
    is_local_inference exposes_props default_context_window
    capability_fetcher default_reasoning_mode
    quota_handler supports_cache_control
    is_third_party_gateway
    validate_provider
);

# Fallback model when no model is configured anywhere.
# This should rarely be reached - Config and provider defaults take priority.
use constant DEFAULT_MODEL => 'gpt-4.1';

=encoding UTF-8

=head1 NAME

CLIO::Providers - Central provider registry for CLIO

=head1 DESCRIPTION

Single source of truth for all API provider configurations.
Defines default settings for each provider (api_base, model, capabilities).
Users can override any setting via /api commands, but these are the defaults.

=head2 Roster

The registry holds 25 providers. The display names below are what the
registry keys map to; the key is listed first, since that is what users
type.

    github_copilot    GitHub Copilot
    openai            OpenAI
    anthropic         Anthropic
    google            Google Gemini
    deepseek          DeepSeek
    llama.cpp         llama.cpp (Local)
    gufo              gufo (Local)
    lmstudio          LM Studio
    ollama_cloud      Ollama Cloud
    openrouter        OpenRouter
    vercel            Vercel AI Gateway
    orca              OrcaRouter
    kilo              KiloCode
    opper             Opper
    hyper             Charm Hyper
    cheaperinference  Cheaper Inference
    cheapaimodel      cheapaimodel
    standardcompute   Standard Compute
    uberllm           MartLLM
    synap             Synap by Linkrra
    minimax           MiniMax
    minimax_token     MiniMax Token Plan
    zai               Z.AI (Chat)
    zai_coding        Z.AI (Coding)
    nvidia            NVIDIA NIM

Anthropic, Google, and NVIDIA use native protocol adapters. Every other
provider speaks the OpenAI-compatible or Copilot format.

=head2 Third-party gateways

Some providers are gateways: they route requests to models authored by
other labs rather than serving models of their own. Those entries set
C<third_party_gateway => 1> and C<is_third_party_gateway()> reports it.

The flag is architectural, not a trust rating. It is set for every
provider that stands between the user and the model's author, because
in every such case the request contents are processed by the gateway
operator first and that operator's retention policy applies alongside
the upstream's. CLIO discloses this in the provider list, the provider
detail view, and on switch, so selecting one is an informed choice.

See docs/PROVIDERS.md for the user-facing note and CONTRIBUTING.md for
the bar a new provider entry has to clear.

tests/unit/test_provider_doc_count.pl asserts that the provider count
claimed in README.md and docs/ matches the registry, so adding a provider
without updating the documentation fails the suite.

=head1 SYNOPSIS

    use CLIO::Providers qw(get_provider list_providers);
    
    my $provider = get_provider('llama.cpp');
    # Returns: { name => 'llama.cpp (Local)', api_base => 'http://localhost:8080/v1/chat/completions', ... }
    
    my @providers = list_providers();
    # Returns: ('llama.cpp', 'github_copilot', 'openai', ...)

=cut

# THE SINGLE SOURCE OF TRUTH FOR PROVIDER CONFIGURATIONS
# Each provider has:
#   - name: Display name
#   - api_base: Base URL for API requests
#   - model: Default model to use
#   - requires_auth: Authentication method (optional, copilot/apikey/none)
#   - supports_tools: Whether provider supports function calling
#   - supports_streaming: Whether provider supports streaming responses
#   - chat_endpoint_suffix: Path to append to api_base for chat (if not already in api_base)
#   - slow_api: Flag for local inference providers requiring longer HTTP timeouts (cloud: 300s, route-based: 300s, slow_api: 900s)
#   - third_party_gateway: Flag for providers that route to models authored by other labs; CLIO discloses the data path to the user
#
# Reasoning control schemas. How a provider receives thinking/effort
# control; APIManager::_inject_reasoning_params dispatches on {mode}:
#   disabled     - never send reasoning params
#   native       - handled by the provider's native API module
#   effort       - top-level string (reasoning_effort)
#   nested       - nested object (OpenRouter reasoning:{enabled,effort})
#   think_object - thinking:{type,...} object (MiniMax)
#   mixed        - thinking:{type} plus a top-level effort (Z.AI)
# These were in lib/CLIO/Core/model-data/provider-defaults.json before that
# file was removed; they are endpoint configuration, so they live with the
# endpoint definition.

my $REASONING_DISABLED = { mode => 'disabled' };

my $REASONING_NATIVE = { mode => 'native' };

my $REASONING_EFFORT = {
    mode => 'effort',
    param => 'reasoning_effort',
    values => [qw(low medium high)],
    default_effort => 'medium',
};

my $REASONING_EFFORT_DEEPSEEK = {
    %$REASONING_EFFORT,
    delete_stream_options => 1,
};

# gufo accepts one provider-neutral scale and clamps per model. off_value
# is the value that turns thinking off; without it "thinking off" would
# leave the server's own default (on) in place.
my $REASONING_EFFORT_GUFO = {
    mode => 'effort',
    param => 'reasoning_effort',
    values => [qw(none minimal low medium high xhigh max)],
    default_effort => 'medium',
    off_value => 'none',
};

my $REASONING_NESTED = {
    mode => 'nested',
    param => 'reasoning',
    effort_field => 'effort',
    enabled_field => 'enabled',
    values => [qw(low medium high max)],
    default_effort => 'medium',
    invalid_effort_default => 'high',
};

my $REASONING_NESTED_VERCEL = {
    %$REASONING_NESTED,
    values => [qw(low medium high xhigh)],
    default_effort => 'high',
};

my $REASONING_THINK_OBJECT = {
    mode => 'think_object',
    think_param => 'thinking',
    budget_param => 'budget_tokens',
    budget_map => { low => 2000, medium => 4000, high => 8000 },
    default_effort => 'high',
    default_budget => 8000,
    disabled_type => 'disabled',
    max_tokens_rename => 'max_completion_tokens',
    reasoning_split => 1,
    message_transform => 'minimax',
};

my $REASONING_MIXED_ZAI = {
    mode => 'mixed',
    think_param => 'thinking',
    think_value => { type => 'enabled' },
    effort_param => 'reasoning_effort',
    values => [qw(max xhigh high medium low minimal none)],
    value_map => { xhigh => 'max', turbo => 'high' },
    default_effort => 'high',
    delete_stream_options => 1,
    coding_plan_peak => 1,
};

# Z.AI publishes no model-listing endpoint - docs.z.ai and its OpenAPI spec
# (docs.z.ai/openapi.json) define /chat/completions and the other APIs but
# no /models path - so the documented lineup lives here for /api models.
# IDs only: capabilities come from the glm-* family heuristics.
# Refresh from the docs.z.ai pricing page ("Latest Models" / "Text Models" /
# "Vision Models" tables) when a generation ships.
my $ZAI_DOCUMENTED_MODELS = [qw(
    glm-5.4 glm-5.3 glm-5.3-flash glm-5.3-flashx glm-5.3-flashx-legal
    glm-5.2 glm-5-turbo glm-5.1 glm-5 glm-4.7 glm-4.7-flash
    glm-4.7-flashx glm-4.6 glm-4.5 glm-4.5-x glm-4.5-air glm-4.5-airx
    glm-4.5-flash glm-4-32b-0414-128k glm-5v-turbo glm-4.6v
    glm-4.6v-flash glm-4.6v-flashx glm-4.5v glm-ocr
)];

my %PROVIDERS = (
    github_copilot => {
        name => 'GitHub Copilot',
        reasoning_schema => $REASONING_EFFORT,
        api_base => 'https://api.githubcopilot.com',
        model => 'claude-sonnet-4.6',  # Default fallback - copilot_models fetches dynamic list at startup
        requires_auth => 'copilot',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,  # Claude 4, GPT-5, o-series exposed via /chat/completions
        chat_endpoint_suffix => '/chat/completions',
        # GitHub Copilot proxies to OpenAI/Anthropic providers and supports
        # their caching mechanisms automatically.
        supports_cache_control => 1,
        copilot_models => 1,
        # Capability fetcher dispatch (replaces `provider =~ /^...$/i`
        # chain in ModelCapabilitiesManager._fetch_provider_capabilities).
        # The fetcher method name is `_fetch_<value>_capabilities`.
        capability_fetcher => 'github_copilot',
        # Copilot exposes a /user/quota endpoint via the CopilotUserAPI.
        # /billing surfaces the result. UI/Commands/API/Auth::handle_quota
        # dispatches by this name to a provider-specific handler method.
        # Centralises the old `provider eq 'github_copilot'` check.
        has_quota_api => 1,
        quota_handler => 'copilot',
        priority_display => 1,
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 1.0],
            supports_tools => 1,
            requires_copilot_headers => 1,
        },
    },
    
    openai => {
        name => 'OpenAI',
        reasoning_schema => $REASONING_EFFORT,
        api_base => 'https://api.openai.com/v1/chat/completions',
        model => 'gpt-4.1',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,  # o-series and gpt-5 accept reasoning_effort
        # OpenAI supports automatic prompt caching (>=1024 token prefix, no
        # configuration needed) and explicit caching via prompt_cache_options
        # on GPT-5.6+. The supports_cache_control flag tells APIManager not
        # to strip cache_control fields from messages sent to this endpoint.
        supports_cache_control => 1,
        endpoint => {
            path_suffix => '/chat/completions',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            openai => 1,  # Marker for APIManager.adapt_request_for_endpoint
        },
    },
    
    deepseek => {
        name => 'DeepSeek',
        reasoning_schema => $REASONING_EFFORT_DEEPSEEK,
        api_base => 'https://api.deepseek.com/v1',
        model => 'deepseek-v4-pro',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        max_context_tokens => 1048576,
        max_output_tokens => 32768,
        # DeepSeek's on-disk KV cache is automatic; the supports_cache_control
        # flag tells APIManager not to strip cache_control fields.
        supports_cache_control => 1,
        default_reasoning_mode => 'effort',  # DeepSeek uses reasoning_effort parameter
        # DeepSeek uses CONCURRENCY limits (not RPM) per their docs at
        # https://api-docs.deepseek.com/quick_start/rate_limit. Different
        # models have different caps:
        #   deepseek-v4-pro:   500 concurrent connections per account
        #   deepseek-v4-flash: 2500 concurrent connections per account
        # These are wired into RateLimiter via configure_rate_limiter().
        model_concurrency => {
            'deepseek-v4-pro'   => 500,
            'deepseek-v4-flash' => 2500,
        },
        chat_endpoint_suffix => '/chat/completions',
        endpoint => {
            path_suffix => '/chat/completions',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
        },
    },
    
   'llama.cpp' => {
        name => 'llama.cpp (Local)',
        api_base => 'http://localhost:8080/v1/chat/completions',
        model => 'local-model',
        requires_auth => 'none',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        reasoning_schema => $REASONING_DISABLED,
        # Arm CLIO's in-flight reasoning abort (POST
        # /v1/chat/completions/control). See exposes_props below.
        reasoning_control => 1,
        slow_api => 1,  # Local inference is significantly slower than cloud APIs
        # CachyLLama SSD cache (which required llama_user_id for per-session
        # isolation) has been deprecated; the server now handles prompt cache
        # reuse via slot similarity matching without needing a client-supplied
        # user ID. Injecting a stale llama_user_id caused "non-consecutive
        # token position" warnings when CLIO's message structure changes
        # between turns (thread_summary folding, dynamic UC, separators).
        local_inference => 1,
        exposes_props => 1,
        capability_fetcher => 'llama_cpp',
        # Port 8080 is the conventional llama.cpp server port (the default
        # --port flag). Auto-detect those URLs so users keep one-step local
        # inference setup; other ports require explicit /api set provider
        # llama.cpp since the port is freely configurable.
        url_detection_patterns => [ qr{^https?://[^/]+:8080/}i ],
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            sampling_defaults => { temperature => 0.7, top_p => 0.95, top_k => 20 },
            # Local inference servers map both reasoning_effort and
            # max_tokens into reasoning.* subkeys, causing "Only one of
            # 'reasoning.effort' and 'reasoning.max_tokens' can be
            # specified" 400s. Models that genuinely support reasoning
            # (e.g. deepseek-r1) think automatically; no param needed.
            requires_no_reasoning => 1,
        },
    },

    lmstudio => {
        name => 'LM Studio',
        reasoning_schema => $REASONING_DISABLED,
        api_base => 'http://localhost:1234/v1/chat/completions',
        model => 'local-model',
        requires_auth => 'none',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        slow_api => 1,  # Local inference is significantly slower than cloud APIs
        local_inference => 1,
        exposes_props => 1,
        capability_fetcher => 'llama_cpp',  # LM Studio is OpenAI-compatible with /props
        url_detection_patterns => [ qr{^https?://[^/]+:1234/}i ],
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            sampling_defaults => { temperature => 0.7, top_p => 0.95, top_k => 20 },
            requires_no_reasoning => 1,
        },
    },
    
    gufo => {
        name => 'gufo (Local)',
        reasoning_schema => $REASONING_EFFORT_GUFO,
        api_base => 'http://localhost:8080/v1/chat/completions',
        model => 'local-model',
        requires_auth => 'none',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        slow_api => 1,  # Local inference is significantly slower than cloud APIs
        local_inference => 1,
        capability_fetcher => 'llama_cpp',  # gufo reports /props in llama.cpp shape
        default_reasoning_mode => 'effort',  # gufo takes reasoning_effort natively
        # No exposes_props: the flag gates CLIO's in-flight reasoning abort via
        # POST /v1/chat/completions/control, and gufo has no control endpoint
        # (it 404s, so the detector would error on every runaway loop). /props
        # is still queried for capability discovery through local_inference.
        # No url_detection_patterns: gufo and llama.cpp share port 8080, so a
        # URL cannot tell them apart. Select gufo explicitly.
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            # No sampling_defaults: gufo applies per-model, per-thinking-mode
            # presets when a request omits sampling values, and an explicit
            # CLIO value would override them. gufo maps reasoning_effort
            # natively, so requires_no_reasoning (a llama.cpp workaround) must
            # stay off here and the reasoning_schema on the provider entry
            # drives injection.
        },
    },

    ollama_cloud => {
        name => 'Ollama Cloud',
        reasoning_schema => $REASONING_DISABLED,
        api_base => 'https://ollama.com/v1/chat/completions',
        model => 'gemma4:31b',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        max_context_tokens => 128000,
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            requires_no_reasoning => 1,
        },
    },
    
    openrouter => {
        name => 'OpenRouter',
        reasoning_schema => $REASONING_NESTED,
        api_base => 'https://openrouter.ai/api/v1/chat/completions',
        # Rolling alias, not a dated snapshot: OpenRouter repoints
        # deepseek-v4.1-flash at each new point release, so the default does
        # not go stale on its own. The dated form (-1214) and :batch / :tee
        # variants are also live. meta-llama/llama-3.1-405b-instruct was
        # retired upstream and 404s as of 2026-12.
        model => 'deepseek/deepseek-v4.1-flash',
        max_context_tokens => 200000,
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        route_timeout => 1,  # Routes to upstream providers — extra latency from the intermediate hop
        # OpenRouter accepts cache_control on content blocks and translates
        # between Anthropic-style and OpenAI-style cache markers when routing
        # to upstream providers. Automatic caching is on by default.
        supports_cache_control => 1,
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            openrouter => 1,
            # OpenRouter uses its own `reasoning: {enabled, effort}` param,
            # not OpenAI's `reasoning_effort`. The reasoning_schema
            # (mode=nested) on the provider entry drives injection.
        },
    },
    
    vercel => {
        name => 'Vercel AI Gateway',
        reasoning_schema => $REASONING_NESTED_VERCEL,
        api_base => 'https://ai-gateway.vercel.sh/v1',
        model => 'poolside/laguna-s-2.1',
        max_context_tokens => 256000,
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        supports_cache_control => 1,
        chat_endpoint_suffix => '/chat/completions',
        url_detection_patterns => [ qr{ai-gateway\.vercel\.sh}i ],
        endpoint => {
            path_suffix => '/chat/completions',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            # Vercel AI Gateway uses OpenAI Responses API-style reasoning object
            # (reasoning: {effort, max_tokens, enabled, exclude}) for Chat Completions.
            # The nested reasoning_schema on the provider entry drives param injection.
        },
    },

    orca => {
        name => 'OrcaRouter',
        reasoning_schema => $REASONING_EFFORT,
        api_base => 'https://api.orcarouter.ai/v1/chat/completions',
        model => 'orcarouter/free',  # Auto-routing free model
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        supports_cache_control => 1,  # Passes cache_control through to upstream
        route_timeout => 1,  # Routes to upstream providers — extra latency from the intermediate hop
        url_detection_patterns => [ qr{api\.orcarouter\.ai}i ],
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            # OrcaRouter is OpenAI-compatible but routes to upstreams
            # with different reasoning formats. The reasoning_schema
            # (mode=effort) in reasoning_schema governs injection.
        },
    },

    kilo => {
        name => 'KiloCode',
        reasoning_schema => $REASONING_EFFORT,
        api_base => 'https://api.kilo.ai/api/gateway/chat/completions',
        model => 'kilo-auto/free',  # Auto-rotating free model
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        supports_cache_control => 1,
        url_detection_patterns => [ qr{api\.kilo\.ai}i ],
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
        },
    },

    opper => {
        name => 'Opper',
        reasoning_schema => $REASONING_DISABLED,
        api_base => 'https://api.opper.ai/v3/compat/chat/completions',
        model => 'claude-sonnet-4-6',
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        route_timeout => 1,  # Routes to upstream providers, extra latency from the intermediate hop
        url_detection_patterns => [ qr{api\.opper\.ai}i ],
        # Bare model ids (e.g. claude-sonnet-4-6) are pools that Opper
        # routes across the providers serving that model. A provider/model
        # id (e.g. anthropic/claude-sonnet-4-6) pins one route. The live
        # /v3/compat/models list is the source of truth for capabilities.
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
        },
    },

    cheaperinference => {
        name => 'Cheaper Inference',
        reasoning_schema => $REASONING_DISABLED,
        api_base => 'https://api.cheaperinference.com/v1/chat/completions',
        model => 'gpt-5.4-mini',
        max_context_tokens => 400000,
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        route_timeout => 1,  # Routes to upstream providers, extra latency from the intermediate hop
        url_detection_patterns => [ qr{api\.cheaperinference\.com}i ],
        # Model ids are bare names (e.g. gpt-5.4-mini, claude-sonnet-5).
        # The live /v1/models list (needs the API key) is the source of
        # truth for capabilities.
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
        },
    },

    cheapaimodel => {
        name => 'cheapaimodel',
        reasoning_schema => $REASONING_DISABLED,
        api_base => 'https://api.cheapaimodel.ai/v1/chat/completions',
        model => 'deepseek-v4-1-flash',
        max_context_tokens => 500000,
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        route_timeout => 1,  # Routes to upstream providers, extra latency from the intermediate hop
        url_detection_patterns => [ qr{api\.cheapaimodel\.ai}i ],
        # Model ids are bare names (e.g. deepseek-v4-1-flash, kimi-k3).
        # The live /v1/models list (needs the API key) is the source of
        # truth for the model list.
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
        },
    },

    standardcompute => {
        name => 'Standard Compute',
        reasoning_schema => $REASONING_DISABLED,
        api_base => 'https://api.stdcmpt.com/v1/chat/completions',
        model => 'StandardCompute',
        max_context_tokens => 200000,
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        route_timeout => 1,  # Routes to upstream providers, extra latency from the intermediate hop
        url_detection_patterns => [ qr{api\.stdcmpt\.com}i ],
        # The default model id StandardCompute is routed: the router picks
        # from the account's enabled models using its quality preference.
        # Pinned ids use provider/model form (e.g.
        # deepseek/deepseek-v4-pro, z-ai/glm-5.3). The public /v1/models
        # list is the source of truth for the model list.
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
        },
    },

    # MartLLM (formerly UberLLM): the id stays 'uberllm' because it is the saved config value and the model-id prefix.
    uberllm => {
        name => 'MartLLM',
        reasoning_schema => $REASONING_DISABLED,
        api_base => 'https://api.martllm.com/v1/chat/completions',
        model => 'deepseek/deepseek-v4-flash',
        max_context_tokens => 200000,
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        route_timeout => 1,  # Routes to upstream providers, extra latency from the intermediate hop
        url_detection_patterns => [ qr{api\.(?:martllm\.com|uberllm\.dev)}i ],
        # Model ids use provider/model form (e.g. deepseek/deepseek-v4-flash,
        # z-ai/glm-5.3). The public /v1/models list is the
        # source of truth for the model list.
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
        },
    },

    synap => {
        name => 'Synap by Linkrra',
        reasoning_schema => $REASONING_DISABLED,
        api_base => 'https://synap402.com/v1/chat/completions',
        model => 'gpt-oss-20b',
        max_context_tokens => 65536,
        requires_auth => 'apikey',
        third_party_gateway => 1,
        public_models => 1,  # Discovery is public; inference still requires auth/payment.
        supports_tools => 1,
        supports_streaming => 1,
        route_timeout => 1,  # Router ids and four upstream-served ids add an intermediate hop
        url_detection_patterns => [ qr{synap402\.com}i, qr{pool\.linkrra\.com}i ],
        # Model ids are used verbatim as published by /v1/models, and the
        # list mixes both forms: bare ids for models served on Linkrra's
        # own GPUs (gpt-oss-20b, qwen3-coder-30b) and namespaced ids for
        # the rest (qwen/qwen3-vl-30b-a3b-instruct, meta/muse-glimmer-30b,
        # deepseek/deepseek-v4-pro). synap-v1 and synap-v1-pro are routers,
        # not fixed models. /v1/models is public - no key needed to read
        # it - and is the source of truth for the model list.
        #
        # A request with no key answers 402 with an x402 payment challenge,
        # not 401: the same endpoint can be paid per call in USDC instead
        # of with an API key. Tests that assert 401 on this provider fail.
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
        },
    },

    google => {
        name => 'Google Gemini',
        reasoning_schema => $REASONING_NATIVE,
        api_base => 'https://generativelanguage.googleapis.com/v1beta',
        model => 'gemini-2.5-flash',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        native_api => 1,
        provider_module => 'CLIO::Providers::Google',
        max_context_tokens => 1048576,
        capability_fetcher => 'google',
        default_reasoning_mode => 'enabled',  # Gemini uses thinkingBudget (enabled) per its native API
        # Google's implicit caching is automatic; the flag tells APIManager
        # not to strip cache_control fields sent via the OpenAI-compatible endpoint.
        supports_cache_control => 1,
        endpoint => {
            path_suffix => '/openai/chat/completions',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            google => 1,
            # Google's Gemini handles thinking via its own native API
            # (temperature settings + thought tokens), not via OpenAI's
            # `reasoning_effort`. The reasoning_schema (mode=native) in
            # schema (mode=disabled) skips OpenAI-compat injection.
        },
    },
    
    hyper => {
        name => 'Charm Hyper',
        reasoning_schema => $REASONING_EFFORT,
        api_base => 'https://hyper.charm.land/v1/chat/completions',
        model => 'deepseek-v4-pro',
        requires_auth => 'apikey',
        third_party_gateway => 1,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        # HyperCharm's /v1/models endpoint returns context_window and
        # max_output_tokens per model (unlike some OpenAI-compatible
        # providers that omit these). The live API is the source of
        # truth; heuristics.json provides fallback for unknown models.
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
        },
    },

    minimax => {
        name => 'MiniMax',
        reasoning_schema => $REASONING_THINK_OBJECT,
        api_base => 'https://api.minimax.io/v1/chat/completions',
        model => 'MiniMax-M3',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        supports_vision => 1,
        max_context_tokens => 1000000,
        max_output_tokens => 131072,
        # MiniMax exposes a /v1/token_plan/quota endpoint for the
        # Token Plan variant. /billing surfaces a hint to use it.
        has_quota_api => 1,
        # UI/Commands/API/Auth::handle_quota dispatches by this name
        # to a provider-specific handler method on the UI command
        # class. Centralising here removes the old
        # `provider =~ /^minimax/i` check.
        quota_handler => 'minimax',
        # MiniMax's /v1/models response lists IDs only - no context, no
        # output limit - so /api models asks MCM (family heuristics) for
        # the missing columns.
        lacks_models_metadata => 1,
        # MiniMax reasoning_mode is decided per-model by the M3 vs M2.x
        # name pattern (M3 adaptive, M2.x enabled). The M3 vs M2.x split
        # is a model-family property, not a provider-level default.
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            minimax => 1,
            # MiniMax handles thinking via its own `thinking: {type}`
            # param + `reasoning_split: true` flag. Skip the OpenAI-compat
            # reasoning_effort injection to avoid double-sending. The
            # reasoning_schema (mode=think_object) handles this.
            # Recommended sampling params per MiniMax model card
            sampling_defaults => { temperature => 1.0, top_p => 0.95, top_k => 40 },
        },
    },

    minimax_token => {
        name => 'MiniMax Token Plan',
        reasoning_schema => $REASONING_THINK_OBJECT,
        api_base => 'https://api.minimax.io/v1/chat/completions',
        model => 'MiniMax-M3',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        supports_vision => 1,
        max_context_tokens => 1000000,
        max_output_tokens => 131072,
        has_quota_api => 1,
        # Token Plan shares the minimax quota handler (same /v1/token_plan/usage
        # endpoint). The dispatch field on this entry points at the same
        # handler so the UI doesn't need a second method.
        quota_handler => 'minimax',
        lacks_models_metadata => 1,
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            minimax => 1,
            sampling_defaults => { temperature => 1.0, top_p => 0.95, top_k => 40 },
        },
    },
    
    zai => {
        name => 'Z.AI (Chat)',
        reasoning_schema => $REASONING_MIXED_ZAI,
        api_base => 'https://api.z.ai/api/paas/v4',
        model => 'glm-5.4',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        supports_vision => 1,
        max_context_tokens => 200000,
        max_output_tokens => 131072,
        documented_models => $ZAI_DOCUMENTED_MODELS,
        lacks_models_metadata => 1,
        default_reasoning_mode => 'enabled',  # GLM uses thinking: {type} thinking mode (enabled by default)
        endpoint => {
            path_suffix => '/chat/completions',
            temperature_range => [0.0, 1.0],
            top_p_default => 0.95,
            supports_tools => 1,
            zai => 1,
            reasoning_field => 'reasoning_content',
            # Z.AI handles thinking via its own `thinking: {type}` param.
            # The reasoning_schema (mode=mixed) handles injection.
            sampling_defaults => { temperature => 1.0, top_p => 0.95 },
        },
    },

    zai_coding => {
        name => 'Z.AI (Coding)',
        reasoning_schema => $REASONING_MIXED_ZAI,
        api_base => 'https://api.z.ai/api/coding/paas/v4',
        model => 'glm-5.4',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        supports_vision => 1,
        max_context_tokens => 200000,
        max_output_tokens => 131072,
        documented_models => $ZAI_DOCUMENTED_MODELS,
        lacks_models_metadata => 1,
        endpoint => {
            path_suffix => '/chat/completions',
            temperature_range => [0.0, 1.0],
            top_p_default => 0.95,
            supports_tools => 1,
            zai => 1,
            reasoning_field => 'reasoning_content',
            coding_plan => 1,
            sampling_defaults => { temperature => 1.0, top_p => 0.95 },
        },
    },

    anthropic => {
        name => 'Anthropic',
        reasoning_schema => $REASONING_NATIVE,
        api_base => 'https://api.anthropic.com/v1/messages',
        model => 'claude-sonnet-5-5',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,
        supports_vision => 1,
        max_context_tokens => 1_000_000,
        # Anthropic supports automatic prompt caching via top-level
        # cache_control (set in Providers/Anthropic.pm build_request).
        # The flag also tells APIManager not to strip cache_control
        # from messages if any are added in the OpenAI-compatible path.
        supports_cache_control => 1,
        # Defaults track the current lineup: Claude 4.6 and later are
        # 1M context / 128K output (platform.claude.com models overview,
        # verified 2026-11-20). The per-model static table in
        # ModelCapabilitiesManager is authoritative for older models
        # (4.5 and earlier are 200K/64K or 200K/32K). The native API
        # also exposes exact limits via /v1/models/{id} when reachable.
        max_output_tokens => 131_072,
        native_api => 1,
        provider_module => 'CLIO::Providers::Anthropic',
        capability_fetcher => 'anthropic',
        default_reasoning_mode => 'adaptive',  # most Anthropic models now use adaptive thinking; family heuristic handles per-version
        endpoint => {
            path_suffix => '',
            temperature_range => [0.0, 1.0],
            supports_tools => 1,
            anthropic => 1,
            # Anthropic handles thinking via its own `thinking: {type}`
            # param (native API). The reasoning_schema (mode=native) in
            # the reasoning_schema on the provider entry governs this.
            auth_header => 'x-api-key',
            auth_value_format => '{api_key}',
            # No static 'anthropic-version' here. The version depends on
            # the endpoint: api.anthropic.com takes 2026-10-21, while
            # Anthropic-compatible proxies (Azure AI Foundry, gateways)
            # only implement 2023-06-01. CLIO::Core::AnthropicAuth owns
            # that decision and the native provider asks it per request.
            # Set ANTHROPIC_CUSTOM_HEADERS or config anthropic_version to
            # force a value.
        },
    },
    
    nvidia => {
        name => 'NVIDIA NIM',
        reasoning_schema => $REASONING_EFFORT,
        api_base => 'https://integrate.api.nvidia.com/v1',
        model => 'nvidia/nemotron-3-ultra-550b-a55b',
        requires_auth => 'apikey',
        third_party_gateway => 0,
        native_api => 1,  # Has dedicated capability fetcher (static map + heuristics)
        supports_tools => 1,
        supports_streaming => 1,
        supports_reasoning => 1,  # Many NIM models support reasoning (DeepSeek V4, Nemotron Ultra, etc.)
        keep_model_prefix => 1,  # NVIDIA model IDs include "nvidia/" namespace prefix
        # NVIDIA's /v1/models response omits most capability fields
        # (context_window, max_output_tokens). The NIM static map in
        # ModelCapabilitiesManager is the source of truth. Flagged so
        # /api models display can pull from MCM.
        lacks_models_metadata => 1,
        endpoint => {
            path_suffix => '/chat/completions',
            temperature_range => [0.0, 2.0],
            supports_tools => 1,
            nvidia => 1,  # Marker for APIManager.adapt_request_for_endpoint
            extra_headers => {
                'Accept' => 'text/event-stream',
            },
        },
    },
);

=head2 get_provider

Get provider configuration by name

Arguments:
  $name - Provider name (e.g. 'llama.cpp', 'openai')

Returns:
  Hashref with provider config, or undef if not found

=cut

sub get_provider {
    my ($name) = @_;
    
    return unless defined $name;
    return unless exists $PROVIDERS{$name};
    
    # Return copy so caller can't modify the registry
    my %provider = %{$PROVIDERS{$name}};
    
    return \%provider;
}

=head2 get_provider_resolved($name, $config)

Get a provider definition for a built-in provider OR a custom provider
alias.

Custom aliases (registered with C</api provider add>) reuse their base
provider's definition - flags, endpoint shape, auth requirement - while
supplying their own name, endpoint and credential. A lookup that goes
straight to C<get_provider> returns undef for an alias, and every flag
derived from it then reads as absent: a local-inference alias looks like
it needs an API key, and a Copilot alias loses token recovery.

Use this wherever a provider name may have come from user configuration
(a model prefix, a C<provider> setting, a session override). Use
C<get_provider> only when the name is known to be a registry id.

Arguments:
  $name   - Provider name (built-in or custom alias)
  $config - Optional CLIO::Core::Config instance. Without it, a Config
            is loaded to resolve the alias. Pass one when the caller
            already holds it - the alias table lives in that config, and
            a fresh instance reads a different store in tests.

Returns: Hashref provider definition, or undef if the name is unknown.

=cut

sub get_provider_resolved {
    my ($name, $config) = @_;
    return undef unless defined $name && length($name);

    my $direct = get_provider($name);
    return $direct if $direct;

    my $base = resolve_custom_provider($name, $config);
    return undef unless defined $base && $base ne $name;

    return get_provider($base);
}

=head2 list_providers

=head2 list_providers

Get list of all provider names

Returns:
  Array of provider names in alphabetical order

=cut

sub list_providers {
    return sort keys %PROVIDERS;
}

=head2 provider_exists

Check if a provider exists

Arguments:
  $name - Provider name to check

Returns:
  1 if provider exists, 0 otherwise

=cut

sub provider_exists {
    my ($name) = @_;
    
    return 0 unless defined $name;
    return exists $PROVIDERS{$name} ? 1 : 0;
}

=head2 resolve_custom_provider

Resolve a provider name that may be a custom alias (e.g., 'anthropic_test')
to its base provider type (e.g., 'anthropic'). Custom aliases are stored
in Config under the 'custom_providers' key.

If the name is already a built-in provider, returns it unchanged.

Arguments:
  $name - Provider name (custom alias or built-in)

Returns:
  Base provider name (e.g. 'anthropic' for 'anthropic_test')

=cut

sub resolve_custom_provider {
    my ($name, $config) = @_;
    return $name unless defined $name && length($name);

    # If it's already a built-in provider, return as-is
    return $name if exists $PROVIDERS{$name};

    # Check config for a custom provider alias
    my $base;
    if ($config && ref($config) eq 'CLIO::Core::Config') {
        $base = $config->resolve_custom_provider($name);
    }
    else {
        eval {
            require CLIO::Core::Config;
            $config = CLIO::Core::Config->new();
            $base = $config->resolve_custom_provider($name);
        };
    }
    if ($@ || !$base) {
        return $name;  # Unknown provider, return as-is for error messages
    }

    return $base;
}

=head2 list_all_providers

List all providers including both built-in and custom (user-registered) ones.

Returns: Array of provider names (sorted). Built-in names come first,
followed by custom provider names.

=cut

sub list_all_providers {
    my @builtins = list_providers();

    my @custom;
    eval {
        require CLIO::Core::Config;
        my $config = CLIO::Core::Config->new();
        for my $cp ($config->list_custom_providers()) {
            push @custom, $cp->{name};
        }
    };
    # Ignore config errors - just return builtins if config isn't loaded

    return (@builtins, sort @custom);
}

=head2 build_endpoint_config($provider_name, $api_key)

Build endpoint configuration for a provider with the given API key.

Combines the static endpoint config from the provider registry with
the dynamic auth value. This is the single source of truth for endpoint
config - APIManager delegates here instead of maintaining its own hashes.

Arguments:
  $provider_name - Provider name (e.g. 'google', 'openrouter')
  $api_key       - API key/token to use for auth

Returns:
  Hashref with: auth_header, auth_value, path_suffix, temperature_range,
  supports_tools, and any provider-specific flags (openrouter, requires_copilot_headers, etc.)

=cut

sub build_endpoint_config {
    my ($provider_name, $api_key, $config) = @_;
    $api_key //= '';

    # Resolve custom provider aliases to their base provider type.
    # Custom providers (e.g., 'anthropic_test') share the same endpoint
    # config as their base provider (e.g., 'anthropic') but have their
    # own API key/base stored per-provider.
    my $resolved_name = resolve_custom_provider($provider_name, $config);

    my $provider = $PROVIDERS{$resolved_name};

    # Default config for unknown providers
    my $defaults = {
        path_suffix => '/chat/completions',
        temperature_range => [0.0, 2.0],
        supports_tools => 1,
    };

    my $endpoint = ($provider && $provider->{endpoint})
        ? { %{$provider->{endpoint}} }
        : { %$defaults };

    # Propagate top-level provider flags into endpoint config for APIManager
    if ($provider && $provider->{supports_reasoning}) {
        $endpoint->{supports_reasoning} //= $provider->{supports_reasoning};
    }
    # Propagate slow_api so APIManager can use extended HTTP timeouts
    # for local inference providers (llama.cpp, LM Studio).
    if ($provider && $provider->{slow_api}) {
        $endpoint->{slow_api} = 1;
    }
    # Propagate route_timeout so APIManager can use a middle-ground timeout
    # for route-based providers (OpenRouter, OrcaRouter) that add upstream
    # latency. These are cloud providers but route through an intermediate,
    # so they need more time than direct cloud providers but less than local.
    if ($provider && $provider->{route_timeout}) {
        $endpoint->{route_timeout} = 1;
    }
    # Propagate supports_cache_control so APIManager can strip cache_control
    # fields from messages when the provider doesn't support them, or pass
    # them through when it does. Currently only Vercel, Orca, and Kilo
    # explicitly set this, but all OpenAI-compatible providers that
    # route through OpenRouter inherit it transitively.
    if ($provider && $provider->{supports_cache_control}) {
        $endpoint->{supports_cache_control} = 1;
    }

    # Reasoning schema, /props flag, and in-flight reasoning control are
    # endpoint configuration declared on the provider entry. Propagate
    # them into the endpoint config APIManager consumes.
    if ($provider) {
        $endpoint->{reasoning_schema}   //= $provider->{reasoning_schema};
        $endpoint->{exposes_props}      //= $provider->{exposes_props};
        $endpoint->{reasoning_control}  //= $provider->{reasoning_control};
    }

    # Add dynamic auth
    $endpoint->{auth_header} = 'Authorization';
    $endpoint->{auth_value}  = "Bearer $api_key";

    # Handle Anthropic-specific auth (x-api-key header instead of Bearer)
    if ($endpoint->{anthropic}) {
        $endpoint->{auth_header} = 'x-api-key';
        $endpoint->{auth_value}  = $api_key;
        # Merge extra_headers into endpoint config for APIManager
        if ($provider && $provider->{endpoint} && $provider->{endpoint}{extra_headers}) {
            $endpoint->{extra_headers} = { %{$provider->{endpoint}{extra_headers}} };
        }
    }

    return $endpoint;
}

=head2 validate_provider

Validate that a provider exists.

Arguments:
  - provider_name: Provider identifier (e.g., 'openai')
  - config: (optional) CLIO::Core::Config instance. When provided,
    custom provider aliases registered via
    Config::add_custom_provider (e.g. 'anthropic_test', 'nimo') are
    recognized. When omitted, a fresh Config is loaded lazily (same
    pattern as resolve_custom_provider below).

Returns:
  - (1, '') if valid
  - (0, error_message) if invalid

=cut

sub validate_provider {
    my ($provider_name, $config) = @_;

    unless (defined $provider_name && length($provider_name)) {
        return (0, "Provider name cannot be empty");
    }

    if (provider_exists($provider_name)) {
        return (1, '');
    }

    # Check custom provider aliases (e.g., 'anthropic_test', 'nimo').
    # These are stored in Config under 'custom_providers' and are not
    # in the static $PROVIDERS registry.
    my $is_custom = 0;
    if ($config && ref($config) eq 'CLIO::Core::Config') {
        $is_custom = $config->is_custom_provider($provider_name);
    } else {
        eval {
            require CLIO::Core::Config;
            $config = CLIO::Core::Config->new();
            $is_custom = $config->is_custom_provider($provider_name);
        };
        # Config load failed - fall through; $is_custom stays 0
    }

    return (1, '') if $is_custom;

    my @providers = list_all_providers();
    my $providers_str = join(', ', @providers);
    return (0, "Provider '$provider_name' not found. Available: $providers_str");
}

=head2 is_local_inference($provider_name)

Returns 1 if the named provider is a local-inference server (llama.cpp,
lmstudio, ...), 0 otherwise.

Centralizes the "is this a local inference server?" check that used to
live as `provider =~ /^(llama.cpp|lmstudio)$/i` scattered across
MessageValidator.pm and APIManager.pm. Adding a new local inference
provider now requires setting the C<local_inference> flag in the
provider's registry entry - no other code changes.

Local inference is flagged when:
- The server runs the model in-process (i.e. on a host the user owns)
  rather than forwarding tokens to a third-party API. Local servers
  are RAM-limited, so DEFAULT_LOCAL_CONTEXT_WINDOW is the safe fallback
  when the /v1/models endpoint doesn't report a context.
- Server-defined extras (conservative timeout) apply.

Arguments:
- $provider_name: provider key (e.g. 'llama.cpp', 'lmstudio')

Returns: 1 if local inference, 0 otherwise (including unknown providers).

=cut

sub is_local_inference {
    my ($provider_name) = @_;

    # Fast path: built-in providers don't need Config. This covers
    # the common case (llama.cpp, lmstudio, openai, etc.) without
    # the overhead of loading and instantiating CLIO::Core::Config.
    if (defined $provider_name && exists $PROVIDERS{$provider_name}) {
        return $PROVIDERS{$provider_name}{local_inference} ? 1 : 0;
    }

    # Resolve custom provider aliases (e.g. 'flip') to their base
    # provider type (e.g. 'llama.cpp') so that local_inference is
    # correctly inherited. Without this, custom aliases that wrap a
    # local-inference provider always return 0, causing thread_summary
    # to be emitted as a mid-conversation system message — which Jinja
    # chat templates (e.g. Qwen3) reject with "System message must be
    # at the beginning" errors.
    my $config;
    eval {
        require CLIO::Core::Config;
        $config = CLIO::Core::Config->new();
    };
    my $resolved_name = resolve_custom_provider($provider_name, $config);
    my $p = get_provider($resolved_name);
    return 0 unless $p;
    return $p->{local_inference} ? 1 : 0;
}

=head2 exposes_props($provider_name)

Returns 1 if the named provider's HTTP server exposes the llama.cpp-style
C</props> endpoint (default_generation_settings.n_ctx), 0 otherwise.

Centralizes the "try /props to discover runtime context window" gating
that used to live as C<$api_type =~ /^(generic|lmstudio|llama.cpp)$/i>
in ModelCapabilitiesManager.pm.

/props is reported by llama.cpp and compatible servers (LM Studio,
llama.cpp forks) as the runtime C<n_ctx>, which is set with C<--ctx-size> on
server start and may differ from the model's training context
(n_ctx_train) reported by /v1/models. For other servers the endpoint
returns 404 or malformed JSON, so we only query it when the flag is set.

Arguments:
- $provider_name: provider key

Returns: 1 if the provider's server supports /props, 0 otherwise.

=cut

sub exposes_props {
    my ($provider_name, $config) = @_;
    my $p = get_provider_resolved($provider_name, $config);
    return 0 unless $p;
    return $p->{exposes_props} ? 1 : 0;
}

=head2 is_third_party_gateway($provider_name)

Returns 1 if the named provider is a gateway that routes requests to
models authored by other parties, 0 otherwise.

This flag describes architecture, not a trust judgement. It is set for
every provider that sits between the user and the model's author,
including large established ones. What the flag means for a user is the
same in every case: the request, and whatever it contains, is processed
by the gateway operator before it reaches the upstream lab, so the
gateway's own retention and handling policy applies in addition to the
upstream's. Which gateways a user is willing to accept is their call;
the flag exists so the choice is informed rather than implicit.

CLIO shows a disclosure wherever this returns 1: the provider list, the
provider detail view, and when switching providers.

Arguments:
- $provider_name: provider key (custom aliases resolve to their base)

Returns: 1 if the provider routes to third-party upstreams, 0 otherwise.

=cut

sub is_third_party_gateway {
    my ($provider_name) = @_;
    return 0 unless defined $provider_name;

    # Custom aliases inherit the base provider's classification: an alias
    # wrapping OpenRouter routes to upstreams exactly as OpenRouter does.
    my $resolved = $provider_name;
    if (!exists $PROVIDERS{$provider_name}) {
        eval {
            require CLIO::Core::Config;
            $resolved = resolve_custom_provider($provider_name, CLIO::Core::Config->new());
        };
    }
    my $p = $PROVIDERS{$resolved} || get_provider($resolved);
    return 0 unless $p;
    return $p->{third_party_gateway} ? 1 : 0;
}

=head2 default_context_window($provider_name)

Returns the right DEFAULT context-window fallback for a provider.
Local inference servers (C<is_local_inference>) get
DEFAULT_LOCAL_CONTEXT_WINDOW (smaller) because the model's max context
is bounded by host RAM. Everything else gets DEFAULT_CONTEXT_WINDOW.

Previously implemented as a ternary on a hardcoded regex list in
MessageValidator.pm and APIManager.pm's _extract_model_capabilities.

Now reads the provider's C<max_context_tokens> from the registry, with
CLIO::Core::Defaults constants as fallback.

Arguments:
- $provider_name: provider key

Returns: integer token count

=cut

sub default_context_window {
    my ($provider_name) = @_;

    # The registry declares the fallback window for every built-in
    # provider. Resolve custom aliases first so an alias over a provider
    # with an explicit window inherits it.
    my $p = get_provider($provider_name);
    if (!$p) {
        my $base = resolve_custom_provider($provider_name);
        $p = get_provider($base) if defined $base;
    }
    return $p->{max_context_tokens} if $p && $p->{max_context_tokens};

    # Fallback to constants
    require CLIO::Core::Defaults;
    if (is_local_inference($provider_name)) {
        return CLIO::Core::Defaults::DEFAULT_LOCAL_CONTEXT_WINDOW();
    }
    return CLIO::Core::Defaults::DEFAULT_CONTEXT_WINDOW();
}

=head2 capability_fetcher($provider_name)

Returns the name of the ModelCapabilitiesManager fetcher method to call
for this provider (e.g. C<'anthropic'> means C<_fetch_anthropic_capabilities>).
Returns undef for providers without a dedicated fetcher (callers fall
back to the generic OpenAI-compatible fetcher).

Centralizes the `provider =~ /^...$/i` chain previously used in
ModelCapabilitiesManager._fetch_provider_capabilities. Adding a new
provider with a dedicated fetcher now means setting one field in the
registry; the dispatcher doesn't change.

Arguments:
- $provider_name: provider key (e.g. 'anthropic', 'minimax')

Returns: string with the fetcher suffix, or undef if no fetcher
         is declared for the provider.

=cut

sub capability_fetcher {
    my ($provider_name, $config) = @_;
    my $p = get_provider_resolved($provider_name, $config);
    return undef unless $p;
    return $p->{capability_fetcher};
}

=head2 default_reasoning_mode($provider_name)

Returns the registry-declared default reasoning_mode for the named
provider, or undef if the provider doesn't declare one. Callers
(typically MCM::_ensure_reasoning_mode) layer this with other
signals (data-driven flags, model-name heuristics) to decide the
final mode.

Centralizes the `provider =~ /^minimax/i` / `provider =~ /^zai/i`
cascade previously in MCM._ensure_reasoning_mode.

Arguments:
- $provider_name: provider key (e.g. 'zai', 'google')

Returns: 'adaptive' | 'enabled' | 'effort' | undef.

=cut

sub default_reasoning_mode {
    my ($provider_name, $config) = @_;
    my $p = get_provider_resolved($provider_name, $config);
    return undef unless $p;
    return $p->{default_reasoning_mode};
}

=head2 quota_handler($provider_name)

Returns the name of the UI/Commands/API/Auth handler method to call
for this provider's quota API, or undef if the provider doesn't
provide one.

Centralizes the `provider =~ /^minimax/i` and `provider eq
'github_copilot'` chain previously used in
CLIO::UI::Commands::API::Auth::handle_quota. Each provider with a
quota API declares a quota_handler in its registry; the UI layer
locates the handler by name without knowing provider names.

For backwards-compatibility the returned suffix is intended to match
an existing C<_handle_<suffix>_quota> method on the UI command class.
Current suffixes used: 'minimax' (covers minimax + minimax_token)
and 'copilot' (github_copilot).

Arguments:
- $provider_name: provider key

Returns: handler suffix string, or undef if no quota API.

=cut

sub quota_handler {
    my ($provider_name, $config) = @_;
    my $p = get_provider_resolved($provider_name, $config);
    return undef unless $p;
    return undef unless $p->{has_quota_api};
    return $p->{quota_handler};
}

=head2 supports_cache_control($provider_name)

Return 1 if the named provider supports explicit cache_control
fields in its API requests. This flag is propagated into the endpoint
config by build_endpoint_config() so APIManager can:

- Strip cache_control fields from messages/tool defs for providers
  that don't support them (defensive — CLIO currently only sets
  cache_control on Anthropic's top-level payload, but third-party
  provider modules or future code may add per-message markers).
- Pass cache_control through unchanged for providers that do support it
  (OpenAI, GitHub Copilot, Google, DeepSeek, OpenRouter, Vercel,
  OrcaRouter, KiloCode, Anthropic).

Providers without this flag (local inference: SAM, llama.cpp, LM Studio,
Ollama Cloud) rely on automatic caching at the API level or local
SSD-backed KV cache — they do not accept explicit cache_control fields.

Arguments:
  $provider_name - Provider key (e.g., 'anthropic', 'openai')

Returns:
  1 if the provider supports cache_control, 0 otherwise

=cut

sub supports_cache_control {
    my ($provider_name, $config) = @_;
    my $p = get_provider_resolved($provider_name, $config);
    return 0 unless $p;
    return $p->{supports_cache_control} ? 1 : 0;
}

=head2 provider_from_url($url)

Detect provider name from an API base URL.

Cloud providers are matched against well-known domain patterns (e.g.
api.anthropic.com). Local inference providers are matched against the
C<url_detection_patterns> declared on their own provider entry -
this way, adding a new local server only requires touching the
registry, not this function.

Arguments
  $url - API base URL (e.g., 'https://api.githubcopilot.com')

Returns:
  Provider name string, or undef if no match

=cut

sub provider_from_url {
    my ($url) = @_;
    return unless defined $url;

    # Standard API providers - well-known domain patterns. Hardcoded
    # by name because the host portion of the URL is the primary key
    # (not a port or path we could confuse with another provider).
    return 'github_copilot' if $url =~ m{githubcopilot\.com}i;
    return 'openai'         if $url =~ m{api\.openai\.com}i;
    return 'google'         if $url =~ m{generativelanguage\.googleapis\.com}i;
    return 'openrouter'     if $url =~ m{openrouter\.ai}i;
    return 'minimax'        if $url =~ m{api\.minimax\.io}i;
    return 'ollama_cloud'   if $url =~ m{ollama\.com}i;
    return 'deepseek'       if $url =~ m{api\.deepseek\.com}i;
    return 'anthropic'      if $url =~ m{api\.anthropic\.com}i;
    return 'zai_coding'     if $url =~ m{api\.z\.ai.*coding}i;
    return 'zai'            if $url =~ m{api\.z\.ai}i;
    return 'nvidia'         if $url =~ m{integrate\.api\.nvidia\.com}i;
    return 'orca'            if $url =~ m{api\.orcarouter\.ai}i;
    return 'kilo'            if $url =~ m{api\.kilo\.ai}i;

    # DashScope variants (unified under 'dashscope' provider)
    return 'dashscope' if $url =~ m{dashscope.*\.aliyuncs\.com}i;

    # Provider-declared URL detection patterns. Iterates each provider
    # that opts in by listing url_detection_patterns -> [qr{}, ...].
    # Useful for local servers where hostname/port identifies the
    # service (e.g. lmstudio on :1234, llama.cpp on :8080). llama.cpp's
    # port is freely configurable; port 8080 (the --port default) is
    # auto-detected, other ports require explicit /api set provider llama.cpp.
    for my $name (list_providers()) {
        my $p = $PROVIDERS{$name};
        next unless $p && ref($p->{url_detection_patterns}) eq 'ARRAY';
        for my $pat (@{$p->{url_detection_patterns}}) {
            return $name if $url =~ $pat;
        }
    }

    return;
}


=head2 configure_rate_limiter

Configure the RateLimiter singleton with provider-specific model concurrency
limits declared in the provider registry. Should be called once at startup
so per-model concurrency caps (e.g. DeepSeek's 500 for v4-pro) take effect
before the first request.

Currently configures:
- DeepSeek: model_concurrency map from Providers.pm
- Other providers: defaults from DEFAULT_MAX_CONCURRENT in RateLimiter

Arguments:
- $rate_limiter: Optional CLIO::Core::RateLimiter instance. If omitted,
                 uses the RateLimiter singleton.

Returns: Number of model concurrency entries configured (for logging).

=cut

sub configure_rate_limiter {
    my ($rate_limiter) = @_;

    # Lazy-load RateLimiter to avoid circular deps (Providers.pm is loaded
    # before RateLimiter.pm in some startup paths).
    unless ($rate_limiter) {
        require CLIO::Core::RateLimiter;
        $rate_limiter = CLIO::Core::RateLimiter->get_instance();
    }

    my $count = 0;
    for my $provider_name (list_providers()) {
        my $provider = $PROVIDERS{$provider_name};
        next unless $provider && $provider->{model_concurrency};

        for my $model (keys %{$provider->{model_concurrency}}) {
            my $max = $provider->{model_concurrency}{$model};
            $rate_limiter->set_model_concurrency($provider_name, $model, $max);
            $count++;
        }
    }
    return $count;
}

=head1 AUTHOR

CLIO Project

=head1 LICENSE

GPL-3.0-only

=cut

1;
