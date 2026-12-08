#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# test_sandbox_tool_surface.pl - the advertised surface matches the sandbox
#
# Verifies:
#  1. without sandbox, network and code-intelligence tools are registered
#  2. with --sandbox they are not registered at all
#  3. write tools stay registered under --sandbox (the gates are per call)
#  4. --sandbox-os-confined does not re-add the always-blocked tools
#  5. the system prompt states the boundary for the model
#  6. the prompt does not claim shell access when the sandbox refuses it

use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use File::Basename qw(dirname);
use Cwd ();

BEGIN {
    my $repo_root = dirname(dirname(dirname(Cwd::abs_path(__FILE__))));
    unshift @INC, "$repo_root/lib";
}

require CLIO::Core::Config;
require CLIO::Core::WorkflowOrchestrator;
require CLIO::Core::PromptBuilder;

my @always_blocked = qw(web_operations remote_execution agent_operations code_intelligence);
my @sandbox_kept   = qw(file_operations version_control terminal_operations
                        apply_patch memory_operations todo_operations interact);

sub build_orchestrator {
    my (%config) = @_;
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    my $cfg = CLIO::Core::Config->new(config_dir => $dir);
    $cfg->set($_, $config{$_}, 0) for keys %config;
    return CLIO::Core::WorkflowOrchestrator->new(config => $cfg, debug => 0);
}

# Baseline: a normal session registers the network and code tools.
my $plain = build_orchestrator();
my $plain_registry = $plain->{tool_registry};
for my $tool (@always_blocked) {
    ok(defined $plain_registry->get_tool($tool), "no sandbox: $tool is registered");
}

# Sandbox: the tools that can only refuse are not registered.
my $sandboxed = build_orchestrator(sandbox => 1);
my $sandbox_registry = $sandboxed->{tool_registry};
for my $tool (@always_blocked) {
    ok(!defined $sandbox_registry->get_tool($tool), "sandbox: $tool is not registered");
}
for my $tool (@sandbox_kept) {
    ok(defined $sandbox_registry->get_tool($tool), "sandbox: $tool stays registered");
}

# The OS-confined flag lifts terminal/apply_patch execution but not the tools
# the OS layer does not narrow.
my $confined = build_orchestrator(sandbox => 1, sandbox_os_confined => 1);
my $confined_registry = $confined->{tool_registry};
for my $tool (@always_blocked) {
    ok(!defined $confined_registry->get_tool($tool), "os-confined: $tool is not registered");
}
for my $tool (qw(terminal_operations apply_patch)) {
    ok(defined $confined_registry->get_tool($tool), "os-confined: $tool stays registered");
}

# Prompt sections.
my $prompt_plain = CLIO::Core::PromptBuilder->new(
    tool_registry => $plain_registry,
);
is($prompt_plain->generate_sandbox_section(), '', 'no sandbox: no sandbox section');

my $prompt_sandboxed = CLIO::Core::PromptBuilder->new(
    tool_registry => $sandbox_registry,
    sandbox       => 1,
);
my $section = $prompt_sandboxed->generate_sandbox_section();
like($section, qr/## Sandbox/, 'sandbox section is present');
like($section, qr/project directory/, 'section names the boundary');
like($section, qr/unavailable/, 'section says shell access is unavailable');
unlike($section, qr/`terminal_operations` and `apply_patch` are available/,
       'section does not claim shell access without the OS flag');

my $prompt_confined = CLIO::Core::PromptBuilder->new(
    tool_registry => $confined_registry,
    sandbox       => 1,
    sandbox_os_confined => 1,
);
my $confined_section = $prompt_confined->generate_sandbox_section();
like($confined_section, qr/`terminal_operations` and `apply_patch` are available/,
     'confined section states that write tools are available');

done_testing();
