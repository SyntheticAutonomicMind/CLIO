#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

=head1 NAME

test_model_switch_sync.pl - Model switches refresh session limits

A model switch must refresh the model-derived session state (context
window and output cap) and must route through the same handler whether
the user typed /model or /api set model. Before this test existed,
_update_billing_state read $self->{api_manager}, a field the /api command
modules never set, so the whole capability block was dead code and the
session kept the previous model's context window.

=cut

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use lib "$Bin/../../lib";

use Test::More;

use CLIO::Core::Config;
use CLIO::Core::Defaults;
use CLIO::UI::Commands::API::Config;
use CLIO::UI::Commands::API::Models;
use CLIO::UI::Commands::API::Auth;

# ---------------------------------------------------------------------------
# Fakes
# ---------------------------------------------------------------------------

{
    package FakeChat;
    sub new { bless { output => [] }, shift }
    sub display_system_message  { push @{$_[0]{output}}, $_[1] }
    sub display_error_message   { push @{$_[0]{output}}, $_[1] }
    sub display_success_message { push @{$_[0]{output}}, $_[1] }
    sub display_warning_message { push @{$_[0]{output}}, $_[1] }
    sub writeline               { push @{$_[0]{output}}, $_[1] }
    sub colorize                { $_[1] }
    sub output                  { @{$_[0]{output}} }

    package FakeAPI;
    sub new { my ($class, %caps) = @_; bless { caps => \%caps }, $class }
    sub can { 1 }
    sub get_model_capabilities {
        my ($self, $model) = @_;
        return $self->{caps}{$model};
    }
    sub get_current_model { $_[0]{current_model} }
    sub get_current_provider { $_[0]{current_provider} }

    package FakeAI;
    sub new { my ($class, $api) = @_; bless { api => $api }, $class }

    package FakeSession;
    sub new { my ($class, $state) = @_; bless { state => $state, saves => 0 }, $class }
    sub state { $_[0]{state} }
    sub save  { $_[0]{saves}++ }
    sub can   { 1 }
}

sub make_config {
    my $dir = "/tmp/clio_model_switch_test_" . int(rand(1e9));
    mkdir $dir;
    my $config = CLIO::Core::Config->new(config_dir => $dir);
    $config->{config} = {};
    $config->{user_set} = {};
    $config->{config}{provider} = 'llama.cpp';
    $config->{config}{model} = 'llama.cpp/old-local';
    $config->{config}{api_base} = 'http://localhost:8080/v1/chat/completions';
    $config->{config}{api_key} = '';
    $config->set_provider_key('openrouter', 'sk-or-test');
    return $config;
}

sub make_state {
    return {
        max_tokens        => 196_608,
        max_output_tokens => 16_384,
        billing           => { model => 'llama.cpp/old-local', multiplier => 0 },
    };
}

# ---------------------------------------------------------------------------
# _update_billing_state refreshes limits through the live AI agent
# ---------------------------------------------------------------------------

subtest '_update_billing_state uses ai_agent->{api} and overwrites limits' => sub {
    my $config = make_config();
    my $state  = make_state();

    my $api = FakeAPI->new(
        'fake/new' => { max_context_window_tokens => 32_000, max_output_tokens => 8_000 },
    );
    my $ai = FakeAI->new($api);
    my $session = FakeSession->new($state);

    my $cmd = CLIO::UI::Commands::API::Config->new(
        chat => FakeChat->new(), config => $config, session => $session,
        ai_agent => $ai, debug => 0,
    );

    $cmd->_update_billing_state('fake/new', 'fake');

    is($state->{max_tokens}, 32_000,
        'context window refreshed from the new model caps');
    is($state->{max_output_tokens}, 8_000,
        'output cap refreshed from the new model caps');
    is($state->{billing}{model}, 'fake/new',
        'billing model refreshed');
    ok($session->{saves} >= 1, 'session persisted');
};

subtest '_update_billing_state resets to defaults when caps are unavailable' => sub {
    my $config = make_config();
    my $state  = make_state();

    my $api = FakeAPI->new();   # no entry for the new model
    my $ai = FakeAI->new($api);
    my $session = FakeSession->new($state);

    my $cmd = CLIO::UI::Commands::API::Config->new(
        chat => FakeChat->new(), config => $config, session => $session,
        ai_agent => $ai, debug => 0,
    );

    $cmd->_update_billing_state('openrouter/unknown-model', 'openrouter');

    require CLIO::Providers;
    my $expected_ctx = CLIO::Providers::default_context_window('openrouter');
    is($state->{max_tokens}, $expected_ctx,
        'stale old-model window replaced with the provider default');
    isnt($state->{max_tokens}, 196_608, 'old model window not retained');
    is($state->{max_output_tokens}, CLIO::Core::Defaults::DEFAULT_MAX_OUTPUT_TOKENS(),
        'output cap reset to the system default');
};

