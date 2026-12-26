#!/usr/bin/env perl
# Test CLIO::Providers - provider_from_url detection
#
# Tests URL-to-provider detection for all known API endpoints.

use strict;
use warnings;
use lib './lib';
use Test::More;

use CLIO::Providers qw(provider_from_url);

# =============================================================================
# Standard API providers
# =============================================================================

subtest 'standard API providers' => sub {
    is(provider_from_url('https://api.githubcopilot.com'), 'github_copilot',
        'GitHub Copilot detected');
    is(provider_from_url('https://api.githubcopilot.com/'), 'github_copilot',
        'GitHub Copilot with trailing slash');
    is(provider_from_url('https://api.openai.com/v1/chat/completions'), 'openai',
        'OpenAI detected');
    is(provider_from_url('https://generativelanguage.googleapis.com/v1beta'), 'google',
        'Google Gemini detected');
    is(provider_from_url('https://openrouter.ai/api/v1/chat/completions'), 'openrouter',
        'OpenRouter detected');
    is(provider_from_url('https://api.minimax.io/v1/chat/completions'), 'minimax',
        'MiniMax detected');
    is(provider_from_url('https://ollama.com/v1/chat/completions'), 'ollama_cloud',
        'Ollama Cloud detected');
    is(provider_from_url('https://api.deepseek.com/v1'), 'deepseek',
        'DeepSeek detected');
    is(provider_from_url('https://api.anthropic.com/v1/messages'), 'anthropic',
        'Anthropic detected');
    is(provider_from_url('https://api.z.ai/api/paas/v4'), 'zai',
        'Z.AI detected');
    is(provider_from_url('https://api.z.ai/api/coding/paas/v4'), 'zai_coding',
        'Z.AI Coding Plan detected');
    is(provider_from_url('https://integrate.api.nvidia.com/v1'), 'nvidia',
        'NVIDIA detected');
    is(provider_from_url('https://api.orcarouter.ai/v1/chat/completions'), 'orca',
        'OrcaRouter detected');
    is(provider_from_url('https://api.kilo.ai/api/gateway/chat/completions'), 'kilo',
        'KiloCode detected');
    is(provider_from_url('https://api.opper.ai/v3/compat/chat/completions'), 'opper',
        'Opper detected');
    is(provider_from_url('https://api.cheaperinference.com/v1/chat/completions'), 'cheaperinference',
        'Cheaper Inference detected');
    is(provider_from_url('https://api.cheapaimodel.ai/v1/chat/completions'), 'cheapaimodel',
        'cheapaimodel detected');
    is(provider_from_url('https://api.stdcmpt.com/v1/chat/completions'), 'standardcompute',
        'Standard Compute detected');
    is(provider_from_url('https://synap402.com/v1/chat/completions'), 'synap',
        'Synap detected');
    is(provider_from_url('https://api.martllm.com/v1/chat/completions'), 'uberllm',
        'MartLLM detected');
    is(provider_from_url('https://api.uberllm.dev/v1/chat/completions'), 'uberllm',
        'legacy UberLLM URL still detected');
    is(provider_from_url('https://droprouter.com/v1/chat/completions'), 'droprouter',
        'DropRouter detected');
};

# =============================================================================
# Local/self-hosted providers
# =============================================================================

subtest 'local providers' => sub {
    is(provider_from_url('http://localhost:1234/v1/chat/completions'), 'lmstudio',
        'LM Studio (localhost) detected');
    is(provider_from_url('http://127.0.0.1:1234/v1'), 'lmstudio',
        'LM Studio (127.0.0.1) detected');
    is(provider_from_url('http://max:1234/v1/chat/completions'), 'lmstudio',
        'LM Studio (LAN hostname) detected');
    is(provider_from_url('http://192.168.1.50:1234/v1'), 'lmstudio',
        'LM Studio (LAN IP) detected');

    is(provider_from_url('http://localhost:8080/v1/chat/completions'), 'llama.cpp',
        'llama.cpp (localhost) detected');
    is(provider_from_url('http://127.0.0.1:8080/v1'), 'llama.cpp',
        'llama.cpp (127.0.0.1) detected');
    is(provider_from_url('http://max:8080/v1/chat/completions'), 'llama.cpp',
        'llama.cpp (LAN hostname) detected');
    is(provider_from_url('http://192.168.1.50:8080/v1'), 'llama.cpp',
        'llama.cpp (LAN IP) detected');

    # llama.cpp has no default port - users must --provider llama.cpp explicitly
    is(provider_from_url('http://localhost:9090/v1/chat/completions'), undef,
        'llama.cpp not auto-detected (no default port)');
};

# =============================================================================
# Edge cases
# =============================================================================

subtest 'edge cases' => sub {
    is(provider_from_url(undef), undef, 'undef returns undef');
    is(provider_from_url(''), undef, 'empty string returns undef');
    is(provider_from_url('https://unknown.example.com'), undef,
        'Unknown URL returns undef');
    is(provider_from_url('https://api.githubcopilot.com/models'), 'github_copilot',
        'GitHub Copilot with /models path detected');
};

done_testing();
