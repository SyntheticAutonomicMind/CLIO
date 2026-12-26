#!/usr/bin/env perl
# Test: provider registry flags and helpers in CLIO::Providers.
#
# Validates the local_inference / exposes_props / default_context_window
# / url_detection_patterns feature flags introduced to replace scattered
# `provider =~ /^(llama\.cpp|lmstudio)$/i` regex checks across the
# codebase.
#
# Adding a new local inference provider should require:
#   1. Add entry to %PROVIDERS with local_inference => 1, exposes_props => 1,
#      (optional) url_detection_patterns => [qr{...}].
#   2. Tests in this file should pass without any code change in the
#      consumers (MessageValidator, APIManager, MCM, provider_from_url).

use strict;
use warnings;
use utf8;
use lib './lib';
use Test::More;
use CLIO::Providers qw(
    get_provider list_providers provider_exists
    build_endpoint_config DEFAULT_MODEL provider_from_url
    resolve_custom_provider list_all_providers
    is_local_inference exposes_props default_context_window
    capability_fetcher default_reasoning_mode
    quota_handler supports_cache_control
);
use CLIO::Core::Defaults qw(
    DEFAULT_LOCAL_CONTEXT_WINDOW DEFAULT_CONTEXT_WINDOW
);
use CLIO::Core::ModelDataLoader;

# Each tier name + the providers that should belong to it.
my @LOCAL_NAMES  = qw(llama.cpp lmstudio);
my @CLOUD_NAMES  = qw(openai anthropic google minimax zai deepseek nvidia github_copilot openrouter ollama_cloud orca kilo hyper opper cheaperinference cheapaimodel standardcompute synap uberllm droprouter);

# ============================================================================
# Registry must declare the flags on every named local provider
# ============================================================================
for my $name (@LOCAL_NAMES) {
    my $p = get_provider($name);
    ok($p, "local provider $name is registered");

    ok($p->{local_inference}, "$name has local_inference flag set");
    ok($p->{exposes_props},   "$name has exposes_props flag set");
}

for my $name (@CLOUD_NAMES) {
    my $p = get_provider($name);
    ok($p, "cloud provider $name is registered");
    ok(!$p->{local_inference}, "$name should NOT have local_inference flag");
    ok(!$p->{exposes_props},   "$name should NOT have exposes_props flag");
}

# ============================================================================
# is_local_inference
# ============================================================================
for my $name (@LOCAL_NAMES) {
    is(is_local_inference($name), 1, "is_local_inference($name) == 1");
}
for my $name (@CLOUD_NAMES) {
    is(is_local_inference($name), 0, "is_local_inference($name) == 0");
}
is(is_local_inference('nonexistent_provider'), 0, "is_local_inference(unknown) == 0");

# ============================================================================
# exposes_props
# ============================================================================
for my $name (@LOCAL_NAMES) {
    is(exposes_props($name), 1, "exposes_props($name) == 1");
}
for my $name (@CLOUD_NAMES) {
    is(exposes_props($name), 0, "exposes_props($name) == 0");
}
is(exposes_props('nonexistent_provider'), 0, "exposes_props(unknown) == 0");

# ============================================================================
# default_context_window
# ============================================================================
for my $name (@LOCAL_NAMES) {
    is(default_context_window($name),
        DEFAULT_LOCAL_CONTEXT_WINDOW(),
        "default_context_window($name) == DEFAULT_LOCAL_CONTEXT_WINDOW");
}
for my $name (@CLOUD_NAMES) {
    # Providers that declare max_context_tokens in the registry use it;
    # every other cloud provider falls back to DEFAULT_CONTEXT_WINDOW
    # (128000). The registry is the only source - there is no JSON overlay.
    my $expected = ($name eq 'anthropic')        ? 1000000
                : ($name eq 'minimax')          ? 1000000
                : ($name eq 'minimax_token')    ? 1000000
                : ($name eq 'openrouter')       ? 200000
                : ($name eq 'cheaperinference') ? 400000
                : ($name eq 'cheapaimodel')     ? 500000
                : ($name eq 'standardcompute')  ? 200000
                : ($name eq 'synap')            ? 65536
                : ($name eq 'uberllm')          ? 200000
                : ($name eq 'droprouter')       ? 128000
                : ($name eq 'vercel')           ? 256000
                : ($name eq 'zai')              ? 200000
                : ($name eq 'zai_coding')       ? 200000
                : ($name eq 'deepseek')         ? 1048576
                : ($name eq 'google')           ? 1048576
                :                                 DEFAULT_CONTEXT_WINDOW();
    is(default_context_window($name), $expected,
        "default_context_window($name) == $expected");
}

