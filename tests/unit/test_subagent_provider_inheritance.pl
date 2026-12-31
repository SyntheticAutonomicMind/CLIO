#!/usr/bin/env perl

# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

=head1 NAME

test_subagent_provider_inheritance.pl - Sub-agents must inherit the parent's provider

=head1 DESCRIPTION

A sub-agent is configured from a model id string. Its first path segment is
treated as a provider only when that segment names a BUILT-IN provider, so a
session running on a custom provider alias (nimo, flip, trillian) produces an
id like "nimo/local_model" that parses as un-prefixed. Without the parent's
provider travelling alongside the model, the child keeps the parent's disk
provider and sends a model id that provider does not serve.

Covers _resolve_child_provider precedence and the resulting Config state.

=cut

use Test::More;
use File::Temp qw(tempdir);

use_ok('CLIO::Coordination::SubAgent') or BAIL_OUT("Cannot load SubAgent");
use_ok('CLIO::Core::Config')            or BAIL_OUT("Cannot load Config");

# Isolated config carrying one custom alias, so the test does not depend on the
# developer's real ~/.clio/config.json.
sub make_config {
    my $dir = tempdir(CLEANUP => 1);
    my $c = CLIO::Core::Config->new(config_dir => $dir);
    $c->{config}{custom_providers} = {
        nimo => { base_provider => 'llama.cpp' },
    };
    # Alias endpoints live in the top-level api_bases map, not under
    # custom_providers - mirror that so api_base assertions are real.
    $c->{config}{api_bases} = {
        nimo => 'http://nimo.test:9090/v1/chat/completions',
    };
    return $c;
}

subtest 'custom alias prefix resolves via the inherited provider' => sub {
    my $config = make_config();
    my $resolved = CLIO::Coordination::SubAgent::_resolve_child_provider(
        'nimo/local_model', 'nimo', $config
    );
    is($resolved, 'nimo', 'inherited custom alias is adopted');
};

subtest 'missing inherited provider reproduces the original bug' => sub {
    my $config = make_config();
    my $resolved = CLIO::Coordination::SubAgent::_resolve_child_provider(
        'nimo/local_model', undef, $config
    );
    is($resolved, undef, 'no provider threaded -> nothing applied');

    # And the consequence: the child lands on the disk provider, not the alias.
    my $c = make_config();
    $c->set('model', 'nimo/local_model', 1);
    isnt($c->get('provider'), 'nimo', 'child provider is not the alias (the bug)');
};

subtest 'built-in provider prefix on the model wins' => sub {
    my $config = make_config();
    my $resolved = CLIO::Coordination::SubAgent::_resolve_child_provider(
        'minimax/MiniMax-M3', 'nimo', $config
    );
    is($resolved, 'minimax', 'explicit model prefix beats inherited provider');
};

subtest 'nested built-in prefix is preserved' => sub {
    my $config = make_config();
    my $resolved = CLIO::Coordination::SubAgent::_resolve_child_provider(
        'openrouter/deepseek/deepseek-v4.1-flash', 'openrouter', $config
    );
    is($resolved, 'openrouter', 'gateway provider resolved from nested model id');
};

subtest 'built-in inherited provider is adopted for a bare model id' => sub {
    my $config = make_config();
    my $resolved = CLIO::Coordination::SubAgent::_resolve_child_provider(
        'local-model', 'openrouter', $config
    );
    is($resolved, 'openrouter', 'bare model id takes the inherited built-in');
};

subtest 'unknown inherited provider is not applied' => sub {
    my $config = make_config();
    my $resolved = CLIO::Coordination::SubAgent::_resolve_child_provider(
        'nimo/local_model', 'not_a_provider_xyz', $config
    );
    is($resolved, undef, 'unknown provider left alone rather than set blindly');
};

subtest 'end-to-end: threaded provider points the child at the alias endpoint' => sub {
    my $config = make_config();
    my $model = 'nimo/local_model';

    my $provider = CLIO::Coordination::SubAgent::_resolve_child_provider(
        $model, 'nimo', $config
    );
    ok($provider, 'provider resolved');
    $config->set_provider($provider);
    $config->set('model', $model, 1);

    is($config->get('provider'), 'nimo', 'child provider is the custom alias');
    like($config->get('api_base') // '', qr/nimo/,
        'child api_base points at the alias endpoint, not OpenRouter');
    unlike($config->get('api_base') // '', qr/openrouter\.ai/,
        'child is not silently sent to OpenRouter');
};

done_testing();
