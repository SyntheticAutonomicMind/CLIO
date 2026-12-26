#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: provider_from_url() only ever returns a real provider id.
#
# provider_from_url() returns a provider identifier that callers feed back
# into get_provider(), is_local_inference(), and APIManager's
# %provider_models_urls lookup. When the returned string is not a registry
# key, those lookups silently return undef.
#
# This happened twice with hyphen/underscore drift:
#   returned 'ollama-cloud' but the registry key is 'ollama_cloud'
#   returned 'zai-coding'   but the registry key is 'zai_coding'
# Both were invisible because the callers that mattered string-compared the
# result against 'github_copilot' only, and APIManager's lookup table used
# the same wrong spelling, so the two errors cancelled out.
#
# This test closes the class: every URL that resolves must resolve to a key
# that exists in the registry, except for an explicit allowlist of names that
# are deliberately not providers.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use CLIO::Providers qw(provider_from_url provider_exists list_providers);

# Names provider_from_url may return that are intentionally NOT registry
# provider ids. Add a name here only with a comment explaining why; an
# unexplained entry is exactly the drift this test exists to catch.
my %NOT_A_REGISTRY_ID = (
    # DashScope is an OpenAI-compatible api_type namespace, not a selectable
    # CLIO provider. APIManager maps both dashscope-cn and dashscope-intl
    # URLs to this api_type. Tested deliberately in test_providers_flags.pl.
    'dashscope' => 'api_type namespace, not a provider (see APIManager %api_configs)',
);

# One URL per branch of provider_from_url's hardcoded chain, plus every
# provider that relies on url_detection_patterns. Each value is the id we
# expect; the assertion under it is the one that actually guards the class.
my @CASES = (
    # Hardcoded well-known hosts
    ['https://api.githubcopilot.com',                                'github_copilot'],
    ['https://api.openai.com/v1/chat/completions',                   'openai'],
    ['https://generativelanguage.googleapis.com/v1beta',             'google'],
    ['https://openrouter.ai/api/v1/chat/completions',                'openrouter'],
    ['https://api.minimax.io/v1/chat/completions',                   'minimax'],
    ['https://ollama.com/v1/chat/completions',                       'ollama_cloud'],
    ['https://api.deepseek.com/v1',                                  'deepseek'],
    ['https://api.anthropic.com/v1/messages',                        'anthropic'],
    ['https://api.z.ai/api/coding/paas/v4',                          'zai_coding'],
    ['https://api.z.ai/api/paas/v4',                                 'zai'],
    ['https://integrate.api.nvidia.com/v1',                          'nvidia'],
    ['https://api.orcarouter.ai/v1/chat/completions',                'orca'],
    ['https://api.kilo.ai/api/gateway/chat/completions',             'kilo'],
    ['https://dashscope.aliyuncs.com/compatible-mode/v1/models',     'dashscope'],

    # Registry-driven url_detection_patterns
    ['https://ai-gateway.vercel.sh/v1/chat/completions',             'vercel'],
    ['https://api.opper.ai/v3/compat/chat/completions',              'opper'],
    ['https://api.cheaperinference.com/v1/chat/completions',         'cheaperinference'],
    ['https://api.cheapaimodel.ai/v1/chat/completions',              'cheapaimodel'],
    ['https://api.stdcmpt.com/v1/chat/completions',                  'standardcompute'],
    ['https://synap402.com/v1/chat/completions',                     'synap'],
    ['https://api.martllm.com/v1/chat/completions',                  'uberllm'],
    ['https://api.uberllm.dev/v1/chat/completions',                  'uberllm'],
    ['https://droprouter.com/v1/chat/completions',                   'droprouter'],
    ['http://localhost:1234/v1/chat/completions',                    'lmstudio'],
    ['http://localhost:8080/v1/chat/completions',                    'llama.cpp'],
);

subtest 'every detected id is a registry id or an allowlisted namespace' => sub {
    plan tests => scalar(@CASES) * 2;
    for my $c (@CASES) {
        my ($url, $expected) = @$c;
        my $got = provider_from_url($url);
        is($got, $expected, "detects $expected for $url");

        # The class guard: the returned id must resolve in the registry,
        # unless it is an explicitly documented non-provider namespace.
        ok(
            provider_exists($got) || exists $NOT_A_REGISTRY_ID{$got},
            "'$got' is a registry id"
              . (exists $NOT_A_REGISTRY_ID{$got} ? " (allowlisted: $NOT_A_REGISTRY_ID{$got})" : ''),
        );
    }
};

subtest 'a provider api_base round-trips back to a real registry id' => sub {
    # Feed each provider's own default api_base back through the detector.
    # A defined result must be a registry id. Equality with the source
    # provider is not required: minimax_token deliberately shares an
    # api_base with minimax, so the URL cannot distinguish them (the
    # explicit /api set provider value is what keeps them separate).
    my @providers = list_providers();
    plan tests => scalar(@providers);
    for my $id (@providers) {
        my $def = CLIO::Providers::get_provider($id);
        my $base = $def && $def->{api_base} ? $def->{api_base} : '';
        my $detected = provider_from_url($base);

        my $verdict = 'detects nothing (valid)';
        my $is_valid = 1;
        if (defined $detected) {
            if (provider_exists($detected)) {
                $verdict = "detects '$detected' (registry id)";
            } elsif (exists $NOT_A_REGISTRY_ID{$detected}) {
                $verdict = "detects '$detected' (allowlisted namespace)";
            } else {
                $verdict = "detects '$detected' (NOT a registry id)";
                $is_valid = 0;
            }
        }
        ok($is_valid, "api_base for '$id' $verdict");
    }
};

subtest 'unknown URLs return undef rather than a stale id' => sub {
    ok(!defined provider_from_url('https://unknown.example.com/v1'),
        'unknown cloud host is undef');
    ok(!defined provider_from_url('http://my-server.local:9999/v1'),
        'unknown LAN host with custom port is undef');
    ok(!defined provider_from_url(undef), 'undef input is undef');
    ok(!defined provider_from_url(''), 'empty input is undef');
};

done_testing();
