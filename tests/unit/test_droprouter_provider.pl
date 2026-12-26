#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
#
# Test: DropRouter provider registration and /api models URL
# construction, chat-only listing and resolved token limits.
#
# DropRouter serves its OpenAI-compatible API under /v1/, so the
# generic $host/v1/models fallback in _fetch_provider_models already
# builds the right URL. No provider-specific case is needed in Models.pm.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;

BEGIN {
    no warnings 'redefine';
    eval { require CLIO::Compat::Terminal; };
    *CLIO::Compat::Terminal::GetTerminalSize = sub { return (80, 24); };
    *CLIO::Compat::Terminal::ReadMode     = sub { };
    *CLIO::Compat::Terminal::ReadKey      = sub { undef };
}

# Pre-load CLIO::Compat::HTTP so we can monkey-patch it before
# _fetch_provider_models uses it.
use CLIO::Compat::HTTP;

# Mock HTTP client: capture the URL and return a fake /v1/models response.
my $captured_url;
my $mock_response_body = '{"object":"list","data":['
    . '{"id":"deepseek-v4.1-flash","name":"DeepSeek V4.1 Flash","kind":"text","type":"chat","context_length":128000,"capabilities":{"tools":true,"max_output_tokens":128000,"default_max_output_tokens":32768}},'
    . '{"id":"small-output","kind":"text","type":"chat","context_length":128000,"capabilities":{"tools":true,"max_output_tokens":4096}},'
    . '{"id":"gpt-oss-120b","kind":"text","type":"chat","context_length":128000,"capabilities":{"tools":true,"max_output_tokens":117964,"default_max_output_tokens":32768}},'
    . '{"id":"an-image-model","type":"image"},'
    . '{"id":"an-image-model-by-kind","kind":"image"},'
    . '{"id":"a-video-model","type":"video"},'
    . '{"id":"an-embedding-model","kind":"embedding"}'
    . ']}';

{
    no warnings 'redefine';
    *CLIO::Compat::HTTP::new = sub {
        my ($class, %opts) = @_;
        return bless { timeout => $opts{timeout} }, $class;
    };
    *CLIO::Compat::HTTP::get = sub {
        my ($self, $url, %opts) = @_;
        $captured_url = $url;
        return bless {
            success         => 1,
            status          => 200,
            reason          => 'OK',
            content         => $mock_response_body,
            headers         => {},
        }, 'CLIO::Compat::HTTP::Response';
    };
}

# Keep Config away from the real ~/.clio.
$ENV{CLIO_TEST} = 1;

use CLIO::UI::Commands::API::Models;
use CLIO::Providers;

# --- Fake config that reports a DropRouter API key ---
package FakeConfig;
sub new { return bless { provider => 'droprouter', _key => 'test-key-123' }, $_[0]; }
sub get {
    my ($s, $k) = @_;
    return $s->{$k} if exists $s->{$k};
    return undef;
}
sub get_provider_key { return $_[0]->{_key}; }
sub get_provider_base { return undef; }
sub save { return 1; }

# --- Fake chat object (Base.pm only needs writeline + colorize) ---
package FakeChat;
sub new { return bless {}, $_[0]; }
sub writeline                { return 1; }
sub colorize                 { return $_[1] // ''; }
sub display_system_message   { return 1; }
sub display_error_message    { return 1; }
sub display_success_message  { return 1; }

package main;

# ============================================================================
# Registry entry
# ============================================================================
my $provider_def = CLIO::Providers::get_provider('droprouter');
ok($provider_def, 'droprouter provider is defined in Providers.pm');
is($provider_def->{name}, 'DropRouter', 'Display name is DropRouter');
is($provider_def->{api_base}, 'https://droprouter.com/v1/chat/completions',
   'droprouter api_base is /v1/chat/completions');
is($provider_def->{model}, 'deepseek-v4.1-flash', 'Default model is deepseek-v4.1-flash');
is($provider_def->{requires_auth}, 'apikey', 'droprouter uses API key auth');
ok($provider_def->{supports_tools}, 'droprouter supports tools');
ok($provider_def->{supports_streaming}, 'droprouter supports streaming');

my $endpoint = CLIO::Providers::build_endpoint_config('droprouter', 'test-key-123');
is($endpoint->{path_suffix}, '', 'Path suffix empty (full URL in api_base)');
is($endpoint->{auth_header}, 'Authorization', 'Auth header is Authorization');
is($endpoint->{auth_value}, 'Bearer test-key-123', 'Auth value is Bearer token');
ok($endpoint->{route_timeout}, 'route_timeout propagates to endpoint config');

# ============================================================================
# /api models URL
# ============================================================================
my $cfg = FakeConfig->new();
my $cmd = CLIO::UI::Commands::API::Models->new(
    config   => $cfg,
    session  => undef,
    ai_agent => undef,
    chat     => FakeChat->new(),
    debug    => 0,
);

$captured_url = undef;
my $models = $cmd->_fetch_provider_models('droprouter', $provider_def, 'test-key-123', 0);

is($captured_url, 'https://droprouter.com/v1/models',
   'droprouter models URL uses the generic /v1/models endpoint');
ok($models && @$models, 'droprouter models are returned (not empty)');
is_deeply([ map { $_->{id} } @$models ], ['deepseek-v4.1-flash', 'small-output', 'gpt-oss-120b'],
   'Only chat models are listed; image, video and embedding rows are left out');
is($models->[1]{_output_tokens}, 4096, 'Output limit is read from capabilities');
ok((grep { $_->{id} eq 'deepseek-v4.1-flash' } @$models), 'Default deepseek-v4.1-flash model is listed');

# The model list is public, so discovery works before a key is set.
$models = $cmd->_fetch_provider_models('droprouter', $provider_def, undef, 1);
is(scalar(@$models), 3, 'Public discovery works without a key');

# ============================================================================
# Resolved capabilities (what the prompt budget is computed from)
# ============================================================================
package PublicModelsHTTP;
sub get { return { success => 1, status => 200, content => $mock_response_body }; }

package main;

require CLIO::Core::ModelCapabilitiesManager;
require CLIO::Memory::TokenEstimator;
{
    no warnings qw(redefine once);
    local *CLIO::Core::ModelCapabilitiesManager::get_http = sub { bless {}, 'PublicModelsHTTP' };
    my $mcm = bless {}, 'CLIO::Core::ModelCapabilitiesManager';

    my $small = $mcm->_sanitize_token_limits(
        $mcm->_fetch_openai_compatible_capabilities('droprouter', 'small-output'));
    is($small->{context_window}, 128000, 'Context window comes from context_length');
    is($small->{max_output_tokens}, 4096, 'Falls back to capabilities.max_output_tokens when there is no default');

    # Real rows carry a ceiling and a lower working default. The default is
    # the output reserve, so the prompt keeps most of the window.
    for my $id ('deepseek-v4.1-flash', 'gpt-oss-120b') {
        my $caps = $mcm->_sanitize_token_limits(
            $mcm->_fetch_openai_compatible_capabilities('droprouter', $id));
        is($caps->{context_window}, 128000, "$id context window resolves");
        is($caps->{max_output_tokens}, 32768, "$id reserves default_max_output_tokens");
        my $budget = CLIO::Memory::TokenEstimator::compute_prompt_budget({
            max_context_window_tokens => $caps->{context_window},
            max_output_tokens         => $caps->{max_output_tokens},
        });
        cmp_ok($budget, '>', 50000, "$id keeps a usable prompt budget");
    }
}

done_testing();
