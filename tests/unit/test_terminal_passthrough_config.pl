#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: /config terminal_passthrough and terminal_autodetect actually
# change how the terminal tool runs a command.
#
# Both keys were settable and documented with no reader anywhere in the
# tree, so /config set terminal_passthrough on reported success and did
# nothing. This asserts the routing decision and the detector that feeds
# it.

use strict;
use warnings;
use utf8;

use File::Basename qw(dirname);
use Cwd qw(abs_path);
use Test::More;

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

BEGIN { $ENV{CLIO_NO_CONFIG_LOAD} = 1; }

use CLIO::Tools::TerminalOperations;

# Minimal config double: returns whatever the test puts in %cfg.
{
    package TestConfig;
    sub new { my ($class, %cfg) = @_; bless { %cfg }, $class }
    sub get { my ($self, $key) = @_; return $self->{$key} }
    sub set { my ($self, $key, $value) = @_; $self->{$key} = $value; 1 }
}

sub make_tool {
    my $tool = CLIO::Tools::TerminalOperations->new();

    no warnings 'redefine';
    *CLIO::Tools::TerminalOperations::_execute_captured = sub {
        my ($self, $command) = @_;
        return $self->success_result("captured:$command", exit_code => 0);
    };
    *CLIO::Tools::TerminalOperations::_execute_passthrough = sub {
        my ($self, $command) = @_;
        return $self->success_result("passthrough:$command", exit_code => 0);
    };

    return $tool;
}

sub run_mode {
    my ($cfg, $command) = @_;
    my $tool = make_tool();
    my $context = { config => $cfg };
    my $result = $tool->execute(
        { operation => 'exec', command => $command // 'true', timeout => 5 },
        $context,
    );
    my $output = $result->{output} // $result->{content} // '';
    return $output =~ /^passthrough:/ ? 'passthrough'
         : $output =~ /^captured:/    ? 'captured'
         : "unknown($output)";
}

is(run_mode(TestConfig->new(), 'true'), 'captured',
    'no config flags: captured mode');

is(run_mode(TestConfig->new(terminal_passthrough => 1), 'true'), 'passthrough',
    'terminal_passthrough=1 forces passthrough');

is(run_mode(TestConfig->new(terminal_autodetect => 1, terminal_passthrough => 0), 'true'),
    'captured', 'autodetect leaves an ordinary command captured');

# The detector itself. Non-TTY test runs are a real condition: autodetect
# must never promote a command when there is no terminal to hand over.
note('interactive detector');

my %expect = (
    'vim foo.txt'          => 1,
    'sudo vim /etc/hosts'  => 1,
    'FOO=1 less README.md' => 1,
    '/usr/bin/nvim x'      => 1,
    'man ls'               => 1,
    'htop'                 => 1,
    'tmux attach'          => 1,
    'git commit -m x'      => 0,
    'ssh host uptime'      => 0,
    'mysql -e "select 1"'  => 0,
    'ls -la'               => 0,
    'vimdiff a b'          => 0,
);

for my $command (sort keys %expect) {
    my $got = CLIO::Tools::TerminalOperations::_is_interactive_command($command);
    is($got, $expect{$command}, "detector: '$command' => $expect{$command}");
}

ok(!CLIO::Tools::TerminalOperations::_is_interactive_command(undef),
    'detector: undef is not interactive');

done_testing();
