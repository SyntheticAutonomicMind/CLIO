#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

=head1 NAME

test_mcm_openrouter_fix.pl - Capability lookup order, family heuristics and
the MCM cache.

The collected model data is now one file: heuristics.json, a set of
family-name patterns. There is no model database and no per-provider
mapping - the provider API is the source of truth and the heuristics fill
gaps. This test pins the parts of that pipeline MCM relies on:

  1. the family patterns resolve the shapes of model ID real providers send
  2. the API fetch is tried before the heuristic fallback
  3. supports_reasoning comes from the provider's reasoning field
  4. the on-disk capability cache is versioned

=cut

use strict;
use warnings;
use utf8;
use Test::More;
use CLIO::Core::ModelDataLoader;
use CLIO::Core::ModelCapabilitiesManager;

my $loader = CLIO::Core::ModelDataLoader->new();

# ── 1. Family heuristics ───────────────────────────────────────────────────

subtest 'family heuristics match real provider IDs' => sub {
    plan tests => 10;

    my $laguna = $loader->match_heuristics('poolside/laguna-s-2.1');
    ok($laguna, 'heuristics match laguna-s-2.1 with an org prefix');
    is($laguna->{supports_tools}, 1, 'laguna supports_tools=1');
    is($laguna->{context_window}, 1048576, 'laguna context_window=1048576');

    my $qwen = $loader->match_heuristics('Qwen2.5-7B-chat-Q4_K_M.gguf');
    ok($qwen, 'heuristics match Qwen2.5 with a quantization suffix');
    is($qwen->{context_window}, 131072, 'Qwen 2.5 context_window=131072');

    my $llama = $loader->match_heuristics('llama-2-7b-chat-hf');
    ok($llama, 'heuristics match generic llama-2');
    is($llama->{context_window}, 4096, 'llama-2 generic context_window=4096');
    is($llama->{supports_tools}, 0, 'llama-2 generic supports_tools=0');

    my $yi = $loader->match_heuristics('yi-1.5');
    ok($yi, 'heuristics match yi-1.5');
    is($yi->{supports_tools}, 1, 'yi-1.5 heuristic supports_tools=1');
};

# ── 2. Reasoning support comes from the API, not the name ──────────────────

{
    my $src = do { local $/; open my $fh, '<', 'lib/CLIO/Core/ModelCapabilitiesManager.pm' or die; <$fh> };
    like($src, qr/\$supports_reasoning_flag = 1/,
        '_fetch_openai_compatible_capabilities sets supports_reasoning from the API reasoning fields');
    like($src, qr/supports_reasoning\s+=>\s+\$supports_reasoning_flag/,
        'supports_reasoning is set from the flag, not just reasoning_mode presence');

    # 3. API first, heuristics last.
    my $api_idx = index($src, '_fetch_openai_compatible_capabilities($base_provider, $model, $effective_api_base)');
    my $heur_idx = index($src, 'Heuristic fallback for');
    ok($api_idx >= 0, '_fetch_openai_compatible_capabilities call exists');
    ok($heur_idx >= 0, 'heuristic fallback path exists');
    ok($api_idx < $heur_idx, 'the API fetcher is called before the heuristic fallback');

    # The heuristic pass fills gaps in an API answer without overwriting it.
    like($src, qr/sub _fill_caps_from_heuristics/, 'gap fill from heuristics exists');
}

# ── 4. Static maps are gone ────────────────────────────────────────────────

{
    my $mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => 0);
    for my $dead (qw(_fetch_nvidia_capabilities _fetch_zai_capabilities
                     _fetch_minimax_capabilities _fetch_deepseek_capabilities
                     _nvidia_model_heuristics _lookup_static_model)) {
        ok(!$mcm->can($dead), "$dead is gone");
    }
    for my $gone (qw(get_model_capabilities_by_provider get_model_capabilities
                     _normalize_model_id _match_canonical_name list_all_models)) {
        ok(!CLIO::Core::ModelDataLoader->can($gone), "ModelDataLoader::$gone is gone");
    }
}

# ── 5. Cache versioning ────────────────────────────────────────────────────

{
    ok(defined CLIO::Core::ModelCapabilitiesManager::CACHE_VERSION(),
        'CACHE_VERSION constant is defined');
    is(CLIO::Core::ModelCapabilitiesManager::CACHE_VERSION(), 2,
        'CACHE_VERSION is 2 (bumped to invalidate stale caches)');

    my $tmp_cache = TestHelper_temp_file();
    my $old_cache = {
        "openrouter:test-model:" => {
            context_window => 1024,
            supports_tools => 0,
            _cached_at => time,
            _cache_version => 1,
        },
    };
    write_cache_file($tmp_cache, $old_cache);

    my $mcm_v2 = CLIO::Core::ModelCapabilitiesManager->new(
        cache_file => $tmp_cache,
        cache_ttl  => 3600,
    );
    my $cached = $mcm_v2->{cache}->{"openrouter:test-model:"};
    ok(!defined $cached, 'Old cache version (1) is discarded, not served');
}

done_testing();

# --- Helpers ---

sub TestHelper_temp_file {
    require File::Temp;
    my $tmp = File::Temp->new(SUFFIX => '.json');
    return $tmp->filename;
}

sub write_cache_file {
    my ($path, $data) = @_;
    require CLIO::Util::JSON;
    my $json = CLIO::Util::JSON::encode_json($data);
    open my $fh, '>:encoding(UTF-8)', $path or die "Cannot write $path: $!";
    print $fh $json;
    close $fh;
}
