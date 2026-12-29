#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Sampling overrides: CLI flags, run-only transient values, session overrides.
#
# Covers:
#   1. Config::set_transient overlays get() without being saved
#   2. _resolved_sampling_params priority:
#        caller opts > CLI transient > session (api_config) > saved config
#   3. adapt_request_for_endpoint injects all six sampling parameters and
#      provider sampling_defaults still fill the gaps
#   4. /api set accepts min_p / presence_penalty / repetition_penalty,
#      validates ranges, and stores 0 as a value (not a clear)
#   5. clio --temperature/--top-p/--top-k/--min-p/--presence-penalty/
#      --repetition-penalty validate input, reach the payload, and do not
#      persist to config.json

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');

use FindBin;
use lib "$FindBin::Bin/../../lib";
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);

use Test::More;
use CLIO::Core::Config;
use CLIO::Core::APIManager;
use CLIO::Providers;

$ENV{CLIO_TEST} = 1;

# ── Test doubles ─────────────────────────────────────────────────────
package FakeChat;
sub new { bless { output => [] }, shift }
sub display_system_message  { my ($s, $t) = @_; push @{$s->{output}}, "SYS:$t" }
sub display_success_message { my ($s, $t) = @_; push @{$s->{output}}, "OK:$t" }
sub display_error_message   { my ($s, $t) = @_; push @{$s->{output}}, "ERR:$t" }
sub display_warning_message { my ($s, $t) = @_; push @{$s->{output}}, "WARN:$t" }
sub display_command_header  { push @{$_[0]->{output}}, "HDR:$_[1]" }
sub display_key_value       { my ($s, $k, $v) = @_; push @{$s->{output}}, "KV:$k=$v" }
sub writeline               { push @{$_[0]->{output}}, "WL:" . ($_[1] // '') }
sub colorize                { my ($s, $t, $c) = @_; return $t }
sub output                  { return join("\n", @{$_[0]->{output}}) }

package FakeSession;
sub new { bless { state_data => { api_config => {} } }, shift }
sub state { return $_[0]->{state_data} }
sub save  { return 1 }
sub session_id { return 'test-session' }

package main;

# Build an APIManager wired to llama.cpp-style endpoint config.
sub make_manager {
    my (%args) = @_;
    my $dir    = tempdir(CLEANUP => 1);
    my $config = $args{config} || CLIO::Core::Config->new(config_dir => $dir);
    $config->set('api_key', 'sk-test');
    $config->set('api_base', 'http://localhost:8080/v1/chat/completions');
    $config->set('provider', 'llama.cpp');

    my $mgr = CLIO::Core::APIManager->new(
        provider => 'llama.cpp',
        model    => 'local-model',
        config   => $config,
    );
    $mgr->{session} = $args{session} if exists $args{session};

    my $ec = CLIO::Providers::build_endpoint_config('llama.cpp', 'sk-test');
    return ($mgr, $ec, $config);
}

sub adapted_payload {
    my ($mgr, $ec, %opts) = @_;
    my $payload = $mgr->_build_payload(
        [{ role => 'user', content => 'hi' }],
        'local-model',
        $ec,
        %opts,
    );
    return $mgr->adapt_request_for_endpoint($payload, $ec);
}

# =============================================================================
# 1. Config transient override layer
# =============================================================================
{
    my $dir = tempdir(CLEANUP => 1);
    my $config = CLIO::Core::Config->new(config_dir => $dir);

    ok(!defined $config->transient_value('sampling_temperature'),
        'transient_value: undef when nothing set');

    $config->set_transient('sampling_temperature', 0.35);
    is($config->get('sampling_temperature'), 0.35,
        'get(): returns the transient value');
    is($config->transient_value('sampling_temperature'), 0.35,
        'transient_value(): returns the transient value');
    is($config->is_user_set('sampling_temperature'), 0,
        'transient value is not marked user-set');

    # A transient numeric 0 is a real value, not "unset"
    $config->set_transient('sampling_presence_penalty', 0);
    ok(defined $config->get('sampling_presence_penalty'),
        'transient 0 is returned as a defined value');
    is($config->get('sampling_presence_penalty'), 0, 'transient 0 is 0');

    # Saving must not write the transient value anywhere
    $config->save();
    my $reloaded = CLIO::Core::Config->new(config_dir => $dir);
    my $saved = $reloaded->get('sampling_temperature');
    ok(!defined $saved || $saved eq '',
        'saved config does not contain the transient sampling value');
    my @leaked = $reloaded->{config}{model_configs}
        ? grep { exists $_->{sampling_temperature} } values %{$reloaded->{config}{model_configs}}
        : ();
    ok(!@leaked, 'transient value did not leak into model_configs');

    $config->clear_transient('sampling_temperature');
    ok(!defined $config->transient_value('sampling_temperature'),
        'clear_transient drops the override');
    my $after = $config->get('sampling_temperature');
    ok(!defined $after || $after eq '',
        'get() falls back to the stored config after clear_transient');
}

# =============================================================================
# 2. Priority: caller opts > CLI transient > session > saved config
# =============================================================================
{
    my $dir = tempdir(CLEANUP => 1);
    my $config = CLIO::Core::Config->new(config_dir => $dir);
    $config->set('sampling_temperature', 0.9);       # saved
    $config->set('sampling_top_p',      0.5);
    $config->set('sampling_top_k',      10);
    $config->set('sampling_min_p',      0.01);
    $config->set('sampling_presence_penalty',   0.1);
    $config->set('sampling_repetition_penalty', 1.0);

    my $state = { api_config => {
        sampling_temperature => 0.4,   # session override
        sampling_top_k       => 25,
    } };
    my ($mgr) = make_manager(config => $config, session => $state);

    my $resolved = $mgr->_resolved_sampling_params();
    is($resolved->{temperature}, 0.4,
        'session override beats saved config');
    is($resolved->{top_k}, 25,
        'session override top_k beats saved config');
    is($resolved->{top_p}, 0.5, 'saved config used when no override');
    is($resolved->{min_p}, 0.01, 'saved min_p is resolved');
    is($resolved->{presence_penalty}, 0.1, 'saved presence_penalty is resolved');
    is($resolved->{repetition_penalty}, 1.0, 'saved repetition_penalty is resolved');

    $config->set_transient('sampling_temperature', 0.2);
    $resolved = $mgr->_resolved_sampling_params();
    is($resolved->{temperature}, 0.2,
        'CLI transient override beats the session override');

    $resolved = $mgr->_resolved_sampling_params({ temperature => 0 });
    is($resolved->{temperature}, 0,
        'caller opts (explicit 0) beat the CLI transient override');

    $resolved = $mgr->_resolved_sampling_params({ temperature => 0.7 });
    is($resolved->{temperature}, 0.7, 'caller opts win');
}

# =============================================================================
# 3. Payload injection: all six parameters, provider defaults as backstop
# =============================================================================
{
    # llama.cpp has sampling_defaults { temperature => 0.7, top_p => 0.95, top_k => 20 }
    my ($mgr, $ec) = make_manager();
    my $adapted = adapted_payload($mgr, $ec);
    is($adapted->{temperature}, 0.7, 'llama.cpp default temperature still applies');
    is($adapted->{top_p},       0.95, 'llama.cpp default top_p still applies');
    is($adapted->{top_k},       20, 'llama.cpp default top_k still applies');
    ok(!exists $adapted->{min_p}, 'min_p omitted when unset');
    ok(!exists $adapted->{presence_penalty}, 'presence_penalty omitted when unset');
    ok(!exists $adapted->{repetition_penalty}, 'repetition_penalty omitted when unset');

    # CLI transient overrides all six
    my ($mgr2, $ec2, $cfg2) = make_manager();
    $cfg2->set_transient('sampling_temperature', 0.15);
    $cfg2->set_transient('sampling_top_p', 0.8);
    $cfg2->set_transient('sampling_top_k', 33);
    $cfg2->set_transient('sampling_min_p', 0.05);
    $cfg2->set_transient('sampling_presence_penalty', -0.25);
    $cfg2->set_transient('sampling_repetition_penalty', 1.1);

    my $adapted2 = adapted_payload($mgr2, $ec2);
    is($adapted2->{temperature},        0.15,  'transient temperature reaches payload');
    is($adapted2->{top_p},              0.8,   'transient top_p reaches payload');
    is($adapted2->{top_k},              33,    'transient top_k reaches payload');
    is($adapted2->{min_p},              0.05,  'transient min_p reaches payload');
    is($adapted2->{presence_penalty},   -0.25, 'transient presence_penalty reaches payload');
    is($adapted2->{repetition_penalty}, 1.1,   'transient repetition_penalty reaches payload');

    # A transient 0 must survive into the payload (defined-ness, not truthiness)
    my ($mgr3, $ec3, $cfg3) = make_manager();
    $cfg3->set_transient('sampling_temperature', 0);
    my $adapted3 = adapted_payload($mgr3, $ec3);
    ok(exists $adapted3->{temperature}, 'temperature=0 is present in payload');
    is($adapted3->{temperature}, 0, 'temperature=0 value is 0');

    # Session override reaches the payload (regression: --session sampling was a no-op)
    my ($mgr4, $ec4) = make_manager(session => {
        api_config => { sampling_temperature => 0.33 },
    });
    my $adapted4 = adapted_payload($mgr4, $ec4);
    is($adapted4->{temperature}, 0.33,
        'session override temperature reaches the payload');
}

# =============================================================================
# 4. /api set sampling handlers
# =============================================================================
{
    require CLIO::UI::Commands::API::Config;

    my $dir = tempdir(CLEANUP => 1);
    my $config  = CLIO::Core::Config->new(config_dir => $dir);
    my $chat    = FakeChat->new();
    my $session = FakeSession->new();
    my $cmd = CLIO::UI::Commands::API::Config->new(
        chat => $chat, config => $config, session => $session,
    );

    for my $pair (
        ['min_p',              0.05],
        ['presence_penalty',   -0.5],
        ['repetition_penalty', 1.1],
    ) {
        my ($name, $value) = @$pair;
        $chat->{output} = [];
        $cmd->handle_set($name, $value, 0);
        is($config->get("sampling_$name"), $value, "/api set $name persists the value");
        unlike($chat->output, qr/ERR:/, "/api set $name accepts $value");
    }

    # Range validation
    for my $bad (
        ['temperature', 3],
        ['top_p', 1.5],
        ['min_p', -0.1],
        ['presence_penalty', 2.5],
        ['top_k', 2.5],
    ) {
        my ($name, $value) = @$bad;
        $chat->{output} = [];
        $cmd->handle_set($name, $value, 0);
        like($chat->output, qr/ERR:.*Invalid \Q$name\E/, "/api set $name rejects $value");
    }

    # --session stores the override in api_config; 0 is a value, not a clear
    $chat->{output} = [];
    $cmd->handle_set('temperature', '0', 1);
    is($session->state->{api_config}{sampling_temperature}, 0,
        '--session temperature=0 is stored (not treated as clear)');
    unlike($chat->output, qr/ERR:/, '--session temperature=0 accepted');

    # reset clears the session override
    $chat->{output} = [];
    $cmd->handle_set('temperature', 'reset', 1);
    ok(!exists $session->state->{api_config}{sampling_temperature},
        '--session reset removes the override');

    # min_p set for the session
    $chat->{output} = [];
    $cmd->handle_set('min_p', '0.02', 1);
    is($session->state->{api_config}{sampling_min_p}, 0.02,
        '--session min_p stored in api_config');

    # An explicit /api set supersedes a CLI transient flag
    $config->set_transient('sampling_repetition_penalty', 1.5);
    $chat->{output} = [];
    $cmd->handle_set('repetition_penalty', '1.2', 0);
    ok(!defined $config->transient_value('sampling_repetition_penalty'),
        '/api set clears a CLI transient override for the same parameter');
    is($config->get('sampling_repetition_penalty'), 1.2,
        'the /api set value is what get() returns after the flag is cleared');
}

# =============================================================================
# 5. CLI flags
# =============================================================================
{
    my $repo_root = "$FindBin::Bin/../../";
    my $clio_bin  = "$repo_root/clio";

    open my $fh, '<', $clio_bin or die "Cannot read $clio_bin: $!";
    my $src = do { local $/; <$fh> };
    close $fh;

    for my $flag (qw(--temperature --top-p --top-k --min-p --presence-penalty --repetition-penalty)) {
        ok($src =~ /\Q$flag\E/, "clio source knows $flag");
    }

    sub run_clio {
        my (@args) = @_;
        my $cfg = tempdir(CLEANUP => 1);
        my $quoted = join(' ', map { my $a = $_; $a =~ s/'/'\\''/g; "'$a'" } @args);
        my $out = `CLIO_NO_CONFIG_LOAD=1 "$^X" "$clio_bin" --config "$cfg" $quoted --no-color 2>&1`;
        my $rc = $? >> 8;
        return ($out, $rc, $cfg);
    }

    my ($help_out, $help_rc) = run_clio('--help');
    ok($help_rc == 0, '--help exits 0');
    like($help_out, qr/--temperature\s+<n>/, '--help lists --temperature');
    like($help_out, qr/--top-p\s+<n>/, '--help lists --top-p');
    like($help_out, qr/--min-p\s+<n>/, '--help lists --min-p');
    like($help_out, qr/--presence-penalty\s+<n>/, '--help lists --presence-penalty');
    like($help_out, qr/--repetition-penalty\s+<n>/, '--help lists --repetition-penalty');

    # Validation failures
    my @bad = (
        [ ['--temperature', '2.5'], qr/--temperature must be a number between 0 and 2/ ],
        [ ['--top-p', '1.5'],       qr/--top-p must be a number between 0 and 1/ ],
        [ ['--top-k', '2.5'],       qr/--top-k must be a whole number/ ],
        [ ['--top-k', '-1'],        qr/--top-k must be a number at least 0/ ],
        [ ['--min-p', '-0.1'],      qr/--min-p must be a number between 0 and 1/ ],
        [ ['--presence-penalty', '2.5'], qr/--presence-penalty must be a number between -2 and 2/ ],
        [ ['--repetition-penalty', '-1'], qr/--repetition-penalty must be a number at least 0/ ],
        [ ['--temperature', 'abc'], qr/--temperature requires a number/ ],
        [ ['--temperature', '--list-models'], qr/--temperature requires a numeric value/ ],
    );
    for my $case (@bad) {
        my ($args, $pattern) = @$case;
        my ($out, $rc) = run_clio(@$args, '--list-models');
        isnt($rc, 0, "rejects @$args (non-zero exit)");
        like($out, $pattern, "rejects @$args with a clear message");
    }

    # Valid flags are accepted and visible in /api show as run-only
    my ($out, $rc, $cfg_dir) = run_clio(
        '--temperature', '0.2',
        '--top-p', '0.9',
        '--top-k', '40',
        '--min-p', '0.05',
        '--presence-penalty', '-0.5',
        '--repetition-penalty', '1.1',
        '--input', '/api show', '--exit',
    );
    is($rc, 0, 'valid sampling flags start cleanly');
    like($out, qr/Temperature:\s+0\.2 \(this run\)/, '/api show reports temperature as this-run');
    like($out, qr/Top P:\s+0\.9 \(this run\)/, '/api show reports top_p');
    like($out, qr/Top K:\s+40 \(this run\)/, '/api show reports top_k');
    like($out, qr/Min P:\s+0\.05 \(this run\)/, '/api show reports min_p');
    like($out, qr/Presence Penalty:\s+-0\.5 \(this run\)/, '/api show reports presence_penalty');
    like($out, qr/Repetition Penalty:\s+1\.1 \(this run\)/, '/api show reports repetition_penalty');

    # Nothing persisted: no config.json written with sampling keys
    my $config_file = "$cfg_dir/config.json";
    if (-f $config_file) {
        open my $cfh, '<', $config_file or die;
        my $json = do { local $/; <$cfh> };
        close $cfh;
        unlike($json, qr/sampling_temperature|sampling_top_p|sampling_top_k|sampling_min_p|sampling_presence_penalty|sampling_repetition_penalty/,
            'sampling flags are not persisted to config.json');
    } else {
        pass('no config.json written at all');
    }

    # Underscore aliases are accepted too
    my ($alias_out, $alias_rc) = run_clio('--top_p', '0.9', '--top_k', '25', '--list-models');
    is($alias_rc, 0, 'underscore aliases --top_p/--top_k accepted');
}

# =============================================================================
# 6. Native provider mapping (Anthropic, Google)
# =============================================================================
{
    require CLIO::Util::JSON;
    require CLIO::Providers::Google;
    require CLIO::Providers::Anthropic;

    # Google: temperature, topP, topK, presencePenalty; min_p/repetition_penalty dropped
    my $google = CLIO::Providers::Google->new(
        api_key => 'test-key', model => 'gemini-2.5-flash',
    );
    my $greq = $google->build_request(
        [{ role => 'user', content => 'hi' }],
        undef,
        {
            model             => 'gemini-2.5-flash',
            max_tokens        => 256,
            temperature       => 0.2,
            top_p             => 0.9,
            top_k             => 40,
            presence_penalty  => -0.3,
            min_p             => 0.05,
            repetition_penalty => 1.1,
        },
    );
    my $gbody = CLIO::Util::JSON::decode_json($greq->{body});
    my $gc = $gbody->{generationConfig};
    is($gc->{temperature}, 0.2, 'Google: temperature mapped');
    is($gc->{topP}, 0.9, 'Google: top_p -> topP');
    is($gc->{topK}, 40, 'Google: top_k -> topK');
    is($gc->{presencePenalty}, -0.3, 'Google: presence_penalty -> presencePenalty');
    ok(!exists $gc->{min_p} && !exists $gc->{minP}, 'Google: min_p not sent');
    ok(!exists $gc->{repetition_penalty}, 'Google: repetition_penalty not sent');

    # Anthropic: legacy version via proxy accepts temperature/top_p/top_k
    my $anthropic = CLIO::Providers::Anthropic->new(
        api_key  => 'test-key',
        model    => 'claude-sonnet-4-20250514',
        api_base => 'https://proxy.example.com/v1/messages',
    );
    my $areq = $anthropic->build_request(
        [{ role => 'user', content => 'hi' }],
        undef,
        {
            model        => 'claude-sonnet-4-20250514',
            max_tokens   => 1024,
            temperature  => 0.3,
            top_p        => 0.9,
            top_k        => 40,
            min_p        => 0.05,
            presence_penalty => 0.5,
        },
    );
    my $abody = CLIO::Util::JSON::decode_json($areq->{body});
    is($abody->{temperature}, 0.3, 'Anthropic: temperature mapped');
    is($abody->{top_p}, 0.9, 'Anthropic: top_p mapped');
    is($abody->{top_k}, 40, 'Anthropic: top_k mapped');
    ok(!exists $abody->{min_p}, 'Anthropic: min_p not sent');
    ok(!exists $abody->{presence_penalty}, 'Anthropic: presence_penalty not sent');
}

done_testing();
