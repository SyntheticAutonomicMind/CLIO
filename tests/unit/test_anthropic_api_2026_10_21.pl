#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

# Coverage for the 2026-10-21 Claude API version and the updated stop
# reasons:
#
#   1. The new version rejects temperature/top_p/top_k outright. CLIO must
#      omit them against the first-party API but keep sending them to
#      Anthropic-compatible proxies that still run an older version.
#   2. Claude 4.7+ accepts only default sampling regardless of version.
#   3. stop_reason values are mapped to the finish_reason vocabulary the
#      rest of CLIO understands, and stop_details (refusal category,
#      fallback model) is passed through instead of dropped.

use Test::More;
use CLIO::Util::JSON qw(decode_json encode_json);
use CLIO::Providers::Anthropic;
use CLIO::Providers;

sub build_body {
    my (%args) = @_;
    my $provider = CLIO::Providers::Anthropic->new(
        api_key  => 'test-key',
        model    => $args{model} // 'claude-sonnet-5-5',
        api_base => $args{api_base},
    );
    my $req = $provider->build_request(
        [{ role => 'user', content => 'hi' }],
        undef,
        {
            model       => $args{model} // 'claude-sonnet-5-5',
            max_tokens  => 1024,
            temperature => 0.3,
            top_p       => 0.9,
        },
    );
    return (decode_json($req->{body}), $req->{headers});
}

# ── API version resolution ───────────────────────────────────────────────

{
    my (undef, $headers) = build_body();
    is($headers->{'anthropic-version'}, '2026-10-21',
        'first-party API uses the current version');
}

{
    my (undef, $headers) = build_body(api_base => 'https://proxy.example.com/v1/messages');
    is($headers->{'anthropic-version'}, '2023-06-01',
        'proxy base keeps 2023-06-01 (proxies implement the older API)');
}

# ── Sampling parameter gating ────────────────────────────────────────────

{
    my ($body) = build_body();
    is($body->{temperature}, undef, '2026-10-21: temperature omitted');
    is($body->{top_p}, undef, '2026-10-21: top_p omitted');
}

{
    # 4.5 predates the model-side restriction, so the version gate is the
    # only thing under test here.
    my ($body) = build_body(
        api_base => 'https://proxy.example.com/v1/messages',
        model    => 'claude-sonnet-4-5',
    );
    is($body->{temperature}, 0.3, 'proxy: temperature still sent');
    is($body->{top_p}, 0.9, 'proxy: top_p still sent');
}

{
    # A current model rejects sampling on the model side even when the
    # endpoint runs an old API version.
    my ($body) = build_body(api_base => 'https://proxy.example.com/v1/messages');
    is($body->{temperature}, undef, 'proxy + 5.5: temperature omitted (model gate)');
}

# Claude 4.7+ rejects sampling even on an old api-version header.
{
    my ($body) = build_body(
        api_base => 'https://proxy.example.com/v1/messages',
        model    => 'claude-opus-4-8',
    );
    is($body->{temperature}, undef, '4.7+: temperature omitted on legacy version');
    is($body->{top_p}, undef, '4.7+: top_p omitted on legacy version');
}

# 4.6 still accepts sampling when the version allows it.
{
    my ($body) = build_body(
        api_base => 'https://proxy.example.com/v1/messages',
        model    => 'claude-sonnet-4-6',
    );
     is($body->{temperature}, 0.3, "4.6 on legacy version: temperature kept");
}

# ── stop_reason mapping ──────────────────────────────────────────────────

{
    my $provider = CLIO::Providers::Anthropic->new(
        api_key => 'test-key',
        model   => 'claude-sonnet-5-5',
    );

    my %expected = (
        'end_turn'                      => 'stop',
        'stop_sequence'                 => 'stop',
        'tool_use'                      => 'tool_calls',
        'max_tokens'                    => 'length',
        'model_context_window_exceeded' => 'length',
        'refusal'                       => 'refusal',
        'pause_turn'                    => 'pause_turn',
        'some_future_reason'            => 'some_future_reason',
    );

    for my $wire (sort keys %expected) {
        my $event = $provider->parse_stream_event(
            'data: ' . encode_json({
                type  => 'message_delta',
                delta => { stop_reason => $wire },
            }),
        );
        is($event->{type}, 'stop', "stop_reason=$wire -> stop event");
        is($event->{stop_reason}, $expected{$wire},
            "stop_reason=$wire maps to $expected{$wire}");
    }
}