# Sentinel value: any provider that is_local_inference() should be enough
# to route to the local default. The function uses is_local_inference so
# any non-empty provider name that triggers a "true" result works.
{
    # A fake provider name that's in the registry gets its own result
    is(default_context_window('llama.cpp'),  DEFAULT_LOCAL_CONTEXT_WINDOW(),
        "default_context_window llama.cpp -> local window");
    is(default_context_window('openai'), DEFAULT_CONTEXT_WINDOW(),
        "default_context_window openai -> cloud window");
}

# ============================================================================
# url_detection_patterns - registry-driven URL discovery
# ============================================================================
{
    # llama.cpp listens on 8080
    is(provider_from_url('http://localhost:8080/v1/models'),    'llama.cpp',
        'llama.cpp URL pattern matches via registry');
    is(provider_from_url('http://localhost:8080/v1/chat/completions'), 'llama.cpp',
        'llama.cpp URL with /chat path still matches');
    is(provider_from_url('http://192.168.1.50:8080/v1'), 'llama.cpp',
        'llama.cpp pattern matches LAN host too');
    is(provider_from_url('https://api.example.com:8080/'), 'llama.cpp',
        'llama.cpp pattern is port-based (not just localhost)');

    # LM Studio listens on 1234
    is(provider_from_url('http://localhost:1234/v1/models'), 'lmstudio',
        'LM Studio URL pattern matches via registry');
    is(provider_from_url('http://gpu-server.local:1234/v1'), 'lmstudio',
        'LM Studio LAN hostname matches');

    # llama.cpp has no detection pattern (port is freely configurable).
    # Confirm the URL falls through to undef, which means user must
    # specify --provider llama.cpp explicitly.
    is(provider_from_url('http://localhost:8080/v1/models'),
        'llama.cpp',
        'llama.cpp detected on port 8080 via URL detection');
}

# ============================================================================
# provider_from_url preserves cloud-provider match behavior
# ============================================================================
{
    is(provider_from_url('https://api.anthropic.com/v1/messages'), 'anthropic',      'Anthropic URL');
    is(provider_from_url('https://api.openai.com/v1/models'),      'openai',         'OpenAI URL');
    is(provider_from_url('https://api.githubcopilot.com'),          'github_copilot', 'Copilot URL');
    is(provider_from_url('https://api.minimax.io/v1/models'),       'minimax',        'MiniMax URL');
    is(provider_from_url('https://api.deepseek.com/v1/models'),     'deepseek',       'DeepSeek URL');
    is(provider_from_url('https://api.z.ai/api/paas/v4/models'),    'zai',            'Z.AI URL');
    is(provider_from_url('https://integrate.api.nvidia.com/v1'),     'nvidia',         'NVIDIA URL');
    is(provider_from_url('https://openrouter.ai/api/v1/models'),     'openrouter',     'OpenRouter URL');
    is(provider_from_url('https://ollama.com/v1/models'),           'ollama_cloud',   'Ollama Cloud URL');
    is(provider_from_url('https://dashscope.aliyuncs.com/compatible-mode/v1/models'),
       'dashscope',
       'DashScope URL');
}

# An unknown LAN URL with explicit port must NOT match any provider,
# so the caller can decide if it's a local server with custom port.
{
    is(provider_from_url('http://my-server.local:9999/v1'),
        undef,
        'Unknown LAN URL with custom port returns undef');
    is(provider_from_url('https://api.example.com/v1'),
        undef,
        'Unknown cloud URL returns undef');
}

# ============================================================================
# capability_fetcher - registry-driven MCM dispatch
# ============================================================================
{
    # Providers with a dedicated fetcher declare it in the registry.
    # Each fetcher value maps to a `_fetch_<value>_capabilities` method
    # on ModelCapabilitiesManager. Most providers use a one-to-one
    # mapping (anthropic -> anthropic), but some share a fetcher
    # (minimax + minimax_token both -> minimax, zai + zai_coding
    # both -> zai). Document the map explicitly so future additions
    # notice when they need to add to the shared set.
    my %EXPECTED_FETCHER = (
        'anthropic'      => 'anthropic',
        'google'         => 'google',
        'github_copilot' => 'github_copilot',
        # Local llama.cpp-compatible servers share the llama_cpp fetcher:
        # LM Studio exposes /props, gufo reports /props in llama.cpp shape.
        'llama.cpp'      => 'llama_cpp',
        'lmstudio'       => 'llama_cpp',
        'gufo'           => 'llama_cpp',
    );
    for my $name (sort keys %EXPECTED_FETCHER) {
        is(capability_fetcher($name), $EXPECTED_FETCHER{$name},
            "capability_fetcher($name) maps to $EXPECTED_FETCHER{$name}");
    }

    # Providers without a dedicated fetcher return undef so the caller
    # falls back to the generic OpenAI-compatible path (and the family
    # heuristics fill whatever the listing leaves out).
    for my $name (qw(openai ollama_cloud openrouter orca kilo hyper opper cheaperinference cheapaimodel standardcompute synap uberllm droprouter deepseek nvidia zai zai_coding minimax minimax_token)) {
        is(capability_fetcher($name), undef,
            "$name has no dedicated fetcher -> undef (caller falls back)");
    }
}

