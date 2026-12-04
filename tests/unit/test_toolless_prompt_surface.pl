#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

use strict;
use warnings;
use utf8;
use lib './lib';
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;

use CLIO::Util::PathResolver;
use CLIO::Core::Config;
use CLIO::Core::WorkflowOrchestrator;
use CLIO::Tools::Registry;
use CLIO::Core::PromptBuilder;

# A session can be told to expose no callable tools at all (--enable none), and
# a persona prompt (--prompt <name>) is supposed to be the whole identity. In
# both cases the system prompt must not contain tool-calling instructions: the
# boilerplate opens by asserting the model has tools and closes with "If a tool
# is listed here, you can use it", so at zero tools it is simply false.

my $tmp = tempdir(CLEANUP => 1);
CLIO::Util::PathResolver::init(base_dir => $tmp);

# A persona prompt to swap the identity with.
my $custom_dir = File::Spec->catdir($tmp, 'system-prompts', 'custom');
mkdir File::Spec->catdir($tmp, 'system-prompts');
mkdir $custom_dir;
open my $fh, '>:encoding(UTF-8)', File::Spec->catfile($custom_dir, 'persona.md') or die $!;
print $fh "# Persona\n\nYou are Persona and nothing else.\n";
close $fh;

my $config = CLIO::Core::Config->new();
$config->set('auto_discover_skills', 0, 0);

sub orchestrator {
    my (%opts) = @_;
    return CLIO::Core::WorkflowOrchestrator->new(
        debug              => 0,
        config             => $config,
        skip_custom        => 1,
        skip_ltm           => 1,
        skip_system_skills => 1,
        %opts,
    );
}

sub registered {
    my ($o) = @_;
    return scalar @{ $o->{tool_registry}->get_all_tools() };
}

# ── The 'none' sentinel ─────────────────────────────────────────────────────

for my $sentinel ('none', 'NONE', 'None') {
    my $o = orchestrator(enable_tools => $sentinel);
    is(registered($o), 0, "--enable $sentinel registers no tools");
}

# An empty --enable is falsy in Perl. It must not be read as 'none': the
# documented meaning of an absent allowlist is "everything is enabled".
my $all = orchestrator();
ok(registered($all) > 1, 'no allowlist registers the full tool set');

# A real allowlist still works, and is not confused by the sentinel check.
my $one = orchestrator(enable_tools => 'interact');
is(registered($one), 1, '--enable interact registers exactly one tool');

# The sentinel also works when it arrives via persisted config rather than the
# CLI flag.
my $cfg2 = CLIO::Core::Config->new();
$cfg2->set('auto_discover_skills', 0, 0);
$cfg2->set('enabled_tools', 'none', 0);
is(registered(CLIO::Core::WorkflowOrchestrator->new(
        debug => 0, config => $cfg2, skip_custom => 1, skip_ltm => 1)),
    0, 'enabled_tools=none in config registers no tools');

# ── The tools section disappears at zero tools ──────────────────────────────

my $o_none = orchestrator(enable_tools => 'none');
my $section = $o_none->{prompt_builder}->generate_tools_section();
is($section, '', 'tools section is empty when nothing is callable');

# The full boilerplate these strings represent is what a tool-less model must
# never see.
my $o_full = orchestrator();
my $full_section = $o_full->{prompt_builder}->generate_tools_section();
ok(length($full_section) > 1000, 'a tool-enabled session still gets the tools section');
like($full_section, qr/function calling tools/, 'and it advertises the tool count');

for my $phrase (
    'function calling tools',
    'HOW TO CALL TOOLS',
    'Available Tools',
    'interact - Communication Tool',
    'Sub-Agents',
    'query vs pattern',
    'JSON FORMAT',
) {
    unlike($section, qr/\Q$phrase\E/, "tools section omits '$phrase'");
}

# ── Chat mode does not override the sentinel ────────────────────────────────

# --chat supplies a default allowlist. It must not clobber an explicit
# --enable none, which is the combination a persona session actually uses.
require CLIO::Core::SimpleAIAgent;
require CLIO::Core::APIManager;

# APIManager croaks without a base URL. Nothing here makes a request, so a
# placeholder is enough to construct the object SimpleAIAgent needs.
$config->set('api_base', 'http://127.0.0.1:1/v1', 0);
my $api = CLIO::Core::APIManager->new(config => $config, debug => 0);

sub chat_agent {
    my (%opts) = @_;
    return CLIO::Core::SimpleAIAgent->new(
        debug              => 0,
        api                => $api,
        chat_mode          => 1,
        skip_custom        => 1,
        skip_ltm           => 1,
        skip_system_skills => 1,
        %opts,
    );
}

# --chat supplies a default allowlist. It must not clobber an explicit
# --enable none, which is the combination a persona session actually uses.
my $chat_none = chat_agent(enable_tools => 'none', prompt_override => 'persona');
isa_ok($chat_none->{orchestrator}, 'CLIO::Core::WorkflowOrchestrator',
    'chat mode with --enable none builds an orchestrator');
is(scalar @{ $chat_none->{orchestrator}{tool_registry}->get_all_tools() }, 0,
    'chat mode respects --enable none instead of applying its own default list');

# Without the sentinel, chat mode still gets its curated tool set.
my $chat_default = chat_agent();
cmp_ok(scalar @{ $chat_default->{orchestrator}{tool_registry}->get_all_tools() },
    '>', 0, 'chat mode without --enable still registers its default tools');

# ── The assembled system prompt for a persona with no tools ─────────────────

my $o_persona = orchestrator(
    enable_tools    => 'none',
    prompt_override => 'persona',
);
my $prompt = $o_persona->{prompt_builder}->build_system_prompt();

like($prompt, qr/You are Persona and nothing else/, 'persona prompt is the identity');
unlike($prompt, qr/Command Line Intelligence Orchestrator/, 'CLIO identity is absent');
unlike($prompt, qr/function calling tools/, 'no tool boilerplate in the system prompt');
unlike($prompt, qr/customInstructions/, 'no custom instructions block');
unlike($prompt, qr/Installed Skills/, 'no skills catalog');

# Puppeteer topology describes the project tree and names agent_spawn. It is
# project context, so a run that skips custom instructions must skip it too.
unlike($prompt, qr/puppeteerTopology/, 'no puppeteer topology under skip_custom');

# With custom instructions enabled the persona still resolves; the topology
# block itself is not asserted here because whether it appears depends on the
# checkout having .clio child projects.
my $o_with_custom = CLIO::Core::WorkflowOrchestrator->new(
    debug              => 0,
    config             => $config,
    enable_tools       => 'none',
    prompt_override    => 'persona',
    skip_ltm           => 1,
    skip_system_skills => 1,
);
my $with_custom = $o_with_custom->{prompt_builder}->build_system_prompt();
like($with_custom, qr/You are Persona and nothing else/,
    'persona still resolves with custom instructions enabled');

# ── A tool-enabled persona keeps its tool instructions ──────────────────────

my $o_persona_tools = orchestrator(prompt_override => 'persona');
my $pt = $o_persona_tools->{prompt_builder}->build_system_prompt();
like($pt, qr/function calling tools/,
    'a persona with tools still receives tool instructions');

done_testing();
