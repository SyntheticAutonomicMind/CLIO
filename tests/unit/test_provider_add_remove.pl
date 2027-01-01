#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Regression tests for custom provider add/remove, driven through the
# /api handler object (not the interactive editor).
#
# Defects covered:
#
#   1. _provider_add stored a bare-host base URL verbatim. /api set base
#      normalizes local-inference URLs to .../v1/chat/completions; the add
#      path did not, so an alias registered as "http://localhost:8000"
#      produced a 404 from the server on every request.
#   2. A value that looks like host:port was accepted as an API key (it is
#      not a URL by the scheme test, so it fell into the key slot) and got
#      stored in api_keys.
#   3. _provider_remove checked whether the removed provider was current
#      AFTER remove_custom_provider had already cleared the provider
#      setting, so the branch never ran and the reset message never
#      printed.
#   4. The help text advertised four different syntax lines for the command.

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

use CLIO::Core::Config;
use CLIO::UI::Commands::API::Config;
use CLIO::UI::Commands::API;

#--------------------------------------------------------------------------
# Fakes: capture output, no-op colour.
#--------------------------------------------------------------------------
{
    package FakeChat;
    sub new { return bless { lines => [] }, shift }
    sub writeline              { my ($s, $t) = @_; push @{$s->{lines}}, (defined $t ? $t : ''); 1 }
    sub colorize               { return $_[1] // '' }
    sub display_command_header { my ($s, $t) = @_; push @{$s->{lines}}, "HDR:$t"; 1 }
    sub display_section_header { my ($s, $t) = @_; push @{$s->{lines}}, "SEC:$t"; 1 }
    sub display_system_message { my ($s, $t) = @_; push @{$s->{lines}}, "SYS:$t"; 1 }
    sub display_error_message  { my ($s, $t) = @_; push @{$s->{lines}}, "ERR:$t"; 1 }
    sub display_success_message{ my ($s, $t) = @_; push @{$s->{lines}}, "OK:$t"; 1 }
    sub display_key_value      { my ($s, $k, $v) = @_; push @{$s->{lines}}, "$k=$v"; 1 }
    sub display_info_message   { my ($s, $t) = @_; push @{$s->{lines}}, "INFO:$t"; 1 }
    sub display_warning_message{ my ($s, $t) = @_; push @{$s->{lines}}, "WARN:$t"; 1 }
    sub refresh_terminal_size  { 1 }
}

my $config_dir = tempdir(CLEANUP => 1);
$ENV{CLIO_CONFIG_DIR} = $config_dir;

sub fresh_config {
    return CLIO::Core::Config->new(config_dir => tempdir(CLEANUP => 1));
}

sub fresh_cmd {
    my ($config) = @_;
    my $chat = FakeChat->new();
    my $cmd  = CLIO::UI::Commands::API::Config->new(
        chat    => $chat,
        config  => $config,
        session => undef,
        debug   => 0,
    );
    return ($cmd, $chat);
}

# ===========================================================================
# 1. provider add normalizes a local-inference base URL
# ===========================================================================
subtest 'add normalizes a bare host for a local-inference base provider' => sub {
    my $config = fresh_config();
    my ($cmd, $chat) = fresh_cmd($config);

    $cmd->handle_provider('add', 'deskbox', 'llama.cpp', 'http://localhost:8000');

    is($config->get_provider_base('deskbox'),
        'http://localhost:8000/v1/chat/completions',
        'bare host got the /v1/chat/completions path appended');
    ok(grep({ /^OK:.*Added custom provider 'deskbox'/ } @{$chat->{lines}}),
        'provider added');
};

subtest 'add leaves an explicit chat-completions URL alone' => sub {
    my $config = fresh_config();
    my ($cmd, $chat) = fresh_cmd($config);

    $cmd->handle_provider('add', 'deskbox2', 'llama.cpp',
        'http://localhost:8000/v1/chat/completions');

    is($config->get_provider_base('deskbox2'),
        'http://localhost:8000/v1/chat/completions',
        'already-normalized URL is unchanged');
};

subtest 'add does not normalize a cloud provider base URL' => sub {
    my $config = fresh_config();
    my ($cmd, $chat) = fresh_cmd($config);

    $cmd->handle_provider('add', 'anthropic_proxy', 'anthropic',
        'https://proxy.example.com/anthropic/v1/messages');

    is($config->get_provider_base('anthropic_proxy'),
        'https://proxy.example.com/anthropic/v1/messages',
        'non-local provider URL left as typed');
};

# ===========================================================================
# 2. host:port in the key slot is rejected
# ===========================================================================
subtest 'a host:port is not stored as an API key' => sub {
    my $config = fresh_config();
    my ($cmd, $chat) = fresh_cmd($config);

    $cmd->handle_provider('add', 'badsyntax', 'llama.cpp', 'localhost:8000');

    is($config->get_provider_key('badsyntax'), undef,
        'no key stored for a host:port value');
    ok(grep({ /^ERR:/ } @{$chat->{lines}}),
        'an error was shown');
    ok($config->is_custom_provider('badsyntax') ? 0 : 1,
        'the provider was not registered');
};

# ===========================================================================
# 3. removing the active provider reports it
# ===========================================================================
subtest 'removing the active custom provider reports the reset' => sub {
    my $config = fresh_config();
    my ($cmd, $chat) = fresh_cmd($config);

    $cmd->handle_provider('add', 'activebox', 'llama.cpp',
        'http://localhost:8000/v1/chat/completions');
    $config->set_provider('activebox');
    is($config->get('provider'), 'activebox', 'provider is now the alias');

    @{$chat->{lines}} = ();
    $cmd->handle_provider('remove', 'activebox');

    ok(grep({ /was the active provider/ } @{$chat->{lines}}),
        'user is told the alias was the active provider');
    ok(!$config->is_custom_provider('activebox'), 'alias is gone');
    is($config->get('provider'), undef,
        'provider setting is cleared (no silently-chosen replacement)');
};

subtest 'removing a non-active provider does not claim it was current' => sub {
    my $config = fresh_config();
    my ($cmd, $chat) = fresh_cmd($config);

    $cmd->handle_provider('add', 'inactivebox', 'llama.cpp', undef);
    @{$chat->{lines}} = ();
    $cmd->handle_provider('remove', 'inactivebox');

    ok(!grep({ /was the active provider/ } @{$chat->{lines}}),
        'no reset message for an inactive provider');
};

# ===========================================================================
# 4. One canonical usage line, shared by the help and the footer
# ===========================================================================
subtest 'provider add usage line is single-sourced' => sub {
    my $usage = $CLIO::UI::Commands::API::Config::PROVIDER_ADD_USAGE;
    ok(defined $usage && length $usage, 'usage constant is defined');
    like($usage, qr/<name>.*<base>/,
        'usage states the two required arguments');
    like($usage, qr/\[key\|url\]/,
        'usage shows the optional key and base URL as one positional arg');

    my $config = fresh_config();
    my ($cmd, $chat) = fresh_cmd($config);

    # Footer after listing custom providers
    $config->add_custom_provider('listedbox', 'llama.cpp', undef, undef);
    @{$chat->{lines}} = ();
    $cmd->handle_provider('list');
    ok(scalar(grep({ index($_, $usage) >= 0 } @{$chat->{lines}})),
        'the custom-provider listing footer prints the canonical usage');

    @{$chat->{lines}} = ();
    $cmd->handle_provider();
    ok(scalar(grep({ index($_, $usage) >= 0 } @{$chat->{lines}})),
        'the provider help prints the canonical usage');
};

# ===========================================================================
# 5. /api provider (detail view) resolves a custom alias
# ===========================================================================
subtest 'provider detail view resolves a custom alias' => sub {
    my $config = fresh_config();
    my ($cmd, $chat) = fresh_cmd($config);

    $cmd->handle_provider('add', 'detailbox', 'llama.cpp',
        'http://localhost:9000/v1/chat/completions');
    @{$chat->{lines}} = ();

    $cmd->display_providers('detailbox');

    ok(!grep({ /^ERR:Unknown provider/ } @{$chat->{lines}}),
        'no Unknown provider error for an alias');
    ok(grep({ /alias for llama\.cpp/ } @{$chat->{lines}}),
        'detail view labels the provider as an alias');
    # The alias's own base is shown, not the base provider's default.
    ok(grep({ /http:\/\/localhost:9000/ } @{$chat->{lines}}),
        'detail view shows the alias base URL');
};

done_testing();