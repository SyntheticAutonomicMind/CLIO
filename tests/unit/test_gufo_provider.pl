#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Tests for the gufo local provider.
#
# gufo is a local inference server that speaks the OpenAI-compatible API
# and exposes /props in llama-server's shape, but differs from llama.cpp in
# two ways CLIO has to respect:
#
#   1. It accepts reasoning_effort natively (none, minimal, low, medium,
#      high, xhigh, max) and clamps it per model. llama.cpp's provider entry
#      sets requires_no_reasoning because llama.cpp maps reasoning_effort
#      into reasoning.* and rejects the collision.
#   2. It has no /v1/chat/completions/control endpoint, so the gufo entry
#      must not set exposes_props (that flag arms CLIO's in-flight
#      reasoning abort against that URL).
#
# The capability merge is covered too: /props is authoritative for what the
# running server can do (context, vision, tools); the static model database
# and heuristics only fill in model-family facts the API does not report.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use File::Temp qw(tempdir);

use CLIO::Providers qw(
    get_provider provider_exists list_providers
    build_endpoint_config provider_from_url
);
use CLIO::Core::APIManager;
use CLIO::Core::ModelCapabilitiesManager;
use CLIO::Core::ModelDataLoader;

binmode(STDOUT, ':encoding(UTF-8)');

# ---------------------------------------------------------------------------
# 1. Registry entry
# ---------------------------------------------------------------------------
subtest 'gufo is registered as a local inference provider' => sub {
    plan tests => 10;

    ok(provider_exists('gufo'), 'gufo is in the provider registry');
    my $p = get_provider('gufo');
    ok($p->{local_inference}, 'local_inference is set');
    ok($p->{slow_api}, 'slow_api is set (900s local timeout tier)');
    is($p->{requires_auth}, 'none', 'no authentication required');
    is($p->{capability_fetcher}, 'llama_cpp', 'shares the /v1/models + /props fetcher');
    is($p->{default_reasoning_mode}, 'effort', 'default reasoning mode is effort');

    ok(!$p->{exposes_props},
        'exposes_props is NOT set (gufo has no /v1/chat/completions/control)');
    ok(!$p->{url_detection_patterns},
        'no url detection pattern (port 8080 stays llama.cpp, gufo is selected explicitly)');

    my $ep = $p->{endpoint} || {};
    ok(!$ep->{requires_no_reasoning},
        'requires_no_reasoning is not set (gufo accepts reasoning_effort)');
    ok(!$ep->{sampling_defaults},
        'no sampling defaults (gufo chooses per-mode presets; explicit values override them)');
};

# ---------------------------------------------------------------------------
# 2. URL detection must not steal llama.cpp's default port
# ---------------------------------------------------------------------------
subtest 'llama.cpp still owns the default local URL' => sub {
    plan tests => 2;
    is(provider_from_url('http://localhost:8080/v1/chat/completions'), 'llama.cpp',
        'port 8080 resolves to llama.cpp');
    is(provider_from_url('http://nimo:9090/v1/chat/completions'), undef,
        'a LAN alias URL is not auto-detected');
};

# ---------------------------------------------------------------------------
# 3. Endpoint config carries the gufo reasoning schema
# ---------------------------------------------------------------------------
subtest 'endpoint config' => sub {
    plan tests => 12;
    my $ec = build_endpoint_config('gufo', 'irrelevant');

    ok(!$ec->{exposes_props}, 'endpoint config has no exposes_props');
    ok(!$ec->{reasoning_control}, 'endpoint config has no reasoning_control');
    ok(!$ec->{requires_no_reasoning}, 'endpoint config has no requires_no_reasoning');
    ok(!$ec->{sampling_defaults}, 'endpoint config has no sampling_defaults');

    my $schema = $ec->{reasoning_schema};
    ok($schema && ref($schema) eq 'HASH', 'reasoning_schema present');
    is($schema->{mode}, 'effort', 'mode is effort');
    is($schema->{param}, 'reasoning_effort', 'param is reasoning_effort');
    is($schema->{off_value}, 'none', 'off_value is none');
    is($schema->{default_effort}, 'medium', 'default effort is medium');

    my %vals = map { $_ => 1 } @{$schema->{values} || []};
    ok($vals{none}, 'values include none (thinking off)');
    ok($vals{minimal}, 'values include minimal');
    is_deeply($schema->{values}, [qw(none minimal low medium high xhigh max)],
        'values are the full provider-neutral gufo scale');
};

# ---------------------------------------------------------------------------
# 4. Reasoning parameter injection
# ---------------------------------------------------------------------------
package FakeConfig;
sub new { my ($cls, %o) = @_; bless { %o }, $cls }
sub get { my ($self, $k) = @_; return $self->{$k} }

package main;

