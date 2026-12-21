#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
use strict;
use warnings;
use utf8;
use File::Temp ();
use FindBin;
use lib "$FindBin::Bin/../../lib";

# Capability lookup falls back to the family heuristics (heuristics.json)
# when the provider API cannot answer: no key, no listing endpoint, or a
# listing that carries IDs only. The lookup must tolerate the ID shapes
# callers actually pass - bare, mixed case, org-prefixed.

use Test::More;
use CLIO::Core::ModelCapabilitiesManager;

my $mcm = CLIO::Core::ModelCapabilitiesManager->new(
    cache_file => File::Temp->new(SUFFIX => '.json')->filename,
);

# MiniMax - the API lists IDs only; the family heuristic carries the limits.
my $caps = $mcm->get_capabilities('minimax', 'MiniMax-M3');
ok($caps && $caps->{context_window} == 1000000, 'get_capabilities(MiniMax-M3) returns 1M');

# Prefixed model name (real-world use: model_config + /api set)
$caps = $mcm->get_capabilities('minimax', 'minimax/minimax-m3');
ok($caps && $caps->{context_window} == 1000000, 'get_capabilities(minimax/minimax-m3) returns 1M (mixed case slug)');

# DeepSeek V4
$caps = $mcm->get_capabilities('deepseek', 'deepseek-v4-pro');
ok($caps && $caps->{context_window} == 1048576, 'get_capabilities(deepseek-v4-pro) returns 1M');

# Z.AI
$caps = $mcm->get_capabilities('zai', 'glm-5.1');
ok($caps && $caps->{context_window} == 200000, 'get_capabilities(zai/glm-5.1) returns 200K');

# A model family the heuristics do not know still returns undef rather
# than inventing numbers.
$caps = $mcm->get_capabilities('zai', 'not-a-real-model-xyz');
ok(!$caps, 'unknown model with no API answer returns undef');

# Providers with documented_models have no listing endpoint: the capability
# lookup must not issue a /v1/models request for them.
{
    package FakeHTTPDie;
    sub new { bless {}, shift }
    sub get { die "unexpected HTTP request: $_[1]\n" }
    package main;

    my $m = CLIO::Core::ModelCapabilitiesManager->new(
        cache_file => File::Temp->new(SUFFIX => '.json')->filename,
    );
    $m->{http} = FakeHTTPDie->new;
    my $c = $m->get_capabilities('zai', 'glm-5.4');
    ok($c && $c->{context_window} == 1000000,
        'documented_models provider resolves from heuristics without an HTTP call');
}

done_testing();
