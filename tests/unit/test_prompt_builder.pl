#!/usr/bin/env perl
# Test CLIO::Core::PromptBuilder - system prompt construction
#
# Tests the individual section generators that make up the system prompt.
# Cannot test build_system_prompt fully without a full tool registry,
# so we test the independent section generators.

use strict;
use warnings;
use lib './lib';
use Test::More;

use CLIO::Core::PromptBuilder;
use CLIO::Core::ContextBuilder;
use CLIO::Core::MessageHistory qw(messages_to_prose_dynamic);

# Test 1: Constructor
subtest 'constructor - defaults' => sub {
    my $builder = CLIO::Core::PromptBuilder->new();
    ok(defined $builder, 'Builder created');
    is($builder->{debug}, 0, 'Debug defaults to 0');
    is($builder->{skip_custom}, 0, 'skip_custom defaults to 0');
    is($builder->{skip_ltm}, 0, 'skip_ltm defaults to 0');
    is($builder->{non_interactive}, 0, 'non_interactive defaults to 0');
};

subtest 'constructor - custom values' => sub {
    my $builder = CLIO::Core::PromptBuilder->new(
        debug           => 1,
        skip_custom     => 1,
        skip_ltm        => 1,
        non_interactive => 1,
    );
    is($builder->{debug}, 1, 'Debug set to 1');
    is($builder->{skip_custom}, 1, 'skip_custom set');
    is($builder->{skip_ltm}, 1, 'skip_ltm set');
    is($builder->{non_interactive}, 1, 'non_interactive set');
};

# Test 2: user context prose section (live projection path)
subtest 'user context prose section - content' => sub {
    my $builder = CLIO::Core::PromptBuilder->new();
    my $section = $builder->get_user_context();

    ok(defined $section && length($section), 'Section generated');
    like($section, qr/CWD:/, 'Contains working directory');
    like($section, qr/Date:/, 'Contains date header');
    like($section, qr/\d{4}-\d{2}-\d{2}/, 'Contains ISO date');
    unlike($section, qr/sessionContext/, 'No <sessionContext> XML (prose format)');
};

# Test 3: generate_non_interactive_section (static function)
subtest 'generate_non_interactive_section - content' => sub {
    my $section = CLIO::Core::PromptBuilder::generate_non_interactive_section();

    ok(defined $section, 'Section generated');
    like($section, qr/Non-Interactive Mode/, 'Contains mode header');
    like($section, qr/DO NOT use interact/, 'Contains collaboration restriction');
    like($section, qr/DO NOT ask questions/, 'Contains question restriction');
    like($section, qr/DO complete the task/, 'Contains completion instruction');
};

# Test 4: LTM no longer injected by PromptBuilder (now handled by PromptManager)
subtest 'LTM injection removed from PromptBuilder' => sub {
    my $builder = CLIO::Core::PromptBuilder->new();
    ok(!$builder->can('generate_ltm_section'), 'generate_ltm_section removed (now in PromptManager)');
};

# Test 5: skip_ltm flag still logged
subtest 'skip_ltm flag handling' => sub {
    my $builder = CLIO::Core::PromptBuilder->new(skip_ltm => 1);
    is($builder->{skip_ltm}, 1, 'skip_ltm flag preserved');
};

# Test 6: tools section cache
subtest 'generate_tools_section - cache hit' => sub {
    my $builder = CLIO::Core::PromptBuilder->new();
    # Pre-populate cache
    $builder->{_tools_section_cache} = "Cached tools section";
    my $section = $builder->generate_tools_section();
    is($section, "Cached tools section", 'Returns cached value');
};

# Test 7: running model in the user context line
subtest 'user context - Model field' => sub {
    my $builder = CLIO::Core::PromptBuilder->new(
        api_manager => FakeAPIManager->new('openrouter/deepseek/deepseek-v4.1-flash'),
    );
    my $section = $builder->get_user_context();

    like($section, qr/Model: openrouter\/deepseek\/deepseek-v4\.1-flash/,
        'Section names the running model');

    # No api_manager: omit the field rather than print an unknown value.
    my $bare = CLIO::Core::PromptBuilder->new()->get_user_context();
    unlike($bare, qr/Model:/, 'Model field omitted without api_manager');
};

# Test 8: switching models invalidates the cache inside the TTL
#
# The 60s TTL exists for byte stability within a turn, but a model switched
# mid-session must appear immediately - otherwise the model is told the wrong
# thing and may spawn children on the previous model.
subtest 'user context - model switch busts the cache' => sub {
    my $apim = FakeAPIManager->new('openrouter/deepseek/deepseek-v4.1-flash');
    my $builder = CLIO::Core::PromptBuilder->new(api_manager => $apim);

    my $first  = $builder->get_user_context();
    my $second = $builder->get_user_context();
    is($second, $first, 'Same model within TTL returns the cached string');

    $apim->{model} = 'anthropic/claude-sonnet-4-20250514';
    my $third = $builder->get_user_context();

    isnt($third, $first, 'Model change refreshes the cached string');
    like($third, qr/Model: anthropic\/claude-sonnet-4-20250514/,
        'Refreshed string carries the new model');
};

# Minimal stand-in: get_user_context only needs get_current_model.
package FakeAPIManager;

sub new {
    my ($class, $model) = @_;
    return bless { model => $model }, $class;
}

sub get_current_model { return $_[0]->{model} }

package main;

done_testing();
