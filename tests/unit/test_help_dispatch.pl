#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: "/<command> help" is answered by the same help routine as a bare
# "/<command>", for every command that declares one.
#
# Covers the two failure modes this guards against:
#
#   1. The registry dropped the "help" key when copying command
#      definitions, so no command could ever reach central help dispatch
#      even though it was declared.
#   2. A handler interpreted the word "help" as an action (or as data),
#      producing "Unknown command" or refusing because a subsystem was
#      unavailable. Help must not require MCP, plugins, or an AI agent.

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');

use File::Basename qw(dirname);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

BEGIN {
    no warnings 'redefine';
    eval { require CLIO::Compat::Terminal; };
    *CLIO::Compat::Terminal::GetTerminalSize = sub { return (80, 24); };
    *CLIO::Compat::Terminal::ReadMode     = sub { };
    *CLIO::Compat::Terminal::ReadKey      = sub { undef };
}

BEGIN { $ENV{CLIO_NO_CONFIG_LOAD} = 1; }

use Test::More;
use CLIO::UI::Chat;

my $chat = eval {
    CLIO::UI::Chat->new(
        debug    => 0,
        config   => undef,
        session  => undef,
        ai_agent => undef,
        no_color => 1,
    );
};
ok(defined $chat && !$@, 'Chat->new succeeds') or BAIL_OUT("no chat: $@");

my $handler = $chat->{command_handler};
ok($handler, 'CommandHandler exists') or BAIL_OUT('no handler');

# Collect everything the UI would print instead of polling the terminal.
my @output;
{
    no warnings 'redefine';
    *CLIO::UI::Chat::writeline = sub {
        my ($self, $text, %opts) = @_;
        push @output, defined $text ? "$text" : '';
        return;
    };
    *CLIO::UI::Chat::display_system_message = sub {
        my ($self, $text) = @_;
        push @output, "SYSTEM: $text";
        return;
    };
    *CLIO::UI::Chat::display_error_message = sub {
        my ($self, $text) = @_;
        push @output, "ERROR: $text";
        return;
    };
    *CLIO::UI::Chat::display_command_header = sub {
        my ($self, $text) = @_;
        push @output, "HEADER: $text";
        return;
    };
    *CLIO::UI::Chat::display_section_header = sub {
        my ($self, $text) = @_;
        push @output, "SECTION: $text";
        return;
    };
    *CLIO::UI::Chat::display_command_row = sub {
        my ($self, $cmd, $desc) = @_;
        push @output, "$cmd - $desc";
        return;
    };
    *CLIO::UI::Chat::display_key_value = sub {
        my ($self, $key, $value) = @_;
        push @output, "$key: $value";
        return;
    };
    *CLIO::UI::Chat::display_list_item = sub {
        my ($self, $text) = @_;
        push @output, "· $text";
        return;
    };
    *CLIO::UI::Chat::display_info_message = sub {
        my ($self, $text) = @_;
        push @output, "INFO: $text";
        return;
    };
    *CLIO::UI::Chat::colorize = sub {
        my ($self, $text) = @_;
        return $text // '';
    };
}

my $defs = $handler->command_defs;
ok(@$defs, 'command definitions available');

my @with_help = grep { $_->{help} } @$defs;
ok(@with_help > 0, 'at least one command declares help');

# 1. The registry must carry the help reference. Copying only handler,
#    hint, and returns silently dropped it.
for my $def (@$defs) {
    my @names = $def->{names} ? @{$def->{names}} : ($def->{name});
    for my $name (@names) {
        my $entry = $handler->{_registry}{$name};
        ok($entry, "registry entry for '$name'");
        is(!!$entry->{help}, !!$def->{help},
            "registry preserves help flag for '$name'");
    }
}

# 2. "/<cmd> help" must print help and never an unknown/usage error.
for my $def (@with_help) {
    my $name = $def->{names} ? $def->{names}[0] : $def->{name};
    next if $name eq 'exit';    # would leave the process
    # /help renders through the command list renderer rather than the
    # primitives captured above; its output is covered by test_chat_help.
    next if $name eq 'help';

    @output = ();
    my $ok = eval { $handler->handle_command("/$name help"); 1 };
    ok($ok, "/$name help runs without dying") or do {
        diag("died: $@");
        next;
    };

    my $text = join("\n", @output);
    ok(length $text, "/$name help produced output");
    unlike($text, qr/\bUnknown\b/i,
        "/$name help is not reported as an unknown command");
    unlike($text, qr/^\s*Usage:.*\<.*\>/mi,
        "/$name help does not print a bare usage error");
}

# 3. Help must win over a handler that would otherwise treat "help" as data.
{
    @output = ();
    $handler->handle_command('/file read help');
    my $text = join("\n", @output);
    unlike($text, qr/HEADER: FILE/,
        '/file read help reads a file named help, not the help text');
}

# 4. A bare command with no help reference keeps its normal behaviour.
{
    @output = ();
    my $ok = eval { $handler->handle_command('/billing help'); 1 };
    ok($ok, '/billing help runs');
    my $text = join("\n", @output);
    unlike($text, qr/^\s*Provider:/m,
        '/billing help explains the command instead of printing the report');
}

done_testing();