{
    my $am = bless { debug => 0, config => undef, api_base => 'https://x' },
        'CLIO::Core::APIManager';

    no warnings 'redefine';
    *CLIO::Core::APIManager::_get_reasoning_mode = sub {
        my ($self, $m) = @_;
        return 'effort' if $m eq 'Qwen3.8 Flash Next';
        return undef;
    };

    my $run = sub {
        my ($provider, $mode, $show, $effort, $model) = @_;
        $model //= 'Qwen3.8 Flash Next';
        my $ec = build_endpoint_config($provider, 'key');
        $am->{config} = FakeConfig->new(
            thinking_mode   => $mode,
            show_thinking   => $show,
            thinking_effort => $effort,
        );
        my $p = { model => $model, messages => [] };
        $am->adapt_request_for_endpoint($p, $ec);
        return $p;
    };

    subtest 'gufo effort injection' => sub {
        plan tests => 7;
        is($run->('gufo', 'enabled', 1, 'high')->{reasoning_effort}, 'high',
            'thinking_mode=enabled sends the configured effort');
        is($run->('gufo', 'auto', 1, 'medium')->{reasoning_effort}, 'medium',
            'auto + show_thinking sends the configured effort');
        is($run->('gufo', 'enabled', 1, 'minimal')->{reasoning_effort}, 'minimal',
            'minimal passes through');
        is($run->('gufo', 'enabled', 1, 'xhigh')->{reasoning_effort}, 'xhigh',
            'xhigh passes through');
        is($run->('gufo', 'enabled', 1, 'none')->{reasoning_effort}, 'none',
            'effort=none sends none');

        # Off paths must send the server its explicit "off" value. gufo
        # thinks at the model default when reasoning_effort is absent, so
        # omitting the field would leave reasoning enabled.
        is($run->('gufo', 'disabled', 1, 'high')->{reasoning_effort}, 'none',
            'thinking_mode=disabled sends reasoning_effort=none');
        is($run->('gufo', 'auto', 0, 'high')->{reasoning_effort}, 'none',
            'auto + show_thinking=0 sends reasoning_effort=none');
    };

    subtest 'non-reasoning gufo model gets no parameter' => sub {
        plan tests => 1;
        my $p = $run->('gufo', 'enabled', 1, 'high', 'EmbeddingGemma 2');
        ok(!exists $p->{reasoning_effort}, 'unknown/non-reasoning model gets nothing');
    };

    subtest 'off_value is opt-in' => sub {
        plan tests => 1;
        my $p = $run->('openai', 'disabled', 1, 'high', 'gpt-5-reasoning');
        ok(!exists $p->{reasoning_effort},
            'a provider without off_value still sends nothing when thinking is off');
    };
}

# ---------------------------------------------------------------------------
# 5. Heuristics cover the gufo model families
# ---------------------------------------------------------------------------
subtest 'heuristics cover gufo models' => sub {
    my @models = (
        'Qwen3.8 Flash Next',
        'Qwen3.6-35B-A3B',
        'Qwen4 35B-A3B',
        'DeepSeek V4.1 Flash',
        'Inkling 2 Mini',
        'NemoChonk-Nano-95B-A7B-Abliterated',
        'Laguna S 2.1',
        'Loom package',
    );
    plan tests => scalar(@models);

    my $loader = CLIO::Core::ModelDataLoader->new();
    for my $m (@models) {
        my $h = $loader->match_heuristics($m);
        ok($h && $h->{supports_reasoning},
            "$m resolves to a reasoning-capable heuristic");
    }
};

# ---------------------------------------------------------------------------
# 6. Local capability merge: /props wins for what the server reports
# ---------------------------------------------------------------------------
{
    package FakeHTTP;
    sub new { my ($c, %o) = @_; bless { %o }, $c }
    sub get {
        my ($self, $url) = @_;
        return $self->{props_response} if $url =~ m{/props$};
        return { success => 0, status => 404 };
    }

    package main;

    my $props = {
        default_generation_settings => { n_ctx => 262144 },
        modalities                  => { vision => 1 },
        chat_template_caps          => { supports_tools => 1 },
        model_ftype                 => 'Q4_K_XL',
    };

    my $new_mcm = sub {
        my ($resp) = @_;
        my $tmp = tempdir(CLEANUP => 1);
        my $mcm = CLIO::Core::ModelCapabilitiesManager->new(
            cache_file => "$tmp/cache.json", debug => 0);
        $mcm->{http} = FakeHTTP->new(props_response => $resp);
        return $mcm;
    };

    subtest 'props facts merge over the JSON model entry (gufo)' => sub {
        plan tests => 7;
        my $mcm = $new_mcm->({ success => 1, content => do { require CLIO::Util::JSON; CLIO::Util::JSON::encode_json($props) } });
        my $c = $mcm->get_capabilities('gufo', 'Qwen3.8 Flash Next',
            'http://nimo:9090/v1/chat/completions');
        ok($c, 'capabilities returned');
        is($c->{context_window}, 262144, 'runtime n_ctx wins over the static value');
        is($c->{max_prompt_tokens}, 262144, 'prompt limit follows n_ctx');
        is($c->{supports_vision}, 1,
            '/props modalities.vision overrides the JSON entry (was lost before)');
        is($c->{supports_tools}, 1, 'tools from /props');
        is($c->{supports_reasoning}, 1, 'reasoning comes from the heuristic for an uncatalogued model');
        is($c->{quantization}, 'Q4_K_XL', 'quantization comes from /props model_ftype');
    };

    subtest 'props can disable tools' => sub {
        plan tests => 1;
        my $no_tools = { %$props, chat_template_caps => { supports_tools => 0 } };
        my $mcm = $new_mcm->({ success => 1, content => do { require CLIO::Util::JSON; CLIO::Util::JSON::encode_json($no_tools) } });
        my $c = $mcm->get_capabilities('gufo', 'Qwen3.8 Flash Next',
            'http://nimo:9090/v1/chat/completions');
        is($c->{supports_tools}, 0,
            'chat_template_caps.supports_tools=0 is honored (the old ternary always said 1)');
    };

    subtest 'llama.cpp gets the same merge' => sub {
        plan tests => 3;
        my $mcm = $new_mcm->({ success => 1, content => do { require CLIO::Util::JSON; CLIO::Util::JSON::encode_json($props) } });
        my $c = $mcm->get_capabilities('llama.cpp', 'Qwen3.8 Flash Next',
            'http://localhost:8080/v1/chat/completions');
        ok($c, 'capabilities returned');
        is($c->{context_window}, 262144, 'runtime n_ctx used');
        is($c->{supports_vision}, 1, '/props vision honored for llama.cpp too');
    };
}

done_testing();
