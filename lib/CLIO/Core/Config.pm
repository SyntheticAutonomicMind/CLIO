# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::Config;

use strict;
use warnings;
use utf8;
use Carp qw(croak);
use CLIO::UI::Terminal qw(box_char);
use CLIO::Core::Logger qw(should_log log_debug log_warning);
use CLIO::Util::ConfigPath qw(get_config_dir);
use CLIO::Providers qw(get_provider list_providers provider_exists);
use CLIO::Core::API::RetryPolicy ();
use CLIO::Util::JSON qw(encode_json decode_json);
use CLIO::Security::SecretRedactor qw(DEFAULT_REDACT_LEVEL);
use Storable qw(dclone);
use File::Path qw(make_path);
use File::Spec;
use Cwd qw(realpath);

=head1 NAME

CLIO::Core::Config - Configuration management for CLIO

=head1 SYNOPSIS

    use CLIO::Core::Config;

    my $config = CLIO::Core::Config->new();
    my $value = $config->get('section', 'key');
    $config->set('section', 'key', $value);

=head1 DESCRIPTION

Manages configuration for API settings, model selection, and provider selection.
Config file location: ~/.clio/config.json (or ~/Documents/.clio on iOS)

Only user-explicitly-set values are saved to config file.
Provider defaults come from CLIO::Providers and are applied dynamically.
Run-only overrides (set_transient, used by CLI flags such as --temperature)
are never saved and win over stored values for this process only.

Priority: Run-only overrides > User-set values > Provider defaults > System defaults

=cut

# Log level constants
use constant LOG_LEVEL => {
    ERROR => 0,
    WARNING => 1,
    INFO => 2,
    DEBUG => 3,
};

# Config keys scoped per model (provider/model ID). When switching models,
# these values are saved to model_configs and restored on switch back.
use constant MODEL_SCOPED_KEYS => [
    qw(cap_context_window cap_max_output cap_max_prompt
       show_thinking thinking_effort thinking_mode
       sampling_temperature sampling_top_p sampling_top_k
       sampling_min_p sampling_presence_penalty sampling_repetition_penalty
       force_tools force_vision force_reasoning)
];


# Default configuration (system-level defaults only)
# Provider-specific defaults come from CLIO::Providers
# IMPORTANT: Mutable nested structures (model_configs, model_candidates,
# model_routes, api_keys, api_bases) MUST be freshly cloned per consumer.
# The hashrefs/arrayrefs here are shared across every Config instance;
# mutating them in one Config leaks state into every other Config.
# Use _default_config() instead of dereferencing DEFAULT_CONFIG directly.
use constant DEFAULT_CONFIG => {
    model_configs => {},  # Per-model scoped config
    model_configs_explicit => {},  # Per-model explicit override flags: { model_id => { key => 1 } }
                                  # Marks per-model entries the user set explicitly via
                                  # /api set, even when the value matches DEFAULT_CONFIG.
                                  # Used by load() to distinguish deliberate per-model
                                  # overrides (honored on restore) from migration junk
                                  # (skipped on restore).
    model_candidates => [],  # List of models for routing (e.g. ["openrouter/foo", "kilo/bar"])
    model_routing_index => 0,  # Current index into model_candidates
   model_routes => {},  # Named routing profiles: { "route-name" => ["model1", "model2"] }
                           #   Legacy routes are ARRAY refs: ["openrouter/foo", "kilo/bar"]
                           #   Extended routes are HASH refs: { strategy => 'role-aware',
                           #     models => [...], roles => {...}, default_role => 'reasoning',
                           #     fallbacks => {...}, intelligent => {...} }
   route_verbose => 1,  # Show rerouting system messages (1=on, 0=quiet)
    route_retry_delay => 1.0,  # Seconds to wait between model switches when routing
    route_max_attempts => 15,  # Max total routing attempts before giving up
    route_wait_for_rate_limits => 1,  # Honor per-provider rate limits during routing: wait for cooldowns to expire before routing to a rate-limited provider (1=on, 0=off)
    api_key => '',
    api_keys => {},  # Per-provider API keys: { google => 'AIza...', minimax => '...' }
    api_bases => {},  # Per-provider API base URLs: { 'llama.cpp' => 'http://localhost:9090/...' }
    custom_providers => {},  # Named provider aliases: { 'anthropic_test' => { base_provider => 'anthropic' }, ... }
    provider => undef,  # No default - must be configured by user
   route_name => undef,  # Active named routing profile (from --route or /api route use)
    route_active_role => undef,  # Currently active work role for role-aware routes (transient: per-turn, not persisted)
   editor => $ENV{EDITOR} || $ENV{VISUAL} || 'vim',  # Default editor
    log_level => 'ERROR',  # Default log level: ERROR, WARNING, INFO, DEBUG
    # Web search configuration (SerpAPI)
    serpapi_key => '',  # SerpAPI key for reliable web search
    search_engine => 'google',  # SerpAPI engine: google, bing, duckduckgo
    search_provider => 'auto',  # auto | serpapi | duckduckgo_direct
    # Terminal operations configuration
    terminal_passthrough => 0,  # Force passthrough mode for all commands (default: off, use auto-detect)
    terminal_autodetect => 1,   # Auto-detect interactive commands and use passthrough (default: on)
    # Session auto-pruning configuration
    session_auto_prune => 0,    # Enable automatic session pruning on startup (default: off)
    session_prune_days => 30,   # Delete sessions older than this many days (default: 30)
    session_maintenance_hours => 24,  # Run the prune pass at most this often (default: 24)
    session_vault_days => 7,    # Delete file-undo snapshots older than this many days (default: 7)
    # Session history replay on resume/switch (configurable, auto-disabled in --input mode)
    session_replay => 1,        # Auto-render conversation history when resuming/switching sessions (1=on, 0=off)
    session_replay_max => 100,  # Max messages to replay before pagination (0 = no limit)
    # Security configuration
    redact_level => DEFAULT_REDACT_LEVEL, # Redaction level: strict, standard, api_permissive, pii, off
    # Refuse to transmit a request body that contains a configured
    # credential. 1 = block and surface the label, 0 = log and send.
    block_credential_egress => 1,
    # Command security analysis level
    security_level => 'standard',  # Command security: relaxed, standard, strict (default: standard)
    # Text sanitizer mode: strict (warn on invisible char injection), relaxed (filter silently)
    sanitize_mode => 'strict',
    # Writes into these directories need no path-authorization prompt, in
    # addition to the session directory itself. Comma-separated; empty string
    # disables. /tmp is here because scratch scripts and temp output belong
    # there and prompting for each one is pure friction. Enforced by
    # CLIO::Security::PathAuthorizer on resolved paths, so a symlink in /tmp
    # that points elsewhere still asks.
    auto_allow_paths => '/tmp',
    # File/directory creation umask (controls default permissions)
    # Value is octal as integer: 0077 (restrictive), 0022 (standard), 0000 (permissive)
    # Setting this to 0077 ensures files are only readable/writable by owner
    file_umask => 0022,  # Default: 0022 (owner read/write, group/other read)
    # HTTP proxy for API requests and update checks
    # Supports: http://, https://, socks5://, socks5h://, socks4://
    # Falls back to HTTPS_PROXY, HTTP_PROXY, ALL_PROXY environment variables
    http_proxy => '',
    # Reasoning/thinking display
    show_thinking => 1,         # Show model's reasoning/thinking output (default: on)
    thinking_effort => 'medium', # Reasoning effort level: low, medium, high, xhigh (default: medium)
    # Accepted values depend on provider+model:
    # - Anthropic adaptive (4.6+): low|medium|high|xhigh|max
    # - Anthropic enabled (older): low|medium|high|xhigh|max (mapped to budget_tokens)
    # - OpenAI: low|medium|high
    # - Google Gemini: low|medium|high (mapped to thinkingBudget)
    thinking_mode => 'auto',    # Reasoning mode: auto|enabled|disabled (default: auto)
    # - auto: use adaptive thinking for capable Anthropic models (recommended),
    #   legacy enabled mode for older Anthropic models, and the existing
    #   show_thinking-gated behavior for all other providers.
    # - enabled: force legacy enabled mode (thinking.type=enabled + budget_tokens)
    #   for any model that supports it. Models that reject enabled mode
    #   (Fable 5, Mythos 5, Mythos Preview, Sonnet 5, Opus 4.7, Opus 4.8)
    #   will fall back to adaptive with a warning.
    # - disabled: omit the thinking parameter entirely. Models that REQUIRE
    #   thinking (Fable 5, Mythos 5, Mythos Preview) will still receive
    #   adaptive with a warning because the API rejects thinking.type=disabled.
    # Sampling parameter overrides (empty string = use model/provider defaults)
    sampling_temperature => '',  # Override temperature (e.g. 0.7); empty = use provider default
    sampling_top_p => '',        # Override top_p (e.g. 0.9); empty = use provider default
    sampling_top_k => '',        # Override top_k (e.g. 40); empty = use provider default
    sampling_min_p => '',        # Override min_p (e.g. 0.05); empty = use provider default
    sampling_presence_penalty => '',   # Override presence_penalty (e.g. 0.5); empty = provider default
    sampling_repetition_penalty => '', # Override repetition_penalty (e.g. 1.1); empty = provider default
    # In-flight reasoning loop recovery for llama.cpp endpoints: arm the
    # server-side reasoning budget sampler and force reasoning_end
    # mid-stream when the streaming loop detector fires. No-op on
    # servers without the control endpoint.
    llamacpp_reasoning_control => 1,
    # Capability overrides (cap_* caps model value, force_* overrides boolean)
    cap_context_window => 0,     # Cap model's context window (0 = no cap, e.g. 128000 for DeepSeek 1M -> 128k)
    cap_max_output => 0,         # Cap model's max output tokens (0 = no cap)
    cap_max_prompt => 0,         # Cap model's max prompt tokens (0 = no cap)
    force_tools => '',           # Force tools on/off ('', 'on', 'off')
    force_vision => '',          # Force vision on/off ('', 'on', 'off')
    force_reasoning => '',       # Force reasoning on/off ('', 'on', 'off')
    # Agent iteration limit (0 = unlimited)
    max_iterations => 0,
    # Feature switches (tools available to agent)
    enable_subagents => 1,  # Enable agent_operations tool (sub-agent spawning)
    enable_remote => 1,     # Enable remote_execution tool (SSH remote tasks)
    # Inter-agent bus (CLIO::Bus): join the bus when a session starts, and
    # expose the bus_operations tool. Off by default - a bus is an opt-in
    # capability. See /bus join and docs/BUS.md.
    # bus_enabled: the bus is CONFIGURED (peers, token) - set by /bus join.
    # bus_connect: THIS SESSION joined the bus - set by --bus-connect or
    # /bus join, never persisted. Without it no listener starts and no peer
    # message arrives, whatever the config says.
    bus_enabled => 0,
    bus_connect => 0,
    bus_identity => '',            # fixed identity; empty = per-session clio-<short>
    bus_identity_prefix => 'clio', # prefix for a generated identity
    bus_listen => '127.0.0.1:8199', # listen address for the inbound endpoint
    bus_token_env => 'CLIO_BUS_TOKEN', # env var holding the token this instance accepts
    bus_peers => {},               # peer id => { url, token_env, adapter, ... }
    # UI display options
    show_banner => 1,       # Display startup banner (1=yes, 0=no). Override with --no-banner.
    # Auto-discover installed skills in the system prompt and expose skill_operations tool
    # Off = no skill catalog injected, tool not registered (current behavior)
    auto_discover_skills => 1,
    # Auto-create skills at session end for substantial completed work.
    # When enabled, the system prompt includes instructions for the agent to
    # create a reusable skill when it completes significant, reusable tasks.
    # Disable with /skills autocreate off.
    auto_create_skills => 1,
    # Tool filtering (persistent version of --enable/--disable flags)
    enabled_tools => '',    # Comma-separated allowlist of tools (empty = all)
    disabled_tools => '',   # Comma-separated blocklist of tools (empty = none)
    # GitHub Copilot API version headers (update to match latest vscode-copilot-chat)
    editor_version => 'vscode/2.0.0',  # Editor version for API requests
    plugin_version => 'copilot-chat/0.38.0',  # Plugin version for API requests
    copilot_language_server_version => '1.378.1799',  # Completions core version
    github_api_version => '2025-05-01',  # GitHub API version for requests
};

