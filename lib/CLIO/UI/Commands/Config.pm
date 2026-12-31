# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::UI::Commands::Config;

use strict;
use warnings;
use utf8;
use parent 'CLIO::UI::Commands::Base';

use Carp qw(croak);
use CLIO::UI::Terminal qw(box_char);
use File::Spec;
use CLIO::Util::PathResolver qw(expand_tilde);

=head1 NAME

CLIO::UI::Commands::Config - Configuration commands for CLIO

=head1 SYNOPSIS

  use CLIO::UI::Commands::Config;
  
  my $config_cmd = CLIO::UI::Commands::Config->new(
      chat => $chat_instance,
      config => $config,
      session => $session,
      debug => 0
  );
  
  # Handle /config commands
  $config_cmd->handle_config_command('show');
  $config_cmd->handle_loglevel_command('DEBUG');
  $config_cmd->handle_style_command('set', 'dark');
  $config_cmd->handle_theme_command('list');

=head1 DESCRIPTION

Handles all configuration-related commands including:
- /config show|set|save|load|workdir|loglevel
- /loglevel - Log level management
- /style - Color scheme management
- /theme - Output template management

Extracted from Chat.pm to improve maintainability.

=cut

sub new {
    my ($class, %args) = @_;
    
    my $self = {
        chat => $args{chat} || croak "chat instance required",
        debug => $args{debug} // 0,
    };
    
    # Assign object references separately
    $self->{config} = $args{config};
    $self->{session} = $args{session};
    
    bless $self, $class;
    return $self;
}


=head2 handle_config_command(@args)

Main dispatcher for /config commands.

=cut

