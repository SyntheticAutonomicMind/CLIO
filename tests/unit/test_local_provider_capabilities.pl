#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Regression tests for the custom-provider and local-model capability path.
#
# The defects covered here:
#
#   1. A llama.cpp-compatible server that reports its context window as
#      context_length / max_model_len at the top level of /v1/models
#      (gufo and other server implementations) was ignored because the
#      fetcher read only meta.n_ctx. The window came back undef, the
#      session fell back to DEFAULT_LOCAL_CONTEXT_WINDOW (64K) and
#      trimmed the conversation regardless of what the server could hold.
#   2. supports_reasoning read 0 for a server that reports
#      reasoning.thinks => true, and supports_vision ignored
#      architecture.input_modalities.
#   3. A provider that declares requires_auth => 'none' listed zero models
#      unless a key was stored, so every keyless local provider (and every
#      keyless custom alias of one) was missing from /api models.
#   4. requires_auth was looked up with get_provider(), which knows only
#      built-in names. An alias therefore reported no auth requirement and
#      a keyless alias failed with "Missing API key".
#   5. /api models dropped positional arguments, so "/api models openrouter"
#      printed every provider.
#   6. The listing header and footer counted the raw list rather than the
#      rows rendered, disagreeing with the screen whenever embedding or
#      router entries were filtered out.

use strict;
use warnings;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../../lib";
use File::Temp qw(tempdir);

BEGIN {
    no warnings 'redefine';
    eval { require CLIO::Compat::Terminal; };
    *CLIO::Compat::Terminal::GetTerminalSize = sub { return (100, 40); };
    *CLIO::Compat::Terminal::ReadMode     = sub { };
    *CLIO::Compat::Terminal::ReadKey      = sub { undef };
}

$ENV{CLIO_TEST} = 1;

use CLIO::Compat::HTTP;
use CLIO::Core::Config;
use CLIO::Core::ModelCapabilitiesManager;
use CLIO::Providers;
use CLIO::UI::Commands::API::Models;

# ---------------------------------------------------------------------------
# Mock HTTP: one /v1/models document whose shape is the top-level
# context_length form (context_length, architecture.input_modalities,
# reasoning block) and which answers 404 for /props.
# ---------------------------------------------------------------------------
my %mock_docs = (
    'http://mock-server:8000/v1/models' => {
        object => 'list',
        data   => [
            {
                id               => 'local/loaded-model',
                object           => 'model',
                context_length   => 1048576,
                max_model_len    => 1048576,
                vision           => 0,
                input_modalities => ['text'],
                reasoning        => {
                    thinks  => 1,
                    efforts => ['low', 'high'],
                    default => 'high',
                },
            },
        ],
    },
);

{
    no warnings 'redefine';
    *CLIO::Compat::HTTP::new = sub {
        my ($class, %opts) = @_;
        return bless { timeout => $opts{timeout} }, $class;
    };
    *CLIO::Compat::HTTP::get = sub {
        my ($self, $url, %opts) = @_;
        if (my $doc = $mock_docs{$url}) {
            return bless {
                success => 1,
                status  => 200,
                reason  => 'OK',
                content => encode_doc($doc),
                headers => {},
            }, 'CLIO::Compat::HTTP::Response';
        }
        # Everything else (notably /props on this server shape) 404s.
        return bless {
            success => 0,
            status  => 404,
            reason  => 'Not Found',
            content => '{"error":{"message":"not found"}}',
            headers => {},
        }, 'CLIO::Compat::HTTP::Response';
    };
}

sub encode_doc {
    my ($data) = @_;
    require CLIO::Util::JSON;
    return CLIO::Util::JSON::encode_json($data);
}
# The reason/thinks values above are Perl integers; JSON wants real booleans
# for the server's own flags but plain integers are accepted by this parser.