# ── stop_details passthrough ─────────────────────────────────────────────

{
    my $provider = CLIO::Providers::Anthropic->new(
        api_key => 'test-key',
        model   => 'claude-sonnet-5-5',
    );

    my $details = {
        type        => 'refusal',
        category    => 'cyber',
        explanation => 'This request asks for exploit tooling.',
    };

    my $event = $provider->parse_stream_event(
        'data: ' . encode_json({
            type  => 'message_delta',
            delta => { stop_reason => 'refusal', stop_details => $details },
        }),
    );
    is_deeply($event->{stop_details}, $details,
        'stop_details from delta is passed through intact');
    is($event->{stop_details}{category}, 'cyber',
        'refusal category survives');
}

# ── Effort clamping per documented level sets ────────────────────────────

{
    my $provider = CLIO::Providers::Anthropic->new(
        api_key => 'test-key',
        model   => 'claude-sonnet-4-6',
    );
    my $req = $provider->build_request(
        [{ role => 'user', content => 'hi' }],
        undef,
        {
            model      => 'claude-sonnet-4-6',
            max_tokens => 2048,
            thinking   => { enabled => 1, mode => 'adaptive', effort => 'xhigh' },
        },
    );
    my $body = decode_json($req->{body});
    is($body->{output_config}{effort}, 'high',
        '4.6 clamps xhigh -> high (4.6 has no xhigh level)');
}

{
    my $provider = CLIO::Providers::Anthropic->new(
        api_key => 'test-key',
        model   => 'claude-opus-4-8',
    );
    my $req = $provider->build_request(
        [{ role => 'user', content => 'hi' }],
        undef,
        {
            model      => 'claude-opus-4-8',
            max_tokens => 2048,
            thinking   => { enabled => 1, mode => 'adaptive', effort => 'max' },
        },
    );
    my $body = decode_json($req->{body});
    is($body->{output_config}{effort}, 'max',
        '4.8 keeps max');
}

# ── Default model ────────────────────────────────────────────────────────

{
    my $def = CLIO::Providers::get_provider('anthropic');
    is($def->{default_model}, 'claude-sonnet-5-5',
        'Anthropic provider default model is the current Sonnet');
}

# ── Anthropic-compatible proxies (Azure AI Foundry and friends) ──────────
#
# A proxy is a custom provider alias pointing at a non-Anthropic host. It
# must keep the legacy protocol version and its own credential even when
# a first-party key is exported in the environment.

{
    local %ENV = %ENV;
    $ENV{ANTHROPIC_API_KEY}   = 'sk-ant-first-party';
    $ENV{ANTHROPIC_AUTH_TOKEN} = 'gateway-token';
    delete $ENV{ANTHROPIC_BASE_URL};

    require CLIO::Core::AnthropicAuth;
    my $auth = CLIO::Core::AnthropicAuth->new(
        api_base      => 'https://my-resource.services.ai.azure.com/anthropic/v1/messages',
        api_key       => 'azure-key',
        provider_name => 'anthropic_azure',
        env           => \%ENV,
    );

    is($auth->api_version, '2023-06-01',
        'Azure-style proxy gets the legacy protocol version');

    my $cred = $auth->resolve('anthropic_azure');
    is($cred->{source}, 'provider',
        'Azure-style proxy uses its own configured key, not the env');
    is($cred->{header}, 'x-api-key',
        'Azure-style proxy uses x-api-key');
    is($cred->{value}, 'azure-key',
        'Azure-style proxy key is not the first-party key');
}

{
    local %ENV = %ENV;
    delete $ENV{ANTHROPIC_AUTH_TOKEN};
    delete $ENV{ANTHROPIC_API_KEY};
    delete $ENV{ANTHROPIC_BASE_URL};

    require CLIO::Core::AnthropicAuth;
    my $auth = CLIO::Core::AnthropicAuth->new(
        api_key => 'sk-ant-oat01-example',
        provider_name => 'anthropic',
        env => \%ENV,
    );
    my $cred = $auth->resolve('anthropic');
    is($cred->{header}, 'Authorization',
        'OAuth token (sk-ant-oat) is sent as Bearer');
    ok($cred->{oauth}, 'OAuth token is flagged as oauth');
}