sub handle_config_command {
    my ($self, @args) = @_;
    
    unless ($self->{config}) {
        $self->display_error_message("Configuration system not available");
        return;
    }
    
    my $action = $args[0] || '';
    # // not || so that a literal 0 survives. "set retry_jitter 0" was
    # arriving as an empty value and being rejected as a usage error.
    my $arg1 = $args[1] // '';
    my $arg2 = $args[2] // '';
    # Multi-word values ("set editor code --wait") join with a space.
    $arg2 .= ' ' . join(' ', @args[3 .. $#args]) if @args > 3;
    
    $action = lc($action);
    
    # /config (no args) - show help
    if ($action eq '' || $action eq 'help') {
        $self->_display_config_help();
        return;
    }
    
    # /config show - display global config
    if ($action eq 'show') {
        $self->show_global_config();
        return;
    }
    
    # /config set <key> <value> - set a config value
    if ($action eq 'set') {
        $self->_handle_config_set($arg1, $arg2);
        return;
    }
    
    # /config save - save configuration
    if ($action eq 'save') {
        my $theme_mgr = $self->{chat}->{theme_mgr};
        my $current_style = $theme_mgr->get_current_style();
        my $current_theme = $theme_mgr->get_current_theme();
        
        $self->{config}->set('style', $current_style);
        $self->{config}->set('theme', $current_theme);
        require Cwd;
        $self->{config}->set('working_directory', Cwd::getcwd());
        
        if ($self->{config}->save()) {
            $self->display_system_message("Configuration saved successfully");
        } else {
            $self->display_error_message("Failed to save configuration");
        }
        return;
    }
    
    # /config load - reload configuration
    if ($action eq 'load') {
        $self->{config}->load();
        $self->display_system_message("Configuration reloaded");
        return;
    }
    
    # /config workdir [path] - get/set working directory
    if ($action eq 'workdir') {
        if ($arg1) {
            # Set working directory
            my $dir = $arg1;
            $dir = expand_tilde($dir);
            
            unless (-d $dir) {
                $self->display_error_message("Directory does not exist: $dir");
                return;
            }
            
            require Cwd;
            $dir = Cwd::abs_path($dir);
            
            if ($self->{session} && $self->{session}->state()) {
                my $state = $self->{session}->state();
                $state->{working_directory} = $dir;
                $self->{session}->save();
                $self->display_system_message("Working directory set to: $dir");
            } else {
                $self->display_error_message("No active session");
            }
        } else {
            # Show working directory
            require Cwd;
            my $dir = '.';
            if ($self->{session} && $self->{session}->state()) {
                $dir = $self->{session}->state()->{working_directory} || Cwd::getcwd();
            }
            $self->display_system_message("Working directory: $dir");
        }
        return;
    }
    
    # /config loglevel [level] - get/set log level
    if ($action eq 'loglevel') {
        $self->handle_loglevel_command($arg1);
        return;
    }
    
    # Unknown action
    $self->display_error_message("Unknown action: /config $action");
    $self->_display_config_help();
}

=head2 _display_config_help

Display help for /config commands using unified style.

=cut

sub _display_config_help {
    my ($self) = @_;
    
    $self->display_command_header("CONFIG");
    
    $self->display_section_header("COMMANDS");
    $self->display_command_row("/config show", "Display global configuration", 35);
    $self->display_command_row("/config set <key> <value>", "Set a configuration value (saved immediately)", 35);
    $self->display_command_row("/config save", "Save UI state: cwd, style, theme", 35);
    $self->display_command_row("/config load", "Reload from disk", 35);
    $self->display_command_row("/config workdir [path]", "Get or set working directory for this session", 35);
    $self->display_command_row("/config loglevel [level]", "Get or set log level", 35);
    $self->writeline("", markdown => 0);

    # Generated from the same table /config set validates against, so a
    # documented key is always a working key.
    my $specs = $self->_config_key_specs();
    my @groups = (
        ['ui',       'UI AND DISPLAY'],
        ['runtime',  'TERMINAL'],
        ['security', 'SECURITY'],
        ['network',  'NETWORK AND RETRIES'],
        ['tools',    'TOOLS AND SKILLS'],
        ['sessions', 'SESSIONS AND FILES'],
    );

    for my $group (@groups) {
        my ($id, $title) = @$group;
        my @keys = sort grep { ($specs->{$_}{group} // '') eq $id } keys %$specs;
        next unless @keys;
        $self->display_section_header($title);
        for my $key (@keys) {
            $self->display_key_value($key, $specs->{$key}{desc}, 25);
        }
        $self->writeline("", markdown => 0);
    }
    
    $self->display_section_header("REDACTION LEVELS");
    $self->display_key_value("strict", "Redact all (PII + crypto + API keys + tokens)", 25);
    $self->display_key_value("standard", "Same as strict", 25);
    $self->display_key_value("api_permissive", "Allow API keys/tokens (PII + crypto redacted)", 25);
    $self->display_key_value("pii", "Only redact PII", 25);
    $self->display_key_value("off", "No redaction (use with caution)", 25);
    $self->writeline("", markdown => 0);
    
    $self->display_section_header("COMMAND SECURITY LEVELS");
    $self->display_key_value("relaxed", "Block destructive commands; script writes still prompt (reported low)", 25);
    $self->display_key_value("standard", "Prompt for high-risk commands (default)", 25);
    $self->display_key_value("strict", "Prompt for all risky commands", 25);
    $self->writeline("", markdown => 0);
    
    $self->display_section_header("EXAMPLES");
    $self->display_command_row("/config set style dark", "Switch to dark color scheme", 35);
    $self->display_command_row("/config set theme compact", "Use compact output theme (see /theme list)", 35);
    $self->display_command_row("/config workdir ~/projects", "Change working directory (this session only)", 35);
    $self->display_command_row("/config set working_directory ~/projects", "Set the default working directory", 35);
    $self->display_command_row("/config set redact_level api_permissive", "Allow API keys in agent output", 35);
    $self->display_command_row("/config set block_credential_egress off", "Send requests even if a configured key is in the body", 35);
    $self->display_command_row("/config set security_level strict", "Prompt for all risky commands", 35);
    $self->display_command_row("/config set sanitize_mode relaxed", "Quiet filtering for binary data work", 35);
    $self->display_command_row("/config set enable_subagents off", "Disable sub-agent tool", 35);
    $self->display_command_row("/config set enable_remote off", "Disable remote execution tool", 35);
    $self->display_command_row("/config set log_level ERROR", "Set log level (ERROR/WARNING/INFO/DEBUG)", 35);
    $self->display_command_row("/config set auto_discover_skills off", "Hide skill catalog and disable skill_operations tool", 35);
    $self->display_command_row("/config set show_banner off", "Suppress the startup banner", 35);
    $self->display_command_row("/config set session_replay off", "Disable history replay on resume/switch", 35);
    $self->display_command_row("/config set session_replay_max 200", "Set max messages to replay", 35);
    $self->display_command_row("/config set retry_max_delay 120", "Cap one retry wait at 2 minutes", 35);
    $self->display_command_row("/config set retry_jitter 0", "Make retry waits deterministic", 35);
    $self->display_command_row("/config set http_connect_timeout 5", "Fail a dead connect in 5s", 35);
    $self->display_command_row("/config set http_proxy http://host:8080", "Route API and web requests through a proxy", 35);
    $self->display_command_row("/config set http_proxy none", "Clear the proxy", 35);
    $self->display_command_row("/config set disabled_tools web_search,fetch_url", "Hide specific tools", 35);
    $self->writeline("", markdown => 0);
    
    $self->display_section_header("TIPS");
    $self->display_tip("For API settings, use /api set");
    $self->display_tip("terminal_autodetect detects vim, nano, GPG, ssh, etc.");
    $self->display_tip("Use api_permissive when agent needs to work with API tokens");
    $self->display_tip("Keys marked with a restart note take effect on the next session start");
    $self->display_tip("Retry and connection settings take effect on the next request");
    $self->display_tip("Every /config set value is written to disk immediately");
    $self->writeline("", markdown => 0);
}

=head2 _handle_config_set

Handle /config set <key> <value>

=cut

sub _handle_config_set {
    my ($self, $key, $value) = @_;
    
    $key = lc($key || '');
    
    unless ($key) {
        $self->display_error_message("Usage: /config set <key> <value>");
        $self->writeline("Keys: " . join(', ', sort keys %{$self->_config_key_specs()}), markdown => 0);
        return;
    }

    # Aliases: /config set workdir and /config workdir are the same
    # setting, so they must not take different code paths.
    $key = 'working_directory' if $key eq 'workdir';

    unless (defined $value && $value ne '') {
        $self->display_error_message("Usage: /config set $key <value>");
        return;
    }

    my $specs = $self->_config_key_specs();
    my $spec  = $specs->{$key};

    unless ($spec) {
        $self->display_error_message("Unknown config key: $key");
        $self->writeline("Allowed keys: " . join(', ', sort keys %$specs), markdown => 0);
        $self->writeline("Run /config help for descriptions.", markdown => 0);
        return;
    }

    # Validate and normalize by declared type. Every key goes through
    # this, so a key cannot be advertised and then rejected.
    my ($ok, $normalized, $error) = $self->_validate_config_value($key, $spec, $value);
    unless ($ok) {
        $self->display_error_message($error);
        return;
    }
    $value = $normalized;

    # Keys that act on live objects rather than the config hash.
    if ($spec->{type} eq 'theme_style') {
        my $theme_mgr = $self->{chat}->{theme_mgr};
        if ($theme_mgr->set_style($value)) {
            if ($self->{session} && $self->{session}->state()) {
                $self->{session}->state()->{style} = $value;
                $self->{session}->save();
            }
            $self->{config}->set('style', $value);
            $self->{config}->save();
            $self->display_system_message("Style set to: $value");
        } else {
            $self->display_error_message("Style '$value' not found. Use /style list to see available styles.");
        }
        return;
    }

    if ($spec->{type} eq 'theme') {
        my $theme_mgr = $self->{chat}->{theme_mgr};
        if ($theme_mgr->set_theme($value)) {
            if ($self->{session} && $self->{session}->state()) {
                $self->{session}->state()->{theme} = $value;
                $self->{session}->save();
            }
            $self->{config}->set('theme', $value);
            $self->{config}->save();
            $self->display_system_message("Theme set to: $value");
        } else {
            $self->display_error_message("Theme '$value' not found. Use /theme list to see available themes.");
        }
        return;
    }

    if ($key eq 'working_directory') {
        $self->{config}->set('working_directory', $value);
        $self->{config}->save();
        $self->display_system_message("Global working directory set to: $value");
        if ($self->{session} && $self->{session}->state()) {
            $self->{session}->state()->{working_directory} = $value;
            $self->{session}->save();
            $self->display_info_message("Applied to the current session too.");
        }
        $self->display_info_message("New sessions still start in the launch directory; use /config workdir for the current session only.");
        return;
    }

    if ($key eq 'sanitize_mode') {
        # Applied to the running filter as well as persisted.
        eval {
            require CLIO::Util::TextSanitizer;
            CLIO::Util::TextSanitizer::set_sanitize_mode($value);
        };
    }

    if ($key eq 'log_level') {
        $ENV{CLIO_LOG_LEVEL} = $value;
    }

    $self->{config}->set($key, $value);
    unless ($self->{config}->save()) {
        $self->display_error_message("Failed to save $key to the config file");
        return;
    }

    $self->display_system_message(sprintf("%s set to: %s", $spec->{label}, $self->_format_config_value($spec, $value)));

    # Consequences the user should know about.
    $self->display_info_message($spec->{note}) if $spec->{note};
    if ($spec->{restart}) {
        $self->display_info_message("Takes effect on the next session start.");
    }
    if ($key eq 'block_credential_egress' && !$value) {
        $self->display_info_message("WARNING: this is the check that keeps a copied key from reaching an aggregator endpoint");
    }
    if ($key eq 'redact_level' && $value eq 'off') {
        $self->display_info_message("WARNING: All secrets and PII may be exposed to the AI and logs");
    }
    if ($key eq 'security_level' && $value eq 'relaxed') {
        $self->display_info_message("WARNING: Network and credential access commands run without a prompt");
    }
}

=head2 _config_key_specs()

Return the table of settable /config keys.

One table drives three things that previously drifted: /config set
validation, the "unknown key" listing, and the SETTABLE KEYS section of
/config help. Add a key here and it appears in all three.

Spec fields:
  type    - bool | count | number | jitter | enum | dir | list | string |
            theme_style | theme
  label   - name used in the confirmation message
  desc    - one-line description for /config help
  group   - help section: ui | runtime | security | network | tools | sessions
  values  - allowed values (enum)
  min/max - numeric bounds
  note    - extra line printed after setting the value
  restart - value applies on the next session start

=cut

my %CONFIG_KEY_SPECS;

=head2 settable_keys (Class)

Return the canonical /config set key names.

Usable as a class method (C<< CLIO::UI::Commands::Config->settable_keys >>)
so tab completion and tests can read the table without building a
command object.

=cut

sub settable_keys {
    my $self = shift;
    return sort keys %{ $self->_config_key_specs() };
}

sub _config_key_specs {
    my ($self) = @_;

    return \%CONFIG_KEY_SPECS if %CONFIG_KEY_SPECS;

    %CONFIG_KEY_SPECS = (
        style => {
            type => 'theme_style', group => 'ui', label => 'Style',
            desc => 'UI color scheme (see /style list)',
        },
        theme => {
            type => 'theme', group => 'ui', label => 'Theme',
            desc => 'Banner and template theme (see /theme list)',
        },
        show_banner => {
            type => 'bool', group => 'ui', label => 'Startup banner',
            desc => 'Display the startup banner (--no-banner overrides once)',
        },
        session_replay => {
            type => 'bool', group => 'ui', label => 'Session replay',
            desc => 'Render history when resuming or switching sessions',
        },
        session_replay_max => {
            type => 'count', group => 'ui', label => 'Session replay limit',
            desc => 'Messages replayed before paginating (0 = unlimited)',
        },
        log_level => {
            type => 'enum', group => 'ui', label => 'Log level',
            values => [qw(ERROR WARNING INFO DEBUG)], upper => 1,
            desc => 'Log verbosity',
        },
        working_directory => {
            type => 'dir', group => 'ui', label => 'Working directory',
            desc => 'Project directory (/config workdir sets it for this session only)',
        },
        terminal_passthrough => {
            type => 'bool', group => 'runtime', label => 'Terminal passthrough',
            desc => 'Force direct terminal access; agent sees exit codes only',
            note => 'Direct access hides command output from the agent.',
        },
        terminal_autodetect => {
            type => 'bool', group => 'runtime', label => 'Terminal autodetect',
            desc => 'Route full-screen commands (vim, less, top, tmux, gpg) through the terminal',
        },
        redact_level => {
            type => 'enum', group => 'security', label => 'Redaction level',
            values => [qw(strict standard api_permissive pii off)],
            desc => 'Secret/PII redaction: strict, standard, api_permissive, pii, off',
        },
        block_credential_egress => {
            type => 'bool', group => 'security', label => 'Credential egress check',
            desc => 'Refuse requests whose body contains a configured API key',
        },
        security_level => {
            type => 'enum', group => 'security', label => 'Command security level',
            values => [qw(relaxed standard strict)],
            desc => 'Command risk prompts: relaxed, standard, strict',
        },
        sanitize_mode => {
            type => 'enum', group => 'security', label => 'Sanitize mode',
            values => [qw(strict relaxed)],
            desc => 'Invisible-character filter: strict warns, relaxed filters silently',
        },
        auto_allow_paths => {
            type => 'string', group => 'security', label => 'Auto-allowed paths',
            desc => 'Comma-separated directories writable without a prompt (default /tmp; empty disables)',
        },
        http_proxy => {
            type => 'string', group => 'network', label => 'HTTP proxy',
            desc => 'Proxy URL for API and web requests (empty string to clear)',
        },
        retry_max_attempts => {
            type => 'count', group => 'network', label => 'Max retry attempts',
            desc => 'Total attempts for a transient failure (default 3)',
        },
        retry_max_server_attempts => {
            type => 'count', group => 'network', label => 'Max server-error attempts',
            desc => 'Attempts for 5xx responses (0 = unlimited, default 0)',
        },
        retry_max_rate_limit_attempts => {
            type => 'count', group => 'network', label => 'Max rate-limit attempts',
            desc => 'Attempts for 429 responses (0 = unlimited, default 0)',
        },
        retry_max_delay => {
            type => 'number', group => 'network', label => 'Retry delay cap',
            desc => 'Ceiling on one transient-error wait, seconds (default 300)',
        },
        retry_rate_limit_max_delay => {
            type => 'number', group => 'network', label => 'Rate-limit delay cap',
            desc => 'Ceiling on one rate-limit wait, seconds (default 900)',
        },
        retry_jitter => {
            type => 'jitter', group => 'network', label => 'Retry jitter',
            desc => 'Fractional jitter on computed waits, 0 to 0.5 (default 0.2)',
        },
        http_connect_timeout => {
            type => 'number', group => 'network', label => 'Connect timeout',
            desc => 'Seconds to open one connection (default 10)',
        },
        http_stall_timeout => {
            type => 'count', group => 'network', label => 'Stall timeout',
            desc => 'Seconds a stalled transfer may idle (0 = disabled)',
        },
        anthropic_auth_style => {
            type => 'enum', group => 'network', label => 'Anthropic auth style',
            desc => 'How the Anthropic credential is sent: auto, bearer, or x-api-key',
            values => [qw(auto bearer x-api-key)],
        },
        anthropic_version => {
            type => 'string', group => 'network', label => 'Anthropic API version',
            desc => 'anthropic-version header for Anthropic endpoints (YYYY-MM-DD; empty uses the per-host default)',
        },
        enable_subagents => {
            type => 'bool', group => 'tools', label => 'Sub-agents',
            desc => 'Expose the agent tool for spawning sub-agents',
            restart => 1,
        },
        enable_remote => {
            type => 'bool', group => 'tools', label => 'Remote execution',
            desc => 'Expose the remote execution tool',
            restart => 1,
        },
        auto_discover_skills => {
            type => 'bool', group => 'tools', label => 'Skill auto-discovery',
            desc => 'Inject the installed skill catalog and expose the skill tool',
            restart => 1,
        },
        auto_create_skills => {
            type => 'bool', group => 'tools', label => 'Skill auto-create',
            desc => 'Let the agent write reusable skills after substantial work',
        },
        enabled_tools => {
            type => 'list', group => 'tools', label => 'Enabled tools',
            desc => 'Comma-separated allowlist of tool names (overrides disabled_tools)',
            restart => 1,
        },
        disabled_tools => {
            type => 'list', group => 'tools', label => 'Disabled tools',
            desc => 'Comma-separated list of tool names to hide',
            restart => 1,
        },
        llamacpp_reasoning_control => {
            type => 'bool', group => 'tools', label => 'llama.cpp reasoning control',
            desc => 'Send reasoning_control and use the control endpoint for local servers',
        },
        session_auto_prune => {
            type => 'bool', group => 'sessions', label => 'Session auto-prune',
            desc => 'Delete old sessions at startup',
        },
        session_prune_days => {
            type => 'count', group => 'sessions', label => 'Session prune age',
            desc => 'Delete sessions older than this many days (default 30)',
        },
        session_maintenance_hours => {
            type => 'count', group => 'sessions', label => 'Prune interval',
            desc => 'Run the prune pass at most this often, in hours (default 24)',
        },
        session_vault_days => {
            type => 'count', group => 'sessions', label => 'Undo snapshot age',
            desc => 'Delete file-undo snapshots older than this many days (default 7)',
        },
        file_umask => {
            type => 'octal', group => 'sessions', label => 'File umask',
            desc => 'Permissions removed from new files (octal, e.g. 022, 077)',
        },
        editor => {
            type => 'string', group => 'sessions', label => 'Editor',
            desc => 'Editor used by /edit and editor-based commands',
        },
    );

    return \%CONFIG_KEY_SPECS;
}

=head2 _validate_config_value($key, $spec, $raw)

Validate and normalize one value against its spec.

Returns: (1, $normalized) on success, (0, undef, $error) on failure.

=cut

sub _validate_config_value {
    my ($self, $key, $spec, $raw) = @_;

    my $type = $spec->{type};

    if ($type eq 'bool') {
        return (1, 1) if $raw =~ /^(true|1|yes|on)$/i;
        return (1, 0) if $raw =~ /^(false|0|no|off)$/i;
        return (0, undef, "Invalid boolean value for $key: $raw. Use on/off, true/false, yes/no, 1/0.");
    }

    if ($type eq 'enum') {
        my $candidate = $spec->{upper} ? uc($raw) : lc($raw);
        my %valid = map { ($spec->{upper} ? uc($_) : lc($_)) => $_ } @{$spec->{values}};
        return (0, undef, "Invalid $key: $raw. Valid values: " . join(', ', @{$spec->{values}}))
            unless exists $valid{$candidate};
        return (1, $valid{$candidate});
    }

    if ($type eq 'count') {
        return (0, undef, "Invalid $key: $raw. Must be a whole number >= 0.") unless $raw =~ /^\d+$/;
        return (1, int($raw));
    }

    if ($type eq 'number') {
        return (0, undef, "Invalid $key: $raw. Must be a positive number.") unless $raw =~ /^\d+(?:\.\d+)?$/;
        return (0, undef, "Invalid $key: $raw. Must be greater than 0.") unless $raw > 0;
        return (1, $raw + 0);
    }

    if ($type eq 'jitter') {
        return (0, undef, "Invalid $key: $raw. Must be a number between 0 and 0.5.") unless $raw =~ /^\d*(?:\.\d+)?$/ && length $raw;
        return (0, undef, "Invalid $key: $raw. Must be between 0 and 0.5.") if $raw < 0 || $raw > 0.5;
        return (1, $raw + 0);
    }

    if ($type eq 'octal') {
        return (0, undef, "Invalid $key: $raw. Must be octal digits, e.g. 022 or 077.")
            unless $raw =~ /^[0-7]{1,4}$/;
        return (1, oct($raw));
    }

    if ($type eq 'dir') {
        require CLIO::Util::InputHelpers;
        my ($valid, $result) = CLIO::Util::InputHelpers::validate_directory($raw, 1, 0);
        return (0, undef, $result) unless $valid;
        return (1, $result);
    }

    if ($type eq 'list') {
        my @items = grep { length } map { s/^\s+|\s+$//gr } split /,/, $raw;
        return (0, undef, "Invalid $key: empty list.") unless @items;
        return (1, join(',', @items));
    }

    if ($type eq 'string') {
        # An empty value is how you clear http_proxy/editor, but the
        # dispatcher refuses empty values before we get here. Accept the
        # literal word so clearing stays possible.
        my $value = ($raw eq 'none' || $raw eq 'unset') ? '' : $raw;
        return (1, $value);
    }

    # theme_style / theme are validated by their handler.
    return (1, $raw);
}

=head2 _format_config_value($spec, $value)

Render a stored value for the confirmation message.

=cut

sub _format_config_value {
    my ($self, $spec, $value) = @_;

    my $type = $spec->{type};

    return $value ? 'on' : 'off' if $type eq 'bool';
    return sprintf('%04o', $value) if $type eq 'octal';
    return '(cleared)' if $type eq 'string' && $value eq '';
    return $value;
}


=head2 show_global_config

Display global configuration in formatted view

=cut

sub show_global_config {
    my ($self) = @_;
    
    $self->display_command_header("GLOBAL CONFIGURATION");
    
    # API Settings
    $self->display_section_header("API Settings");
    
    my $provider = $self->{config}->get('provider');
    unless ($provider) {
        my $api_base = $self->{config}->get('api_base') || '';
        my $presets = $self->{config}->get('provider_presets') || {};
        if ($api_base && $presets) {
            for my $p (keys %$presets) {
                if ($presets->{$p}->{base} eq $api_base) {
                    $provider = $p;
                    last;
                }
            }
        }
    }
    $provider ||= 'unknown';
    
    require CLIO::Providers;
    my $model = $self->{config}->get('model') || CLIO::Providers::DEFAULT_MODEL();
    my $api_key = $self->{config}->get('api_key');
    my $api_base = $self->{config}->get('api_base');
    
    # Check for authentication status
    my $auth_status = '[NOT SET]';
    if ($api_key && length($api_key) > 0) {
        $auth_status = '[SET]';
    } elsif ($provider eq 'github_copilot') {
        eval {
            require CLIO::Core::GitHubAuth;
            my $gh_auth = CLIO::Core::GitHubAuth->new(debug => 0);
            my $token = $gh_auth->get_copilot_token();
            if ($token) {
                $auth_status = '[TOKEN]';
            } else {
                $auth_status = '[NO TOKEN - use /login]';
            }
        };
        if ($@) {
            $auth_status = '[NOT SET]';
        }
    }
    
    $self->display_key_value("Provider", $provider, 18);
    $self->display_key_value("Model", $model, 18);
    $self->display_key_value("API Key", $auth_status, 18);
    
    my $display_url = $api_base || '[default]';
    $self->display_key_value("API Base URL", $display_url, 18);
    
    # UI Settings
    $self->writeline("", markdown => 0);
    $self->display_section_header("UI Settings");
    my $style = $self->{config}->get('style') || 'default';
    my $theme = $self->{config}->get('theme') || 'default';
    my $stored_level = $self->{config}->get('log_level') || 'ERROR';
    my $loglevel = $ENV{CLIO_LOG_LEVEL} || $stored_level;
    # ENV wins at runtime, so say so rather than hiding the stored value.
    $loglevel .= " (env override; stored: $stored_level)"
        if $ENV{CLIO_LOG_LEVEL} && uc($ENV{CLIO_LOG_LEVEL}) ne uc($stored_level);

    $self->display_key_value("Color Style", $style, 18);
    $self->display_key_value("Output Theme", $theme, 18);
    $self->display_key_value("Log Level", $loglevel, 18);
    
    # Security Settings
    $self->writeline("", markdown => 0);
    $self->display_section_header("Security");
    
    # Get redact_level
    my $redact_level = $self->{config}->get('redact_level') || 'standard';  # Default
    
    my %level_desc = (
        strict => '(all: PII + crypto + keys + tokens)',
        standard => '(all: PII + crypto + keys + tokens)',
        api_permissive => '(PII + crypto, allows API keys)',
        pii => '(SSN, credit cards, phone, email only)',
        off => '(DISABLED - use with caution)',
    );
    my $redact_display = "$redact_level " . ($level_desc{$redact_level} || '');
    $self->display_key_value("Redact Level", $redact_display, 18);
    
    # Command security level
    my $security_level = $self->{config}->get('security_level') || 'standard';
    my %sec_desc = (
        relaxed  => '(block destructive; scripts scanned, reported low)',
        standard => '(prompt for high-risk commands)',
        strict   => '(prompt for all risky commands)',
    );
    my $security_display = "$security_level " . ($sec_desc{$security_level} || '');
    $self->display_key_value("Security Level", $security_display, 18);
    
    # Sanitize mode
    my $sanitize_mode = $self->{config}->get('sanitize_mode') || 'strict';
    my %san_desc = (
        strict  => '(warn on invisible char injection)',
        relaxed => '(filter silently, for binary data)',
    );
    my $sanitize_display = "$sanitize_mode " . ($san_desc{$sanitize_mode} || '');
    $self->display_key_value("Sanitize Mode", $sanitize_display, 18);
    
    # Sandbox status
    my $sandbox = $self->{config}->get('sandbox') ? 'ACTIVE' : 'off';
    $self->display_key_value("Sandbox", $sandbox, 18);

    # Network and retries. These come from the Config getters so the
    # displayed value is the one the HTTP layer will actually use.
    $self->writeline("", markdown => 0);
    $self->display_section_header("Network");
    my $proxy = $self->{config}->get('http_proxy');
    $proxy = (defined $proxy && length $proxy)
        ? $proxy
        : ($ENV{HTTPS_PROXY} || $ENV{HTTP_PROXY} || $ENV{ALL_PROXY} || '[none]');
    $self->display_key_value("Proxy", $proxy, 18);
    $self->display_key_value("Connect Timeout", $self->{config}->get_http_connect_timeout() . 's', 18);
    my $stall = $self->{config}->get_http_stall_timeout();
    $self->display_key_value("Stall Timeout", ($stall ? "${stall}s" : 'disabled'), 18);
    my $server_attempts = $self->{config}->get_retry_max_server_attempts();
    $self->display_key_value("Server Retries",
        ($server_attempts ? $server_attempts : 'unlimited') . ' (' . $self->{config}->get_retry_max_delay() . 's cap)', 18);
    my $rl_attempts = $self->{config}->get_retry_max_rate_limit_attempts();
    $self->display_key_value("Rate-Limit Retries",
        ($rl_attempts ? $rl_attempts : 'unlimited') . ' (' . $self->{config}->get_retry_rate_limit_max_delay() . 's cap)', 18);
    $self->display_key_value("Retry Jitter", int($self->{config}->get_retry_jitter() * 100) . '%', 18);

    # Feature Switches
    $self->writeline("", markdown => 0);
    $self->display_section_header("Features");
    my $subagents = $self->{config}->get('enable_subagents');
    $subagents = 1 unless defined $subagents;
    my $remote = $self->{config}->get('enable_remote');
    $remote = 1 unless defined $remote;
    my $auto_discover_skills = $self->{config}->get('auto_discover_skills');
    $auto_discover_skills = 1 unless defined $auto_discover_skills;
    $self->display_key_value("Sub-agents", $subagents ? 'enabled' : 'disabled', 18);
    $self->display_key_value("Remote Exec", $remote ? 'enabled' : 'disabled', 18);
    $self->display_key_value("Skill Auto-Discover", $auto_discover_skills ? 'enabled' : 'disabled', 18);
    
    my $session_replay = $self->{config}->get('session_replay');
    $session_replay = 1 unless defined $session_replay;
    $self->display_key_value("Session Replay", $session_replay ? 'enabled' : 'disabled', 18);

    my $auto_create = $self->{config}->get('auto_create_skills');
    $auto_create = 1 unless defined $auto_create;
    $self->display_key_value("Skill Auto-Create", $auto_create ? 'enabled' : 'disabled', 18);

    # Paths
    $self->writeline("", markdown => 0);
    $self->display_section_header("Paths & Files");
    require Cwd;
    # The active session's directory wins over the global default; they
    # are different settings and showing only one of them is how the two
    # get confused for each other.
    my $session_workdir = ($self->{session} && $self->{session}->state())
        ? $self->{session}->state()->{working_directory}
        : undef;
    my $global_workdir = $self->{config}->get('working_directory');
    my $workdir = $session_workdir || $global_workdir || Cwd::getcwd();
    my $config_file = $self->{config}->{config_file};

    $self->display_key_value("Working Dir", $workdir, 18);
    $self->display_key_value("Global Default", ($global_workdir || '[launch directory]'), 18) if $session_workdir;
    $self->display_key_value("Config File", $config_file, 18);
    my $umask = $self->{config}->get('file_umask');
    $self->display_key_value("New File Umask", (defined $umask ? sprintf('%04o', $umask) : '[process]'), 18);
    my $prune = $self->{config}->get('session_auto_prune') ? 'enabled' : 'disabled';
    if ($self->{config}->get('session_auto_prune')) {
        my $days  = $self->{config}->get('session_prune_days') || 30;
        my $hours = $self->{config}->get('session_maintenance_hours') || 24;
        $prune .= " ($days days, checked every ${hours}h)";
    }
    $self->display_key_value("Session Prune", $prune, 18);
    require CLIO::Util::PathResolver;
    $self->display_key_value("Sessions Dir", CLIO::Util::PathResolver::get_sessions_dir(), 18);
    $self->display_key_value("Styles Dir", File::Spec->catdir('.', 'styles'), 18);
    $self->display_key_value("Themes Dir", File::Spec->catdir('.', 'themes'), 18);

    $self->writeline("", markdown => 0);
    $self->display_info_message("Each '/config set' is saved immediately; /config save persists UI state only");
    $self->writeline("", markdown => 0);
}

=head2 show_session_config

Display session-specific configuration

=cut

sub show_session_config {
    my ($self) = @_;
    
    my $state = $self->{session}->state();
    
    $self->writeline("", markdown => 0);
    $self->writeline($self->colorize("SESSION CONFIGURATION", 'DATA'), markdown => 0);
    $self->writeline($self->colorize(box_char("hhorizontal") x 51, "DIM"), markdown => 0);
    $self->writeline("", markdown => 0);
    
    $self->writeline($self->colorize("Session Info:", 'SYSTEM'), markdown => 0);
    $self->writeline(sprintf("  Session ID:   %s", $state->{session_id}), markdown => 0);
    $self->writeline(sprintf("  Messages:     %d", scalar(@{$state->{history} || []})), markdown => 0);
    require Cwd;
    $self->writeline(sprintf("  Working Dir:  %s", $state->{working_directory} || Cwd::getcwd()), markdown => 0);
    
    $self->writeline("", markdown => 0);
    $self->writeline($self->colorize("UI Settings:", 'SYSTEM'), markdown => 0);
    my $session_style = $state->{style} || $self->{config}->get('style') || 'default';
    my $session_theme = $state->{theme} || $self->{config}->get('theme') || 'default';
    $self->writeline(sprintf("  Style:        %s%s", $session_style, ($state->{style} ? '' : ' (from global)')), markdown => 0);
    $self->writeline(sprintf("  Theme:        %s%s", $session_theme, ($state->{theme} ? '' : ' (from global)')), markdown => 0);
    
    $self->writeline("", markdown => 0);
    $self->writeline($self->colorize("Model:", 'SYSTEM'), markdown => 0);
    require CLIO::Providers;
    my $session_model = $state->{selected_model} || $self->{config}->get('model') || CLIO::Providers::DEFAULT_MODEL();
    $self->writeline(sprintf("  Selected:     %s%s", $session_model, ($state->{selected_model} ? '' : ' (from global)')), markdown => 0);
    
    $self->writeline("", markdown => 0);
}

=head2 handle_loglevel_command

Handle /loglevel command

=cut

sub handle_loglevel_command {
    my ($self, $level) = @_;
    
    unless ($level) {
        my $current = $ENV{CLIO_LOG_LEVEL} || $self->{config}->get('log_level') || 'ERROR';
        $self->writeline("", markdown => 0);
        $self->writeline($self->colorize("CURRENT LOG LEVEL", 'DATA'), markdown => 0);
        $self->writeline($self->colorize(box_char("hhorizontal") x 51, "DIM"), markdown => 0);
        $self->writeline("", markdown => 0);
        $self->writeline("  $current", markdown => 0);
        $self->writeline("  Levels: ERROR, WARNING, INFO, DEBUG", markdown => 0);
        $self->writeline("", markdown => 0);
        return;
    }
    
    my %valid = map { $_ => 1 } qw(DEBUG INFO WARNING ERROR);
    
    unless ($valid{uc($level)}) {
        $self->display_error_message("Invalid log level: $level");
        $self->writeline("Valid levels: DEBUG, INFO, WARNING, ERROR", markdown => 0);
        return;
    }
    
    my $new_level = uc($level);
    
    # Set env var so Logger picks it up immediately for all modules
    $ENV{CLIO_LOG_LEVEL} = $new_level;
    
    # Persist to config
    $self->{config}->set('log_level', $new_level);
    $self->{config}->save();
    
    $self->display_system_message("Log level set to: $new_level (saved)");
}

=head2 handle_style_command

Handle /style command - manage color schemes

=cut

sub handle_style_command {
    my ($self, $action, @args) = @_;
    
    my $theme_mgr = $self->{chat}->{theme_mgr};
    
    # Default to 'show' if no action provided
    $action ||= 'show';
    
    # If action is not a known command, treat it as "set <action>"
    unless ($action =~ /^(list|show|set|save)$/) {
        unshift @args, $action;
        $action = 'set';
    }
    
    if ($action eq 'list') {
        my @styles = $theme_mgr->list_styles();
        my $current = $theme_mgr->get_current_style();
        
        $self->writeline($self->colorize(box_char("hhorizontal") . " AVAILABLE STYLES " . box_char("hhorizontal") . (box_char("hhorizontal") x 41), "DATA"), markdown => 0);
        $self->writeline("", markdown => 0);
        for my $style (@styles) {
            my $marker = ($style eq $current) ? ' (current)' : '';
            $self->writeline(sprintf("  %-20s%s", $style, $self->colorize($marker, 'PROMPT')), markdown => 0);
        }
        $self->writeline("", markdown => 0);
        $self->writeline("Use " . $self->colorize("/style set <name>", 'PROMPT') . " to switch styles", markdown => 0);
    }
    elsif ($action eq 'show') {
        my $current = $theme_mgr->get_current_style();
        $self->writeline($self->colorize(box_char("hhorizontal") . " CURRENT STYLE " . box_char("hhorizontal") . (box_char("hhorizontal") x 47), "DATA"), markdown => 0);
        $self->writeline("", markdown => 0);
        $self->writeline("  " . $self->colorize($current, 'USER'), markdown => 0);
        $self->writeline("", markdown => 0);
    }
    elsif ($action eq 'set') {
        my $name = $args[0];
        unless ($name) {
            $self->display_error_message("Usage: /style set <name>");
            return;
        }
        
        if ($theme_mgr->set_style($name)) {
            $self->{session}->state()->{style} = $name;
            $self->{session}->save();
            $self->display_system_message("Style changed to: $name");
            # Re-render header to show new style immediately
            if ($self->{chat} && $self->{chat}->can('display_header')) {
                $self->{chat}->display_header();
            }
        } else {
            $self->display_error_message("Style '$name' not found. Use /style list to see available styles.");
        }
    }
    elsif ($action eq 'save') {
        my $name = $args[0];
        unless ($name) {
            $self->display_error_message("Usage: /style save <name>");
            return;
        }
        
        if ($theme_mgr->save_style($name)) {
            $self->display_system_message("Style saved as: $name");
            $self->display_system_message("Use " . $self->colorize("/style set $name", 'PROMPT') . " to activate later.");
        } else {
            $self->display_error_message("Failed to save style");
        }
    }
}

=head2 handle_theme_command

Handle /theme command - manage output templates

=cut

sub handle_theme_command {
    my ($self, $action, @args) = @_;
    
    my $theme_mgr = $self->{chat}->{theme_mgr};
    
    # Default to 'show' if no action provided
    $action ||= 'show';
    
    # If action is not a known command, treat it as "set <action>"
    unless ($action =~ /^(list|show|set|save)$/) {
        unshift @args, $action;
        $action = 'set';
    }
    
    if ($action eq 'list') {
        my @themes = $theme_mgr->list_themes();
        my $current = $theme_mgr->get_current_theme();
        
        $self->writeline($self->colorize(box_char("hhorizontal") . " AVAILABLE THEMES " . box_char("hhorizontal") . (box_char("hhorizontal") x 41), "DATA"), markdown => 0);
        $self->writeline("", markdown => 0);
        for my $theme (@themes) {
            my $marker = ($theme eq $current) ? ' (current)' : '';
            $self->writeline(sprintf("  %-20s%s", $theme, $self->colorize($marker, 'PROMPT')), markdown => 0);
        }
        $self->writeline("", markdown => 0);
        $self->writeline("Use " . $self->colorize("/theme set <name>", 'PROMPT') . " to switch themes", markdown => 0);
    }
    elsif ($action eq 'show') {
        my $current = $theme_mgr->get_current_theme();
        $self->writeline($self->colorize(box_char("hhorizontal") . " CURRENT THEME " . box_char("hhorizontal") . (box_char("hhorizontal") x 47), "DATA"), markdown => 0);
        $self->writeline("", markdown => 0);
        $self->writeline("  " . $self->colorize($current, 'USER'), markdown => 0);
        $self->writeline("", markdown => 0);
    }
    elsif ($action eq 'set') {
        my $name = $args[0];
        unless ($name) {
            $self->display_error_message("Usage: /theme set <name>");
            return;
        }
        
        if ($theme_mgr->set_theme($name)) {
            $self->{session}->state()->{theme} = $name;
            $self->{session}->save();
            $self->display_system_message("Theme changed to: $name");
            # Re-render header to show new theme immediately
            if ($self->{chat} && $self->{chat}->can('display_header')) {
                $self->{chat}->display_header();
            }
        } else {
            $self->display_error_message("Theme '$name' not found. Use /theme list to see available themes.");
        }
    }
    elsif ($action eq 'save') {
        my $name = $args[0];
        unless ($name) {
            $self->display_error_message("Usage: /theme save <name>");
            return;
        }
        
        if ($theme_mgr->save_theme($name)) {
            $self->display_system_message("Theme saved as: $name");
            $self->display_system_message("Use " . $self->colorize("/theme set $name", 'PROMPT') . " to activate later.");
        } else {
            $self->display_error_message("Failed to save theme");
        }
    }
}

=head2 handle_preview_command

Render a recognizable sample of UI output using a temporary style/theme
without persisting the change. Lets users audition a look before committing
via /style set or /theme set.

    /preview                  Show current style + theme
    /preview style [<name>]   Preview a style (or current if name omitted)
    /preview theme [<name>]   Preview a theme (or current if name omitted)

=cut

sub handle_preview_command {
    my ($self, @args) = @_;

    my $theme_mgr = $self->{chat}->{theme_mgr};
    unless ($theme_mgr) {
        $self->display_error_message("Theme manager not available");
        return;
    }

    my $action = lc($args[0] // '');
    my $target = $args[1] // '';

    # /preview (no args) -> preview the current style and theme.
    if ($action eq '' || $action eq 'show' || $action eq 'current') {
        $self->_render_preview_sample(
            style => $theme_mgr->get_current_style(),
            theme => $theme_mgr->get_current_theme(),
            label => 'current',
        );
        return;
    }

    if ($action eq 'style') {
        my $name = $target ne '' ? $target : $theme_mgr->get_current_style();
        unless (exists $theme_mgr->{styles}->{$name}) {
            $self->display_error_message("Style '$name' not found. Use /style list to see options.");
            return;
        }
        $self->_render_preview_sample(
            style => $name,
            theme => $theme_mgr->get_current_theme(),
            label => $target ne '' ? "style: $name" : "current style: $name",
        );
        return;
    }

    if ($action eq 'theme') {
        my $name = $target ne '' ? $target : $theme_mgr->get_current_theme();
        unless (exists $theme_mgr->{themes}->{$name}) {
            $self->display_error_message("Theme '$name' not found. Use /theme list to see options.");
            return;
        }
        $self->_render_preview_sample(
            style => $theme_mgr->get_current_style(),
            theme => $name,
            label => $target ne '' ? "theme: $name" : "current theme: $name",
        );
        return;
    }

    $self->display_error_message("Usage: /preview [style|theme] [<name>]");
}

# Internal: swap to (style, theme) without persisting, render a sample,
# then restore. The original style/theme are restored regardless of any
# error during rendering so /preview is always safe to run.
sub _render_preview_sample {
    my ($self, %opts) = @_;

    my $theme_mgr = $self->{chat}->{theme_mgr};
    my $orig_style = $theme_mgr->get_current_style();
    my $orig_theme = $theme_mgr->get_current_theme();

    my $new_style = $opts{style} // $orig_style;
    my $new_theme = $opts{theme} // $orig_theme;

    # Apply the requested style+theme for this preview only.
    $theme_mgr->set_style($new_style);
    $theme_mgr->set_theme($new_theme);

    # Header banner
    my $label = $opts{label} // "$new_style + $new_theme";
    $self->display_command_header("PREVIEW: $label");

    eval {
        # Section 1: Banner (uses theme templates).
        $self->writeline("", markdown => 0);
        $self->writeline($self->colorize("[ BANNER ]", 'ASSISTANT'), markdown => 0);
        my $banner_line = $theme_mgr->render('banner_line1', {
            agent_name      => 'CLIO',
            agent_subtitle  => 'AI Assistant',
        });
        $self->writeline($banner_line, markdown => 0);

        # Section 2: User message and agent response
        $self->writeline("", markdown => 0);
        $self->writeline($self->colorize("[ CONVERSATION ]", 'ASSISTANT'), markdown => 0);
        my $user_prefix = $theme_mgr->render('user_message_prefix');
        $self->writeline(
            $self->colorize($user_prefix, 'USER') . $self->colorize("Read lib/CLIO/Core/Config.pm and summarize the load() method.", 'USER'),
            markdown => 0,
        );
        my $agent_prefix = $theme_mgr->render('agent_message_prefix', { agent_name => 'CLIO' });
        $self->writeline(
            $self->colorize($agent_prefix, 'ASSISTANT') . $self->colorize("Config->load() reads .clio/config.json and merges it with defaults.", 'DATA'),
            markdown => 0,
        );

        # Section 3: Thinking block
        $self->writeline("", markdown => 0);
        $self->writeline($self->colorize("[ THINKING ]", 'ASSISTANT'), markdown => 0);
        my $bullet      = box_char('topleft') . box_char('horizontal') . box_char('horizontal') . box_char('tleft') . ' ';
        my $bullet_color = $theme_mgr->get_color('muted') // '';
        my $name_color   = $theme_mgr->get_color('ASSISTANT') || $theme_mgr->get_color('agent_label') || '';
        my $data_color   = $theme_mgr->get_color('agent_text') || $theme_mgr->get_color('value') || '';
        my $reset        = "\e[0m";
        $self->writeline(
            "${bullet_color}${bullet}${reset}" .
            "${name_color}THINKING${reset} " .
            "${bullet_color}${bullet}${reset}",
            markdown => 0,
        );
        $self->writeline(
            "${data_color}    Reading the file structure and identifying the load() function.${reset}",
            markdown => 0,
        );

        # Section 4: Tool header (inline format)
        $self->writeline("", markdown => 0);
        $self->writeline($self->colorize("[ TOOL CALL ]", 'ASSISTANT'), markdown => 0);
        # Ask the theme for the tool header symbols, as the tool header
        # path does. box_char() has no 'bullet' entry, so asking it for one
        # printed its '?' placeholder, and a literal ' -> ' ignored the
        # separator the theme (and the terminal) use.
        my $tool_bullet = $theme_mgr->get_ui_char('tool_bullet') . ' ';
        my $tool_sep    = $theme_mgr->get_ui_char('tool_separator') . ' ';
        $self->writeline(
            "${bullet_color}${tool_bullet}${name_color}FILE OPERATIONS${reset} " .
            "${bullet_color}${tool_sep}${data_color}reading lib/CLIO/Core/Config.pm (1247 bytes)${reset}",
            markdown => 0,
        );

        # Section 5: Status indicators
        $self->writeline("", markdown => 0);
        $self->writeline($self->colorize("[ STATUS ]", 'ASSISTANT'), markdown => 0);
        $self->writeline($self->colorize('ERROR:', 'error') . ' ' . $self->colorize('Sample error message', 'DATA'), markdown => 0);
        $self->writeline($self->colorize('WARN:', 'warning') . '  ' . $self->colorize('Sample warning message', 'DATA'), markdown => 0);
        $self->writeline($self->colorize('OK:', 'success') . '   ' . $self->colorize('Sample success message', 'DATA'), markdown => 0);
        $self->writeline($self->colorize('INFO:', 'info') . '  ' . $self->colorize('Sample info message', 'DATA'), markdown => 0);

        # Section 6: Markdown
        $self->writeline("", markdown => 0);
        $self->writeline($self->colorize("[ MARKDOWN ]", 'ASSISTANT'), markdown => 0);
        $self->writeline(
            $theme_mgr->get_color('markdown_h1') . '# Heading 1' . $reset . ' ' .
            $theme_mgr->get_color('markdown_bold') . 'bold' . $reset . ' ' .
            $theme_mgr->get_color('markdown_italic') . 'italic' . $reset . ' ' .
            $theme_mgr->get_color('markdown_code') . 'inline code' . $reset,
            markdown => 0,
        );

        # Section 7: Input prompt
        $self->writeline("", markdown => 0);
        $self->writeline($self->colorize("[ PROMPT ]", 'ASSISTANT'), markdown => 0);
        my $input_prompt = $theme_mgr->render('input_prompt', { prompt => 'clio>' });
        $self->writeline($input_prompt, markdown => 0);
    };

    if ($@) {
        # Render error inline but continue to restore originals below.
        $self->writeline("", markdown => 0);
        $self->display_error_message("Preview render error: $@");
    }

    # Always restore originals - /preview never persists.
    $theme_mgr->set_style($orig_style);
    $theme_mgr->set_theme($orig_theme);

    $self->writeline("", markdown => 0);
    $self->display_info_message("Preview only - active style/theme unchanged.");
}

1;

__END__

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

Same as CLIO.

=cut

1;