=head2 _default_config

Return a deep-cloned copy of DEFAULT_CONFIG so the caller can mutate
nested hashrefs/arrayrefs (model_configs, model_candidates, model_routes,
api_keys, api_bases) without polluting the constant for every other
Config instance. This is mandatory - any code that does
`my %config = %{DEFAULT_CONFIG()}` and then writes to
`$config{model_configs}{...}` is leaking into every other Config.

=cut

sub _default_config {
    return { %{dclone(DEFAULT_CONFIG)} };
}

sub new {
    my ($class, %args) = @_;
    
    my $self = {
        debug => $args{debug} || 0,
        config_dir => $args{config_dir} || get_config_dir(),
        config_file => undef,  # Will be set in _get_config_path
        config => {},
        user_set => {},  # Track which values user explicitly configured
        transient => {}, # Run-only overrides (CLI flags); overlaid by get(), never saved
        persist => 1,    # When false (test mode), config is never written to disk
    };
    
    bless $self, $class;

    # Test-mode isolation: when constructed from under tests/ (or with
    # CLIO_TEST set) and no explicit config_dir was given, point at a private
    # tempdir and refuse to persist. PREVENTS unit/integration tests from ever
    # writing provider/model into the user's real ~/.clio/config.json.
    if (_config_in_test_mode() && !$args{config_dir}) {
        $self->{persist} = 0;
        require File::Temp;
        $self->{config_dir} = File::Temp::tempdir(CLEANUP => 1);
    }

    $self->{config_file} = $self->_get_config_path();
    $self->load();
    
    return $self;
}

=head2 _get_config_path

Get the full path to the config file

=cut

sub _get_config_path {
    my ($self) = @_;
    
    return File::Spec->catfile($self->{config_dir}, 'config.json');
}

=head2 _config_in_test_mode (Internal)

True when this Config instance is being constructed from a test: either the
CLIO_TEST environment variable is set, or the entry script lives under a
tests/ directory. Used to auto-isolate config writes so tests can never
pollute the real ~/.clio.

The production entry point is never treated as a test, no matter where it is
installed, so a checkout reached through a directory named C{tests} keeps its
configuration instead of silently loading an empty one.

=cut

sub _config_in_test_mode {
    return 1 if $ENV{CLIO_TEST};
    my $caller_file = (caller(1))[1] // '';
    return 0 unless length $caller_file;

    # Match the resolved path, not the literal string the interpreter was
    # handed. "tests/unit/x.pl", "./tests/unit/x.pl" and
    # "/abs/tests/unit/x.pl" name the same file and must isolate identically;
    # matching the raw string made isolation depend on how the path was
    # typed, so `perl -Ilib tests/unit/x.pl` wrote to the real ~/.clio.
    my $path = eval { File::Spec->rel2abs($caller_file) } || $caller_file;

    # Collapse ".." as well as make the path absolute. Resolving the string is
    # what makes `perl ../../clio`, run from tests/integration, name the
    # production script rather than a file under tests/.
    $path = realpath($path) || $path;

    # The production entry point is not a test wherever it sits. Without this,
    # a checkout installed under a path containing a "tests" component
    # (~/tests/CLIO, a CI workspace at /build/tests/CLIO) counted as a test:
    # configuration came from an empty tempdir and every write was discarded,
    # with nothing on screen to say so.
    my (undef, undef, $entry_name) = File::Spec->splitpath($path);
    return 0 if $entry_name eq 'clio';

    return 1 if $path =~ m{(?:^|/)tests/};
    return 0;
}

=head2 load

Load configuration from file and apply provider defaults

Only user-explicitly-set values are loaded from file.
Provider defaults (api_base, model) come from CLIO::Providers dynamically.

=cut