{
    local %ENV = %ENV;
    delete $ENV{ANTHROPIC_AUTH_TOKEN};
    delete $ENV{ANTHROPIC_API_KEY};
    delete $ENV{ANTHROPIC_BASE_URL};

    require CLIO::Core::AnthropicAuth;
    my $auth = CLIO::Core::AnthropicAuth->new(
        api_key => 'sk-ant-api03-example',
        provider_name => 'anthropic',
        env => \%ENV,
    );
    my $cred = $auth->resolve('anthropic');
    is($cred->{header}, 'x-api-key',
        'plain API key keeps x-api-key form');
    ok(!$cred->{oauth}, 'plain API key is not flagged as oauth');
}

# Workload Identity Federation: a broken identity token file surfaces as a
# credential error on the request instead of an unauthenticated send.
{
    local %ENV = %ENV;
    delete $ENV{ANTHROPIC_AUTH_TOKEN};
    delete $ENV{ANTHROPIC_API_KEY};
    delete $ENV{ANTHROPIC_BASE_URL};
    $ENV{ANTHROPIC_IDENTITY_TOKEN_FILE} = '/nonexistent/clio-test-token.jwt';
    $ENV{ANTHROPIC_FEDERATION_RULE_ID}  = 'fdrl_test';
    $ENV{ANTHROPIC_ORGANIZATION_ID}     = '00000000-0000-0000-0000-000000000000';
    $ENV{ANTHROPIC_SERVICE_ACCOUNT_ID}  = 'svac_test';

    my $provider = CLIO::Providers::Anthropic->new(
        api_key => undef,
        model   => 'claude-sonnet-5-5',
    );
    my $req = $provider->build_request(
        [{ role => 'user', content => 'hi' }],
        undef,
        { model => 'claude-sonnet-5-5', max_tokens => 1024 },
    );
    ok($req->{credential_error},
        'WIF failure is reported on the request');
    like($req->{credential_error}, qr/identity token file/i,
        'WIF failure names the missing identity token file');
    ok(!exists $req->{headers}{'x-api-key'},
        'no API key header is sent when WIF resolution fails');
}

# WIF with the JWT injected as a literal env var rather than a file, and
# with no service account ID - both are supported by the published
# exchange contract.
{
    local %ENV = %ENV;
    delete $ENV{ANTHROPIC_AUTH_TOKEN};
    delete $ENV{ANTHROPIC_API_KEY};
    delete $ENV{ANTHROPIC_BASE_URL};
    delete $ENV{ANTHROPIC_IDENTITY_TOKEN_FILE};
    delete $ENV{ANTHROPIC_SERVICE_ACCOUNT_ID};
    $ENV{ANTHROPIC_IDENTITY_TOKEN}     = 'inline.jwt.assertion';
    $ENV{ANTHROPIC_FEDERATION_RULE_ID} = 'fdrl_test';
    $ENV{ANTHROPIC_ORGANIZATION_ID}    = '00000000-0000-0000-0000-000000000000';
    $ENV{ANTHROPIC_WIF_ENDPOINT}       = 'https://oauth.example.test/v1/oauth/token';

    require CLIO::Compat::HTTP;
    my $captured;
    no warnings 'redefine';
    local *CLIO::Compat::HTTP::post = sub {
        my ($self, $url, %opts) = @_;
        $captured = { url => $url, %opts };
        return bless {
            success => 1,
            status  => 200,
            content => encode_json({ access_token => 'sk-ant-oat01-inline', expires_in => 3600 }),
        }, 'CLIO::Compat::HTTP::Response';
    };

    my $provider = CLIO::Providers::Anthropic->new(
        api_key => undef,
        model   => 'claude-sonnet-5-5',
    );
    my $req = $provider->build_request(
        [{ role => 'user', content => 'hi' }],
        undef,
        { model => 'claude-sonnet-5-5', max_tokens => 1024 },
    );

    my $sent = decode_json($captured->{content});
    is($sent->{assertion}, 'inline.jwt.assertion',
        'literal identity token is sent as the assertion');
    ok(!exists $sent->{service_account_id},
        'service_account_id is omitted when it is not configured');
    is($req->{headers}{Authorization}, 'Bearer sk-ant-oat01-inline',
        'inline-token federation authenticates the request');
}

