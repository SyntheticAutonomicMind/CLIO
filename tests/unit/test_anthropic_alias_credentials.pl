#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;

# Regression coverage for two defects found by running the Anthropic
# provider against a local proxy that records request headers and body:
#
# 1. Credential leak into Anthropic-compatible proxies.
#    APIManager passed the RESOLVED base provider name ('anthropic') to
#    ModelCapabilitiesManager along with the alias's api_base. MCM then
#    resolved credentials for 'anthropic', so a session holding
#    ANTHROPIC_AUTH_TOKEN sent that first-party token to the alias host
#    (Azure AI Foundry, a corporate gateway, a local mock) while the
#    chat request itself used the alias key. Capability queries must use
#    the credential that belongs to the endpoint being queried.
#
# 2. Provider prefix leaked into the model ID.
#    APIManager passes get_current_model() - "anthropic/claude-sonnet-5-5"
#    or "<alias>/claude-sonnet-5-5" - straight into build_request, which
#    put it on the wire verbatim. The first path segment is CLIO's routing
#    prefix, not part of the model ID Anthropic accepts.

use CLIO::Providers::Anthropic;
use CLIO::Core::ModelCapabilitiesManager;
use CLIO::Util::JSON qw(decode_json);

sub built_model {
    my ($provider) = @_;
    my $req = $provider->build_request(
        [{ role => 'user', content => 'hi' }],
        undef,
        { model => $provider->{model}, max_tokens => 128 },
    );
    return decode_json($req->{body})->{model};
}

# ========================================================================
# 1. build_request strips the active provider's own prefix
# ========================================================================

{
    my $provider = CLIO::Providers::Anthropic->new(
        api_key       => 'sk-test',
        provider_name => 'anthropic',
        model         => 'anthropic/claude-sonnet-5-5',
    );
    is(built_model($provider), 'claude-sonnet-5-5',
        'built-in provider: routing prefix stripped from model ID');
}

{
    my $provider = CLIO::Providers::Anthropic->new(
        api_key       => 'proxy-key',
        provider_name => 'anthropic_azure',
        model         => 'anthropic_azure/claude-sonnet-5-5',
    );
    is(built_model($provider), 'claude-sonnet-5-5',
        'custom alias: alias prefix stripped from model ID');
}

# Only the provider's own prefix is removed. A proxy that genuinely
# serves models named "anthropic/..." keeps that namespace: its CLIO
# provider name is different, so only that name is stripped.
{
    my $provider = CLIO::Providers::Anthropic->new(
        api_key       => 'gw-key',
        provider_name => 'corp_gateway',
        model         => 'corp_gateway/anthropic/claude-sonnet-5-5',
    );
    is(built_model($provider), 'anthropic/claude-sonnet-5-5',
        'gateway alias: only the CLIO provider prefix is stripped');
}

# A bare model ID passes through untouched.
{
    my $provider = CLIO::Providers::Anthropic->new(
        api_key       => 'sk-test',
        provider_name => 'anthropic',
        model         => 'claude-opus-4-8',
    );
    is(built_model($provider), 'claude-opus-4-8',
        'bare model ID unchanged');
}

# ========================================================================
# Config fixture: one Anthropic alias with its own key plus an
# env ANTHROPIC_AUTH_TOKEN that must never reach the alias host.
# ========================================================================

my $dir = tempdir(CLEANUP => 1);
make_path($dir);

my $config_file = "$dir/config.json";
open my $fh, '>:encoding(UTF-8)', $config_file or die "write config: $!";
print $fh JSON::PP->new->canonical->encode({
    provider     => 'anthropic_azure',
    model        => 'anthropic_azure/claude-sonnet-5-5',
    api_base     => 'https://foundry.example.test/anthropic/v1/messages',
    api_keys     => { anthropic_azure => 'sk-alias-key-123' },
    api_bases    => { anthropic_azure => 'https://foundry.example.test/anthropic/v1/messages' },
    custom_providers => {
        anthropic_azure => {
            base_provider => 'anthropic',
            display_name  => 'Anthropic (Azure Foundry)',
        },
        mm_alias => {
            base_provider => 'minimax',
            display_name  => 'MiniMax (gateway alias)',
        },
    },
});
close $fh;

my $local_env = $ENV{ANTHROPIC_AUTH_TOKEN};
$ENV{ANTHROPIC_AUTH_TOKEN} = 'sk-ant-oat01-env-must-not-leak';

require CLIO::Core::Config;
my $config = CLIO::Core::Config->new(config_dir => $dir);

{
    no warnings 'redefine';
    my $original = \&CLIO::Core::Config::new;
    *CLIO::Core::Config::new = sub { $config };
}

# ========================================================================
# 2. MCM capability query for an alias uses the alias credential
# ========================================================================

{
    package FakeHTTP;
    sub new { bless { calls => [] }, shift }
    sub get {
        my ($self, $url, %args) = @_;
        push @{ $self->{calls} }, { url => $url, headers => $args{headers} };
        return { success => 0, status => 404, content => '' };
    }
}

my $mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => 0);
my $fake = FakeHTTP->new;
$mcm->{http} = $fake;

my $caps = $mcm->_fetch_anthropic_capabilities(
    'anthropic_azure',
    'claude-sonnet-5-5',
    'https://foundry.example.test/anthropic/v1/messages',
);

my @calls = @{ $fake->{calls} };
ok(@calls >= 1, 'alias capability query issued at least one request');

for my $call (@calls) {
    my $h = $call->{headers} || {};
    is($h->{'x-api-key'}, 'sk-alias-key-123',
        "alias capability query uses the alias key ($call->{url})");
    ok(!exists $h->{Authorization},
        "alias capability query never sends a bearer token ($call->{url})");
}