sub load {
    my ($self) = @_;

    # Check if we have a cached config for the current provider.
    # Only cache when a provider IS configured - no provider = full reload.
    my $cache_key = $self->{config}->{provider};
    
    if ($cache_key && $self->{_provider_cache} && $self->{_provider_cache}{provider} eq $cache_key) {
        # Return cached config merged with user-set values
        my %config = %{_default_config()};
        %config = (%config, %{$self->{_provider_cache}{config}});
        
        # Apply user-set values on top of cached provider defaults
        if ($self->{config_file} && -f $self->{config_file}) {
            eval {
                open my $fh, '<', $self->{config_file} or croak "Cannot open: $!";
                my $json = do { local $/; <$fh> };
                close $fh;
                
                my $file_config = decode_json($json);
                
                # Load user-set values and mark them as user-set
                for my $key (keys %$file_config) {
                    $config{$key} = $file_config->{$key};
                    $self->{user_set}->{$key} = 1;  # Mark as user-explicitly-set
                }
            };
        }
        
        $self->{config} = \%config;
        return $self->{config};
    }
    
    # Start with system defaults
    my %config = %{_default_config()};

    # Reset user_set tracking
    $self->{user_set} = {};
    
    # Try to load user-explicitly-set values from file
    if (-f $self->{config_file}) {
        eval {
            open my $fh, '<', $self->{config_file} or croak "Cannot open: $!";
            my $json = do { local $/; <$fh> };
            close $fh;
            
            my $file_config = decode_json($json);
            
            # Load user-set values and mark them as user-set
            for my $key (keys %$file_config) {
                $config{$key} = $file_config->{$key};
                $self->{user_set}->{$key} = 1;  # Mark as user-explicitly-set
            }
            
            log_debug('Config', "Loaded user config from $self->{config_file}");
            log_debug('Config', "User-set keys: " . join(', ', sort keys %{$self->{user_set}}));
        };
        
        if ($@) {
            log_debug('Config', "Failed to load config file: $@");
        }
    } else {
        log_debug('Config', "No config file found at $self->{config_file}");
    }
    
    # Apply provider defaults if provider is set and user hasn't overridden
    if ($config{provider}) {
        # Resolve custom aliases to base provider for registry lookups
        # (get_provider only knows built-ins). The alias name itself
        # remains the configured 'provider' for key/base resolution.
        #
        # NOTE: we must NOT call $self->resolve_custom_provider() here
        # because $self->{config} is not yet assigned (that happens at
        # the end of load()). Instead, look up custom_providers from the
        # local %config hash that was just populated from disk.
        my $lookup_provider = $config{provider};
        if ($config{custom_providers}) {
            my $cp = $config{custom_providers}{$config{provider}};
            if ($cp && $cp->{base_provider}) {
                $lookup_provider = $cp->{base_provider};
            }
        }
        my $provider_config = get_provider($lookup_provider);
        if ($provider_config) {
            # Apply provider's api_base unless user explicitly set it
            unless ($self->{user_set}->{api_base}) {
                # Check per-provider stored base URL first
                my $api_bases = $config{api_bases} || {};
                my $stored_base = $api_bases->{$config{provider}};
                if ($stored_base) {
                    $config{api_base} = $stored_base;
                    log_debug('Config', "Using stored api_base for provider '$config{provider}': $config{api_base}");
                } elsif ($config{provider} eq 'github_copilot') {
                    # Check if a static PAT is configured for this provider
                    # ghu_ tokens are fine-grained PATs that work with individual endpoint
                    my $api_keys = $config{api_keys} || {};
                    my $provider_key = $api_keys->{$config{provider}};
                    my $direct_key = $config{api_key};
                    my $static_pat = $provider_key || $direct_key;
                    
                    if ($static_pat && $static_pat =~ /^ghu_/) {
                        # Fine-grained PAT (ghu_) - use individual endpoint directly
                        $config{api_base} = 'https://api.individual.githubcopilot.com';
                        log_debug('Config', "Using individual endpoint for fine-grained PAT");
                    } else {
                        # For GitHub Copilot, try to get user-specific API endpoint
                        my $user_api_base = $self->_get_copilot_user_api_endpoint();
                        if ($user_api_base) {
                            $config{api_base} = $user_api_base;
                            log_debug('Config', "Using user-specific GitHub Copilot API: $config{api_base}");
                        } else {
                            $config{api_base} = $provider_config->{api_base};
                            log_debug('Config', "Using default GitHub Copilot API: $config{api_base}");
                        }
                    }
                } else {
                    $config{api_base} = $provider_config->{api_base};
                    log_debug('Config', "Using api_base from provider '$config{provider}': $config{api_base}");
                }
            }
            
            # Apply provider's model unless user explicitly set it
            unless ($self->{user_set}->{model}) {
                my $default_model = $provider_config->{model};
                if (defined $default_model) {
                    # Use the saved model if it's already properly prefixed (has "/"),
                    # otherwise apply the provider's default
                    unless ($config{model} && $config{model} =~ m{/}) {
                        # Strip the base provider prefix if present and re-apply
                        # the alias name (custom) or base name (built-in), so
                        # the model is consistently aliased. Mirrors set_provider's
                        # prefix logic.
                        my $stripped = $default_model;
                        if ($stripped =~ m{^\Q$lookup_provider\E/}) {
                            $stripped =~ s{^\Q$lookup_provider\E/}{};
                        }
                        $config{model} = "$config{provider}/$stripped";
                    }
                    log_debug('Config', "Using model from provider '$config{provider}': $config{model}");
                } else {
                    require CLIO::Providers;
                    $config{model} = $config{model} || CLIO::Providers::DEFAULT_MODEL();
                    log_debug('Config', "Provider '$config{provider}' has no default model, using: $config{model}");
                }
            }
            
            # Load the provider's api_key if one exists in the api_keys
            my $api_keys = $config{api_keys} || {};
            my $provider_key = $api_keys->{$config{provider}};
            if ($provider_key) {
                # If the stored key looks like a URL, it was accidentally
                # stored as a key (old _provider_add behavior before URL
                # auto-detection). Do NOT use it as an api_key — the URL
                # belongs in api_base, not api_key. The user should set a
                # real key via /api set key.
                if ($provider_key =~ m{^https?://}) {
                    log_debug('Config', "WARNING: Per-provider key for '$config{provider}' looks like a URL ("
                        . substr($provider_key, 0, 20) . "...) — ignoring it as a key. "
                        . "Run /api set key <value> to provide a real API key.");
                } else {
                    $config{api_key} = $provider_key;
                    log_debug('Config', "Loaded api_key for provider '$config{provider}'");
                }
            }
            
            # Cache the provider config (without user-set values)
            my %provider_defaults = %config;
            # Remove user-set values from cache
            for my $key (keys %{$self->{user_set}}) {
                delete $provider_defaults{$key};
            }
            $self->{_provider_cache} = {
                provider => $cache_key,
                config => \%provider_defaults,
            };
        } else {
            log_debug('Config', "Unknown provider '$config{provider}', using defaults");
        }
    } else {
        # No provider set. The clio executable will prompt the user
        # if no provider is configured; reaching here means the user
        # has already configured one.
        log_debug('Config', 'No provider set - waiting for user configuration');
    }

    # Log level is controlled by CLIO_LOG_LEVEL environment variable
    # (set by the --debug flag in the main clio script).

    $self->{config} = \%config;

    # Per-model scoped config for the current model. Two phases:
    #   1. Migration: if the current model has no model_configs entry yet
    #      but the global scoped keys have non-default values, snapshot
    #      those into the model's entry so they survive model switches.
    #   2. Restore: apply the model's entry on top of the global config.
    #      Uses the shared _restore_model_config helper so the same
    #      model_configs_explicit logic applies at startup and at
    #      model-switch time.
    if ($self->{config}->{model} && $self->{config}->{model} =~ m{/}) {
        my $model = $self->{config}->{model};
        my $model_configs = $self->{config}->{model_configs} ||= {};

        # Seed the model's entry from current global scoped values if
        # it doesn't exist yet. Only non-default values are migrated -
        # default-value entries are skipped to avoid creating entries
        # the explicit-flag guard would later ignore.
        if (!exists $model_configs->{$model} || !%{$model_configs->{$model}}) {
            my $has_migration = 0;
            my $entry = $model_configs->{$model} ||= {};
            for my $key (@{MODEL_SCOPED_KEYS()}) {
                my $val = $self->{config}->{$key};
                my $default = DEFAULT_CONFIG->{$key};
                if (defined $val && (!defined $default || $val ne $default)) {
                    $entry->{$key} = $val;
                    $has_migration = 1;
                }
            }
            if ($has_migration) {
                log_debug('Config', "Migrated existing scoped config values to model_configs{$model}");
            }
        }

        # Restore delegates to the helper for consistent semantics with
        # the model-switch path (set('model', ...)).
        $self->_restore_model_config($model);
    }

    return 1;
}

=head2 save

Save ONLY user-explicitly-set values to file

Provider defaults (api_base, model from provider) are NOT saved.
Only saves what user explicitly configured via /api commands.

Before overwriting an existing config.json, the current file is copied into
a sibling C<config_backups/> directory with a date-stamped name
(C<YYYYMMDD_HHMMSS.json>). Two saves that fall within the same second get a
C<_1> / C<_2> ... suffix so neither is clobbered. Backups are best-effort
(non-fatal on failure) and inherit the live file's 0600 permissions
(because they contain API keys). The user's own hand-managed
C<config.json.bak> / C<config.json.bak2> snapshots are never touched by
this mechanism.

=cut

sub save {
    my ($self) = @_;

    # TEST-MODE GUARD: a Config constructed in test mode (persist => 0) must
    # never write to disk. The config_dir is an ephemeral tempdir; writing
    # is pointless and, more importantly, we must never fall through to the
    # real ~/.clio if the tempdir resolution ever fails. This is the last
    # line of defense behind the test-mode isolation in new().
    return 1 unless $self->{persist};

    # TEST-RUNNER GUARD: a persist => 1 Config created from library code during
    # a test run is not covered by the test-mode check above, because the caller
    # is a module rather than a test file. Those instances resolve to the real
    # ~/.clio and can rewrite the developer's config - which is how fixture
    # api_bases (http://192.0.2.1:9090/... from the test suite) ended up in a
    # real config file. Reading the real config is legitimate; writing it from a
    # test is always a leak. Tests that need persistence use --config or an
    # overridden HOME, so their config_dir differs from the real one.
    if ($ENV{CLIO_TEST_RUNNER_INVOKED} && $ENV{HOME}) {
        my $real_config_dir = File::Spec->catdir($ENV{HOME}, '.clio');
        if (File::Spec->rel2abs($self->{config_dir}) eq File::Spec->rel2abs($real_config_dir)) {
            log_debug('Config', "Refusing to persist to the real config from a test process: $self->{config_dir}");
            return 1;
        }
    }

    # Ensure config directory exists with secure permissions
    unless (-d $self->{config_dir}) {
        make_path($self->{config_dir}, { mode => 0700 }) or croak "Cannot create config dir: $!";
    }
    
   # Build config to save - ONLY user-explicitly-set values
   my %config_to_save;
   for my $key (keys %{$self->{user_set}}) {
       $config_to_save{$key} = $self->{config}->{$key};
   }
    $config_to_save{model_configs} = $self->{config}->{model_configs}
        if $self->{config}->{model_configs} && %{$self->{config}->{model_configs}};
    $config_to_save{model_configs_explicit} = $self->{config}->{model_configs_explicit}
        if $self->{config}->{model_configs_explicit} && %{$self->{config}->{model_configs_explicit}};
   
   # Log what we're saving
    if (should_log('DEBUG')) {
        log_debug('Config', "Saving user-set values: " . join(', ', sort keys %config_to_save));
    }

    # Back up the existing config before overwriting it. We use a date-stamped
    # filename in a sibling config_backups/ directory (one per save timestamp)
    # rather than rotating a single .bak: this never clobbers the user's
    # own manually-managed config.json.bak / .bak2 snapshots, and gives a
    # recoverable history if a save truncates the live config. The backup is
    # best-effort (failure is non-fatal) and inherits the live file's 0600
    # perms via a chmod after copy.
    if (-e $self->{config_file}) {
        eval {
            require File::Copy;
            my $backup_dir = File::Spec->catdir($self->{config_dir}, 'config_backups');
            unless (-d $backup_dir) {
                make_path($backup_dir, { mode => 0700 })
                    or die "Cannot create backup dir '$backup_dir': $!";
            }
            # Localize to avoid leaking into other code that formats time later.
            my $stamp = (require POSIX)
                    ? POSIX::strftime('%Y%m%d_%H%M%S', localtime)
                    : sprintf('%04d%02d%02d_%02d%02d%02d',
                              (localtime)[5] + 1900, (localtime)[4] + 1, (localtime)[3],
                              (localtime)[2], (localtime)[1], (localtime)[0]);
            my $name = $stamp . '.json';
            my $dest = File::Spec->catfile($backup_dir, $name);
            # Two saves within the same second would collide; disambiguate.
            if (-e $dest) {
                $dest = File::Spec->catfile($backup_dir, $stamp . '_1.json');
                my $n = 2;
                while (-e $dest) {
                    $dest = File::Spec->catfile($backup_dir, $stamp . "_${n}.json");
                    $n++;
                }
            }
            File::Copy::copy($self->{config_file}, $dest)
                or die "Backup copy failed: $!";
            chmod 0600, $dest;
            log_debug('Config', "Backed up config to $dest");
        };
        if ($@) {
            # Non-fatal: we still want to attempt the live save. But if the
            # backup failed because of a permissions/IO issue, the live write
            # will likely fail too — surface both.
            log_debug('Config', "Config backup skipped: $@");
        }
    }

    # Save config with secure permissions (contains API keys)
    eval {
        open my $fh, '>', $self->{config_file} or croak "Cannot write: $!";
        print $fh encode_json(\%config_to_save);
        close $fh;
        chmod 0600, $self->{config_file};

        log_debug('Config', "Saved to $self->{config_file}");
    };
    
    if ($@) {
        log_debug('Config', "Failed to save config: $@");
        return 0;
    }
    
    return 1;
}

=head2 get

Get a configuration value

=cut

sub get {
    my ($self, $key) = @_;

    # A transient override (set by a CLI flag such as --temperature) wins
    # over the stored config for this process only.
    return $self->{transient}->{$key} if exists $self->{transient}->{$key};

    return $self->{config}->{$key};
}

=head2 set_transient($key, $value)

Record a run-only override for a configuration key.

Handed out by CLI flags that must not persist: the value is visible to
C<get()> for the life of this process but is never marked user-set, never
written into C<model_configs>, and never reaches C<config.json> or the
session file. Use C<set()> for anything that should be saved.

Arguments: $key (string), $value (scalar)
Example: $cfg->set_transient('sampling_temperature', 0.7);

=cut

sub set_transient {
    my ($self, $key, $value) = @_;

    $self->{transient} ||= {};
    $self->{transient}->{$key} = $value;
    return 1;
}

=head2 transient_value($key)

Return the run-only override for C<$key>, or undef when none is set.
Unlike C<get()> this ignores the stored config, so callers that need to
tell "CLI flag" apart from "saved config" can.

=cut

sub transient_value {
    my ($self, $key) = @_;

    return undef unless $self->{transient};
    return $self->{transient}->{$key};
}

=head2 clear_transient($key)

Drop a run-only override. With no key, drop all of them.

=cut

sub clear_transient {
    my ($self, $key) = @_;

    return unless $self->{transient};
    if (defined $key) {
        delete $self->{transient}->{$key};
    } else {
        $self->{transient} = {};
    }
    return 1;
}

=head2 is_user_set

Check whether a configuration key was explicitly set by the user.

Every key present in the saved config file is marked user-set when the
file loads, and Config::set marks a key user-set unless told otherwise.
This lets callers tell "the user chose this value" apart from "this is
the built-in default", which matters for settings where the default and
an explicit zero have different meanings.

Arguments: $key (string)
Returns: 1 if the user explicitly set the key, 0 otherwise
Example: my $explicit = $cfg->is_user_set('max_iterations');

=cut

sub is_user_set {
    my ($self, $key) = @_;

    return 0 unless defined $key && length $key;
    return $self->{user_set}->{$key} ? 1 : 0;
}

=head2 set

Set a configuration value (marks as user-explicitly-set)

When called via /api commands, marks the value as user-set so it gets saved.

=cut

sub set {
   my ($self, $key, $value, $mark_user_set) = @_;

    # When model changes, save old scoped config and restore new one
    if ($key eq 'model' && defined $value && $value ne ''
        && $self->{config}->{model} && $self->{config}->{model} ne $value)
    {
        my $old_model = $self->{config}->{model};
        # Save old model config if it was resolved (has "/")
        $self->_save_model_config($old_model) if $old_model =~ m{/};

        # If switching to a different model on the SAME provider and the
        # new model has no stored entry, seed its entry from the old model's
        # just-saved entry. Without this, per-provider settings (e.g. user
        # toggled show_thinking on for minimax) are silently reset when the
        # user runs `/api set model minimax/some-other-model`. Switching to
        # a model on a different provider still falls through to defaults
        # (no entry to copy from), preserving the existing behavior.
        #
        # We do NOT overwrite an existing new-model entry - if the user
        # ever explicitly customized settings for the destination model,
        # those still win. The explicit-flag map must be copied alongside
        # so the seeded values are honored as explicit overrides if the
        # destination model is later restored.
        if ($old_model =~ m{^([^/]+)/} && $value =~ m{^\Q$1\E/}) {
            my $old_entry = $self->{config}->{model_configs}{$old_model};
            my $new_entry = $self->{config}->{model_configs}{$value};
            if ($old_entry && %$old_entry && (!$new_entry || !%$new_entry)) {
                $self->{config}->{model_configs}{$value} = { %$old_entry };
                # Carry over the explicit-flag set so restore honors
                # the seeded values as deliberate overrides (not migration junk).
                if ($self->{config}->{model_configs_explicit}{$old_model}) {
                    $self->{config}->{model_configs_explicit}{$value}
                        = { %{$self->{config}->{model_configs_explicit}{$old_model}} };
                }
                log_debug('Config', "Seeded new model entry '$value' from '$old_model' (same provider, no prior entry)");
            }
        }

        $self->{config}->{$key} = $value;
       # Restore new model config if it is resolved (has "/")
       $self->_restore_model_config($value, $old_model) if $value =~ m{/};
        # Persist scoped config immediately to avoid data loss on exit
        $self->save() if $old_model =~ m{/} && (!defined $mark_user_set || $mark_user_set);
   } else {
   $self->{config}->{$key} = $value;
    }
   
   # Mark as user-set unless explicitly told not to (default: mark as user-set)
   if (!defined $mark_user_set || $mark_user_set) {
       $self->{user_set}->{$key} = 1;
       log_debug('Config', "Marked '$key' as user-set");
   }
   
    # If this is a model-scoped key, update model_configs immediately.
    # Mark the (model, key) pair as explicit so load()'s restore can
    # distinguish deliberate per-model overrides (including ones whose
    # value happens to match DEFAULT_CONFIG) from migration junk.
    if (grep { $_ eq $key } @{MODEL_SCOPED_KEYS()}) {
        my $model = $self->{config}->{model};
        if ($model && $model =~ m{/}) {
            $self->{config}->{model_configs} ||= {};
            $self->{config}->{model_configs}{$model} ||= {};
            $self->{config}->{model_configs}{$model}{$key} = $value;
            if (!defined $mark_user_set || $mark_user_set) {
                $self->{config}->{model_configs_explicit} ||= {};
                $self->{config}->{model_configs_explicit}{$model} ||= {};
                $self->{config}->{model_configs_explicit}{$model}{$key} = 1;
            }
        }
    }
    return 1;
}

=head2 clear_model_scoped($key, $skip_model)

Remove a model-scoped key from every model_configs entry, optionally
leaving one model untouched.

Use this when the user signals a true reset (e.g. /api set X off) so that
no stale per-model shadow can resurrect the old value on the next load.
Distinct from set($key, '') which only updates the current model's entry -
callers that genuinely want a per-model override to the default value
(e.g. setting show_thinking=0 for one model while another stays at 1)
should use set(), not clear_model_scoped().

Arguments:
    $key        - A model-scoped key name (sampling_*, cap_*, force_*,
                  show_thinking, etc.)
    $skip_model - Optional model id to preserve. Callers that just ran
                  set($key, $value) pass the active model so the entry
                  set() wrote is not scrubbed by the same call. Omit it
                  to clear every entry.

Returns: number of model_configs entries the key was removed from

=cut

sub clear_model_scoped {
    my ($self, $key, $skip_model) = @_;

    return 0 unless grep { $_ eq $key } @{MODEL_SCOPED_KEYS()};
    return 0 unless $self->{config}->{model_configs};

    my $cleared = 0;
    for my $model_id (keys %{$self->{config}->{model_configs}}) {
        # Skip the active model so a freshly-set per-model override (e.g.
        # from /api set thinking on) is not scrubbed out before save.
        # handle_set('thinking') passes the current model for this reason;
        # direct callers (no $skip_model) clear all entries as before.
        next if $skip_model && $model_id eq $skip_model;
        if (exists $self->{config}->{model_configs}{$model_id}{$key}) {
            delete $self->{config}->{model_configs}{$model_id}{$key};
            $cleared++;
        }
        # Also drop the explicit marker so a future set() on this same
        # model starts fresh (no stale "user once pinned this" flag).
        if ($self->{config}->{model_configs_explicit}
            && $self->{config}->{model_configs_explicit}{$model_id}) {
            delete $self->{config}->{model_configs_explicit}{$model_id}{$key};
        }
    }
    return $cleared;
}


=head2 _save_model_config($model_id)

Snapshot the current global scoped-key state into
model_configs{$model_id} for the model being switched away from.
Only NON-default values are written - default-value entries are
skipped so they cannot accumulate as stale junk. Combined with the
explicit-flag restore logic, this keeps model_configs slim while
preserving any genuine per-model override the user has set.

Called automatically when switching models via set('model', ...).

=cut

sub _save_model_config {
    my ($self, $model_id) = @_;
    return unless $model_id;

    $self->{config}->{model_configs} ||= {};
    my $entry = $self->{config}->{model_configs}{$model_id};
    my $had_prior_entry = $entry && %$entry ? 1 : 0;

    # Snapshot current global scoped values into the outgoing model's entry.
    # Only persist values that differ from the system defaults - those are
    # the meaningful per-model choices. Writing default values would just
    # create phantom entries for models the user briefly visited without
    # customizing, which shadows the cross-provider default-reset fallback
    # in _restore_model_config.
    my $wrote = 0;
    for my $key (@{MODEL_SCOPED_KEYS()}) {
        my $val = $self->{config}->{$key};
        next unless defined $val;
        my $default = DEFAULT_CONFIG->{$key};
        next if defined $default && defined $val && $val eq $default;
        $entry->{$key} = $val;
        $wrote = 1;
    }
    if (!$had_prior_entry && !$wrote) {
        # No existing entry and nothing worth persisting - do not
        # materialize an empty entry. This keeps model_configs free of
        # phantom entries for uncustomized models.
        delete $self->{config}->{model_configs}{$model_id};
        log_debug('Config', "Skipped saving model config for '$model_id' (no non-default scoped values)");
        return;
    }
    $entry = $self->{config}->{model_configs}{$model_id} ||= {};
    log_debug('Config', "Saved model config for '$model_id': " . scalar(keys %$entry) . " keys");
}

=head2 _restore_model_config($model_id)

Restore per-model scoped config values from model_configs{$model_id}.
Falls back to DEFAULT_CONFIG values if no stored config exists for this model.
Called automatically when switching models via set('model', ...).

=cut

sub _restore_model_config {
    my ($self, $model_id, $old_model) = @_;
    return unless $model_id;

    $self->{config}->{model_configs} ||= {};
    $self->{config}->{model_configs_explicit} ||= {};
    my $entry = $self->{config}->{model_configs}{$model_id};
    my $explicit = $self->{config}->{model_configs_explicit}{$model_id} || {};

    # Thinking-scoped keys reset to defaults when switching to a
    # DIFFERENT PROVIDER's model that has no stored entry. Reasoning
    # display settings are user-intent about how to view output, not
    # model-character tuning, so a fresh provider/model gets a clean
    # slate (show_thinking=0, thinking_mode='auto'). Sampling params
    # (temperature, top_p, ...) are NOT in this set: they persist across
    # provider switches so a user global "/api set temperature 0.7" is
    # not silently lost (see test D: sampling_temperature survives a
    # 3-way provider round-trip). Within the same provider, same-provider
    # seeding in set() already carries the old model's entry forward.
    my %reset_on_cross_provider = map { $_ => 1 }
                                  qw(show_thinking thinking_effort thinking_mode);

    # A switch is cross-provider only when set() hands us the outgoing
    # model. On load() (initial restore) there is no switch - we just
    # restore the saved entry (or keep globals) as before.
    #
    # NOTE: the original expression `defined $old_model && _same_provider(...) ? 0 : 1`
    # was parsed as `(defined $old_model && _same_provider(...)) ? 0 : 1`, which
    # made $cross_provider=1 when $old_model was undef (initial load from
    # load()). That caused thinking keys missing from model_configs to be
    # silently reset to DEFAULT_CONFIG values instead of keeping the user's
    # saved global values. Initial load is NOT a provider switch, so
    # $cross_provider must be 0 when there is no outgoing model.
    my $cross_provider = defined $old_model
        ? (_same_provider($old_model, $model_id) ? 0 : 1)
        : 0;

    # If no entry exists, the behavior depends on whether this is a
    # cross-provider switch. Within a provider we KEEP current globals
    # (set() seeds same-provider entries). Across providers, thinking
    # keys reset to their system defaults; sampling/other keys keep
    # their current global value.
    my $restored_count = 0;
    for my $key (@{MODEL_SCOPED_KEYS()}) {
        if (exists $entry->{$key}) {
            my $val = $entry->{$key};
            my $default = DEFAULT_CONFIG->{$key};
            # Only restore stored per-model values if either:
            #   (a) the value differs from DEFAULT_CONFIG (it's a real override), or
            #   (b) the user explicitly set this per-model key (tracked in
            #       model_configs_explicit). Without (b), a stale default-value
            #       entry from old migrations would silently override the user's
            #       newer global setting on every load.
            # The explicit flag also lets users pin a single model to a
            # value that happens to match the default - the per-model
            # override is honored regardless of whether it equals the default.
            my $is_default_value = defined $default && defined $val && $val eq $default;
            next if $is_default_value && !$explicit->{$key};
            $self->{config}->{$key} = $val;
            $restored_count++;
        } elsif ($cross_provider && $reset_on_cross_provider{$key}) {
            # Cross-provider model switch with no stored entry: reset
            # this thinking key to its system default so the user is
            # not surprised by another provider's leftover show_thinking.
            my $default = DEFAULT_CONFIG->{$key};
            $self->{config}->{$key} = $default if defined $default;
            $restored_count++;
            log_debug('Config', "Reset '$key' to default on cross-provider switch to '$model_id'");
        }
        # Otherwise (same provider, or non-thinking key across providers):
        # KEEP current global config value.
    }

    if ($restored_count) {
        log_debug('Config', "Restored $restored_count model config value(s) for '$model_id'");
    } else {
        log_debug('Config', "No model config for '$model_id' - keeping global values");
    }
}

=head3 _same_provider

Internal: determine whether two resolved model IDs (provider/model) belong
to the same provider.

Arguments:
- $a, $b: model IDs, each expected in "provider/model" form.

Returns:
- 1 if both share the same provider prefix; 0 otherwise. Either argument
  without a "/" is considered unresolvable and returns 0 (the caller
  treats that as the no-reset path).

=cut

sub _same_provider {
    my ($a, $b) = @_;
    return 0 unless defined $a && defined $b && $a ne '' && $b ne '';
    my ($pa) = $a =~ m{^([^/]+)/};
    my ($pb) = $b =~ m{^([^/]+)/};
    return 0 unless defined $pa && defined $pb;
    return $pa eq $pb ? 1 : 0;
}

=head2 set_provider

Switch to a provider (applies provider defaults from CLIO::Providers)

Provider defaults (api_base, model) are NOT marked as user-set.
Only the provider name itself is marked as user-set.
User can override individual settings later.

=cut

sub set_provider {
    my ($self, $provider) = @_;
    
    # Check if provider exists (built-in or custom alias)
    unless (provider_exists($provider) || $self->is_custom_provider($provider)) {
        log_debug('Config', "Unknown provider: $provider");
        log_debug('Config', "Available providers: " . join(', ', list_providers()));
        return 0;
    }
    
    # Resolve custom provider aliases to their base provider type for
    # registry lookups (get_provider only knows built-ins). The alias
    # name itself is kept as the configured 'provider' so per-alias
    # key/base resolution continues to work downstream.
    my $base_provider = $self->resolve_custom_provider($provider);
    
    # Save outgoing provider's custom api_base before switching
    # If the user had set a custom api_base for the current provider,
    # preserve it in per-provider storage so it survives the switch
    my $old_provider = $self->get('provider');
    if ($old_provider && $self->{user_set}->{api_base}) {
        my $current_base = $self->{config}->{api_base};
        if ($current_base) {
            $self->set_provider_base($old_provider, $current_base);
            log_debug('Config', "Saved custom api_base for outgoing provider '$old_provider'");
        }
    }
    
    my $provider_config = get_provider($base_provider);
    
    # Set provider name (this IS user-set - they chose the provider)
    $self->set('provider', $provider, 1);  # Mark as user-set
    
    # Load the incoming provider's stored api_base, or fall back to provider default
    my $provider_base = $self->get_provider_base($provider);
    if ($provider_base) {
        $self->{config}->{api_base} = $provider_base;
        log_debug('Config', "Loaded custom api_base for provider '$provider' from api_bases");
    } else {
        $self->{config}->{api_base} = $provider_config->{api_base};
    }
    
    # Store default model with provider prefix
    # If provider has no default model (undef), we'll use the first available model from the API
    my $default_model = $provider_config->{model};
    if (defined $default_model) {
        # For providers whose default model already carries the base
        # provider's prefix (e.g. nvidia's "nvidia/nemotron-...",
        # keep_model_prefix=1), strip that base prefix and re-apply the
        # actual provider name (alias for custom, built-in otherwise).
        # For bare model names, simply prefix with the provider/alias.
        if ($default_model =~ m{^\Q$base_provider\E/} || $provider_config->{keep_model_prefix}) {
            my $stripped = $default_model;
            $stripped =~ s{^\Q$base_provider\E/}{};
            $self->set("model", "$provider/$stripped", 0);
        } else {
            $self->set("model", "$provider/$default_model", 0);
        }
    } else {
        # No default model for this provider - keep existing model if it's
        # already set and is a real model (not a provider-name placeholder).
        # If nothing is set, use DEFAULT_MODEL as fallback.
        my $existing = $self->get('model');
        if ($existing && length($existing) && $existing ne $provider && $existing ne '') {
            log_debug('Config', "Keeping existing model for provider '$provider': $existing");
        } else {
            require CLIO::Providers;
            $self->set("model", CLIO::Providers::DEFAULT_MODEL(), 0);
            log_debug('Config', "No default model for '$provider', using global fallback: " . CLIO::Providers::DEFAULT_MODEL());
        }
    }
    
    # When switching providers, load the per-provider API key if available
    # Switching between providers with stored keys
    my $provider_key = $self->get_provider_key($provider);
    if ($provider_key) {
        # If the stored key looks like a URL, it was accidentally stored
        # as a key (old _provider_add behavior). Do NOT use it as an api_key.
        if ($provider_key =~ m{^https?://}) {
            log_debug('Config', "WARNING: Per-provider key for '$provider' looks like a URL — " .
                "it should be an API key, not a base URL. Run /api set key <value> to fix.");
        } else {
            $self->{config}->{api_key} = $provider_key;
            log_debug('Config', "Loaded API key for provider '$provider' from api_keys");
        }
    }
    # When no per-provider key exists, keep existing api_key.
    # It may be valid for the new provider. Providers that use other
    # auth (GitHub Copilot OAuth) will handle that in APIManager.
    
    # Remove api_base and model from user_set; the provider's
    # defaults now apply.
    delete $self->{user_set}->{api_base};
    delete $self->{user_set}->{model};
    
    log_debug('Config', "Switched to provider: $provider");
    log_debug('Config', "api_base: " . $self->{config}->{api_base} . " (from " . ($provider_base ? "stored" : "provider") . ")");
    log_debug('Config', "model: " . ($provider_config->{model} // '(no default - will fetch from API)') . " (from provider)");
    
    return 1;
}

=head2 credential_values

Return every configured credential as C<< label => value >> pairs, for
literal scrubbing of text that is about to leave the process.

    my %secrets = $config->credential_values;

Covers the flat C<api_key> plus every entry in the per-provider
C<api_keys> hash. Custom provider aliases keep their keys in the same
hash under the alias name, so they need no separate pass; the alias name
is the label, which is what makes a hit readable in a log line.

Values are returned exactly as stored. Length filtering and substitution
are the caller's decision - see
L<CLIO::Security::SecretRedactor/redact_known_secrets>.

Returns: Hash of label => value. Empty hash when nothing is configured.

=cut

sub credential_values {
    my ($self) = @_;

    my %out;
    my $cfg = $self->{config} || {};

    my $flat = $cfg->{api_key};
    $out{'api_key'} = $flat if defined $flat && length $flat;

    my $keys = $cfg->{api_keys} || {};
    for my $provider (keys %$keys) {
        my $v = $keys->{$provider};
        next unless defined $v && length $v;
        $out{$provider} = $v;
    }

    return %out;
}

=head2 get_provider_key($provider)

Get the API key for a specific provider from per-provider storage.

Arguments:
- $provider: Provider name (e.g., 'google', 'minimax')

Returns: API key string or undef if not set

=cut

sub get_provider_key {
    my ($self, $provider) = @_;
    
    return unless $provider;
    
    my $api_keys = $self->{config}->{api_keys} || {};
    return $api_keys->{$provider};
}

=head2 set_provider_key($provider, $key)

Set the API key for a specific provider.
This stores the key in per-provider storage and also sets it as current
if the provider matches the current provider.

Arguments:
- $provider: Provider name (e.g., 'google', 'minimax')
- $key: API key value

Returns: 1 on success

=cut

sub set_provider_key {
    my ($self, $provider, $key) = @_;
    
    # Initialize api_keys hash if needed
    $self->{config}->{api_keys} //= {};
    
    # Store the key
    $self->{config}->{api_keys}{$provider} = $key;
    $self->{user_set}->{api_keys} = 1;
    
    # If this is the current provider, also set api_key
    my $current_provider = $self->get('provider');
    if ($current_provider && $current_provider eq $provider) {
        $self->{config}->{api_key} = $key;
        $self->{user_set}->{api_key} = 1;
    }
    
    log_debug('Config', "Stored API key for provider '$provider'");
    
    # Save config (keys are sensitive, save immediately)
    $self->save();
    
    return 1;
}

=head2 list_provider_keys()

List all providers that have stored API keys.

Returns: Array of provider names

=cut

sub list_provider_keys {
    my ($self) = @_;
    
    my $api_keys = $self->{config}->{api_keys} || {};
    return sort keys %$api_keys;
}

=head2 get_provider_base($provider)

Get the API base URL for a specific provider from per-provider storage.

Arguments:
- $provider: Provider name (e.g., 'llama.cpp')

Returns: API base URL string or undef if not set

=cut

sub get_provider_base {
    my ($self, $provider) = @_;
    
    return unless $provider;
    
    my $api_bases = $self->{config}->{api_bases} || {};
    return $api_bases->{$provider};
}

=head2 set_provider_base($provider, $url)

Set the API base URL for a specific provider.
This stores the URL in per-provider storage and also sets it as current
if the provider matches the current provider.

Arguments:
- $provider: Provider name (e.g., 'llama.cpp')
- $url: API base URL value

Returns: 1 on success

=cut

sub set_provider_base {
    my ($self, $provider, $url) = @_;
    
    # Initialize api_bases hash if needed
    $self->{config}->{api_bases} //= {};
    
    # Store the base URL
    $self->{config}->{api_bases}{$provider} = $url;
    $self->{user_set}->{api_bases} = 1;
    
    # Clear the flat api_base from user_set so it doesn't get saved as a
    # top-level key and override per-provider api_bases on next load.
    # The per-provider storage in api_bases is the authoritative source.
    delete $self->{user_set}->{api_base};
    
    # If this is the current provider, also set api_base
    my $current_provider = $self->get('provider');
    if ($current_provider && $current_provider eq $provider) {
        $self->{config}->{api_base} = $url;
    }
    
    log_debug('Config', "Stored API base for provider '$provider': $url");
    
    return 1;
}

=head2 add_custom_provider($name, $base_provider, $api_key, $api_base)

Register a custom provider alias. A custom provider is a named configuration
that maps to a built-in provider type, allowing multiple accounts for the
same provider type (e.g., two Anthropic accounts).

Example:
    $config->add_custom_provider('anthropic_test', 'anthropic', 'sk-...', 'https://api.anthropic.com');

Arguments:
    $name: Custom provider name (e.g., 'anthropic_test')
    $base_provider: Built-in provider type (e.g., 'anthropic')
    $api_key: API key for this provider (optional)
    $api_base: API base URL override (optional, uses base provider default if omitted)

Returns: 1 on success, croak on error

=cut

sub add_custom_provider {
    my ($self, $name, $base_provider, $api_key, $api_base) = @_;

    # Validate the base provider exists
    require CLIO::Providers;
    my $base_def = CLIO::Providers::get_provider($base_provider);
    unless ($base_def) {
        croak "Unknown base provider '$base_provider'. Available: " .
              join(', ', CLIO::Providers::list_providers());
    }

    $name = lc($name);
    $self->{config}->{custom_providers} //= {};

    $self->{config}->{custom_providers}{$name} = {
        base_provider => lc($base_provider),
        display_name  => $base_def->{name} . ' (' . $name . ')',
        created_at    => time(),
    };
    $self->{user_set}->{custom_providers} = 1;

    # Store per-provider API key and base if provided.
    # If api_base is provided, clear any stale api_key for this provider —
    # the old _provider_add stored URLs as api_key, so a re-registration
    # with the corrected flow should not keep a URL masquerading as a key.
    if (defined $api_base && length($api_base)) {
        $self->set_provider_base($name, $api_base);
        # Clear stale key that may have been a URL from old behavior
        my $api_keys = $self->{config}->{api_keys} || {};
        my $stale_key = $api_keys->{$name};
        if ($stale_key && $stale_key =~ m{^https?://}) {
            delete $api_keys->{$name};
            # Also clear the flat api_key if it currently holds this URL
            if ($self->{config}->{api_key} && $self->{config}->{api_key} eq $stale_key) {
                delete $self->{config}->{api_key};
            }
            log_debug('Config', "Cleared stale api_key (was a URL) for provider '$name'");
        }
    }
    if (defined $api_key && length($api_key)) {
        $self->set_provider_key($name, $api_key);
    }
    if (defined $api_base && length($api_base)) {
        $self->set_provider_base($name, $api_base);
    }

    log_debug('Config', "Registered custom provider '$name' -> '$base_provider'");
    $self->save();
    return 1;
}

=head2 list_custom_providers()

List all registered custom provider aliases.

Returns: Array of hashrefs:
    [
        { name => 'anthropic_test', base_provider => 'anthropic', display_name => 'Anthropic (anthropic_test)' },
        ...
    ]

=cut

sub list_custom_providers {
    my ($self) = @_;

    my $custom = $self->{config}->{custom_providers} || {};
    my @result;
    for my $name (sort keys %$custom) {
        push @result, {
            name => $name,
            base_provider => $custom->{$name}{base_provider},
            display_name => $custom->{$name}{display_name} || $custom->{$name}{base_provider},
            api_base => $self->get_provider_base($name),  # may be undef
            has_key => defined $self->get_provider_key($name),
        };
    }
    return @result;
}

=head2 get_custom_provider($name)

Get a custom provider definition by name.

Arguments:
    $name: Custom provider name (e.g., 'anthropic_test')

Returns: Hashref with base_provider, display_name, or undef if not found

=cut

sub get_custom_provider {
    my ($self, $name) = @_;
    return unless $name;
    $name = lc($name);
    my $custom = $self->{config}->{custom_providers} || {};
    return $custom->{$name};
}

=head2 resolve_custom_provider($name)

Resolve a provider name (which may be a custom alias) to its base provider type.

If $name is a custom provider alias, returns the base provider name (e.g.,
'anthropic_test' -> 'anthropic'). If $name is a built-in provider, returns it
unchanged.

Arguments:
    $name: Provider name (custom alias or built-in)

Returns: Base provider name (string)

=cut

sub resolve_custom_provider {
    my ($self, $name) = @_;
    return $name unless $name;
    $name = lc($name);

    # Check if it's a custom provider alias
    my $custom = $self->{config}->{custom_providers} || {};
    if (exists $custom->{$name}) {
        return $custom->{$name}{base_provider};
    }

    # Not a custom provider - return as-is (may be built-in)
    return $name;
}

=head2 is_custom_provider($name)

Check if a provider name is a custom alias.

Arguments:
    $name: Provider name

Returns: Boolean (1 if custom, 0 if built-in)

=cut

sub is_custom_provider {
    my ($self, $name) = @_;
    return 0 unless $name;
    $name = lc($name);
    my $custom = $self->{config}->{custom_providers} || {};
    return exists $custom->{$name} ? 1 : 0;
}

=head2 is_valid_provider($name)

Check if a provider name is valid - either a built-in provider or a
registered custom provider alias.

This is the single check callers should use when they need to accept any
provider the user can target (built-in or custom alias), rather than
calling C<CLIO::Providers::provider_exists> directly, which only knows
about built-ins and silently rejects custom aliases.

Arguments:
    $name: Provider name (built-in or custom alias)

Returns: Boolean (1 if valid, 0 otherwise)

=cut

sub is_valid_provider {
    my ($self, $name) = @_;
    return 0 unless $name;
    return CLIO::Providers::provider_exists($name)
        || ($self->{config} && $self->is_custom_provider($name));
}

=head2 remove_custom_provider($name)

Remove a custom provider alias and its stored credentials.

Arguments:
    $name: Custom provider name

Returns: 1 on success, 0 if provider not found

=cut

sub remove_custom_provider {
    my ($self, $name) = @_;
    return 0 unless $name;
    $name = lc($name);

    my $custom = $self->{config}->{custom_providers} || {};
    unless (exists $custom->{$name}) {
        return 0;
    }

    delete $custom->{$name};
    $self->{user_set}->{custom_providers} = 1;

    # Clean up stored key and base for this provider name
    if ($self->{config}->{api_keys}) {
        delete $self->{config}->{api_keys}{$name};
    }
    if ($self->{config}->{api_bases}) {
        delete $self->{config}->{api_bases}{$name};
    }

    # If the current provider is the one being removed, reset it
    if (($self->get('provider') || '') eq $name) {
        $self->set('provider', undef, 0);
    }

    log_debug('Config', "Removed custom provider '$name'");
    $self->save();
    return 1;
}

=head2 get_model_alias($name)

Get the model value for a given alias name. Returns undef if not found.

=cut

sub get_model_alias {
    my ($self, $name) = @_;

    my $aliases = $self->{config}->{model_aliases} || {};
    return $aliases->{lc($name)};
}

=head2 set_model_alias($name, $model)

Set a model alias. Stores in config and marks for saving.

=cut

sub set_model_alias {
    my ($self, $name, $model) = @_;
    
    $self->{config}->{model_aliases} ||= {};
    $self->{config}->{model_aliases}{lc($name)} = $model;
    $self->{user_set}->{model_aliases} = 1;
    
    return 1;
}

=head2 get_model_candidates()

Get the list of model routing candidates from config.

Returns: Arrayref of model strings (e.g. ["openrouter/foo", "kilo/bar"]),
or empty arrayref if no candidates are set.

=cut

sub get_model_candidates {
    my ($self) = @_;
    my $candidates = $self->{config}->{model_candidates} || [];
    return ref($candidates) eq 'ARRAY' ? $candidates : [];
}

=head2 set_model_candidates($candidates)

Set the list of model routing candidates.

Arguments:
  $candidates - Arrayref of model strings (e.g. ["openrouter/foo", "kilo/bar"])

Returns: 1 on success

=cut

sub set_model_candidates {
    my ($self, $candidates) = @_;
    $self->{config}->{model_candidates} = $candidates || [];
    $self->{user_set}->{model_candidates} = 1;
    return 1;
}

=head2 get_model_routing_index()

Get the current index into the model_candidates list.

Returns: Integer index (0-based)

=cut

sub get_model_routing_index {
    my ($self) = @_;
    return $self->{config}->{model_routing_index} // 0;
}

=head2 set_model_routing_index($idx)

Set the current index into the model_candidates list.

Arguments:
  $idx - Integer index (0-based)

Returns: 1 on success

=cut

sub set_model_routing_index {
    my ($self, $idx) = @_;
    $self->{config}->{model_routing_index} = $idx // 0;
    $self->{user_set}->{model_routing_index} = 1;
    return 1;
}

=head2 get_route_verbose()

Whether to show rerouting system messages when the model router switches
models on an API error. 1 = on (default, current behavior), 0 = quiet
(suppress the per-cycle "API X, rerouting to Y" line).

Returns: 0 or 1.

=cut

sub get_route_verbose {
    my ($self) = @_;
    return $self->{config}->{route_verbose} // 1 ? 1 : 0;
}

=head2 set_route_verbose($on)

Toggle the rerouting system message visibility.

Arguments:
  $on - Truthy to enable, falsy to disable.

Returns: 1 on success.

=cut

sub set_route_verbose {
    my ($self, $on) = @_;
    $self->{config}->{route_verbose} = $on ? 1 : 0;
    $self->{user_set}->{route_verbose} = 1;
    return 1;
}

=head2 get_route_retry_delay()

Seconds to wait between model switches when the model router cycles
to a new candidate on an API error. Defaults to 1.0. The actual wait
is interruptible (user pressing ESC cancels the wait) and is clamped
to a minimum of 0 (use 0 to disable the delay entirely).

Returns: Non-negative number of seconds.

=cut

sub get_route_retry_delay {
    my ($self) = @_;
    my $d = $self->{config}->{route_retry_delay};
    return 1.0 unless defined $d;
    return $d >= 0 ? $d : 1.0;
}

=head2 set_route_retry_delay($seconds)

Set the inter-cycle delay used by the model router.

Arguments:
  $seconds - Non-negative number of seconds (0 disables the delay).

Returns: 1 on success.

=cut

sub set_route_retry_delay {
    my ($self, $seconds) = @_;
    my $v = defined $seconds ? $seconds : 0;
    $self->{config}->{route_retry_delay} = $v >= 0 ? $v : 1.0;
    $self->{user_set}->{route_retry_delay} = 1;
    return 1;
}

=head2 get_route_max_attempts()

Maximum total number of model-routing attempts before the router gives
up and surfaces the last error. Defaults to 15. Counts every model
switch plus every retry within a model. Independent of
C<max_retries>, C<max_rate_limit_retries>, and C<max_server_retries>.

Returns: Positive integer (1 or more).

=cut

sub get_route_max_attempts {
    my ($self) = @_;
    my $n = $self->{config}->{route_max_attempts};
    return 15 unless defined $n && $n =~ /^\d+$/ && $n >= 1;
    return $n;
}

=head2 set_route_max_attempts($n)

Set the maximum total number of model-routing attempts.

Arguments:
  $n - Positive integer (1 or more).

Returns: 1 on success.

=cut

sub set_route_max_attempts {
    my ($self, $n) = @_;
    $self->{config}->{route_max_attempts} = ($n && $n =~ /^\d+$/ && $n >= 1) ? $n : 15;
    $self->{user_set}->{route_max_attempts} = 1;
    return 1;
}

=head2 get_route_wait_for_rate_limits()

Whether the model router should wait for per-provider rate-limit
cooldowns to expire before routing to a rate-limited provider. When on
(default), a provider that returned 429 is remembered and the router
waits for its cooldown to expire before trying it again. When off, the
router cycles providers immediately (original behavior).

Returns: 0 or 1.

=cut

sub get_route_wait_for_rate_limits {
    my ($self) = @_;
    return $self->{config}->{route_wait_for_rate_limits} // 1 ? 1 : 0;
}

=head2 set_route_wait_for_rate_limits($on)

Toggle whether the model router waits for per-provider rate-limit
cooldowns before routing to a rate-limited provider.

Arguments:
  $on - Truthy to enable, falsy to disable.

Returns: 1 on success.

=cut

sub set_route_wait_for_rate_limits {
    my ($self, $on) = @_;
    $self->{config}->{route_wait_for_rate_limits} = $on ? 1 : 0;
    $self->{user_set}->{route_wait_for_rate_limits} = 1;
    return 1;
}

=head2 Retry and transport settings

The retry loop reads these through the getters below rather than through
C<get()> directly, because a typo in the config file must not turn into a
zero-second backoff, a NaN sleep, or an attempt budget of "-1".

Defaults live in L<CLIO::Core::API::RetryPolicy> so the retry policy, the
config layer, and the error handler cannot drift apart.

=cut

=head2 _setting_number($key, $default)

Read a non-negative number from configuration. Anything non-numeric or
negative falls back to C<$default>.

=cut

sub _setting_number {
    my ($self, $key, $default) = @_;

    my $value = $self->{config}->{$key};
    return $default unless defined $value;
    return $default unless $value =~ /^\d+(?:\.\d+)?$/;
    return $value + 0;
}

=head2 _setting_count($key, $default)

Read a non-negative integer from configuration. Used for attempt budgets,
where 0 has a meaning (unlimited) and everything else must be a whole
number of retries.

=cut

sub _setting_count {
    my ($self, $key, $default) = @_;

    my $value = $self->{config}->{$key};
    return $default unless defined $value && $value =~ /^\d+$/;
    return $value + 0;
}

=head2 get_retry_max_attempts()

Retries for errors that do not fall into the transient or rate-limit
classes (malformed tool JSON, unrecognized 400s, and similar). Default 3.

Returns: Number of retries, 0 or more.

=cut

sub get_retry_max_attempts {
    my ($self) = @_;

    return $self->_setting_count('retry_max_attempts',
        CLIO::Core::API::RetryPolicy::DEFAULT_MAX_ATTEMPTS());
}

=head2 get_retry_max_server_attempts()

Retries for transient errors: 5xx, connection failures, upstream timeouts,
truncated streams. Default 0, meaning retry until the request succeeds or
the user interrupts.

Returns: Number of retries; 0 means unlimited.

=cut

sub get_retry_max_server_attempts {
    my ($self) = @_;

    return $self->_setting_count('retry_max_server_attempts',
        CLIO::Core::API::RetryPolicy::DEFAULT_MAX_SERVER_ATTEMPTS());
}

=head2 get_retry_max_rate_limit_attempts()

Retries for rate limits and local concurrency limits. Default 0, meaning
keep waiting until the provider lets the request through.

Returns: Number of retries; 0 means unlimited.

=cut

sub get_retry_max_rate_limit_attempts {
    my ($self) = @_;

    return $self->_setting_count('retry_max_rate_limit_attempts',
        CLIO::Core::API::RetryPolicy::DEFAULT_MAX_RATE_LIMIT_ATTEMPTS());
}

=head2 get_retry_max_delay()

Ceiling on one transient-error wait, in seconds. Default 300.

Returns: Number of seconds.

=cut

sub get_retry_max_delay {
    my ($self) = @_;

    return $self->_setting_number('retry_max_delay',
        CLIO::Core::API::RetryPolicy::DEFAULT_MAX_DELAY());
}

=head2 get_retry_rate_limit_max_delay()

Ceiling on one rate-limit wait, in seconds. Default 900.

Returns: Number of seconds.

=cut

sub get_retry_rate_limit_max_delay {
    my ($self) = @_;

    return $self->_setting_number('retry_rate_limit_max_delay',
        CLIO::Core::API::RetryPolicy::DEFAULT_RATE_LIMIT_MAX_DELAY());
}

=head2 get_retry_jitter()

Fractional jitter applied to computed waits, clamped to 0..0.5. Default
0.2. Zero disables jitter.

Returns: Jitter fraction.

=cut

sub get_retry_jitter {
    my ($self) = @_;

    my $jitter = $self->_setting_number('retry_jitter',
        CLIO::Core::API::RetryPolicy::DEFAULT_JITTER());
    return 0 if $jitter < 0;
    return 0.5 if $jitter > 0.5;
    return $jitter;
}

=head2 get_http_connect_timeout()

Seconds one attempt may spend opening a socket. Default 10.

Returns: Positive number of seconds.

=cut

sub get_http_connect_timeout {
    my ($self) = @_;

    my $value = $self->_setting_number('http_connect_timeout',
        CLIO::Core::API::RetryPolicy::DEFAULT_CONNECT_TIMEOUT());
    return $value > 0
        ? $value
        : CLIO::Core::API::RetryPolicy::DEFAULT_CONNECT_TIMEOUT();
}

=head2 get_http_stall_timeout()

Seconds a transfer may sit idle before it is abandoned. Default 0, which
disables the ceiling.

Returns: Number of seconds; 0 disables.

=cut

sub get_http_stall_timeout {
    my ($self) = @_;

    return $self->_setting_number('http_stall_timeout',
        CLIO::Core::API::RetryPolicy::DEFAULT_STALL_TIMEOUT());
}

=head2 delete_model_alias($name)

Remove a model alias. Returns 1 if deleted, 0 if not found.

=cut

sub delete_model_alias {
    my ($self, $name) = @_;
    
    my $aliases = $self->{config}->{model_aliases} || {};
    return 0 unless exists $aliases->{lc($name)};
    
    delete $aliases->{lc($name)};
    $self->{user_set}->{model_aliases} = 1;
    
    return 1;
}

=head2 list_model_aliases

Return hash of all model aliases (name => model).

=cut

sub list_model_aliases {
    my ($self) = @_;
    
    return %{$self->{config}->{model_aliases} || {}};
}

=head2 set_model_route($name, $models)

Save a named sequential model routing profile as a plain arrayref.

Arguments:
  $name    - Route name
  $models  - Arrayref of model strings

Returns: 1 on success.

For extended route-aware configs, use C<set_model_route_config> instead.

=cut

sub set_model_route {
    my ($self, $name, $models) = @_;
    return 0 unless $name && $models && ref($models) eq 'ARRAY';
    $self->{config}->{model_routes} ||= {};
    $self->{config}->{model_routes}{lc($name)} = $models;
    $self->{user_set}->{model_routes} = 1;
    return 1;
}

=head2 delete_model_route($name)

Remove a named model routing profile. Returns 1 if deleted, 0 if not found.

=cut

sub delete_model_route {
    my ($self, $name) = @_;
    return 0 unless $name;
    my $routes = $self->{config}->{model_routes} || {};
    return 0 unless exists $routes->{lc($name)};
    delete $routes->{lc($name)};
    $self->{user_set}->{model_routes} = 1;
    return 1;
}

=head2 list_model_routes

Return hash of all routing profiles. Values may be ARRAY refs sequential
or HASH refs (extended route-aware configs).

=cut

sub list_model_routes {
    my ($self) = @_;
    my $routes = $self->{config}->{model_routes} || {};
    return %$routes;
}

=head2 get_model_route

Get a named model routing profile. Handles both sequential (ARRAY ref) and
extended (HASH ref) route formats.

For sequential routes, returns the arrayref of model strings.
For extended routes, returns the C<models> array from the route config
hashref. Returns undef if the route does not exist or has no models.

=cut

sub get_model_route {
    my ($self, $name) = @_;
    return unless $name;
    my $routes = $self->{config}->{model_routes} || {};
    my $route = $routes->{lc($name)};
    return undef unless defined $route;

    # Legacy format: plain arrayref of model strings.
    return $route if ref($route) eq 'ARRAY';

    # Extended format: hashref with a 'models' key.
    if (ref($route) eq 'HASH') {
        my $models = $route->{models};
        return $models if ref($models) eq 'ARRAY' && @$models;
    }

    return undef;
}

=head2 get_model_route_config($name)

Get the full configuration of a named route, normalized to a hashref.

For sequential arrayref routes, returns:
  { strategy => 'sequential', models => [original model list] }

For extended hashref routes, returns a dclone of the stored config so
callers can mutate it without leaking state into the Config singleton.

Returns undef if the route does not exist.

=cut

sub get_model_route_config {
    my ($self, $name) = @_;
    return unless $name;
    my $routes = $self->{config}->{model_routes} || {};
    my $route = $routes->{lc($name)};
    return undef unless defined $route;

    if (ref($route) eq 'ARRAY') {
        # Legacy route: normalize to the extended structure.
        return {
            strategy => 'sequential',
            models   => [ @$route ],
        };
    }

    if (ref($route) eq 'HASH') {
        require Storable;
        return Storable::dclone($route);
    }

    return undef;
}

=head2 set_model_route_config($name, $config)

Save an extended route configuration as a hashref.

Arguments:
  $name   - Route name
  $config - Hashref with keys like strategy, models, roles, default_role,
            fallbacks, intelligent, constraints

Returns: 1 on success.

=cut

sub set_model_route_config {
    my ($self, $name, $config) = @_;
    return 0 unless $name && $config && ref($config) eq 'HASH';
    my $routes = $self->{config}->{model_routes} ||= {};
    $routes->{lc($name)} = $config;
    $self->{user_set}->{model_routes} = 1;
    return 1;
}

=head2 get_route_strategy($name)

Get the routing strategy for a named route.

Returns: 'sequential' for plain arrayref routes, or the configured strategy
('role-aware', 'intelligent', etc.) for extended routes. Returns undef
if the route does not exist.

=cut

sub get_route_strategy {
    my ($self, $name) = @_;
    return unless $name;
    my $routes = $self->{config}->{model_routes} || {};
    my $route = $routes->{lc($name)};
    return undef unless defined $route;

    if (ref($route) eq 'ARRAY') {
        return 'sequential';
    }
    if (ref($route) eq 'HASH') {
        return $route->{strategy} || 'sequential';
    }
    return 'sequential';
}

=head2 get_route_active_role / set_route_active_role

Track the currently active work role for an active role-aware route.
This is transient runtime state (per-turn) and is NOT persisted across
sessions. The WorkflowOrchestrator sets it at the start of each turn
after role resolution.

=cut

sub get_route_active_role {
    my ($self) = @_;
    return $self->{config}->{route_active_role};
}

sub set_route_active_role {
    my ($self, $role) = @_;
    # Deliberately do NOT mark as user_set — this is runtime state.
    $self->{config}->{route_active_role} = $role;
    return 1;
}

=head2 get_all

Get the entire configuration hash

=cut

sub get_all {
    my ($self) = @_;
    
    return $self->{config};
}

=head2 agent_name

Return the agent display name. Defaults to "CLIO" unless overridden
by the CLIO_AGENT_NAME environment variable (used by host applications
to rebrand the interface).

=cut

sub agent_name {
    return $ENV{CLIO_AGENT_NAME} || 'CLIO';
}

=head2 display

Display current configuration (with masked API key)

Shows current provider, settings, and which values are user-set vs provider defaults.

=cut

sub display {
    my ($self) = @_;
    
    my $config = $self->{config};
    
    my @lines;
    
    push @lines, "Current Configuration:";
    push @lines, box_char('hhorizontal') x 54;
    
    my $current_provider = $config->{provider} || 'openai';
    my $key = $config->{api_key};
    my $key_display = '(not set)';
    
    # Check for GitHub token
    if ($current_provider eq 'github_copilot') {
        # Check for GitHub Copilot token
        require CLIO::Core::GitHubAuth;
        my $gh_auth = CLIO::Core::GitHubAuth->new(debug => $self->{debug});
        if ($gh_auth->is_authenticated()) {
            my $token = $gh_auth->get_copilot_token();
            $key_display = $token ? 
                substr($token, 0, 8) . '...' . substr($token, -4) : 
                '(GitHub authenticated)';
        }
    } elsif ($key) {
        $key_display = substr($key, 0, 8) . '...' . substr($key, -4);
    }
    
    push @lines, sprintf("API Key:   %s%s", 
        $key_display,
        $self->{user_set}->{api_key} ? ' (user-set)' : '');
    
    # API Base - show if user-set or from provider
    push @lines, sprintf("API Base:  %s%s", 
        $config->{api_base} || '(not set)',
        $self->{user_set}->{api_base} ? ' (user-set)' : ' (from provider)');
    
    # Model - show if user-set or from provider
    push @lines, sprintf("Model:     %s%s", 
        $config->{model} || '(not set)',
        $self->{user_set}->{model} ? ' (user-set)' : ' (from provider)');
    
    # Log Level
    push @lines, sprintf("Log Level: %s", $config->{log_level} || 'ERROR');
    
    # Current Provider
    push @lines, sprintf("Provider:  %s%s", 
        $current_provider,
        $self->{user_set}->{provider} ? ' (user-set)' : ' (default)');
    
    # Available providers from Providers.pm
    push @lines, "";
    push @lines, "Available Providers:";
    push @lines, box_char('hhorizontal') x 54;
    
    for my $provider (list_providers()) {
        my $provider_config = get_provider($provider);
        my $marker = ($provider eq $current_provider) ? '* ' : '  ';
        push @lines, sprintf("%s%-15s  %s", 
            $marker,
            $provider, 
            $provider_config->{api_base}
        );
    }
    
    return join("\n", @lines);
}

=head2 _get_copilot_user_api_endpoint

Get the user-specific GitHub Copilot API endpoint from CopilotUserAPI.
This ensures we use the correct endpoint (e.g., api.individual.githubcopilot.com)
instead of the generic api.githubcopilot.com.

Returns:
- String: User-specific API endpoint URL
- undef: If unable to fetch or not applicable

=cut

sub _get_copilot_user_api_endpoint {
    my ($self) = @_;
    
    my $endpoint;
    eval {
        require CLIO::Core::CopilotUserAPI;
        my $user_api = CLIO::Core::CopilotUserAPI->new(debug => $self->{debug} || 0);
        
        # Try cached data first (no API call), fall back to fresh fetch
        my $user_data = $user_api->get_cached_user() || $user_api->fetch_user();
        if ($user_data) {
            $endpoint = $user_data->get_api_endpoint();
        }
    };
    if ($@) {
        log_debug('Config', "Could not get user-specific Copilot endpoint: $@");
    }
    
    return $endpoint;
}

1;

__END__

=head1 USAGE

    use CLIO::Core::Config;
    
    my $config = CLIO::Core::Config->new(debug => 1);
    
    # Get values
    my $api_key = $config->get('api_key');
    my $model = $config->get('model');
    
    # Set values
    $config->set('model', 'gpt-4-turbo');
    $config->set_provider('openai');  # Quick switch
    
    # Save to file
    $config->save();
    
    # Display
    print $config->display();

=head1 AUTHOR

Fewtarius

=cut

1;
