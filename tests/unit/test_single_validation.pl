#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# One validation per request.
#
# The orchestrator trims before every API call and the APIManager validated
# the same array again inside _prepare_api_request: two full token estimates
# of the same bytes per request. When alternation left the array unchanged
# the caller's plan is now reused. And the trim inputs (active task, todos,
# unresolved, LTM) now reach the API manager, so its trim compresses with
# the same state - previously active_task was always empty there.

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use lib './lib';
use Test::More;
use File::Temp;

use CLIO::Core::APIManager;
use CLIO::Core::Config;

sub _new_manager {
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    my $config = CLIO::Core::Config->new(config_dir => $dir);
    $config->set('api_key', 'sk-test');
    $config->set('api_base', 'https://api.example.com/v1/chat/completions');
    return CLIO::Core::APIManager->new(
        provider => 'openai',
        model    => 'gpt-4.1',
        config   => $config,
    );
}

my $mgr = _new_manager();

# ── 1: a caller-validated plan is reused ─────────────────────────────────
{
    my $messages = [
        { role => 'system', content => 'sys' },
        { role => 'user',   content => 'hello' },
        { role => 'assistant', content => 'hi' },
        { role => 'user',   content => 'next' },
    ];
    my $plan = {
        model            => 'gpt-4.1',
        effective_limit  => 999_999,
        estimated_before => 123,
        estimated_after  => 123,
        trimmed          => 0,
    };
    my $result = $mgr->validate_and_truncate_messages(
        $messages, 'gpt-4.1', [],
        already_validated => 1,
        context_plan      => $plan,
    );
    is($result, $messages, 'the array is returned untouched (same reference)');
    is($mgr->get_last_context_plan()->{estimated_after}, 123,
        'the caller plan is what is recorded');
    ok(ref($mgr->get_last_context_plan()->{breakdown}) eq 'HASH',
        'composition is still computed on the serialized array');
}

# ── 2: trim inputs reach the API manager's trim ──────────────────────────
{
    my $marker = 'UNIQUE_TASK_MARKER_ABCDEFGHIJ';
    my $big    = 'x' x 4000;
    my @messages = (
        { role => 'system', content => 'sys' },
        { role => 'user',      content => 'old request ' . $big },
        { role => 'assistant', content => 'old answer ' . ('y' x 3000) },
    );
    for my $i (1 .. 4) {
        push @messages,
            { role => 'user',      content => "middle $i " . ('z' x 1000) },
            { role => 'assistant', content => "reply $i "  . ('w' x 1000) };
    }
    push @messages, { role => 'user', content => 'current request' };
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    my $config = CLIO::Core::Config->new(config_dir => $dir);
    $config->set('api_key', 'sk-test');
    $config->set('api_base', 'https://api.example.com/v1/chat/completions');
    $config->set('cap_context_window', 30000);
    my $small = CLIO::Core::APIManager->new(
        provider => 'openai', model => 'gpt-4.1', config => $config,
    );
    my $plan2 = {};
    my $result = $small->validate_and_truncate_messages(
        \@messages, 'gpt-4.1', [],
        trim_context => { active_task => $marker, active_todos => [], unresolved => [], ltm_entries => [] },
        context_plan => $plan2,
    );
    ok($plan2->{trimmed}, 'the small window forced a trim');
    my $last_user = (grep { ($_->{role} // '') eq 'user' } @$result)[-1];
    like($last_user->{content} // '', qr/\Q$marker\E/,
        'the summary carries the active task passed by the caller');
}

done_testing();