like($calls[0]{url}, qr{^https://foundry\.example\.test/anthropic/v1/models/claude-sonnet-5-5$},
    'alias capability query hits the alias host, not api.anthropic.com');

# ========================================================================
# 3. APIManager passes the alias (not the base name) to MCM
# ========================================================================

{
    require CLIO::Core::APIManager;

    my @seen;
    no warnings 'redefine';
    my $original_get_caps = \&CLIO::Core::ModelCapabilitiesManager::get_capabilities;
    *CLIO::Core::ModelCapabilitiesManager::get_capabilities = sub {
        my ($self, $provider, $model, $api_base) = @_;
        push @seen, { provider => $provider, model => $model, api_base => $api_base };
        return undef;
    };

    my $api = CLIO::Core::APIManager->new(config => $config, debug => 0);
    $api->get_model_capabilities('anthropic_azure/claude-sonnet-5-5');

    *CLIO::Core::ModelCapabilitiesManager::get_capabilities = $original_get_caps;

    ok(@seen >= 1, 'APIManager queried MCM for the model');
    is($seen[0]{provider}, 'anthropic_azure',
        'APIManager passes the alias name to MCM (credential + endpoint identity)');
    is($seen[0]{api_base}, 'https://foundry.example.test/anthropic/v1/messages',
        'APIManager passes the alias api_base to MCM');
}

# ========================================================================
# 4. Alias reasoning-mode resolution falls back to the base provider
# ========================================================================

{
    my $alias_mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => 0);
    my $caps = {
        supports_reasoning => 1,
        reasoning_mode     => undef,
    };
    $alias_mcm->_ensure_reasoning_mode($caps, 'anthropic_azure', 'claude-sonnet-5-5');
    is($caps->{reasoning_mode}, 'adaptive',
        'alias reasoning_mode resolves through the base provider (adaptive)');
}

# Registry-only branch: the MiniMax M3-vs-M2.x split is keyed off the
# base provider's registry entry, which an alias name does not have.
{
    my $alias_mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => 0);
    my $caps = { supports_reasoning => 1, reasoning_mode => undef };
    $alias_mcm->_ensure_reasoning_mode($caps, 'mm_alias', 'MiniMax-M3');
    is($caps->{reasoning_mode}, 'adaptive',
        'alias reasoning_mode resolves the base provider registry entry (MiniMax M3 adaptive)');
}

if (defined $local_env) {
    $ENV{ANTHROPIC_AUTH_TOKEN} = $local_env;
}
else {
    delete $ENV{ANTHROPIC_AUTH_TOKEN};
}

# ========================================================================
# 5. AnthropicAuth env-credential containment for aliases
# ========================================================================

use CLIO::Core::AnthropicAuth;

{
    my %env = (
        ANTHROPIC_AUTH_TOKEN => 'sk-ant-oat01-env',
        ANTHROPIC_API_KEY    => 'sk-ant-env',
    );

    my $alias = CLIO::Core::AnthropicAuth->new(
        config        => $config,
        api_base      => 'https://foundry.example.test/anthropic/v1/messages',
        provider_name => 'anthropic_azure',
        env           => { %env },
    );
    my $cred = $alias->resolve('anthropic_azure');
    is($cred->{value}, 'sk-alias-key-123',
        'alias with a key ignores ANTHROPIC_AUTH_TOKEN/ANTHROPIC_API_KEY');

    my $keyless = CLIO::Core::AnthropicAuth->new(
        config        => $config,
        api_base      => 'https://gateway.example.test/v1/messages',
        provider_name => 'keyless_alias',
        env           => { %env },
    );
    is($keyless->resolve('keyless_alias'), undef,
        'keyless alias on a third-party host does not inherit first-party env credentials');

    # Same alias name pointed at the first-party API: the env credential is
    # the documented way to authenticate, so it applies.
    my $first_party_alias = CLIO::Core::AnthropicAuth->new(
        config        => $config,
        api_base      => 'https://api.anthropic.com/v1/messages',
        provider_name => 'claude_personal',
        env           => { %env },
    );
    my $fp_cred = $first_party_alias->resolve('claude_personal');
    is($fp_cred->{source}, 'env_auth_token',
        'alias targeting api.anthropic.com still uses the env token');
}

# ANTHROPIC_BASE_URL must not change the alias protocol version either -
# the alias talks to its own host, which implements the legacy API.
{
    my $alias = CLIO::Core::AnthropicAuth->new(
        config        => $config,
        api_base      => 'https://foundry.example.test/anthropic/v1/messages',
        provider_name => 'anthropic_azure',
        env           => {
            ANTHROPIC_BASE_URL   => 'https://api.anthropic.com/v1/messages',
            ANTHROPIC_AUTH_TOKEN => 'sk-ant-oat01-env',
        },
    );
    is($alias->api_version, '2023-06-01',
        'alias api_version ignores ANTHROPIC_BASE_URL');
}

# ANTHROPIC_CUSTOM_HEADERS (which can carry a key) is first-party only.
{
    local $ENV{ANTHROPIC_CUSTOM_HEADERS} = '{"x-api-key":"sk-ant-env-leak"}';
    my $alias = CLIO::Providers::Anthropic->new(
        api_key       => 'sk-alias-key-123',
        provider_name => 'anthropic_azure',
        model         => 'claude-sonnet-5-5',
        api_base      => 'https://foundry.example.test/anthropic/v1/messages',
    );
    my $headers = $alias->get_headers('claude-sonnet-5-5');
    is($headers->{'x-api-key'}, 'sk-alias-key-123',
        'alias ignores ANTHROPIC_CUSTOM_HEADERS (its own key is sent)');
}

done_testing();
