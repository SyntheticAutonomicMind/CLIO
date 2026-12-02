#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: the credential-egress decision reaches the security vocabulary.
#
# APIManager has no UI, so WorkflowOrchestrator installs a decider that
# prompts through CLIO::Security::Consent. The prompt is only safe when
# there is a terminal and an interactive run. Everything else must deny
# without blocking.
#
# This exercises the wiring at the seam:
#   1. the constructor installs a decider on the API manager
#   2. non-interactive runs deny without touching the terminal
#   3. a missing UI denies without touching the terminal
#   4. the decider, installed on APIManager, drives the review result

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use CLIO::Core::WorkflowOrchestrator;
use CLIO::Core::APIManager;

# ---------------------------------------------------------------------------
# 1. The constructor installs the decider.
# ---------------------------------------------------------------------------
subtest 'constructor installs a decider on the API manager' => sub {
    package FakeAPI;
    sub new { bless { decider => undef }, shift }
    sub set_credential_egress_decider {
        my ($self, $decider) = @_;
        $self->{decider} = $decider;
        return 1;
    }
    package main;

    my $api = FakeAPI->new();
    my $orch = CLIO::Core::WorkflowOrchestrator->new(
        api_manager     => $api,
        config          => undef,
        debug           => 0,
        non_interactive => 1,
    );

    ok($orch, 'orchestrator constructed');
    is(ref($api->{decider}), 'CODE', 'a decider was installed');
    is($api->{decider}->(['openai'], 'chat request'), 'deny',
        'non-interactive decider denies without prompting');
};

# ---------------------------------------------------------------------------
# 2. Deny gates read only fields, so a blessed hash is enough.
# ---------------------------------------------------------------------------
subtest 'non-interactive denies' => sub {
    my $orch = bless {
        non_interactive => 1,
        ui              => undef,
        spinner         => undef,
    }, 'CLIO::Core::WorkflowOrchestrator';

    is($orch->_decide_credential_egress(['openai', 'minimax'], 'chat request'),
        'deny', 'non-interactive run denies');
};

subtest 'no UI denies' => sub {
    my $orch = bless {
        non_interactive => 0,
        ui              => undef,
        spinner         => undef,
    }, 'CLIO::Core::WorkflowOrchestrator';

    is($orch->_decide_credential_egress(['openai'], 'chat request'),
        'deny', 'no UI means no prompt and no send');
};

subtest 'a UI without colorize denies' => sub {
    package BareUI;
    sub new { bless {}, shift }
    package main;

    my $orch = bless {
        non_interactive => 0,
        ui              => BareUI->new(),
        spinner         => undef,
    }, 'CLIO::Core::WorkflowOrchestrator';

    is($orch->_decide_credential_egress(['openai'], 'chat request'),
        'deny', 'a UI that cannot present the prompt is not used');
};

# ---------------------------------------------------------------------------
# 3. The gate is wired to the scrub decision.
# ---------------------------------------------------------------------------
{
    package StubConfig;
    sub new {
        my ($class, %a) = @_;
        return bless { keys => $a{keys} // {} }, $class;
    }
    sub credential_values { return %{ $_[0]{keys} } }
    sub get {
        my ($self, $key) = @_;
        return 'https://api.example.invalid/v1' if $key eq 'api_base';
        return 'test-model'                     if $key eq 'model';
        return 1                                if $key eq 'block_credential_egress';
        return undef;
    }
    package main;
}

subtest 'an installed decider decides the review outcome' => sub {
    my $key = 'sk-or-v1-' . ('a' x 64);
    my $api = CLIO::Core::APIManager->new(
        config   => StubConfig->new(keys => { openrouter => $key }),
        api_key  => undef,
        api_base => 'https://api.example.invalid/v1',
    );

    my $orch = bless {
        non_interactive => 1,
        ui              => undef,
        spinner         => undef,
    }, 'CLIO::Core::WorkflowOrchestrator';

    $api->set_credential_egress_decider(sub {
        return $orch->_decide_credential_egress(@_);
    });

    my $review = $api->_credential_egress_review(
        qq({"messages":[{"content":"$key"}]}), 'chat request');

    is($review->{action}, 'deny',
        'a non-interactive orchestrator makes the guard deny');
    unlike($review->{body} // '', qr/\Q$key\E/,
        'no body is emitted on deny');
};

done_testing();
