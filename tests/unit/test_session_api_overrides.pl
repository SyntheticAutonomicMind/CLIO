#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

=head1 NAME

test_session_api_overrides.pl - APIManager honors --session overrides

`/api set model|provider|base ... --session` writes to
state->{api_config} so the global config stays untouched. APIManager
previously read only the cap_*/force_*/max_iterations entries from that
namespace, so a session-only model, provider, or base was displayed as
active but requests kept using the global values.

=cut

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use lib "$Bin/../../lib";

use Test::More;

use CLIO::Core::Config;
use CLIO::Core::APIManager;

sub make_config {
    my $dir = "/tmp/clio_session_override_test_" . int(rand(1e9));
    mkdir $dir;
    my $config = CLIO::Core::Config->new(config_dir => $dir);
    $config->{config} = {};
    $config->{user_set} = {};
    $config->{config}{provider} = 'llama.cpp';
    $config->{config}{model} = 'llama.cpp/startup-model';
    $config->{config}{api_base} = 'http://localhost:8080/v1/chat/completions';
    $config->{config}{api_key} = 'startup-key';
    $config->set_provider_key('openrouter', 'sk-or-session');
    return $config;
}

sub make_state {
    return {
        api_config => {
            model    => 'openrouter/session-model',
            provider => 'openrouter',
            api_base => 'https://openrouter.ai/api/v1/chat/completions',
            api_key  => 'sk-or-session',
        },
    };
}

subtest 'session model/provider/base override the global values' => sub {
    my $config = make_config();
    my $state  = make_state();
    my $api = CLIO::Core::APIManager->new(
        config  => $config,
        session => $state,
        debug   => 0,
    );

    is($api->get_current_model(), 'openrouter/session-model',
        'session model wins over config');
    is($api->get_current_provider(), 'openrouter',
        'session provider wins over config');
    is($api->_effective_api_base(), 'https://openrouter.ai/api/v1/chat/completions',
        'session api_base wins over config');
    is($api->_effective_api_key(), 'sk-or-session',
        'session api_key wins over config');
};

subtest 'endpoint config and request preparation use the session values' => sub {
    my $config = make_config();
    my $api = CLIO::Core::APIManager->new(
        config => $config, session => make_state(), debug => 0,
    );

    my $endpoint_config = $api->get_endpoint_config();
    is($endpoint_config->{auth_header}, 'Authorization',
        'openrouter uses Authorization header');
    is($endpoint_config->{auth_value}, 'Bearer sk-or-session',
        'endpoint auth uses the session key');

    my $prepared = $api->_prepare_endpoint_config();
    is($prepared->{endpoint}, 'https://openrouter.ai/api/v1/chat/completions',
        'request endpoint uses the session api_base');
    is($prepared->{target_provider}, 'openrouter',
        'request target provider is the session provider');
    is($prepared->{model}, 'session-model',
        'provider prefix stripped from the session model');
};

subtest 'session provider without its own key resolves the new provider key' => sub {
    my $config = make_config();
    my $state = make_state();
    delete $state->{api_config}{api_key};
    delete $state->{api_config}{api_base};
    my $api = CLIO::Core::APIManager->new(
        config => $config, session => $state, debug => 0,
    );

    is($api->_effective_api_key(), 'sk-or-session',
        'per-provider key used, not the startup provider key');
    isnt($api->_effective_api_key(), 'startup-key',
        'startup key is not sent to the overridden provider');
};

subtest 'clearing the overrides returns to the configured values' => sub {
    my $config = make_config();
    my $state = make_state();
    my $api = CLIO::Core::APIManager->new(
        config => $config, session => $state, debug => 0,
    );

    delete $state->{api_config}{model};
    delete $state->{api_config}{provider};
    delete $state->{api_config}{api_base};
    delete $state->{api_config}{api_key};

    is($api->get_current_model(), 'llama.cpp/startup-model',
        'model falls back to config');
    is($api->get_current_provider(), 'llama.cpp',
        'provider falls back to config');
    is($api->_effective_api_base(), 'http://localhost:8080/v1/chat/completions',
        'api_base falls back to config');
    is($api->_effective_api_key(), 'startup-key',
        'api_key falls back to the startup key');
};

subtest 'no session overrides leaves request routing unchanged' => sub {
    my $config = make_config();
    my $api = CLIO::Core::APIManager->new(
        config => $config, session => {}, debug => 0,
    );

    is($api->get_current_model(), 'llama.cpp/startup-model', 'config model');
    is($api->get_current_provider(), 'llama.cpp', 'config provider');
    is($api->_effective_api_base(), 'http://localhost:8080/v1/chat/completions',
        'config api_base');
    is($api->_effective_api_key(), 'startup-key', 'config key');
};

subtest 'capability overrides apply when the State object is passed directly' => sub {
    my $config = make_config();
    $config->set('cap_context_window', 256_000);

    # Production passes Session::State (no state() method) to APIManager,
    # unlike the older wrapper shape used by test_capability_overrides.pl.
    my $state = { api_config => { cap_context_window => 64_000 } };
    my $api = CLIO::Core::APIManager->new(
        config => $config, session => $state, debug => 0,
    );

    my $caps = { max_context_window_tokens => 1_000_000 };
    $api->_apply_capability_overrides($caps);
    is($caps->{max_context_window_tokens}, 64_000,
        'session cap applies to the direct State shape');
};

done_testing();