# ---------------------------------------------------------------------------
# A tempdir config for alias tests - never the real ~/.clio.
# CLIO_CONFIG_DIR makes Config->new() (which the Providers accessors use when
# no config is passed) resolve to the same tempdir, so an alias registered
# here is visible to them.
# ---------------------------------------------------------------------------
my $config_dir = tempdir(CLEANUP => 1);
$ENV{CLIO_CONFIG_DIR} = $config_dir;
my $config = CLIO::Core::Config->new(config_dir => $config_dir);

# ===========================================================================
# 1. Capability parsing from the context_length shape
# ===========================================================================
subtest 'top-level context_length is read for local models' => sub {
    my $mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => 0);
    my $caps = $mcm->get_capabilities(
        'llama.cpp',
        'local/loaded-model',
        'http://mock-server:8000/v1/chat/completions',
    );

    ok($caps, 'capabilities returned');
    is($caps->{context_window}, 1048576,
        'context_window comes from top-level context_length, not from meta.n_ctx');
    is($caps->{max_prompt_tokens}, 1048576, 'max_prompt_tokens follows the window');
    is($caps->{supports_reasoning}, 1,
        'supports_reasoning is 1 when the server reports reasoning.thinks');
    is($caps->{supports_vision}, 0,
        'supports_vision follows input_modalities (text only)');
};

subtest 'max_model_len is accepted as a context window field' => sub {
    my $mcm = CLIO::Core::ModelCapabilitiesManager->new(debug => 0);
    $mcm->{http} = undef;    # force a fresh fetch

    # Replace the document for this subtest only.
    local $mock_docs{'http://maxlen-server:8000/v1/models'} = {
        object => 'list',
        data   => [
            {
                id             => 'only-maxlen',
                max_model_len  => 524288,
                input_modalities => ['text'],
            },
        ],
    };
    my $caps = $mcm->get_capabilities(
        'llama.cpp',
        'only-maxlen',
        'http://maxlen-server:8000/v1/chat/completions',
    );
    ok($caps, 'capabilities returned');
    is($caps->{context_window}, 524288, 'context_window from max_model_len');
    is($caps->{supports_reasoning}, 0,
        'no reasoning block leaves supports_reasoning at the safe default');
};

# ===========================================================================
# 2. requires_auth resolves custom aliases
# ===========================================================================
$config->add_custom_provider('deskbox', 'llama.cpp', undef, 'http://mock-server:8000/v1/chat/completions');

subtest 'alias resolves to its base provider flags' => sub {
    my $p = CLIO::Providers::get_provider_resolved('deskbox', $config);
    ok($p, 'get_provider_resolved finds the base definition for an alias');
    is($p->{requires_auth}, 'none',
        'a keyless alias of a local provider reports requires_auth=none');
    is($p->{capability_fetcher}, 'llama_cpp', 'capability_fetcher inherited from the base');
    ok(CLIO::Providers::exposes_props('deskbox', $config), 'exposes_props resolves the alias');
    is(CLIO::Providers::capability_fetcher('deskbox', $config), 'llama_cpp',
        'capability_fetcher accessor resolves the alias');

    is(CLIO::Providers::get_provider_resolved('no_such_provider', $config), undef,
        'unknown provider still returns undef');
};

