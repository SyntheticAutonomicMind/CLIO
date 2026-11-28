#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: Config::credential_values returns every configured credential.
#
# Both mitigations - the tool-output scrub and the egress guard - take their
# list of values from this one method. If it misses a place a credential can
# live, both defenses quietly do nothing for that credential while still
# looking configured. So coverage here is about completeness of gathering:
# the flat key, the per-provider hash, and custom provider aliases, which
# store their keys in the same hash under the alias name.
#
# Isolation: an explicit tempdir config_dir keeps the real ~/.clio untouched.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use File::Temp qw(tempdir);
use CLIO::Core::Config;

my $KEY_A = 'sk-or-v1-' . ('a' x 64);
my $KEY_B = 'nvapi-'   . ('b' x 60);
my $KEY_C = 'sk-cp-'   . ('c' x 40);

sub fresh_config {
    my $td = tempdir(CLEANUP => 1);
    return CLIO::Core::Config->new(config_dir => $td);
}

# ---------------------------------------------------------------------------
subtest 'empty config yields no credentials' => sub {
    my $config = fresh_config();
    my %creds = $config->credential_values;
    is(scalar(keys %creds), 0, 'nothing configured, nothing returned');
};

subtest 'per-provider keys are returned' => sub {
    my $config = fresh_config();
    $config->set_provider_key('openrouter', $KEY_A);
    $config->set_provider_key('nvidia', $KEY_B);

    my %creds = $config->credential_values;
    is($creds{openrouter}, $KEY_A, 'openrouter key present under its label');
    is($creds{nvidia}, $KEY_B, 'nvidia key present under its label');
};

subtest 'the flat api_key is returned' => sub {
    my $config = fresh_config();
    $config->set('api_key', $KEY_C);

    my %creds = $config->credential_values;
    is($creds{api_key}, $KEY_C, 'flat api_key present');
};

subtest 'flat and per-provider keys both appear' => sub {
    my $config = fresh_config();
    $config->set('api_key', $KEY_C);
    $config->set_provider_key('openrouter', $KEY_A);

    my %creds = $config->credential_values;
    is(scalar(keys %creds), 2, 'both sources gathered in one pass');
    is($creds{api_key}, $KEY_C, 'flat one');
    is($creds{openrouter}, $KEY_A, 'provider one');
};

subtest 'custom provider aliases are covered' => sub {
    # Aliases keep their key in the same api_keys hash under the alias name,
    # so they need no separate enumeration - but that has to stay true, or
    # an alias credential would be invisible to both defenses.
    my $config = fresh_config();
    $config->add_custom_provider('mymirror', 'openai', $KEY_B);

    my %creds = $config->credential_values;
    ok(exists $creds{mymirror}, 'alias credential gathered under the alias name');
    is($creds{mymirror}, $KEY_B, 'with the right value');
};

subtest 'empty and undef values are omitted' => sub {
    my $config = fresh_config();
    $config->set_provider_key('openrouter', $KEY_A);
    $config->set_provider_key('deepseek', '');
    $config->set('api_key', '');

    my %creds = $config->credential_values;
    ok(exists $creds{openrouter}, 'the real key is present');
    ok(!exists $creds{deepseek}, 'an empty provider key is omitted');
    ok(!exists $creds{api_key}, 'an empty flat key is omitted');
};

subtest 'values are returned verbatim' => sub {
    # Whitespace and mixed case must survive exactly - the defenses compare
    # by exact substring, so normalization here would make them miss.
    my $config = fresh_config();
    my $odd = '  sk-MixedCase-AbC123=' . ('z' x 30);
    $config->set_provider_key('weird', $odd);

    my %creds = $config->credential_values;
    is($creds{weird}, $odd, 'value returned byte-identical');
};

subtest 'round-trips through save and load' => sub {
    my $td = tempdir(CLEANUP => 1);
    my $config = CLIO::Core::Config->new(config_dir => $td);
    $config->set_provider_key('openrouter', $KEY_A);
    $config->save();

    my $reloaded = CLIO::Core::Config->new(config_dir => $td);
    my %creds = $reloaded->credential_values;
    is($creds{openrouter}, $KEY_A, 'gathered the same way after reload');
};

done_testing();