subtest '_update_billing_state still refreshes limits without a billing block' => sub {
    my $config = make_config();
    my $state  = { max_tokens => 196_608, max_output_tokens => 16_384 };  # no billing key
    my $api = FakeAPI->new(
        'fake/new' => { max_context_window_tokens => 64_000, max_output_tokens => 4_096 },
    );
    my $cmd = CLIO::UI::Commands::API::Config->new(
        chat => FakeChat->new(), config => $config,
        session => FakeSession->new($state), ai_agent => FakeAI->new($api), debug => 0,
    );

    $cmd->_update_billing_state('fake/new', 'fake');
    is($state->{max_tokens}, 64_000, 'limits refreshed without billing data');
};

# ---------------------------------------------------------------------------
# /api set model switches provider and refreshes limits
# ---------------------------------------------------------------------------

subtest '_set_model switches provider and refreshes session limits' => sub {
    my $config = make_config();
    my $state  = make_state();
    my $session = FakeSession->new($state);

    my $api = FakeAPI->new(
        'openrouter/new-model' => { max_context_window_tokens => 1_048_576, max_output_tokens => 131_072 },
    );
    $api->{current_model} = 'openrouter/new-model';
    my $ai = FakeAI->new($api);

    my $cmd = CLIO::UI::Commands::API::Config->new(
        chat => FakeChat->new(), config => $config, session => $session,
        ai_agent => $ai, debug => 0,
    );

    # reinit_api_manager constructs a real APIManager; keep the fake in
    # place so capability lookups stay deterministic and offline.
    {
        no warnings 'redefine';
        local *CLIO::UI::Commands::API::Auth::reinit_api_manager = sub {
            my ($self) = @_;
            $self->{ai_agent}{api} = $api;
            return 1;
        };
        $cmd->_set_model('openrouter/new-model', 0);
    }

    is($config->get('model'), 'openrouter/new-model', 'model set');
    is($config->get('provider'), 'openrouter', 'provider switched');
    like($config->get('api_base'), qr{openrouter\.ai}, 'api_base switched');
    is($state->{max_tokens}, 1_048_576, 'context window refreshed');
    is($state->{max_output_tokens}, 131_072, 'output cap refreshed');
};

# ---------------------------------------------------------------------------
# /model delegates to the same handler
# ---------------------------------------------------------------------------

subtest '/model delegates to the config model handler' => sub {
    package FakeCfg;
    sub new { bless { calls => [] }, shift }
    sub handle_set { my ($self, @args) = @_; push @{$self->{calls}}, [@args]; return 1 }

    package main;

    my $cmd = CLIO::UI::Commands::API::Models->new(
        chat => FakeChat->new(),
        config => make_config(),
        session => undef,
        ai_agent => undef,
        debug => 0,
        cfg => FakeCfg->new(),
    );

    $cmd->handle_model('openrouter/new-model');

    my $calls = $cmd->{cfg}{calls};
    is(scalar(@$calls), 1, 'one delegation');
    is_deeply($calls->[0], ['model', 'openrouter/new-model', 0],
        '/model passes the model to /api set model');
};

subtest '/model list still lists models instead of switching' => sub {
    my $cmd = CLIO::UI::Commands::API::Models->new(
        chat => FakeChat->new(),
        config => make_config(),
        session => undef,
        ai_agent => undef,
        debug => 0,
        cfg => bless({ calls => [] }, 'FakeCfgList'),
    );
    no warnings 'redefine';
    local *CLIO::UI::Commands::API::Models::handle_models = sub {
        my ($self) = @_;
        push @{$self->{chat}{output}}, 'LIST-CALLED';
        return;
    };
    $cmd->handle_model('list');
    like(join("\n", $cmd->{chat}->output()), qr/LIST-CALLED/,
        '/model list routed to the model list');
    is(scalar(@{$cmd->{cfg}{calls}}), 0, 'no model change');
};

done_testing();