# Workload Identity Federation: a successful exchange sends the
# short-lived token as a bearer credential.
{
    local %ENV = %ENV;
    delete $ENV{ANTHROPIC_AUTH_TOKEN};
    delete $ENV{ANTHROPIC_API_KEY};
    delete $ENV{ANTHROPIC_BASE_URL};

    require File::Temp;
    my ($fh, $token_file) = File::Temp::tempfile(UNLINK => 1);
    print $fh "idp.jwt.assertion\n";
    close $fh;

    $ENV{ANTHROPIC_IDENTITY_TOKEN_FILE} = $token_file;
    $ENV{ANTHROPIC_FEDERATION_RULE_ID}  = 'fdrl_test';
    $ENV{ANTHROPIC_ORGANIZATION_ID}     = '00000000-0000-0000-0000-000000000000';
    $ENV{ANTHROPIC_SERVICE_ACCOUNT_ID}  = 'svac_test';
    $ENV{ANTHROPIC_WIF_ENDPOINT}        = 'https://oauth.example.test/v1/oauth/token';

    require CLIO::Compat::HTTP;
    my $captured;
    no warnings 'redefine';
    local *CLIO::Compat::HTTP::post = sub {
        my ($self, $url, %opts) = @_;
        $captured = { url => $url, %opts };
        return bless {
            success => 1,
            status  => 200,
            reason  => 'OK',
            content => encode_json({ access_token => 'sk-ant-oat01-wif', expires_in => 3600 }),
        }, 'CLIO::Compat::HTTP::Response';
    };

    my $provider = CLIO::Providers::Anthropic->new(
        api_key => undef,
        model   => 'claude-sonnet-5-5',
    );
    my $req = $provider->build_request(
        [{ role => 'user', content => 'hi' }],
        undef,
        { model => 'claude-sonnet-5-5', max_tokens => 1024 },
    );

    is($captured->{url}, 'https://oauth.example.test/v1/oauth/token',
        'WIF exchange posts to the OAuth token endpoint');
    my $sent = decode_json($captured->{content});
    is($sent->{grant_type}, 'urn:ietf:params:oauth:grant-type:jwt-bearer',
        'WIF exchange uses the jwt-bearer grant');
    is($sent->{assertion}, 'idp.jwt.assertion',
        'WIF exchange sends the identity token as the assertion');
    is($sent->{federation_rule_id}, 'fdrl_test',
        'WIF exchange sends the federation rule id');
    ok(!exists $sent->{workspace_id},
        'WIF exchange omits workspace_id when unset');

    is($req->{headers}{Authorization}, 'Bearer sk-ant-oat01-wif',
        'WIF access token is sent as a bearer credential');
    ok(!exists $req->{headers}{'x-api-key'},
        'WIF request sends no x-api-key header');
    ok(!$req->{credential_error},
        'successful WIF exchange leaves no credential error');
}

# A failed refresh must not fail a request the cached token can still
# serve; the cached token is used until it actually expires.
{
    require CLIO::Core::AnthropicAuth;
    local %ENV = %ENV;
    $ENV{ANTHROPIC_IDENTITY_TOKEN_FILE} = '/nonexistent/token.jwt';
    $ENV{ANTHROPIC_FEDERATION_RULE_ID}  = 'fdrl_test';
    $ENV{ANTHROPIC_ORGANIZATION_ID}     = '00000000-0000-0000-0000-000000000000';
    $ENV{ANTHROPIC_SERVICE_ACCOUNT_ID}  = 'svac_test';

    my $auth = CLIO::Core::AnthropicAuth->new(
        provider_name => 'anthropic',
        api_base      => 'https://api.anthropic.com/v1/messages',
    );
    # Inside the advisory window (60s left), still valid.
    $auth->{_wif_token}      = 'sk-ant-oat01-cached';
    $auth->{_wif_expires_at} = time + 60;
    my $token = eval { $auth->wif_access_token };
    is($token, 'sk-ant-oat01-cached',
        'failed refresh falls back to a still-valid cached token');
    ok(!$@, 'no error surfaces while the cached token is valid');

    # Past expiry the failure must surface instead of serving dead creds.
    $auth->{_wif_expires_at} = time - 1;
    eval { $auth->wif_access_token };
    like($@, qr/identity token file/,
        'expired token surfaces the refresh failure');
}

done_testing();
