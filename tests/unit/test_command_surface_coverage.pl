#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Guard against slash-command surface drift.
#
# The failure mode this catches: a setting becomes settable, or a
# subcommand ships, and one of the three places that describe it (/help
# text, no-arg listing, tab completion) is never updated. Users then read
# a help screen that omits working settings, or tab-complete into an
# error. Each assertion below reads the authoritative table and checks
# the rendered surfaces against it.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;

use CLIO::Core::APISettings;
use CLIO::Core::TabCompletion;
use CLIO::UI::Commands::API;
use CLIO::UI::Commands::API::Config;
use CLIO::UI::Commands::Config;
use CLIO::UI::Commands::Memory;

# ---------------------------------------------------------------------------
# Minimal terminal stub. The help renderers only ever call these methods,
# so a hash-based recorder is enough to capture what a user would see.
# ---------------------------------------------------------------------------
package StubPager;
sub enable  { 1 }
sub disable { 1 }

package StubChat;
sub new { bless { lines => [], pager => bless({}, 'StubPager') }, shift }
sub colorize          { return $_[1] }
sub writeline         { my ($s, $t) = @_; push @{$s->{lines}}, defined $t ? $t : ''; 1 }
sub display_command_header { my ($s, $t) = @_; push @{$s->{lines}}, $t // ''; 1 }
sub display_section_header { my ($s, $t) = @_; push @{$s->{lines}}, $t // ''; 1 }
sub display_command_row    { my ($s, $c, $d) = @_; push @{$s->{lines}}, "$c $d"; 1 }
sub display_key_value      { my ($s, $k, $v) = @_; push @{$s->{lines}}, "$k: $v"; 1 }
sub display_list_item      { my ($s, $t) = @_; push @{$s->{lines}}, $t // ''; 1 }
sub display_tip            { my ($s, $t) = @_; push @{$s->{lines}}, $t // ''; 1 }
sub display_error_message   { my ($s, $t) = @_; push @{$s->{lines}}, "ERROR: $t"; 1 }
sub display_system_message  { my ($s, $t) = @_; push @{$s->{lines}}, "SYSTEM: $t"; 1 }
sub display_warning_message { my ($s, $t) = @_; push @{$s->{lines}}, "WARN: $t"; 1 }
sub display_info_message    { my ($s, $t) = @_; push @{$s->{lines}}, "INFO: $t"; 1 }
sub text { join "\n", @{$_[0]{lines}} }

package main;

my @settings = CLIO::Core::APISettings::all();
my @names    = CLIO::Core::APISettings::names();

# ---------------------------------------------------------------------------
# The settings table itself
# ---------------------------------------------------------------------------
subtest 'APISettings table is well formed' => sub {
    ok(@settings > 0, 'table is not empty');

    my %seen;
    for my $spec (@settings) {
        my $name = $spec->{name} // '<undef>';
        isnt($name, '<undef>', "$name: has a name");
        ok($name =~ /^[a-z0-9_]+$/, "$name: name is a lowercase identifier");
        ok(!$seen{$name}++, "$name: name is unique");
        ok(length $spec->{usage}, "$name: declares a usage string");
        ok(length $spec->{desc},  "$name: declares a description");
        ok(length $spec->{group}, "$name: declares a group");
        ok(!exists $spec->{session} || ref $spec->{session} eq '',
            "$name: session flag is a plain scalar");
        if (exists $spec->{values}) {
            is(ref $spec->{values}, 'ARRAY', "$name: values is an array");
            ok(@{ $spec->{values} } > 0, "$name: values is non-empty");
        }
    }

    for my $alias (CLIO::Core::APISettings::aliases()) {
        ok(!$seen{ $alias->{alias} }++, "alias $alias->{alias} does not shadow a setting name");
        ok(CLIO::Core::APISettings::lookup($alias->{alias}),
            "alias $alias->{alias} resolves");
    }
};

# ---------------------------------------------------------------------------
# /api help advertises every settable name
# ---------------------------------------------------------------------------
subtest '/api help lists every settable name' => sub {
    my $chat = StubChat->new();
    my $api  = bless { chat => $chat,
                       config => {}, session => undef, ai_agent => undef },
                     'CLIO::UI::Commands::API';
    $api->_display_api_help();
    my $text = $chat->text();

    for my $name (@names) {
        like($text, qr{/api set \Q$name\E\b}, "/api help documents '$name'");
    }

    # Every documented sample command in this section must be a real name.
    while ($text =~ m{/api set ([a-z0-9_]+)}g) {
        ok(CLIO::Core::APISettings::lookup($1), "documented setting '$1' exists in the table");
    }
};

# ---------------------------------------------------------------------------
# /api set with no arguments lists every settable name
# ---------------------------------------------------------------------------
subtest '/api set with no arguments lists every settable name' => sub {
    my $chat = StubChat->new();
    my $cfg  = bless { chat => $chat, config => {}, session => undef },
                     'CLIO::UI::Commands::API::Config';
    $cfg->_display_settable_settings();
    my $text = $chat->text();

    for my $name (@names) {
        like($text, qr/^\s+\Q$name\E\s/m, "/api set lists '$name'");
    }
};

# ---------------------------------------------------------------------------
# Enum values advertised by /api set are the ones validation accepts
# ---------------------------------------------------------------------------
subtest 'enum usage text matches declared values' => sub {
    for my $spec (@settings) {
        next unless $spec->{values};
        my $joined = join('|', @{ $spec->{values} });
        is($spec->{usage}, $joined, "$spec->{name}: usage lists exactly the accepted values");
    }
};

# ---------------------------------------------------------------------------
# Every table name reaches a handler in handle_set
# ---------------------------------------------------------------------------
subtest 'APISettings names are handled by handle_set' => sub {
    my $source = do {
        open my $fh, '<:encoding(UTF-8)', "$RealBin/../../lib/CLIO/UI/Commands/API/Config.pm"
            or die "cannot read API/Config.pm: $!";
        local $/;
        <$fh>;
    };

    my ($body) = $source =~ /(sub handle_set \{.*?\n\}\n)/s;
    ok($body, 'extracted handle_set');

    my %handled;
    while ($body =~ /\$setting eq '([a-z0-9_]+)'/g) {
        $handled{$1} = 1;
    }
    while ($body =~ m{\$setting\s*=~\s*/\^\(([a-z0-9_|]+)\)\$/}g) {
        $handled{$_} = 1 for split /\|/, $1;
    }

    for my $name (@names) {
        ok($handled{$name}, "handle_set has a branch for '$name'");
    }

    # The reverse direction: a branch with no table entry is a setting
    # nobody can discover or validate.
    for my $handled (sort keys %handled) {
        next if $handled eq 'serpapi';    # documented alias of serpapi_key
        ok(CLIO::Core::APISettings::lookup($handled),
            "dispatcher branch '$handled' is in APISettings");
    }
};

# ---------------------------------------------------------------------------
# /config set: help, no-arg listing and validation all read one table
# ---------------------------------------------------------------------------
subtest '/config set surface is table-driven' => sub {
    require CLIO::UI::Commands::Config;

    my $chat = StubChat->new();
    my $cmd  = bless { chat => $chat, config => {} }, 'CLIO::UI::Commands::Config';

    my $specs = $cmd->_config_key_specs();
    my @keys  = sort keys %$specs;
    ok(@keys > 0, 'config specs table is not empty');

    my %groups;
    for my $key (@keys) {
        my $spec = $specs->{$key};
        ok(length $spec->{label}, "$key: has a label");
        ok(length $spec->{desc},  "$key: has a description");
        ok(length $spec->{type},  "$key: declares a type");
        $groups{ $spec->{group} // '' } = 1;
        if ($spec->{type} eq 'enum') {
            is(ref $spec->{values}, 'ARRAY', "$key: enum declares values");
            ok(@{ $spec->{values} } > 0, "$key: enum values are non-empty");
        }
    }

    # A group name the renderer does not know is a key that never prints.
    my %rendered = map { $_ => 1 } qw(ui runtime security network tools sessions);
    for my $group (sort keys %groups) {
        ok($rendered{$group}, "group '$group' is rendered by /config help");
    }

    $chat->{lines} = [];
    $cmd->_display_config_help();
    my $help = $chat->text();
    for my $key (@keys) {
        like($help, qr/^\s*\Q$key\E:/m, "/config help lists '$key'");
    }

    # Every example in /config help must name a real key.
    while ($help =~ m{/config set ([a-z0-9_]+) }g) {
        next if $1 eq 'value';    # the "<key> <value>" row
        ok(exists $specs->{$1} || $1 eq 'workdir', "example key '$1' exists");
    }
};

# ---------------------------------------------------------------------------
# Tab completion tracks the tables
# ---------------------------------------------------------------------------
subtest 'tab completion tracks the setting tables' => sub {
    my $tc = CLIO::Core::TabCompletion->new();

    my @api = $tc->complete('/api set ', '/api set ', 0);
    my %api_got = map { my $c = $_; $c =~ s{^/api set }{}; $c => 1 } @api;
    for my $name (@names) {
        ok($api_got{$name}, "tab completes /api set $name");
    }

    my @subs = $tc->complete('/api ', '/api ', 0);
    my %subs = map { my $c = $_; $c =~ s{^/api }{}; $c => 1 } @subs;
    for my $sub (qw(show set models model providers provider route remove alias login logout quota)) {
        ok($subs{$sub}, "tab completes /api $sub");
    }

    my @cfg = $tc->complete('/config set ', '/config set ', 0);
    my %cfg_got = map { my $c = $_; $c =~ s{^/config set }{}; $c => 1 } @cfg;
    require CLIO::UI::Commands::Config;
    for my $key (CLIO::UI::Commands::Config->settable_keys()) {
        ok($cfg_got{$key}, "tab completes /config set $key");
    }

    # Closed value sets complete instead of falling through to paths.
    my @vals = $tc->complete('/api set thinking ', '/api set thinking ', 0);
    is_deeply(\@vals, [ '/api set thinking on', '/api set thinking off' ],
        '/api set thinking completes its declared values');
};

# ---------------------------------------------------------------------------
# /memory help matches the dispatcher
# ---------------------------------------------------------------------------
subtest '/memory help matches its dispatch table' => sub {
    my $source = do {
        open my $fh, '<:encoding(UTF-8)', "$RealBin/../../lib/CLIO/UI/Commands/Memory.pm"
            or die "cannot read Memory.pm: $!";
        local $/;
        <$fh>;
    };

    my ($dispatch) = $source =~ /(sub handle_memory_command \{.*?\n\}\n)/s;
    ok($dispatch, 'extracted handle_memory_command');

    my @dispatched;
    while ($dispatch =~ /\$subcmd eq '([a-z]+)'/g) {
        push @dispatched, $1;
    }
    my %dispatched = map { $_ => 1 } @dispatched;

    my ($usage) = $source =~ /(sub _print_usage \{.*?\n\}\n)/s;
    ok($usage, 'extracted _print_usage');

    my %documented;
    while ($usage =~ m{/memory ([a-z]+)}g) {
        $documented{$1} = 1;
    }
    # "/memory [list|ls] [type]" spells its alternatives in brackets.
    while ($usage =~ m{/memory \[([a-z|]+)\] }g) {
        $documented{$_} = 1 for split /\|/, $1;
    }

    for my $cmd (sort keys %dispatched) {
        next if $cmd eq 'help' || $cmd eq 'ls';    # aliases, not rows
        ok($documented{$cmd}, "/memory help documents '$cmd'");
    }
    for my $cmd (sort keys %documented) {
        ok($dispatched{$cmd}, "/memory '$cmd' is dispatched");
    }
};

done_testing();