# ===========================================================================
# 3. Keyless local provider lists models
# ===========================================================================
{
    package FakeChat;
    sub new { return bless { lines => [] }, shift }
    sub writeline              { my ($s, $t) = @_; push @{$s->{lines}}, (defined $t ? $t : ''); 1 }
    sub colorize               { return $_[1] // '' }
    sub display_system_message { my ($s, $t) = @_; push @{$s->{lines}}, "SYS:$t"; 1 }
    sub display_error_message  { my ($s, $t) = @_; push @{$s->{lines}}, "ERR:$t"; 1 }
    sub display_success_message{ 1 }
    sub refresh_terminal_size  { 1 }
}
{
    package FakeChat::Pager;
    sub new { bless {}, shift }
    sub reset { }
    sub enable { }
    sub disable { }
}

my $chat = FakeChat->new();
$chat->{terminal_width} = 100;
$chat->{pager} = FakeChat::Pager->new();

my $models_cmd = CLIO::UI::Commands::API::Models->new(
    chat     => $chat,
    config   => $config,
    cfg      => undef,
    debug    => 0,
);

subtest 'keyless local provider is listed' => sub {
    my $provider_def = CLIO::Providers::get_provider('llama.cpp');
    my $models = $models_cmd->_fetch_provider_models('deskbox', $provider_def, undef, 0);
    ok($models && @$models, 'models are fetched despite no API key');
    is(scalar(@$models), 1, 'one model returned by the mock server');
    is($models->[0]{id}, 'local/loaded-model', 'model id as reported');
};

# ===========================================================================
# 4. /api models <provider> filters
# ===========================================================================
subtest '/api models filters to one provider' => sub {
    # Capture the header line the filter path produces for a known provider
    # with a documented lineup (no network needed).
    my @zipped = sort { $a cmp $b } CLIO::Providers::list_providers();

    # Drive the dispatcher: "/api models <provider>" must not fall through to
    # the unfiltered listing. Use a provider whose definition carries
    # documented_models (zai) so no HTTP is required.
    local $mock_docs{'http://mock-server:8000/v1/models'} = {
        object => 'list',
        data   => [ { id => 'local/loaded-model', context_length => 4096 } ],
    };
    @{$chat->{lines}} = ();

    my $only = CLIO::UI::Commands::API::Models->new(
        chat   => $chat, config => $config, cfg => undef, debug => 0,
    );
    $only->handle_models('deskbox');

    my @lines = @{$chat->{lines}};
    my @errs  = grep { /^ERR:/ } @lines;

    ok(!grep(/^ERR:/, @lines), 'no error for a valid provider filter');

    my $header = (grep { /AVAILABLE MODELS/ } @lines)[0] // '';
    like($header, qr/\(1 provider, 1 model\)/,
        'header counts one provider and one model');
    my $total = (grep { /^Total:/ } @lines)[0] // '';
    like($total, qr/Total: 1 model across 1 provider/,
        'footer counts the rendered rows');
    ok(!grep(/OpenRouter/ => @lines),
        'providers outside the filter are not listed');
};

subtest '/api models with an unknown provider is an error' => sub {
    @{$chat->{lines}} = ();
    my $c = CLIO::UI::Commands::API::Models->new(
        chat => $chat, config => $config, cfg => undef, debug => 0,
    );
    $c->handle_models('not_a_real_provider');
    ok(grep(/^ERR:Unknown provider: not_a_real_provider/ => @{$chat->{lines}}),
        'unknown provider filter reports an error');
    ok(!grep(/AVAILABLE MODELS/ => @{$chat->{lines}}),
        'no listing is printed for an unknown provider');
};

# ===========================================================================
# 5. Counter agrees with rendered rows (no pre-filter counting)
# ===========================================================================
subtest 'rendered row count matches the reported total' => sub {
    local $mock_docs{'http://mock-server:8000/v1/models'} = {
        object => 'list',
        data   => [
            { id => 'chat-model',       context_length => 4096 },
            { id => 'embed-model',      context_length => 4096 },  # filtered out
            { id => 'vendor/routers/x', context_length => 4096 },  # filtered out
        ],
    };
    @{$chat->{lines}} = ();
    my $c = CLIO::UI::Commands::API::Models->new(
        chat => $chat, config => $config, cfg => undef, debug => 0,
    );
    $c->handle_models('deskbox');
    my @lines = @{$chat->{lines}};
    my ($header) = grep { /AVAILABLE MODELS/ } @lines;
    my ($total)  = grep { /^Total:/ } @lines;

    like($header, qr/1 model\)/, 'header counts only the rendered rows');
    like($total,  qr/Total: 1 model across 1 provider/, 'footer matches');
};

done_testing();