# ============================================================================
# default_reasoning_mode - registry-driven MCM reasoning_mode heuristic
# ============================================================================
{
    # Providers with an explicit default
    is(default_reasoning_mode('anthropic'), 'adaptive',
        'anthropic default is adaptive (most 5+ models)');
    is(default_reasoning_mode('google'), 'enabled',
        'google default is enabled (thinkingBudget)');
    is(default_reasoning_mode('zai'),  'enabled',
        'zai default is enabled (GLM thinking type)');
    is(default_reasoning_mode('deepseek'), 'effort',
        'deepseek default is effort (reasoning_effort)');

    # Cloud providers without a declared default: fall through to
    # the effort-mode fallback in MCM. The registry returns undef
    # so MCM can apply its own model-name heuristics.
    for my $name (qw(openai github_copilot openrouter nvidia)) {
        is(default_reasoning_mode($name), undef,
            "$name has no declared default -> undef (MCM uses fallback)");
    }

    # MiniMax family: per-model (M3 adaptive vs M2.x enabled),
    # so the registry deliberately leaves the default undef and lets
    # the model-name pattern in MCM run.
    is(default_reasoning_mode('minimax'),      undef,
        'minimax leaves default undef (M3/M2.x split is per-model)');
    is(default_reasoning_mode('minimax_token'), undef,
        'minimax_token leaves default undef (same reason)');
}

# ============================================================================
# quota_handler - registry-driven /api quota dispatch
# ============================================================================
{
    # quota_handler returns the suffix that maps to `_handle_<x>_quota`
    # on the UI/Commands/API/Auth command class. Providers without a
    # quota API return undef (caller shows "no quota API" message).
    is(quota_handler('github_copilot'), 'copilot',
        'github_copilot -> copilot handler');
    is(quota_handler('minimax'),       'minimax',
        'minimax -> minimax handler');
    is(quota_handler('minimax_token'), 'minimax',
        'minimax_token shares the minimax handler (Token Plan API)');

    # Providers without quota APIs
    for my $name (qw(openai anthropic google zai nvidia deepseek openrouter)) {
        is(quota_handler($name), undef,
            "$name has no quota API -> undef");
    }
}

# ============================================================================
# supports_cache_control - which providers accept cache_control fields
# ============================================================================
# Cloud providers with automatic or explicit caching accept cache_control.
# Local inference providers (llama.cpp, LM Studio, Ollama Cloud)
# rely on automatic caching at the API level or local SSD-backed KV cache.
my @CACHE_CONTROL_PROVIDERS = qw(
    anthropic google openai deepseek github_copilot
    openrouter vercel orca kilo
);

my @NO_CACHE_CONTROL_PROVIDERS = qw(
    llama.cpp lmstudio ollama_cloud
    minimax zai zai_coding nvidia minimax_token
);

for my $name (@CACHE_CONTROL_PROVIDERS) {
    is(supports_cache_control($name), 1,
        "supports_cache_control($name) == 1");
}

for my $name (@NO_CACHE_CONTROL_PROVIDERS) {
    is(supports_cache_control($name), 0,
        "supports_cache_control($name) == 0");
}

is(supports_cache_control('nonexistent'), 0,
    "supports_cache_control(unknown) == 0");

# Verify the flag propagates to endpoint config via build_endpoint_config
for my $name (@CACHE_CONTROL_PROVIDERS) {
    my $cfg = build_endpoint_config($name, 'test-key');
    ok($cfg->{supports_cache_control},
        "build_endpoint_config($name) propagates supports_cache_control");
}

for my $name (@NO_CACHE_CONTROL_PROVIDERS) {
    my $cfg = build_endpoint_config($name, 'test-key');
    ok(!$cfg->{supports_cache_control},
        "build_endpoint_config($name) does NOT set supports_cache_control");
}

done_testing();
