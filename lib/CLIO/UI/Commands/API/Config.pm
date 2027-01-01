# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::UI::Commands::API::Config;

use strict;
use warnings;
use utf8;
use parent 'CLIO::UI::Commands::Base';

use Carp qw(croak);
use CLIO::Core::Logger qw(log_debug log_warning);
use CLIO::Util::JSON qw(decode_json);
use CLIO::Providers qw(provider_exists);
use CLIO::Util::DisplayWidth qw(pad_to display_width);
use CLIO::Core::APISettings;

# Single source for the /api provider add syntax. It appeared in four
# places (this module's help, the /api help table, the custom-provider
# listing footer, and the POD) with four different argument lists, and
# the footer named only [api-key] while the command actually accepts a
# base URL as well. Keep one string and reference it everywhere.
our $PROVIDER_ADD_USAGE = '/api provider add <name> <base> [key|url]';

=head1 NAME

CLIO::UI::Commands::API::Config - API configuration and settings commands

=head1 DESCRIPTION

Handles /api set, /api show, /api providers, /api alias, and related
configuration operations. Extracted from CLIO::UI::Commands::API.

=cut

sub new {
    my ($class, %args) = @_;
    my $self = $class->SUPER::new(%args);
    $self->{config}    = $args{config};
    $self->{session}   = $args{session};
    $self->{ai_agent}  = $args{ai_agent};
    return $self;
}

# Shared helper: caller passes in Auth module for reinit
sub _get_auth_helper {
    my ($self) = @_;
    require CLIO::UI::Commands::API::Auth;
    return CLIO::UI::Commands::API::Auth->new(
        chat => $self->{chat}, config => $self->{config},
        session => $self->{session}, ai_agent => $self->{ai_agent},
        debug => $self->{debug},
    );
}

sub _scope_tag {
    my ($self, $session_only) = @_;
    return $session_only ? ' (this session)' : '';
}

sub handle_set {
    my ($self, $setting, $value, $session_only) = @_;

    $setting = lc($setting || '');

    unless ($setting) {
        $self->_display_settable_settings();
        return;
    }

    # The settings table is the single source for accepted names. It
    # replaced a hand-maintained list here, a different hand-maintained
    # list in /api help, and a third in tab completion - all three had
    # drifted.
    my $spec = CLIO::Core::APISettings::lookup($setting);
    unless ($spec) {
        $self->display_error_message("Unknown setting: $setting");
        $self->_display_settable_settings();
        return;
    }
    $setting = $spec->{name};

    if ($session_only && !$spec->{session}) {
        $self->display_system_message("Note: '$setting' is stored globally (--session ignored)");
    }

    unless (defined $value && $value ne '') {
        $self->display_error_message("Usage: /api set $setting $spec->{usage}");
        $self->writeline("  Valid values: " . join(', ', @{$spec->{values}}), markdown => 0)
            if $spec->{values};
        return;
    }

    if ($setting eq 'key') {
        $self->_set_key($value, $session_only);
    }
    elsif ($setting eq 'serpapi_key' || $setting eq 'serpapi') {
        $self->_set_serpapi_key($value, $session_only);
    }
    elsif ($setting eq 'search_engine') {
        $self->_set_search_engine($value);
    }
    elsif ($setting eq 'search_provider') {
        $self->_set_search_provider($value);
    }
    elsif ($setting eq 'github_pat') {
        $self->_set_github_pat($value, $session_only);
    }
    elsif ($setting eq 'base') {
        $self->_set_base($value, $session_only);
    }
    elsif ($setting eq 'model') {
        $self->_set_model($value, $session_only);
    }
    elsif ($setting eq 'provider') {
        $self->_set_provider($value, $session_only);
    }
    elsif ($setting eq 'thinking') {
        my $enabled = ($value =~ /^(on|true|1|yes|enabled)$/i) ? 1 : 0;
        my $thinking_key = 'show_thinking';
        if ($session_only) {
            $self->_write_session_override($thinking_key, $enabled);
        } else {
            my $current_model = $self->{config}->get('model') || '';
            # show_thinking is model-scoped; clear stale per-model
            # entries so a switch back to a model that previously had
            # the opposite value does not resurrect the old setting.
            # Skip the current model - set() just wrote its entry and
            # explicit flag, and the clear would otherwise scrub them.
            # The re-pin below states that value explicitly instead of
            # relying on set()'s side effect.
            $self->{config}->set($thinking_key, $enabled);
            $self->{config}->clear_model_scoped($thinking_key, $current_model);
            if ($current_model && $current_model =~ m{/}) {
                $self->{config}->{model_configs} ||= {};
                $self->{config}->{model_configs}{$current_model} ||= {};
                $self->{config}->{model_configs}{$current_model}{$thinking_key} = $enabled;
                $self->{config}->{model_configs_explicit} ||= {};
                $self->{config}->{model_configs_explicit}{$current_model} ||= {};
                $self->{config}->{model_configs_explicit}{$current_model}{$thinking_key} = 1;
            }
            $self->{config}->save();
        }
        my $state_label = $enabled ? "enabled" : "disabled";
        $self->display_system_message("Thinking/reasoning display $state_label" . $self->_scope_tag($session_only));
    }
    elsif ($setting eq 'thinking_effort') {
        my $level = lc($value // '');
        # Validate against the current provider's allowed values.
        # Each provider's reasoning_schema (from the provider registry)
        # lists its accepted values; we validate before setting so the
        # user gets immediate feedback rather than a deferred API error.
        my $schema = $self->_get_current_provider_schema();
        my $valid;
        if ($schema && $schema->{values} && ref($schema->{values}) eq 'ARRAY') {
            $valid = { map { $_ => 1 } @{$schema->{values}} };
        }
        # Fall back to the broad set if no schema is available
        $valid = { map { $_ => 1 } qw(low medium high xhigh max) } unless $valid;

        unless ($valid->{$level}) {
            $self->display_error_message("Invalid thinking_effort value: '$value'");
            if ($schema && $schema->{values} && ref($schema->{values}) eq 'ARRAY') {
                my $vals = join(', ', @{$schema->{values}});
                $self->writeline("Valid values for this provider: $vals", markdown => 0);
            } else {
                $self->writeline("Valid values: low, medium, high, xhigh, max (xhigh and max require Anthropic 4.6+ adaptive)", markdown => 0);
            }
            return;
        }
        if ($schema && ($schema->{mode} // '') eq 'disabled') {
            # Accepting the value silently implied it reached the model.
            # It does not: local inference servers take no reasoning
            # params. Kept so it applies if the user switches providers.
            $self->display_warning_message(
                "Provider does not send reasoning parameters. "
                . "Stored 'thinking_effort=$level' for when you switch to a "
                . "provider that does; it has no effect on llama.cpp, LM Studio, or Ollama."
            );
        }
        if ($session_only) {
            $self->_write_session_override('thinking_effort', $level);
        } else {
            my $current_model = $self->{config}->get('model') || '';
            $self->{config}->set('thinking_effort', $level);
            # thinking_effort is model-scoped; clear stale per-model
            # entries so a switch back to a model that previously had
            # a different effort does not resurrect the old setting.
            # Skip the current model - set() just wrote its entry, and
            # we re-pin it below with the explicit flag.
            $self->{config}->clear_model_scoped('thinking_effort', $current_model);
            if ($current_model && $current_model =~ m{/}) {
                $self->{config}->{model_configs} ||= {};
                $self->{config}->{model_configs}{$current_model} ||= {};
                $self->{config}->{model_configs}{$current_model}{'thinking_effort'} = $level;
                $self->{config}->{model_configs_explicit} ||= {};
                $self->{config}->{model_configs_explicit}{$current_model} ||= {};
                $self->{config}->{model_configs_explicit}{$current_model}{'thinking_effort'} = 1;
            }
            $self->{config}->save();
        }
        $self->display_system_message("Thinking effort set to '$level'" . $self->_scope_tag($session_only));
    }
    elsif ($setting eq 'thinking_mode') {
        my $mode = lc($value // '');
        # thinking_mode controls how the harness decides whether to send
        # thinking params. auto is the default and the recommended choice
        # for Anthropic (sends adaptive thinking without requiring
        # show_thinking). enabled forces thinking ON regardless of
        # show_thinking. disabled forces thinking OFF - may be overridden
        # to adaptive for models that require it (Fable 5, Mythos 5,
        # Mythos Preview) with a warning.
        unless ($mode =~ /^(auto|enabled|disabled)$/) {
            $self->display_error_message("Invalid thinking_mode value: '$value'");
            $self->writeline("Valid values: auto, enabled, disabled", markdown => 0);
            $self->writeline("  auto:    Recommended. Sends adaptive thinking for Anthropic models,", markdown => 0);
            $self->writeline("           other providers gate on show_thinking as before.", markdown => 0);
            $self->writeline("  enabled: Force thinking ON regardless of show_thinking.", markdown => 0);
            $self->writeline("  disabled: Force thinking OFF. May 400 on Fable 5/Mythos 5/", markdown => 0);
            $self->writeline("            Mythos Preview (overridden to adaptive with warning).", markdown => 0);
            return;
        }

        # Warn when enabling thinking on a provider that doesn't support it
        if ($mode eq 'enabled') {
            my $schema = $self->_get_current_provider_schema();
            if ($schema && $schema->{mode} eq 'disabled') {
                $self->display_warning_message(
                    "Provider does not support reasoning params. "
                    . "thinking_mode=enabled has no effect on local inference servers "
                    . "(llama.cpp, LM Studio, Ollama). Set show_thinking=1 instead "
                    . "to display the model's built-in thinking output."
                );
            }
        }

        if ($session_only) {
            $self->_write_session_override('thinking_mode', $mode);
        } else {
            my $current_model = $self->{config}->get('model') || '';
            $self->{config}->set('thinking_mode', $mode);
            # thinking_mode is model-scoped; clear stale per-model
            # entries so a switch back to a model that previously had
            # a different mode does not resurrect the old setting.
            # Skip the current model - set() just wrote its entry, and
            # we re-pin it below with the explicit flag.
            $self->{config}->clear_model_scoped('thinking_mode', $current_model);
            if ($current_model && $current_model =~ m{/}) {
                $self->{config}->{model_configs} ||= {};
                $self->{config}->{model_configs}{$current_model} ||= {};
                $self->{config}->{model_configs}{$current_model}{'thinking_mode'} = $mode;
                $self->{config}->{model_configs_explicit} ||= {};
                $self->{config}->{model_configs_explicit}{$current_model} ||= {};
                $self->{config}->{model_configs_explicit}{$current_model}{'thinking_mode'} = 1;
            }
            $self->{config}->save();
        }
        $self->display_system_message("Thinking mode set to '$mode'" . $self->_scope_tag($session_only));
    }
    elsif ($setting =~ /^(temperature|top_p|top_k|min_p|presence_penalty|repetition_penalty)$/) {
        my $key = "sampling_$setting";

        # An explicit /api set supersedes a CLI flag for the same parameter:
        # the flag is a starting point, not a lock.
        if ($self->{config} && $self->{config}->can('clear_transient')) {
            $self->{config}->clear_transient($key);
        }

        if (!defined $value || $value eq '' || $value =~ /^(reset|default|off)$/i) {
            # Clear override - revert to provider defaults. A true reset
            # must scrub stale per-model entries that would otherwise
            # shadow the cleared global value on the next load.
            if ($session_only) {
                $self->_write_session_override($key, undef);
            } else {
                $self->{config}->set($key, '');
                $self->{config}->clear_model_scoped($key);
                $self->{config}->save();
            }
            $self->display_system_message("$setting reset to provider default" . $self->_scope_tag($session_only));
        } else {
            unless ($value =~ /^-?\d+(?:\.\d+)?$/) {
                $self->display_error_message("Invalid $setting value: '$value' (must be a number)");
                return;
            }
            my $number = $value + 0;
            if ($spec->{integer} && $number != int($number)) {
                $self->display_error_message("Invalid $setting value: '$value' (must be a whole number)");
                return;
            }
            if (defined $spec->{min} && $number < $spec->{min}) {
                $self->display_error_message("Invalid $setting value: '$value' (minimum is $spec->{min})");
                return;
            }
            if (defined $spec->{max} && $number > $spec->{max}) {
                $self->display_error_message("Invalid $setting value: '$value' (maximum is $spec->{max})");
                return;
            }
            if ($session_only) {
                $self->_write_session_override($key, $number);
            } else {
                $self->{config}->set($key, $number);
                $self->{config}->save();
            }
            $self->display_system_message("$setting set to $value" . $self->_scope_tag($session_only));
        }
    }
    elsif ($setting eq 'context_window' || $setting eq 'max_output' || $setting eq 'max_prompt') {
        $self->_set_capability_cap($setting, $value, $session_only);
    }
    elsif ($setting eq 'tools' || $setting eq 'vision' || $setting eq 'reasoning') {
        $self->_set_capability_force($setting, $value, $session_only);
    }
    elsif ($setting eq 'max_iterations') {
        $self->_set_max_iterations($value, $session_only);
    }
    else {
        # Reached only when APISettings lists a name that this dispatcher
        # does not implement. The table must never advertise dead keys,
        # so say so plainly instead of pretending the value was applied.
        $self->display_error_message("Setting '$setting' is listed but has no handler - this is a bug");
    }
}

=head2 _display_settable_settings

Print the grouped list of settings `/api set` accepts. Used for the
no-argument usage line and for the unknown-setting error.

=cut

sub _display_settable_settings {
    my ($self) = @_;

    my %group_label = (
        model      => 'Model and connection',
        auth       => 'Credentials',
        reasoning  => 'Reasoning',
        sampling   => 'Sampling overrides',
        capability => 'Capability overrides',
        agent      => 'Agent',
        search     => 'Web search',
    );
    my @group_order = qw(model auth reasoning sampling capability agent search);

    $self->display_system_message("Settings:  /api set <setting> <value> [--session]");
    for my $group (@group_order) {
        my @specs = CLIO::Core::APISettings::of_group($group);
        next unless @specs;
        $self->writeline("  " . $self->colorize($group_label{$group} . ':', 'SYSTEM'), markdown => 0);
        for my $spec (@specs) {
            my $session = $spec->{session} ? '' : '  (global only)';
            $self->writeline(sprintf("    %-20s %-30s %s%s",
                $spec->{name}, $spec->{usage}, $spec->{desc}, $session), markdown => 0);
        }
    }
}
=head2 handle_route

Handle /api route commands for named model routing profiles.

Commands:
  /api route add <name> <model1> [model2 model3 ...]
  /api route list
  /api route use <name>
  /api route replace <name> <model1> [model2 ...]
  /api route remove <name>
  /api route verbose [on|off]
  /api route set delay <seconds>
  /api route set max_attempts <N>
  /api route set wait_for_rate_limits [on|off]

Role-aware routing:
  /api route strategy <name> <sequential|role-aware|intelligent>
  /api route role <name> <role> <model>       # Assign a model to a role
  /api route role list <name>                  # List role assignments
  /api route role remove <name> <role>         # Remove a role assignment
  /api route default-role <name> <role>       # Set the default role
  /api route fallback <name> <role> <model>... # Set per-role fallback models
  /api route explain                           # Explain current routing decision
  /api route history [N]                       # Show recent routing decisions

=cut

sub handle_route {
    my ($self, @args) = @_;

    my $action = shift @args || '';
    $action = lc($action // '');

    unless ($action) {
        $self->display_error_message("Usage: /api route <add|list|use|replace|remove|verbose|set|strategy|role|default-role|fallback|explain|history> [args...]");
        return;
    }

    if ($action eq 'add') {
        $self->_route_add(@args);
    }
    elsif ($action eq 'list') {
        $self->_route_list();
    }
    elsif ($action eq 'use') {
        $self->_route_use(@args);
    }
    elsif ($action eq 'replace') {
        $self->_route_replace(@args);
    }
    elsif ($action eq 'remove' || $action eq 'rm') {
        $self->_route_remove(@args);
    }
    elsif ($action eq 'verbose' || $action eq 'quiet') {
        $self->_route_verbose(@args);
    }
    elsif ($action eq 'set') {
        $self->_route_set(@args);
    }
    elsif ($action eq 'strategy') {
        $self->_route_strategy(@args);
    }
    elsif ($action eq 'role') {
        $self->_route_role(@args);
    }
    elsif ($action eq 'default-role') {
        $self->_route_default_role(@args);
    }
    elsif ($action eq 'fallback') {
        $self->_route_fallback(@args);
    }
    elsif ($action eq 'explain') {
        $self->_route_explain(@args);
    }
    elsif ($action eq 'history') {
        $self->_route_history(@args);
    }
    else {
        $self->display_error_message("Unknown route action: $action");
        $self->writeline("Valid actions: add, list, use, replace, remove, verbose, set, strategy, role, default-role, fallback, explain, history", markdown => 0);
    }
}

=head2 _route_add($name, @models)

Save a named model routing profile.

  /api route add <name> <model1> [model2 model3 ...]

Example:
  /api route add laguna openrouter/poolside/laguna-s-2.1 kilo/poolside/laguna-s-2.1 vercel/poolside/laguna-s-2.1

=cut

sub _route_add {
    my ($self, $name, @models) = @_;

    unless ($name && length($name)) {
        $self->display_error_message("Usage: /api route add <name> <model1> [model2 ...]");
        return;
    }

    @models = grep { defined && length } @models;
    unless (@models >= 1) {
        $self->display_error_message("Must specify at least one model");
        $self->writeline("Example: /api route add laguna openrouter/foo kilo/bar", markdown => 0);
        return;
    }

    # Validate each model has a valid provider prefix
    for my $m (@models) {
        my ($full_model, $display_model, $target_provider, $api_model) =
            $self->_resolve_model_details($m);
        if ($target_provider eq ($self->{config}->get('provider') || '')) {
            # Same provider - fine
        } else {
            my ($has_auth, $auth_error) = $self->_check_provider_auth($target_provider);
            unless ($has_auth) {
                $self->display_error_message($auth_error);
                $self->display_system_message("Set it with: /api set provider $target_provider && /api set key <your-key>");
                return;
            }
        }
    }

    $self->{config}->set_model_route($name, \@models);
    if ($self->{config}->save()) {
        $self->display_system_message("Route '$name' saved with " . scalar(@models) . " models");
    } else {
        $self->display_system_message("Route '$name' saved (warning: failed to save)");
    }
    $self->_get_auth_helper()->reinit_api_manager();
}

=head2 _route_list

List all saved routing profiles.

=cut

sub _route_list {
    my ($self) = @_;
    my %routes = $self->{config}->list_model_routes();

    unless (%routes) {
        $self->display_system_message("No routing profiles saved. Create one with:");
        $self->writeline("  /api route add <name> <model1> [model2 model3 ...]", markdown => 0);
        $self->_route_show_settings();
        return;
    }

    $self->display_command_header("ROUTING PROFILES");
    for my $name (sort keys %routes) {
        my $raw = $routes{$name};
        if (ref($raw) eq 'ARRAY') {
            # Legacy route
            my $display = join(", ", @$raw);
            $self->display_key_value($name, "$display  (sequential)");
        }
        elsif (ref($raw) eq 'HASH') {
            # Extended route
            my $strategy = $raw->{strategy} || 'sequential';
            my $roles = $raw->{roles} || {};
            my @role_info;
            for my $role (sort keys %$roles) {
                push @role_info, "$role=" . ($roles->{$role}{model} // '?');
            }
            my $role_str = @role_info ? join(", ", @role_info) : '(no roles)';
            my $fallback = exists $raw->{default_role} ? "default: $raw->{default_role}" : '';
            $self->display_key_value($name, "strategy: $strategy | roles: $role_str" . ($fallback ? " | $fallback" : ''));
        }
        else {
            $self->display_key_value($name, '(invalid)');
        }
    }
    $self->_route_show_settings();
}

=head2 _route_show_settings

Display the current global routing parameters (verbose, delay, max_attempts).
Shared by /api route list and /api route add (when no profiles yet exist).

=cut

sub _route_show_settings {
    my ($self) = @_;
    my $cfg = $self->{config};
    return unless $cfg->can('get_route_verbose');

    my $delay = $cfg->get_route_retry_delay();
    my $delay_str = ($delay == int($delay)) ? sprintf('%d', $delay) : sprintf('%.2f', $delay);
    # Trim trailing zeros from a formatted float (e.g. "1.50" -> "1.5")
    $delay_str =~ s/0+$//;
    $delay_str =~ s/\.$//;

    $self->writeline("", markdown => 0);
    $self->display_command_header("ROUTING SETTINGS");
    $self->display_key_value('verbose',               $cfg->get_route_verbose() ? 'on' : 'off');
    $self->display_key_value('delay',                 "${delay_str}s");
    $self->display_key_value('max_attempts',          $cfg->get_route_max_attempts());
    $self->display_key_value('wait_for_rate_limits',  $cfg->get_route_wait_for_rate_limits() ? 'on' : 'off');
}

=head2 _route_use($name)

Activate a named routing profile.

  /api route use <name>

=cut

sub _route_use {
    my ($self, $name) = @_;

    unless ($name && length($name)) {
        $self->display_error_message("Usage: /api route use <name>");
        return;
    }

    my $routes = { $self->{config}->list_model_routes() };
    unless (exists $routes->{lc($name)}) {
        $self->display_error_message("Route '$name' not found. Create one with /api route add");
        # Try to list available routes
        if (%$routes) {
            $self->writeline("Available routes: " . join(", ", sort keys %$routes), markdown => 0);
        }
        return;
    }

    # Get the normalized route config (handles both sequential and extended routes)
    my $route_cfg = $self->{config}->get_model_route_config($name);
    my $strategy = $route_cfg && $route_cfg->{strategy} || 'sequential';
    my $is_role_aware = $strategy eq 'role-aware' || $strategy eq 'intelligent';

    # Get the models list (handles both arrayref and hashref formats)
    my $models = $self->{config}->get_model_route($name);

    if ($is_role_aware) {
        # Role-aware route: set up with the default role's model.
        # The actual role will be resolved per-turn by
        # APIManager->prepare_routing_for_turn() based on the task.
        my $default_role = $route_cfg->{default_role} || 'reasoning';
        $self->{config}->set_route_active_role($default_role) if $self->{config}->can('set_route_active_role');

        # Build initial candidates from the default role's primary + fallbacks
        require CLIO::Core::RouteManager;
        my $rm = CLIO::Core::RouteManager->new();
        my $candidates = $rm->get_route_candidates($route_cfg, $default_role);

        if ($candidates && @$candidates) {
            $self->{config}->set_model_candidates($candidates);
            $self->{config}->set_model_routing_index(0);
            $self->{config}->set('route_name', $name, 0);

            # Activate the first model's provider
            my ($full_model, $display_model, $target_provider, $api_model) =
                $self->_resolve_model_details($candidates->[0]);

            my $ok = $self->_activate_model_with_provider($full_model, $target_provider, 0);
            if (!$ok) {
                return;
            }
            $self->{config}->save();

            my $role_ctx = " (role: $default_role)";
            $self->display_system_message("Route '$name' activated with strategy '$strategy'$role_ctx");
            $self->display_system_message("Active model: $display_model");
            $self->display_system_message("On API errors, CLIO will try the next $role_ctx candidate");
            $self->_get_auth_helper()->reinit_api_manager();
            $self->_update_billing_state($full_model, $target_provider);
            $self->_post_set_model_validation($full_model, $api_model);
            return;
        }
        # Role-aware route with no usable candidates — fall back to any models list
        $self->display_error_message("Role-aware route '$name' has no models configured for role '$default_role'");
        $self->writeline("Assign a model with: /api route role $name $default_role <model>", markdown => 0);
        return;
    }

    # Legacy route: use the existing flat model list
    return unless $models && @$models;
    $self->{config}->set_model_candidates($models);
    $self->{config}->set_model_routing_index(0);
    $self->{config}->set('route_name', $name, 0);

    # Set the first model as active
    my ($full_model, $display_model, $target_provider, $api_model) =
        $self->_resolve_model_details($models->[0]);

    # Switch the global provider to match the route's first model BEFORE
    # setting the model. Without this, /api show displays the stale
    # provider (e.g. github_copilot) even though APIManager routes via the
    # model prefix. The --route CLI flag already does this at clio:355-380;
    # this brings /api route use in line.
    my $ok = $self->_activate_model_with_provider($full_model, $target_provider, 0);
    return unless $ok;
    $self->{config}->save();

    $self->display_system_message("Route '$name' activated (" . scalar(@$models) . " models)");
    $self->display_system_message("Active model: $display_model");
    $self->display_system_message("On API errors, CLIO will automatically try the next model");

    $self->_get_auth_helper()->reinit_api_manager();
    $self->_update_billing_state($full_model, $target_provider);
    $self->_post_set_model_validation($full_model, $api_model);
}

=head2 _route_remove($name)

Remove a named routing profile.

  /api route remove <name>

=cut

sub _route_remove {
    my ($self, $name) = @_;

    unless ($name && length($name)) {
        $self->display_error_message("Usage: /api route remove <name>");
        return;
    }

    my $deleted = $self->{config}->delete_model_route($name);
    unless ($deleted) {
        $self->display_error_message("Route '$name' not found");
        return;
    }

    $self->{config}->save();
    $self->display_system_message("Route '$name' removed");
    $self->_get_auth_helper()->reinit_api_manager();
}

=head2 _route_verbose($value)

Toggle the rerouting system message visibility for the active route.

  /api route verbose on    - show "API X, rerouting to Y" on each switch
  /api route verbose off   - silent routing (no per-cycle message)
  /api route verbose       - show current state

=cut

sub _route_verbose {
    my ($self, $value) = @_;

    my $cfg = $self->{config};

    if (!defined $value || $value eq '') {
        my $current = $cfg->can('get_route_verbose') ? $cfg->get_route_verbose() : 1;
        $self->display_key_value('Route verbose', $current ? 'on' : 'off');
        return;
    }

    my $v = lc($value);
    my $on;
    if ($v eq 'on' || $v eq '1' || $v eq 'true' || $v eq 'yes') {
        $on = 1;
    }
    elsif ($v eq 'off' || $v eq '0' || $v eq 'false' || $v eq 'no' || $v eq 'quiet') {
        $on = 0;
    }
    else {
        $self->display_error_message("Usage: /api route verbose <on|off>");
        return;
    }

    $cfg->set_route_verbose($on);
    $cfg->save();
    $self->display_system_message("Route verbose " . ($on ? 'on (rerouting messages shown)' : 'off (silent routing)'));
}

=head2 _route_set($key, $value)

Set a routing parameter. Currently supports:

  /api route set delay <seconds>             - inter-cycle delay (default 1.0)
  /api route set max_attempts <N>            - max total attempts (default 15)
  /api route set wait_for_rate_limits <on|off>  - wait for per-provider rate-limit cooldowns (default on)

=cut

sub _route_set {
    my ($self, $key, $value) = @_;

    unless ($key && length($key)) {
        $self->display_error_message("Usage: /api route set <delay|max_attempts|wait_for_rate_limits> <value>");
        $self->writeline("  /api route set delay 1.5", markdown => 0);
        $self->writeline("  /api route set max_attempts 20", markdown => 0);
        $self->writeline("  /api route set wait_for_rate_limits off", markdown => 0);
        return;
    }

    my $cfg = $self->{config};

    if ($key eq 'delay') {
        unless (defined $value && $value =~ /^\d+(\.\d+)?$/) {
            $self->display_error_message("Usage: /api route set delay <seconds>  (e.g. 0.5, 1.0, 2)");
            return;
        }
        $cfg->set_route_retry_delay($value + 0);
        $cfg->save();
        $self->display_system_message("Route retry delay set to ${value}s");
    }
    elsif ($key eq 'max_attempts' || $key eq 'attempts') {
        unless (defined $value && $value =~ /^\d+$/ && $value >= 1) {
            $self->display_error_message("Usage: /api route set max_attempts <N>  (e.g. 9, 15, 30)");
            return;
        }
        $cfg->set_route_max_attempts($value + 0);
        $cfg->save();
        $self->display_system_message("Route max attempts set to $value");
    }
    elsif ($key eq 'wait_for_rate_limits' || $key eq 'wait_rl') {
        my $v = lc($value // '');
        my $on;
        if ($v eq 'on' || $v eq '1' || $v eq 'true' || $v eq 'yes') {
            $on = 1;
        }
        elsif ($v eq 'off' || $v eq '0' || $v eq 'false' || $v eq 'no') {
            $on = 0;
        }
        else {
            $self->display_error_message("Usage: /api route set wait_for_rate_limits <on|off>");
            return;
        }
        $cfg->set_route_wait_for_rate_limits($on);
        $cfg->save();
        $self->display_system_message("Route wait_for_rate_limits " . ($on ? 'on (will wait for provider cooldowns)' : 'off (cycling ignores rate limits)'));
    }
    else {
        $self->display_error_message("Unknown route setting: $key");
        $self->writeline("Valid settings: delay, max_attempts, wait_for_rate_limits", markdown => 0);
    }
}

=head2 _route_replace($name, @models)

Replace an existing named routing profile's model list. Unlike
C<_route_add>, which silently creates/overwrites, C<_route_replace>
requires the route to already exist - it refuses to silently create
a new profile with the wrong command.

  /api route replace <name> <model1> [model2 model3 ...]

Example:
  /api route replace laguna openrouter/foo kilo/bar

=cut

sub _route_replace {
    my ($self, $name, @models) = @_;

    unless ($name && length($name)) {
        $self->display_error_message("Usage: /api route replace <name> <model1> [model2 ...]");
        return;
    }

    # Refuse to silently create a new route with the replace syntax.
    my $existing = $self->{config}->get_model_route($name);
    unless ($existing) {
        $self->display_error_message("Route '$name' not found");
        $self->display_system_message("Create it with: /api route add $name <model1> [model2 ...]");
        return;
    }

    @models = grep { defined && length } @models;
    unless (@models >= 1) {
        $self->display_error_message("Must specify at least one model");
        $self->writeline("Example: /api route replace $name openrouter/foo kilo/bar", markdown => 0);
        return;
    }

    # Validate each model has a valid provider prefix (same as _route_add).
    for my $m (@models) {
        my ($full_model, $display_model, $target_provider, $api_model) =
            $self->_resolve_model_details($m);
        if ($target_provider eq ($self->{config}->get('provider') || '')) {
            # Same provider - fine
        } else {
            my ($has_auth, $auth_error) = $self->_check_provider_auth($target_provider);
            unless ($has_auth) {
                $self->display_error_message($auth_error);
                $self->display_system_message("Set it with: /api set provider $target_provider && /api set key <your-key>");
                return;
            }
        }
    }

    $self->{config}->set_model_route($name, \@models);
    if ($self->{config}->save()) {
        $self->display_system_message("Route '$name' replaced with " . scalar(@models) . " models");
    } else {
        $self->display_system_message("Route '$name' replaced (warning: failed to save)");
    }
    $self->_get_auth_helper()->reinit_api_manager();
}


=head2 _get_current_provider_schema

Build the endpoint config for the current provider and return its
reasoning_schema (propagated from the provider registry via
build_endpoint_config). Returns undef if the provider has no schema.

=cut

sub _get_current_provider_schema {
    my ($self) = @_;

    my $state = ($self->{session} && $self->{session}->can('state'))
        ? $self->{session}->state() : undef;
    my $ac = ($state && ref($state->{api_config}) eq 'HASH')
        ? $state->{api_config} : {};

    my $provider = (defined $ac->{provider} && length $ac->{provider})
        ? $ac->{provider} : ($self->{config}->get('provider') || 'openai');
    my $api_key = (defined $ac->{api_key} && length $ac->{api_key})
        ? $ac->{api_key} : ($self->{config}->get('api_key') || '');
    require CLIO::Providers;
    my $endpoint_config = CLIO::Providers::build_endpoint_config($provider, $api_key);
    return $endpoint_config->{reasoning_schema};
}

sub _set_key {
    my ($self, $value, $session_only) = @_;

    if ($session_only) {
        $self->display_system_message("Note: API key is always global (ignoring --session)");
    }

    my ($valid, $error) = $self->_validate_api_key($value, 1);
    unless ($valid) {
        $self->display_error_message($error);
        return;
    }

    my $current_provider = $self->_effective_provider();
    $self->{config}->set_provider_key($current_provider, $value);
    $self->{config}->set('api_key', $value);

    if ($self->{config}->save()) {
        $self->display_system_message("API key set for provider: $current_provider");
    } else {
        $self->display_system_message("API key set (warning: failed to save)");
    }

    $self->_get_auth_helper()->reinit_api_manager();
}

sub _set_serpapi_key {
    my ($self, $value, $session_only) = @_;

    if ($session_only) {
        $self->display_system_message("Note: API keys are always global (ignoring --session)");
    }

    my ($valid, $error) = $self->_validate_api_key($value, 1);
    unless ($valid) {
        $self->display_error_message($error);
        return;
    }

    $self->{config}->set('serpapi_key', $value);

    if ($self->{config}->save()) {
        my $display_key = substr($value, 0, 8) . '...' . substr($value, -4);
        $self->display_system_message("SerpAPI key set: $display_key");
        $self->display_system_message("Web search will now use SerpAPI for reliable results");
    } else {
        $self->display_system_message("SerpAPI key set (warning: failed to save)");
    }
}

sub _set_search_engine {
    my ($self, $value) = @_;

    require CLIO::Util::InputHelpers;
    my @valid_engines = _get_search_engines();
    my ($valid, $result) = CLIO::Util::InputHelpers::validate_enum($value, \@valid_engines);
    unless ($valid) {
        $self->display_error_message($result);
        return;
    }

    $self->{config}->set('search_engine', lc($result));

    if ($self->{config}->save()) {
        $self->display_system_message("Search engine set to: " . lc($result));
    } else {
        $self->display_system_message("Search engine set (warning: failed to save)");
    }
}

sub _set_search_provider {
    my ($self, $value) = @_;

    require CLIO::Util::InputHelpers;
    my @valid_providers = _get_search_providers();
    my ($valid, $result) = CLIO::Util::InputHelpers::validate_enum($value, \@valid_providers);
    unless ($valid) {
        $self->display_error_message($result);
        return;
    }

    $self->{config}->set('search_provider', lc($result));

    if ($self->{config}->save()) {
        $self->display_system_message("Search provider set to: " . lc($result));
    } else {
        $self->display_system_message("Search provider set (warning: failed to save)");
    }
}

sub _set_github_pat {
    my ($self, $value, $session_only) = @_;

    if ($session_only) {
        $self->display_system_message("Note: GitHub PAT is always global (ignoring --session)");
    }

    unless ($value && $value =~ /^(ghp_|ghu_|github_pat_)/) {
        $self->display_error_message("Invalid GitHub PAT format. Must start with 'ghp_', 'ghu_', or 'github_pat_'");
        return;
    }

    $self->{config}->set('github_pat', $value);

    if ($self->{config}->save()) {
        my $display_key = substr($value, 0, 8) . '...' . substr($value, -4);
        $self->display_system_message("GitHub PAT set: $display_key");
        $self->display_system_message("Extended model access enabled for GitHub Copilot");
    } else {
        $self->display_system_message("GitHub PAT set (warning: failed to save)");
    }

    $self->_get_auth_helper()->reinit_api_manager();
}

sub _set_base {
    my ($self, $value, $session_only) = @_;

    my ($valid, $error) = $self->_validate_url($value);
    unless ($valid) {
        $self->display_error_message($error);
        return;
    }

    # Normalize the URL for local inference providers (llama.cpp, lmstudio).
    # These providers expose an OpenAI-compatible /v1/chat/completions
    # endpoint and are configured with path_suffix => '' in Providers.pm,
    # meaning CLIO does not append any suffix - the user must provide the
    # full URL. A bare host like http://nimo:9090 silently produces a 404
    # ("File Not Found") from the server because the request hits the
    # server root instead of the chat endpoint. Normalize so the user
    # doesn't have to memorize the convention.
    my $current_provider = $self->_effective_provider();
    my ($normalized, $normalize_msg) = $self->_normalize_local_inference_url($value, $current_provider);
    if ($normalize_msg) {
        $value = $normalized;
        $self->display_system_message($normalize_msg);
    }

    # Store per-provider when setting globally
    unless ($session_only) {
        if ($current_provider) {
            $self->{config}->set_provider_base($current_provider, $value);
        }
    }

    $self->_set_api_setting('api_base', $value, $session_only);
    $self->display_system_message("API base set to: $value" . $self->_scope_tag($session_only));
    $self->_get_auth_helper()->reinit_api_manager();
}

=head2 _normalize_local_inference_url($url, $provider)

Auto-append the OpenAI-compatible chat completions path for local inference
providers (llama.cpp, lmstudio). These servers expose the chat
endpoint at /v1/chat/completions and are configured with path_suffix => ''
in CLIO::Providers, so the user must provide the full URL. Normalize the
common mistake of providing a bare host (http://nimo:9090) by appending
the path automatically, with a one-line note about what changed.

Arguments:
- $url: User-supplied URL
- $provider: Current provider name

Returns: ($url, $note)
- $url: Possibly-normalized URL (unchanged if no normalization was needed)
- $note: Undef if no change. Otherwise a short system message describing
  the normalization so the user can verify the URL was rewritten correctly.

=cut

sub _normalize_local_inference_url {
    my ($self, $url, $provider) = @_;

    require CLIO::Providers;
    return ($url, undef) unless CLIO::Providers::is_local_inference($provider);

    # Already a chat completions URL - leave alone.
    return ($url, undef) if $url =~ m{/chat/completions/?$};

    # Bare /v1 or /v1/ - append chat/completions, keeping the version
    # segment. The rewrite used to replace "/v1" with "/chat/completions",
    # producing http://host/chat/completions, which 404s on every
    # llama.cpp-compatible server (the chat endpoint lives under /v1).
    if ($url =~ m{/v1/?$}) {
        (my $rewritten = $url) =~ s{/+$}{};
        $rewritten .= '/chat/completions';
        return ($rewritten, "Normalized: appended /chat/completions to existing /v1");
    }

    # Anything else (bare host or non-/v1 path) - append /v1/chat/completions.
    (my $clean = $url) =~ s{/+$}{};
    my $rewritten = "${clean}/v1/chat/completions";
    return ($rewritten,
        "Normalized: appended /v1/chat/completions. Local inference servers (llama.cpp, "
        . "LM Studio) expect the full chat completions path. Pass a bare host "
        . "like http://localhost:8080 and we'll fill in the rest; pass a custom "
        . "path and it will be left alone.");
}

=head2 _set_model_candidates($models, $session_only)

Handle /api set model with multiple space-separated models for routing.
Stores the list as model_candidates and sets the first as the active model.

Arguments:
  $models       - Arrayref of model strings (e.g. ["openrouter/foo", "kilo/bar"])
  $session_only - If true, store as session-only override

=cut

sub _set_model_candidates {
    my ($self, $models, $session_only) = @_;

    my @candidates;
    for my $m (@$models) {
        next unless $m && length($m);
        my $resolved = $self->{config}->get_model_alias($m);
        push @candidates, $resolved || $m;
    }

    unless (@candidates) {
        $self->display_error_message("No valid models provided");
        return;
    }

    # Validate each model has a valid provider
    my @validated;
    for my $m (@candidates) {
        my ($full_model, $display_model, $target_provider, $api_model) =
            $self->_resolve_model_details($m);

        if ($target_provider ne $self->_effective_provider()) {
            my ($has_auth, $auth_error) = $self->_check_provider_auth($target_provider);
            unless ($has_auth) {
                $self->display_error_message($auth_error);
                $self->display_system_message("Set it with: /api set provider $target_provider && /api set key <your-key>");
                return;
            }
        }

        if ($target_provider eq 'github_copilot') {
            my ($valid, $error) = $self->_validate_github_copilot_model($api_model);
            unless ($valid) {
                $self->display_error_message($error);
                return;
            }
        }

        push @validated, $full_model;
    }

    # Store candidates and set first as active
    if ($session_only) {
        if ($self->{session} && $self->{session}->can('state')) {
            my $state = $self->{session}->state();
            $state->{api_config} ||= {};
            $state->{api_config}{model_candidates} = \@validated;
            $state->{api_config}{model_routing_index} = 0;
            $state->{api_config}{route_name} = undef;  # Inline multi-model set is not a named route
            $self->{session}->save();
        }
    } else {
        # Clear any previously-active named route since the user is defining
        # an ad-hoc list (not using /api route use). Without this, a stale
        # route_name would still show "via <oldname>" in the banner.
        $self->{config}->set('route_name', undef, 0) if $self->{config}->get('route_name');
        $self->{config}->set_model_candidates(\@validated);
        $self->{config}->set_model_routing_index(0);
        $self->{config}->save();
    }

    $self->display_system_message("Model routing enabled with " . scalar(@validated) . " models:");
    for my $i (0 .. $#validated) {
        my $marker = ($i == 0) ? ' (active)' : '';
        $self->display_system_message("  [$i] $validated[$i]$marker");
    }
    $self->display_system_message("Active model: $validated[0]" . $self->_scope_tag($session_only));
    $self->display_system_message("On API errors, CLIO will automatically try the next model in the list");

    # Switch the global/session provider to match the first candidate's
    # provider BEFORE setting the model. /api show would otherwise keep
    # displaying the previous provider even though APIManager routes via
    # the model prefix at request time. All candidates were already
    # validated for auth above, so no auth re-check is needed here.
    my ($first_full, $first_display, $first_provider, $first_api_model) =
        $self->_resolve_model_details($validated[0]);
    my $ok = $self->_activate_model_with_provider($validated[0], $first_provider, $session_only);
    return unless $ok;

    $self->_get_auth_helper()->reinit_api_manager();

    $self->_update_billing_state($validated[0], $first_provider);
    $self->_post_set_model_validation($validated[0], $first_api_model);
}

#==========================================================================
# Role-aware routing subcommands
#==========================================================================

=head2 _route_strategy($name, $strategy)

Set the routing strategy for a route.

  /api route strategy <name> <sequential|role-aware|intelligent>

Converts a sequential route to an extended route (or vice versa) without
losing the model list. When converting to role-aware/intelligent, the
existing models become the sequential fallback list.

=cut

sub _route_strategy {
    my ($self, $name, $strategy) = @_;

    unless ($name && length($name)) {
        # Show current strategy of the active route or all routes
        my $active = $self->{config}->get('route_name');
        if ($active) {
            my $s = $self->{config}->get_route_strategy($active);
            $self->display_key_value('Active route', $active);
            $self->display_key_value('Strategy', $s // 'sequential');
        } else {
            $self->display_system_message("No active route. Set one with /api route use <name>");
        }
        return;
    }

    unless ($strategy && length($strategy)) {
        $self->display_error_message("Usage: /api route strategy <name> <sequential|role-aware|intelligent>");
        $self->writeline("", markdown => 0);
        $self->writeline("Strategies:", markdown => 0);
        $self->writeline("  sequential       - Original sequential model fallback (original /api route behavior)", markdown => 0);
        $self->writeline("  role-aware      - Assign models to work roles (reasoning, coding, documentation, design)", markdown => 0);
        $self->writeline("  intelligent     - Role-aware + adaptive LLM classification of ambiguous tasks", markdown => 0);
        return;
    }

    $strategy = lc($strategy);
    my @valid = qw(sequential role-aware intelligent);
    unless (grep { $_ eq $strategy } @valid) {
        $self->display_error_message("Invalid strategy '$strategy'. Valid: " . join(', ', @valid));
        return;
    }

    # Get current route config
    my $routes = { $self->{config}->list_model_routes() };
    unless (exists $routes->{lc($name)}) {
        $self->display_error_message("Route '$name' not found. Create one with /api route add");
        return;
    }

    my $route_cfg = $self->{config}->get_model_route_config($name);
    unless ($route_cfg && ref($route_cfg) eq 'HASH') {
        $self->display_error_message("Route '$name' has an invalid configuration");
        return;
    }

    # Validate the strategy transition
    require CLIO::Core::RouteManager;
    my $rm = CLIO::Core::RouteManager->new();

    if ($strategy eq 'sequential') {
        # Convert to sequential: extract models list, store as plain arrayref
        my $models = $route_cfg->{models} || [];
        unless (@$models) {
            # No models list — check if roles have models
            my $roles = $route_cfg->{roles} || {};
            my @role_models;
            for my $r (sort keys %$roles) {
                push @role_models, $roles->{$r}{model} if $roles->{$r}{model};
            }
            $models = \@role_models;
        }
        unless (@$models) {
            $self->display_error_message("Cannot convert route '$name' to sequential: no models available (assign roles first)");
            return;
        }
        $self->{config}->set_model_route($name, $models);  # Stores as arrayref (sequential)
    } else {
        # Convert to role-aware/intelligent: ensure we have a hashref
        $route_cfg->{strategy} = $strategy;
        $route_cfg->{models} //= [];
        $route_cfg->{roles} //= {};
        $route_cfg->{default_role} //= 'reasoning';
        $route_cfg->{fallbacks} //= {};
        $route_cfg->{intelligent} //= {};
        $route_cfg->{intelligent}{classification} //= 'adaptive';

        # Validate
        my ($ok, $err) = $rm->validate_route_config($route_cfg);
        unless ($ok) {
            $self->display_error_message("Route config invalid: $err");
            return;
        }

        $self->{config}->set_model_route_config($name, $route_cfg);
    }

    $self->{config}->save();
    $self->_get_auth_helper()->reinit_api_manager();
    $self->display_system_message("Route '$name' strategy set to '$strategy'");

    if ($strategy eq 'role-aware' || $strategy eq 'intelligent') {
        $self->writeline("Assign models to roles with: /api route role $name <role> <model>", markdown => 0);
        $self->writeline("Available roles: reasoning, coding, documentation, design (custom roles supported)", markdown => 0);
    }
}

=head2 _route_role($name, @rest)

Manage role-to-model assignments for a route.

  /api route role <name> <role> <model>     - Assign a model to a role
  /api route role list <name>              - List all role assignments
  /api route role remove <name> <role>     - Remove a role assignment

=cut

sub _route_role {
    my ($self, $name, @rest) = @_;

    unless ($name && length($name)) {
        $self->display_error_message("Usage: /api route role <name> <role|list> <model|...>");
        return;
    }

    my $sub = shift @rest;

    if (!defined $sub || $sub eq '') {
        $self->display_error_message("Usage: /api route role <name> <role> <model>");
        $self->writeline("        /api route role <name> list", markdown => 0);
        $self->writeline("        /api route role <name> remove <role>", markdown => 0);
        return;
    }

    $sub = lc($sub);

    if ($sub eq 'list') {
        _route_role_list($self, $name);
        return;
    }
    elsif ($sub eq 'remove' || $sub eq 'rm') {
        my ($rm_role) = @rest;
        _route_role_remove($self, $name, $rm_role);
        return;
    }

    # Otherwise: /api route role <name> <role> <model>
    my ($role, $model) = ($sub, $rest[0]);
    _route_role_assign($self, $name, $role, $model);
}

sub _route_role_assign {
    my ($self, $name, $role, $model) = @_;

    unless ($role && length($role)) {
        $self->display_error_message("Usage: /api route role <name> <role> <model>");
        return;
    }
    unless ($model && length($model)) {
        $self->display_error_message("Usage: /api route role <name> <role> <model>");
        $self->writeline("Example: /api route role $name coding openrouter/deepseek-v4", markdown => 0);
        return;
    }

    # Get and validate the route config
    my $route_cfg = $self->{config}->get_model_route_config($name);
    unless ($route_cfg) {
        $self->display_error_message("Route '$name' not found. Create one with /api route add");
        return;
    }

    # Validate model has a provider prefix
    my ($full_model, $display_model, $target_provider, $api_model) =
        $self->_resolve_model_details($model);

    # Validate provider auth
    my ($has_auth, $auth_error) = $self->_check_provider_auth($target_provider);
    unless ($has_auth) {
        $self->display_error_message($auth_error);
        $self->display_system_message("Set it with: /api set provider $target_provider && /api set key <your-key>");
        return;
    }

    # Validate model against provider capabilities
    require CLIO::Core::ModelCapabilitiesManager;
    my $mcm = CLIO::Core::ModelCapabilitiesManager->new();
    my $caps = $mcm->get_capabilities($target_provider, $api_model);
    if (!$caps && $target_provider ne 'github_copilot') {
        # Model not found in capabilities database — warn but allow (model
        # may be very new or custom). Don't silently reject.
        $self->display_system_message("Warning: model '$display_model' not found in capabilities database (will still be saved)");
    }

    # Ensure route is role-aware or intelligent
    my $strategy = $route_cfg->{strategy} || 'sequential';
    if ($strategy eq 'sequential') {
        $strategy = 'role-aware';
        $route_cfg->{strategy} = $strategy;
        $route_cfg->{models} //= [];
        $route_cfg->{default_role} = $role;  # Set default to the role being assigned
        $route_cfg->{fallbacks} //= {};
        $route_cfg->{intelligent} //= {};
        $route_cfg->{intelligent}{classification} //= 'adaptive';
    }

    # Assign the role
    $route_cfg->{roles} //= {};
    $route_cfg->{roles}{$role} = { model => $full_model };

    # Validate
    require CLIO::Core::RouteManager;
    my $rm = CLIO::Core::RouteManager->new();
    my ($ok, $err) = $rm->validate_route_config($route_cfg);
    if (!$ok) {
        $self->display_error_message("Route config invalid: $err");
        return;
    }

    $self->{config}->set_model_route_config($name, $route_cfg);
    $self->{config}->save();
    $self->_get_auth_helper()->reinit_api_manager();
    $self->display_system_message("Route '$name': role '$role' -> $display_model");

    # If this is the active route, update the active model if we were
    # using the default role or this role is now the default.
    my $active = $self->{config}->get('route_name');
    if ($active && lc($active) eq lc($name)) {
        my $current_role = $self->{config}->get_route_active_role();
        if ($current_role && lc($current_role) eq lc($route_cfg->{default_role})) {
            # Re-set the active model to the default role's model
            $self->{config}->set('model', $full_model, 0);
            $self->display_system_message("Updated active model to $display_model ($role role)");
        }
    }
}

sub _route_role_list {
    my ($self, $name) = @_;

    my $route_cfg = $self->{config}->get_model_route_config($name);
    unless ($route_cfg) {
        $self->display_error_message("Route '$name' not found.");
        return;
    }

    my $roles = $route_cfg->{roles} || {};
    my $strategy = $route_cfg->{strategy} || 'sequential';
    my $default = $route_cfg->{default_role} || 'reasoning';

    $self->display_command_header("ROLES: $name ($strategy)");
    $self->display_key_value('default_role', $default);

    if (%$roles) {
        for my $role (sort keys %$roles) {
            my $model = $roles->{$role}{model} || '?';
            my $marker = (lc($role) eq lc($default)) ? ' *' : '';
            $self->display_key_value($role, "$model$marker");
        }
    } else {
        $self->display_system_message("  No roles assigned. Use:");
        $self->writeline("  /api route role $name <role> <model>", markdown => 0);
    }

    # Fallthrough keys
    $self->writeline("", markdown => 0);
    my $fallbacks = $route_cfg->{fallbacks} || {};
    if (%$fallbacks) {
        $self->display_command_header("FALLBACKS");
        for my $role (sort keys %$fallbacks) {
            $self->display_key_value($role, join(", ", @{$fallbacks->{$role}}));
        }
    }
}

sub _route_role_remove {
    my ($self, $name, $role) = @_;

    unless ($role && length($role)) {
        $self->display_error_message("Usage: /api route role remove <name> <role>");
        return;
    }

    my $route_cfg = $self->{config}->get_model_route_config($name);
    unless ($route_cfg) {
        $self->display_error_message("Route '$name' not found.");
        return;
    }

    my $roles = $route_cfg->{roles} || {};
    unless (exists $roles->{lc($role)} || exists $roles->{$role}) {
        # Check case-insensitive
        my @keys = keys %$roles;
        unless (grep { lc($_) eq lc($role) } @keys) {
            $self->display_error_message("Role '$role' is not assigned in route '$name'");
            return;
        }
        # Remove case-insensitive
        for my $k (@keys) {
            if (lc($k) eq lc($role)) {
                delete $roles->{$k};
                last;
            }
        }
    } else {
        delete $roles->{$role};
    }

    $self->{config}->set_model_route_config($name, $route_cfg);
    $self->{config}->save();
    $self->_get_auth_helper()->reinit_api_manager();
    $self->display_system_message("Role '$role' removed from route '$name'");
}

=head2 _route_default_role($name, $role)

Set the default role for a route.

  /api route default-role <name> <role>

=cut

sub _route_default_role {
    my ($self, $name, $role) = @_;

    unless ($name && length($name)) {
        $self->display_error_message("Usage: /api route default-role <name> <role>");
        return;
    }
    unless ($role && length($role)) {
        $self->display_error_message("Usage: /api route default-role <name> <role>");
        $self->writeline("Example: /api route default-role $name reasoning", markdown => 0);
        return;
    }

    my $route_cfg = $self->{config}->get_model_route_config($name);
    unless ($route_cfg) {
        $self->display_error_message("Route '$name' not found.");
        return;
    }

    # Ensure strategy is role-aware
    if (($route_cfg->{strategy} // 'sequential') eq 'sequential') {
        $route_cfg->{strategy} = 'role-aware';
        $route_cfg->{fallbacks} //= {};
        $route_cfg->{intelligent} //= {};
    }

    # Validate the role exists in the route's roles
    my $roles = $route_cfg->{roles} || {};
    my $found = 0;
    for my $r (keys %$roles) {
        if (lc($r) eq lc($role)) {
            $route_cfg->{default_role} = $r;  # Preserve original case
            $found = 1;
            last;
        }
    }
    unless ($found) {
        $self->display_error_message("Role '$role' is not defined in route '$name'");
        $self->writeline("Add it with: /api route role $name $role <model>", markdown => 0);
        return;
    }

    require CLIO::Core::RouteManager;
    my $rm = CLIO::Core::RouteManager->new();
    my ($ok, $err) = $rm->validate_route_config($route_cfg);
    if (!$ok) {
        $self->display_error_message("Route config invalid: $err");
        return;
    }

    $self->{config}->set_model_route_config($name, $route_cfg);
    $self->{config}->save();
    $self->_get_auth_helper()->reinit_api_manager();
    $self->display_system_message("Route '$name' default role set to '$role'");
}

=head2 _route_fallback($name, $role, @models)

Set per-role fallback models for a route.

  /api route fallback <name> <role> <model1> [model2 ...]

The fallback models are tried (in order) only when the role's primary
model fails with a retryable error.

=cut

sub _route_fallback {
    my ($self, $name, $role, @models) = @_;

    unless ($name && length($name)) {
        $self->display_error_message("Usage: /api route fallback <name> <role> <model1> [model2 ...]");
        return;
    }
    unless ($role && length($role)) {
        $self->display_error_message("Usage: /api route fallback <name> <role> <model1> [model2 ...]");
        $self->writeline("Example: /api route fallback $name coding openrouter/fallback-model kilo/fallback-model2", markdown => 0);
        return;
    }

    @models = grep { defined && length } @models;
    unless (@models) {
        $self->display_error_message("Must specify at least one fallback model");
        return;
    }

    my $route_cfg = $self->{config}->get_model_route_config($name);
    unless ($route_cfg) {
        $self->display_error_message("Route '$name' not found.");
        return;
    }

    # Validate each fallback model's provider auth
    for my $m (@models) {
        my ($full_model, $display_model, $target_provider, $api_model) =
            $self->_resolve_model_details($m);
        my ($has_auth, $auth_error) = $self->_check_provider_auth($target_provider);
        unless ($has_auth) {
            $self->display_error_message($auth_error);
            $self->display_system_message("Set it with: /api set provider $target_provider && /api set key <your-key>");
            return;
        }
    }

    # Ensure role has a primary model assigned
    my $roles = $route_cfg->{roles} || {};
    my $role_exists = 0;
    for my $r (keys %$roles) {
        if (lc($r) eq lc($role)) { $role_exists = 1; last; }
    }
    unless ($role_exists) {
        $self->display_error_message("Role '$role' is not assigned in route '$name'. Assign a primary model first with /api route role");
        return;
    }

    # Ensure strategy is role-aware
    if (($route_cfg->{strategy} // 'sequential') eq 'sequential') {
        $route_cfg->{strategy} = 'role-aware';
    }
    $route_cfg->{fallbacks} //= {};

    # Store with original case role key
    my $actual_role = $role;
    for my $r (keys %$roles) {
        if (lc($r) eq lc($role)) { $actual_role = $r; last; }
    }
    $route_cfg->{fallbacks}{$actual_role} = \@models;

    require CLIO::Core::RouteManager;
    my $rm = CLIO::Core::RouteManager->new();
    my ($ok, $err) = $rm->validate_route_config($route_cfg);
    if (!$ok) {
        $self->display_error_message("Route config invalid: $err");
        return;
    }

    $self->{config}->set_model_route_config($name, $route_cfg);
    $self->{config}->save();
    $self->_get_auth_helper()->reinit_api_manager();
    $self->display_system_message("Route '$name': fallback for role '$role' set to " .
        join(", ", @models) . " (" . scalar(@models) . " model" . (scalar(@models) == 1 ? '' : 's') . ")");
}

=head2 _route_explain()

Explain the current routing decision: active route, strategy, role,
selected model, and candidates.

=cut

sub _route_explain {
    my ($self) = @_;

    my $cfg = $self->{config};
    my $route_name = $cfg->get('route_name');
    my $strategy = 'sequential';
    my $active_role = undef;
    my $candidates = $cfg->get_model_candidates() || [];
    my $routing_index = $cfg->get_model_routing_index() // 0;

    if ($route_name && $cfg->can('get_route_strategy')) {
        $strategy = $cfg->get_route_strategy($route_name) || 'sequential';
        $active_role = $cfg->get_route_active_role() if $cfg->can('get_route_active_role');
    }

    $self->display_command_header("ROUTING EXPLAIN");

    $self->display_key_value('Active route', $route_name // '(none)');
    $self->display_key_value('Strategy', $strategy);

    if ($strategy ne 'sequential') {
        my $route_cfg = $route_name && $cfg->can('get_model_route_config')
            ? $cfg->get_model_route_config($route_name)
            : undef;

        if ($route_cfg && ref($route_cfg) eq 'HASH') {
            $active_role = $active_role || ($route_cfg->{default_role} || 'reasoning');
            $self->display_key_value('Work role', $active_role // '(none)');
            $self->display_key_value('Default role', $route_cfg->{default_role} || 'reasoning');

            # Show the current role's model and fallbacks
            require CLIO::Core::RouteManager;
            my $rm = CLIO::Core::RouteManager->new();
            if ($active_role) {
                my $role_model = $rm->get_role_models($route_cfg, $active_role);
                my $role_fbs = $rm->get_role_fallbacks($route_cfg, $active_role);
                $self->display_key_value("Role model", $role_model // '(unassigned)') if $role_model;
                if (@$role_fbs) {
                    $self->display_key_value("Role fallbacks", join(", ", @$role_fbs));
                }
            }

            # Show all role assignments
            my $roles = $route_cfg->{roles} || {};
            if (%$roles) {
                $self->writeline("", markdown => 0);
                $self->display_command_header("ROLE ASSIGNMENTS");
                for my $r (sort keys %$roles) {
                    my $m = $roles->{$r}{model} || '?';
                    my $marker = (lc($r) // '') eq (lc($active_role) // '') ? ' *' : '';
                    $self->display_key_value($r, $m . $marker);
                }
            }

            # Show intelligent classification settings
            my $intel = $route_cfg->{intelligent} || {};
            if (%$intel) {
                $self->writeline("", markdown => 0);
                $self->display_command_header("CLASSIFICATION");
                $self->display_key_value('mode', $intel->{classification} || 'adaptive');
                $self->display_key_value('planner_model', $intel->{planner_model} || '(not set)') if $intel->{planner_model};
            }
        }
    }

    # Show runtime state
    $self->writeline("", markdown => 0);
    $self->display_command_header("RUNTIME STATE");
    if (ref($candidates) eq 'ARRAY' && @$candidates) {
        for my $i (0 .. $#$candidates) {
            my $marker = ($i == $routing_index) ? ' (active)' : '';
            $self->display_system_message("  [$i] $candidates->[$i]$marker");
        }
        $self->display_key_value('candidates', scalar(@$candidates) . " models");
    } else {
        $self->display_system_message("  (no routing candidates)");
    }

    # Show routing decision history (last 5)
    if ($self->{session}) {
        require Scalar::Util;
        if (Scalar::Util::blessed($self->{session}) && $self->{session}->can('state')) {
            my $state = $self->{session}->state();
            if ($state && $state->{routing_decisions}) {
                my @decisions = @{ $state->{routing_decisions} };
                my $count = scalar @decisions;
                if ($count) {
                    $self->writeline("", markdown => 0);
                    $self->display_command_header("RECENT DECISIONS ($count total)");
                    for my $i (reverse 0..$#decisions) {
                        last if $count - $i > 5;
                        my $d = $decisions[$i];
                        my $ts = scalar localtime($d->{timestamp});
                        my $role_str = $d->{role} ? " role=$d->{role}" : '';
                        my $to_str = $d->{to_model} ? " -> $d->{to_model}" : '';
                        $self->display_system_message(sprintf(
                            "  %s [%s] %s%s%s (attempt %d/%d)",
                        $ts, $d->{decision}, $d->{error_label}, $role_str, $to_str,
                        $d->{attempts} // 0, $d->{max_attempts} // 0
                    ));
                }
            }
        }
    }
    }
}

=head2 _route_history($count)

Show recent routing decisions and recovery outcomes.

  /api route history [N]  - Show last N decisions (default 20, max 50)

=cut

sub _route_history {
    my ($self, $count) = @_;

    $count = 20 unless defined $count && $count =~ /^\d+$/;
    $count = 50 if $count > 50;

    $self->display_command_header("ROUTING HISTORY (last $count)");

    my @history = ();
    if ($self->{session}) {
        require Scalar::Util;
        if (Scalar::Util::blessed($self->{session}) && $self->{session}->can('state')) {
            my $state = $self->{session}->state();
            if ($state && $state->{routing_decisions}) {
                @history = @{ $state->{routing_decisions} };
            }
        }
    }

    unless (@history) {
        $self->display_system_message("No routing decisions recorded for this session.");
        $self->display_system_message("Decisions are recorded when model routing is active (route with >1 candidates).");
        return;
    }

    # Show most recent first
    my $start = @history > $count ? $#history - $count + 1 : 0;
    for my $i (reverse $start .. $#history) {
        my $d = $history[$i];
        my $ts = localtime($d->{timestamp});
        my $role_str = $d->{role} ? " (role: $d->{role})" : '';

        $self->writeline("", markdown => 0);
        $self->display_system_message("$ts" . ($role_str));
        $self->display_key_value('decision', $d->{decision});
        $self->display_key_value('error', $d->{error_label} // $d->{error_type});
        $self->display_key_value('attempts', ($d->{attempts} // '?') . '/' . ($d->{max_attempts} // '?'));
        if ($d->{from_model} && $d->{to_model}) {
            $self->display_key_value('from', $d->{from_model});
            $self->display_key_value('to', $d->{to_model});
        } elsif ($d->{to_model}) {
            $self->display_key_value('model', $d->{to_model});
        }
        if (exists $d->{phase}) {
            $self->display_key_value('phase', $d->{phase} == 2 ? 'all-providers-rate-limited' : 'normal-cycling');
        }
        if (exists $d->{wait_seconds}) {
            $self->display_key_value('wait', $d->{wait_seconds} . 's');
        }
    }
}

sub _set_model {
    my ($self, $value, $session_only) = @_;

    # Clear any active route_name AND model_candidates since user is
    # switching to a single explicit model. Without clearing model_candidates,
    # a previous /api route use would leave stale entries that ErrorHandler
    # treats as active routing and silently cycles through on API errors,
    # contradicting the user's explicit single-model choice.
    if ($self->{config}->get('route_name')) {
        $self->{config}->set('route_name', undef, 0);
    }
    if (@{($self->{config}->get_model_candidates() || [])} > 0) {
        $self->{config}->set_model_candidates([]);
        $self->{config}->set_model_routing_index(0);
    }

    # Handle multiple space-separated models for routing:
    #   /api set model "openrouter/foo kilo/bar vercel/baz"
    my @model_list = split(/\s+/, $value);
    if (@model_list > 1) {
        $self->_set_model_candidates(\@model_list, $session_only);
        return;
    }

    # Resolve model aliases
    my $resolved = $self->{config}->get_model_alias($value);
    if ($resolved) {
        $self->display_system_message("Alias '$value' -> $resolved");
        $value = $resolved;
    }

    my ($full_model, $display_model, $target_provider, $api_model) =
        $self->_resolve_model_details($value);

    # Validate that the target provider has credentials configured.
    # Skipped when the target provider is already the current one (no switch implied).
    if ($target_provider ne $self->_effective_provider()) {
        my ($has_auth, $auth_error) = $self->_check_provider_auth($target_provider);
        unless ($has_auth) {
            $self->display_error_message($auth_error);
            $self->display_system_message("Set it with: /api set provider $target_provider && /api set key <your-key>");
            return;
        }
    }

    # Validate model for GitHub Copilot
    if ($target_provider eq 'github_copilot') {
        my ($valid, $error) = $self->_validate_github_copilot_model($api_model);
        unless ($valid) {
            $self->display_error_message($error);
            return;
        }
    }

    # Switch the global/session provider if needed and set the model.
    # Without the provider switch, /api show would keep displaying the
    # previous provider even though APIManager routes via the model prefix.
    my $ok = $self->_activate_model_with_provider($full_model, $target_provider, $session_only);
    return unless $ok;

    $self->display_system_message("Model set to: $display_model" . $self->_scope_tag($session_only));
    $self->_get_auth_helper()->reinit_api_manager();

    # Update billing state for /usage
    $self->_update_billing_state($full_model, $target_provider);

    # Post-set validation
    $self->_post_set_model_validation($full_model, $api_model);
}

=head2 _resolve_model_details

Resolve model details including provider prefix, full model name, and target provider.

Returns: ($full_model, $display_model, $target_provider, $api_model)

=cut

sub _resolve_model_details {
    my ($self, $value) = @_;

    require CLIO::Providers;
    my $current_provider = $self->_effective_provider();
    my $full_model = $value;
    my $display_model = $value;
    my $has_provider_prefix = 0;
    my $target_provider = $current_provider;
    my $api_model = $value;

    if ($value =~ m{^([a-z][a-z0-9_.-]*)/(.+)$}i) {
        my ($prefix, $rest) = ($1, $2);
        # Accept both built-in provider prefixes (e.g. "openai") and custom
        # provider aliases (e.g. "anthropic_test"). Without the
        # is_custom_provider check, custom-prefix model strings were silently
        # treated as belonging to the current provider.
        if (CLIO::Providers::provider_exists($prefix) ||
            ($self->{config} && $self->{config}->can('is_custom_provider') &&
             $self->{config}->is_custom_provider($prefix))) {
            $has_provider_prefix = 1;
            $target_provider = $prefix;
            $api_model = $rest;
            $full_model = $value;
            $display_model = $value;
        }
    }

    if (!$has_provider_prefix && $current_provider) {
        $full_model = "$current_provider/$value";
        $display_model = $full_model;
    }

    return ($full_model, $display_model, $target_provider, $api_model);
}

=head2 _activate_model_with_provider($full_model, $target_provider, $session_only)

Switch the active provider (if needed) and set the model in a single
operation. Centralises the model-prefix-to-provider-switch logic so
C</_route_use>, C</_set_model>, and C</_set_model_candidates> all behave
the same way.

Why this exists: previously, /api route use (and /api set model with a
provider-prefixed model) updated C<$config->{model}> but left
C<$config->{provider}> and C<$config->{api_base}> pointing at whatever
was active before. /api show then displayed a stale provider even
though APIManager routed correctly via the model prefix at request time.
The --route CLI startup flag already had the correct ordering (clio:355-380);
this helper brings the /api path into line.

The order is important: C<set_provider> is called FIRST (which loads the
new provider's per-provider stored or default api_base and api_key, and
sets the provider's default model). Only THEN do we set the model on top
so set_provider's default model doesn't clobber the intended model.

Returns 1 on success, 0 when the target provider lacks credentials (in
which case an error is displayed and the caller should abort). When
C<$target_provider> equals the current provider (or is undef), no switch
is performed - this prevents unnecessary per-provider base clobbering
and avoids triggering the github_copilot OAuth flow on /api set model
when the user already has github_copilot active.

Arguments:
  $full_model      - Fully-prefixed model name (e.g. "openrouter/foo")
  $target_provider - Provider prefix from the model (e.g. "openrouter") or
                      undef if the model has no prefix
  $session_only    - If true, store the provider/model override in session
                      state instead of mutating the global config

=cut

sub _activate_model_with_provider {
    my ($self, $full_model, $target_provider, $session_only) = @_;

    my $current_provider = $self->_effective_provider();
    my $needs_switch = $target_provider && length($target_provider)
                       && $target_provider ne $current_provider;

    if ($needs_switch) {
        # Verify auth before switching so we don't leave the config in a
        # broken state (provider switched, api_key loaded as empty).
        my ($has_auth, $auth_error) = $self->_check_provider_auth($target_provider);
        unless ($has_auth) {
            $self->display_error_message($auth_error);
            $self->display_system_message("Set it with: /api set provider $target_provider && /api set key <your-key>");
            return 0;
        }

        if ($session_only) {
            # Session override: stash in state so display_config shows
            # "(session)" and the global config stays clean.
            if ($self->{session} && $self->{session}->can('state')) {
                my $state = $self->{session}->state();
                $state->{api_config} ||= {};
                $state->{api_config}{provider} = $target_provider;
                my $stored_base = $self->{config}->get_provider_base($target_provider);
                my $base_provider = $self->{config}->resolve_custom_provider($target_provider);
                my $provider_config = CLIO::Providers::get_provider($base_provider);
                if ($provider_config) {
                    $state->{api_config}{api_base} = $stored_base || $provider_config->{api_base};
                    my $provider_key = $self->{config}->get_provider_key($target_provider);
                    $state->{api_config}{api_key} = $provider_key if $provider_key;
                }
                $self->{session}->save();
            }
        } else {
            # Global: set_provider configures api_base + api_key from the
            # per-provider store (or provider default) and sets the provider
            # default model. We override the model on top in the next step.
            $self->{config}->set_provider($target_provider);
        }
    }

    $self->_set_api_setting('model', $full_model, $session_only);
    return 1;
}

=head2 _check_provider_auth

Check whether the given provider has credentials configured.
Returns ($has_auth, $error_message). $has_auth is 1 when credentials
are present OR when the provider does not require explicit credentials
(e.g. github_copilot with device flow, llama.cpp, lmstudio).

=cut

sub _check_provider_auth {
    my ($self, $provider) = @_;

    # Resolve custom alias to base provider so built-in flags apply
    # (e.g. 'nimo' -> 'llama.cpp' so local-inference auth check works)
    my $base_provider = $provider;
    if ($self->{config} && $self->{config}->can('resolve_custom_provider')) {
        $base_provider = $self->{config}->resolve_custom_provider($provider);
    }

    # Providers that don't need an API key in CLIO config
    my %NO_KEY_NEEDED = map { $_ => 1 } qw(
        github_copilot
        llama.cpp
        lmstudio
    );

    return (1, '') if $NO_KEY_NEEDED{$base_provider};

    # If the base provider's requires_auth is 'copilot' or 'none',
    # it doesn't need a stored API key.
    require CLIO::Providers;
    my $pdef = CLIO::Providers::get_provider($base_provider);
    if ($pdef && $pdef->{requires_auth} && ($pdef->{requires_auth} eq 'copilot' || $pdef->{requires_auth} eq 'none')) {
        return (1, '');
    }

    my $provider_key = $self->{config}->get_provider_key($provider);
    if ($provider_key) {
        return (1, '');
    }

    return (0, "Provider '$provider' has no API key configured.");
}

=head2 _validate_github_copilot_model

Validate a model for GitHub Copilot provider.

Returns: ($valid, $error_message)

=cut

sub _validate_github_copilot_model {
    my ($self, $api_model) = @_;

    require CLIO::Core::ModelRegistry;
    my $registry_args = {};
    eval {
        require CLIO::Core::GitHubCopilotModelsAPI;
        my $models_api = CLIO::Core::GitHubCopilotModelsAPI->new(debug => $self->{debug});
        $registry_args->{github_copilot_api} = $models_api;
    };

    my $registry = CLIO::Core::ModelRegistry->new(%$registry_args);
    return $registry->validate_model($api_model);
}

=head2 _post_set_model_validation

Post-set validation for model capabilities.

=cut

sub _post_set_model_validation {
    my ($self, $full_model, $api_model) = @_;

    if ($self->{ai_agent} && $self->{ai_agent}->{api}) {
        eval {
            my $caps = $self->{ai_agent}->{api}->get_model_capabilities($full_model);
            if ($caps && defined $caps->{supports_tools} && !$caps->{supports_tools}) {
                $self->display_system_message("Note: Model '$api_model' does not support function calling. CLIO tools will be disabled.");
            }
        };
    }
}

sub _set_provider {
    my ($self, $value, $session_only) = @_;

    require CLIO::Providers;
    my ($valid, $error) = CLIO::Providers::validate_provider($value, $self->{config});
    unless ($valid) {
        $self->display_error_message($error);
        return;
    }

    if ($session_only) {
        if ($self->{session} && $self->{session}->state()) {
            my $state = $self->{session}->state();
            $state->{api_config} ||= {};
            $state->{api_config}{provider} = $value;

            # Load the provider's api_base (per-provider stored or default) and api_key
            # so the session can actually use this provider.
            # Resolve custom aliases to their base provider for registry lookups
            # (get_provider only knows built-ins), while keeping stored
            # api_base/api_key keyed under the alias name.
            my $stored_base = $self->{config}->get_provider_base($value);
            my $base_provider = $self->{config}->resolve_custom_provider($value);
            my $provider_config = CLIO::Providers::get_provider($base_provider);
            if ($provider_config) {
                $state->{api_config}{api_base} = $stored_base || $provider_config->{api_base};
                # Load per-provider API key
                my $provider_key = $self->{config}->get_provider_key($value);
                if ($provider_key) {
                    $state->{api_config}{api_key} = $provider_key;
                }

                # Match the global provider switch: activate the provider's
                # default model. Without this the previous provider's model
                # string stays active, its prefix wins in
                # _prepare_endpoint_config, and the request goes to the old
                # provider even though the session says otherwise.
                my $default_model = $provider_config->{model};
                if (defined $default_model && length $default_model) {
                    if ($default_model =~ m{^\Q$base_provider\E/}
                        || $provider_config->{keep_model_prefix}) {
                        (my $stripped = $default_model) =~ s{^\Q$base_provider\E/}{};
                        $state->{api_config}{model} = "$value/$stripped";
                    } else {
                        $state->{api_config}{model} = "$value/$default_model";
                    }
                }
            }

            $self->{session}->save();
            $self->display_system_message("Provider set to: $value (this session)");
            $self->_gateway_disclosure(
                $value,
                (CLIO::Providers::get_provider($base_provider) || {})->{name}
            );
        }
    } else {
        if ($self->{config}->set_provider($value)) {
            my $config = $self->{config}->get_all();
            my $has_stored_base = $self->{config}->get_provider_base($value);
            my $base_source = $has_stored_base ? "stored" : "provider default";

            if ($self->{config}->save()) {
                $self->display_system_message("Switched to provider: $value");
                $self->display_system_message("  API Base: " . $config->{api_base} . " (from $base_source)");
                $self->display_system_message("  Model: " . $config->{model} . " (from provider)");
            } else {
                $self->display_system_message("Switched to provider: $value (warning: failed to save)");
            }

            # Disclose the data path at the moment the user commits to it.
            $self->_gateway_disclosure(
                $value,
                (CLIO::Providers::get_provider($value) || {})->{name}
            );

            # Clear any session-only provider/api_base/api_key overrides
            # so the new global values take effect immediately
            if ($self->{session} && $self->{session}->state()) {
                my $state = $self->{session}->state();
                if ($state->{api_config}) {
                    delete $state->{api_config}{provider};
                    delete $state->{api_config}{api_base};
                    delete $state->{api_config}{api_key};
                    delete $state->{api_config}{model};
                    $self->{session}->save();
                }
            }

            if ($value eq 'github_copilot') {
                $self->_get_auth_helper()->check_github_auth();
            }
        }
    }
    $self->_get_auth_helper()->reinit_api_manager();

    # Update billing state for /usage. Ask the live manager for the model
    # actually in effect: a session-only provider switch changes the active
    # model without touching the global config.
    my $api_manager = $self->_current_api_manager();
    my $new_model = ($api_manager && $api_manager->can('get_current_model'))
        ? $api_manager->get_current_model()
        : ($self->{config}->get('model') || '');
    $self->_update_billing_state($new_model, $value);
}

sub _set_api_setting {
    my ($self, $key, $value, $session_only) = @_;

    if ($session_only) {
        # Session-only: store in session state only (not global config)
        if ($self->{session} && $self->{session}->state()) {
            my $state = $self->{session}->state();
            $state->{api_config} ||= {};
            $state->{api_config}{$key} = $value;
            $self->{session}->save();
        }
    } else {
        # Global: save to config file only - do NOT write to session state.
        # Session state should only contain explicit session-only overrides,
        # not copies of global config (which creates stale values on resume).
        $self->{config}->set($key, $value);
        $self->{config}->save();

        # If this key previously had a session-only override, clear it
        # so the global value takes effect immediately
        if ($self->{session} && $self->{session}->state()) {
            my $state = $self->{session}->state();
            if ($state->{api_config} && exists $state->{api_config}{$key}) {
                delete $state->{api_config}{$key};
                $self->{session}->save();
            }
        }
    }
}

=head2 _parse_token_count($value)

Parse a token count value with optional k/M suffix into a raw integer.
Supports formats like "128000", "128k", "1M", "256K".
May be called as instance method or class method.

Returns: integer token count, or undef if invalid.

=cut

sub _parse_token_count {
    my $value;
    if (@_ == 2) {
        # Called as instance/class method: ($self, $value)
        $value = $_[1];
    } else {
        # Called as function: ($value)
        $value = $_[0];
    }
    return undef unless defined $value && $value ne '';

    # Strip whitespace
    $value =~ s/^\s+|\s+$//g;

    # Pure integer
    if ($value =~ /^(\d+)$/) {
        return $1 + 0;
    }

    # Integer with k/K or m/M suffix (with optional decimals)
    if ($value =~ /^(\d+(?:\.\d+)?)\s*([kKmM])$/) {
        my ($num, $suffix) = ($1, lc($2));
        my $multiplier = ($suffix eq 'k') ? 1000 : 1000000;
        return int($num * $multiplier);
    }

    return undef;
}

=head2 _format_token_count($count)

Format a token count for display (e.g. 128000 -> "128k", 1000000 -> "1.0M").
May be called as instance method or class method.

Returns: formatted string.

=cut

sub _format_token_count {
    my $count;
    if (@_ == 2) {
        # Called as instance/class method: ($self, $count)
        $count = $_[1];
    } else {
        # Called as function: ($count)
        $count = $_[0];
    }
    return '0' unless defined $count && $count > 0;
    if ($count >= 1000000) {
        my $m = $count / 1000000;
        return $m == int($m) ? int($m) . 'M' : sprintf('%.1fM', $m);
    }
    elsif ($count >= 1000) {
        my $k = $count / 1000;
        return $k == int($k) ? int($k) . 'k' : sprintf('%.1fk', $k);
    }
    return $count . '';
}

=head2 _humanize_cap_name($cap)

Convert capability cap setting names to user-friendly labels.
Examples: context_window -> Context window, max_output -> Max output,
max_prompt -> Max prompt.

=cut

sub _humanize_cap_name {
    my ($cap) = @_;
    return 'Context window' if $cap eq 'context_window';
    return 'Max output' if $cap eq 'max_output';
    return 'Max prompt' if $cap eq 'max_prompt';
    return $cap;
}

=head2 _set_capability_cap($setting, $value, $session_only)

Handle /api set context_window|max_output|max_prompt <value>.

Caps the model's reported value. Use this to save tokens by limiting
the effective context/output/prompt budget below the model's maximum.

Accepts token counts in raw form (128000) or with k/M suffix (128k, 1M).
Pass 'reset', 'default', or '0' to clear the cap and use the model's value.

=cut

sub _set_capability_cap {
    my ($self, $setting, $value, $session_only) = @_;

    my $config_key = "cap_$setting";

    if (!defined $value || $value eq '' || $value =~ /^(reset|default|off|0)$/i) {
        if ($session_only) {
            $self->_write_session_override($config_key, undef);
        } else {
            # A true cap reset must scrub stale per-model entries that
            # would otherwise shadow the cleared global value on the
            # next load (same bug as the sampling_* reset path).
            $self->{config}->set($config_key, 0);
            $self->{config}->clear_model_scoped($config_key);
            $self->{config}->save();
        }
        $self->display_system_message("$setting cap cleared (using model default)" . $self->_scope_tag($session_only));
        return;
    }

    my $tokens = _parse_token_count($value);
    unless ($tokens && $tokens > 0) {
        $self->display_error_message("Invalid $setting value: '$value'");
        $self->writeline("Use raw tokens (128000) or suffixed form (128k, 1M), or 'reset' to clear", markdown => 0);
        return;
    }

    unless ($tokens >= 1000) {
        $self->display_error_message("$setting cap too small: $tokens (minimum 1000 tokens)");
        return;
    }

    if ($session_only) {
        $self->_write_session_override($config_key, $tokens);
    } else {
        $self->{config}->set($config_key, $tokens);
        $self->{config}->save();
    }
    $self->display_system_message(
        sprintf("%s capped at %s%s",
            $setting,
            _format_token_count($tokens),
            $self->_scope_tag($session_only)
        )
    );
}

=head2 _set_max_iterations($value, $session_only)

Handle /api set max_iterations <number|0>.

Sets the agent iteration limit. 0 removes the limit entirely: the agent
loops until it produces a final answer or hits one of the other
termination guards (tool error loop, session error budget, completion
gate). Without this setting, interactive runs are unlimited and
non-interactive runs (--input, piped stdin, sub-agents, remote
execution) use the safety default.

Accepts a non-negative integer. Use --session to apply the change to
the current session only.

Arguments:
    $value       - The limit (integer >= 0; 0 means unlimited)
    $session_only - When true, apply to this session instead of persisting

=cut

sub _set_max_iterations {
    my ($self, $value, $session_only) = @_;

    if (!defined $value || $value !~ /^\d+$/) {
        $self->display_error_message("Invalid max_iterations value: '$value'");
        $self->writeline("Use a non-negative integer. 0 removes the limit entirely (unlimited).", markdown => 0);
        return;
    }

    my $limit = $value + 0;
    my $label = $limit ? $limit : 'unlimited';

    unless ($self->{config}) {
        $self->display_error_message("Cannot set max_iterations: no configuration is loaded");
        return;
    }

    if ($session_only) {
        # Written directly rather than through _write_session_override:
        # that helper treats 0 as "clear the override", but 0 is a
        # meaningful value here (unlimited).
        my $state = ($self->{session} && $self->{session}->can('state'))
            ? $self->{session}->state() : undef;
        if ($state) {
            $state->{api_config} ||= {};
            $state->{api_config}{max_iterations} = $limit;
            $self->{session}->save() if $self->{session}->can('save');
        }
        $self->display_system_message("Iteration limit set to $label" . $self->_scope_tag(1));
        return;
    }

    $self->{config}->set('max_iterations', $limit);
    $self->{config}->save();
    $self->display_system_message("Iteration limit set to $label" . $self->_scope_tag(0));
    $self->writeline("Takes effect on the next turn.", markdown => 0);
}

=head2 _write_session_override($config_key, $value)

Store a session-only override for a setting (mirrors _set_api_setting
semantics). The session value takes effect immediately; the global
config is left untouched so disk state stays clean. Used by capability
cap and force handlers that share the api_config session namespace.

Arguments:
    $config_key - The config key (e.g. 'cap_context_window', 'force_tools')
    $value      - The override value; undef or '' clears the override.
                  0 is a real value (temperature=0, presence_penalty=0)
                  and is stored, not treated as a clear.

=cut

sub _write_session_override {
    my ($self, $config_key, $value) = @_;

    return unless $self->{session} && $self->{session}->can('state');
    my $state = $self->{session}->state();
    $state->{api_config} ||= {};

    my $clearing = (!defined $value) || (!ref($value) && $value eq '');
    if ($clearing) {
        delete $state->{api_config}{$config_key};
    } else {
        $state->{api_config}{$config_key} = $value;
    }

    $self->{session}->save() if $self->{session}->can('save');
}

=head2 _set_capability_force($setting, $value, $session_only)

Handle /api set tools|vision|reasoning <on|off|auto>.

Force a capability on or off regardless of what the model reports.
Use 'auto' (or 'reset') to clear the override and use the model's value.

=cut

sub _set_capability_force {
    my ($self, $setting, $value, $session_only) = @_;

    my $config_key = "force_$setting";
    my $normalized = lc($value // '');

    # Clear triggers - these explicitly ask to revert to model default.
    # A true reset scrubs stale per-model entries so they cannot shadow
    # the cleared global value on the next load.
    if ($normalized =~ /^(auto|reset|default|'')$/) {
        if ($session_only) {
            $self->_write_session_override($config_key, undef);
        } else {
            $self->{config}->set($config_key, '');
            $self->{config}->clear_model_scoped($config_key);
            $self->{config}->save();
        }
        $self->display_system_message("$setting override cleared (using model default)" . $self->_scope_tag($session_only));
        return;
    }

    # Boolean force values
    unless ($normalized =~ /^(on|off|true|false|enabled|disabled)$/) {
        $self->display_error_message("Invalid $setting value: '$value'");
        $self->writeline("Valid values: on, off, auto (use model default)", markdown => 0);
        return;
    }

    my $forced = ($normalized =~ /^(on|true|enabled)$/) ? 'on' : 'off';
    if ($session_only) {
        $self->_write_session_override($config_key, $forced);
    } else {
        $self->{config}->set($config_key, $forced);
        $self->{config}->save();
    }
    $self->display_system_message("$setting forced: $forced" . $self->_scope_tag($session_only));
}

=head2 _current_api_manager

Return the live APIManager. The command modules hold the AI agent, and
reinit_api_manager() replaces the agent's api object when the model or
provider changes; a reference captured at construction time would be
stale. `api_manager` is kept as a fallback for callers that inject one.

=cut

sub _current_api_manager {
    my ($self) = @_;

    if ($self->{ai_agent} && $self->{ai_agent}->{api}) {
        return $self->{ai_agent}->{api};
    }
    return $self->{api_manager};
}

=head2 _effective_provider

Provider currently in effect: the live APIManager knows about session-only
provider overrides, so ask it first. Falls back to the global config when
no manager is available (early startup, unit tests).

=cut

sub _effective_provider {
    my ($self) = @_;

    my $api_manager = $self->_current_api_manager();
    if ($api_manager && $api_manager->can('get_current_provider')) {
        my $provider = eval { $api_manager->get_current_provider() };
        return $provider if defined $provider && length $provider;
    }

    return $self->{config} ? ($self->{config}->get('provider') || '') : '';
}

=head2 _sync_session_model_limits($model, $provider)

Refresh the session's model-derived limits after a model change.

State::max_tokens and State::max_output_tokens are initialized from the
model in effect when the session starts. They are read by tools that
inspect a session budget and are persisted into the session file, so a
model switch that leaves the old model's values behind means the session
reports and preserves a stale context window.

Both values are overwritten unconditionally. When the capability lookup
fails (new model, provider unreachable, unknown local server), the
provider's default context window and the default output cap are used.
Conditionally updating only when caps are present would preserve the
previous model's numbers, which is the failure this exists to prevent.

Arguments:
  $model    - Full model id, including the provider prefix
  $provider - Provider name (optional; resolved from config when omitted)

=cut

sub _sync_session_model_limits {
    my ($self, $model, $provider) = @_;

    return unless $model;
    return unless $self->{session} && $self->{session}->can('state');
    my $state = $self->{session}->state();
    return unless $state;

    my $api_manager = $self->_current_api_manager();
    my $caps;
    if ($api_manager && $api_manager->can('get_model_capabilities')) {
        $caps = eval { $api_manager->get_model_capabilities($model) };
        log_debug('Config', "Model caps lookup for $model failed: $@") if $@;
    }

    my $provider_name = $provider || $self->{config}->get('provider') || '';
    my $base_provider = $provider_name;
    if ($self->{config}->can('resolve_custom_provider')) {
        $base_provider = $self->{config}->resolve_custom_provider($provider_name);
    }

    my $ctx_window = $caps && ($caps->{max_context_window_tokens}
                            || $caps->{context_window}
                            || $caps->{max_prompt_tokens});
    if (!$ctx_window) {
        require CLIO::Providers;
        $ctx_window = CLIO::Providers::default_context_window($base_provider);
    }
    if ($ctx_window && $ctx_window > 0
        && ($state->{max_tokens} // 0) != $ctx_window) {
        log_debug('Config', "Updated session max_tokens to $ctx_window"
            . " (model $model context window)");
        $state->{max_tokens} = $ctx_window;
    }

    require CLIO::Core::Defaults;
    my $max_output = ($caps && $caps->{max_output_tokens})
        || CLIO::Core::Defaults::DEFAULT_MAX_OUTPUT_TOKENS();
    if ($max_output && $max_output > 0
        && ($state->{max_output_tokens} // 0) != $max_output) {
        log_debug('Config', "Updated session max_output_tokens to $max_output"
            . " (model $model output cap)");
        $state->{max_output_tokens} = $max_output;
    }

    # Persist immediately: on resume the session loads these values before
    # the first request, so an unsaved change would be lost.
    $self->{session}->save() if $self->{session}->can('save');
}

# Update session billing state when provider or model changes mid-session.
# Ensures /usage shows correct model name and quota without restart.
# Also refreshes the model-derived session limits (context window and output
# cap) so trimming and /context use the new model's values immediately.
sub _update_billing_state {
    my ($self, $model, $provider) = @_;

    return unless $self->{session};
    my $state = $self->{session}->can('state') ? $self->{session}->state() : undef;
    return unless $state;

    # Model-derived limits are not billing data. Refresh them even when the
    # session has no billing block (e.g. a synthetic/test session), and do it
    # before the billing-only updates so a missing billing hash cannot skip it.
    $self->_sync_session_model_limits($model, $provider);

    return unless $state->{billing};

    # Update model name
    $state->{billing}{model} = $model if $model;

    # Reset multiplier (will be re-fetched below for copilot)
    $state->{billing}{multiplier} = 0;

    # Update selected_provider for Billing.pm's _get_active_provider()
    $state->{selected_provider} = $provider if $provider;

    # Fetch billing multiplier for GitHub Copilot models
    if ($provider && $provider eq 'github_copilot' && $model) {
        eval {
            require CLIO::Core::GitHubCopilotModelsAPI;
            my $models_api = CLIO::Core::GitHubCopilotModelsAPI->new(debug => $self->{debug});

            # Strip provider prefix for API lookup
            my $api_model = $model;
            if ($api_model =~ m{^([a-z][a-z0-9_.-]*)/(.+)$}i && provider_exists($1)) {
                $api_model = $2;
            }

            my $billing = $models_api->get_model_billing($api_model);
            if ($billing && defined $billing->{multiplier}) {
                $state->{billing}{multiplier} = $billing->{multiplier};
                log_debug('Config', "Updated billing: $api_model -> $billing->{multiplier}x");
            }
            if ($billing && $billing->{category}) {
                $state->{billing}{category} = $billing->{category};
            }
            if ($billing && $billing->{vendor}) {
                $state->{billing}{vendor} = $billing->{vendor};
            }
        };
    }

    # Refresh quota for GitHub Copilot
    if ($provider && $provider eq 'github_copilot') {
        eval {
            require CLIO::Core::CopilotUserAPI;
            my $user_api = CLIO::Core::CopilotUserAPI->new(debug => $self->{debug});
            my $user_data = $user_api->get_cached_user();

            if ($user_data) {
                my $premium = $user_data->get_premium_quota();
                if ($premium) {
                    $state->{quota} = {
                        entitlement       => $premium->{entitlement},
                        used              => $premium->{used},
                        available         => $premium->{entitlement} - $premium->{used},
                        percent_remaining => $premium->{percent_remaining},
                        overage_used      => $premium->{overage_count} || 0,
                        overage_permitted => $premium->{overage_permitted},
                        reset_date        => $user_data->{quota_reset_date_utc} || 'unknown',
                        last_updated      => time(),
                    };
                }

                $state->{copilot_user} = {
                    login            => $user_data->{login},
                    copilot_plan     => $user_data->{copilot_plan},
                    access_type_sku  => $user_data->{access_type_sku},
                };
            }
        };
    }
}

sub display_config {
    my ($self) = @_;

    $self->display_command_header("API Configuration");

    # Session-only overrides win over the global config; show what a
    # request will actually use rather than the global value with a tag.
    my $state = ($self->{session} && $self->{session}->can('state'))
        ? $self->{session}->state() : undef;
    my $ac = ($state && ref($state->{api_config}) eq 'HASH')
        ? $state->{api_config} : {};

    my $provider = (defined $ac->{provider} && length $ac->{provider})
        ? $ac->{provider} : ($self->{config}->get('provider') || 'not set');
    my $model    = (defined $ac->{model} && length $ac->{model})
        ? $ac->{model} : ($self->{config}->get('model') || 'not set');
    my $api_base = (defined $ac->{api_base} && length $ac->{api_base})
        ? $ac->{api_base} : ($self->{config}->get('api_base') || 'not set');
    my $api_key  = (defined $ac->{api_key} && length $ac->{api_key})
        ? $ac->{api_key} : ($self->{config}->get('api_key') || '');

    my $display_key = $api_key
        ? substr($api_key, 0, 8) . '...' . substr($api_key, -4)
        : 'not set';

    # Check for session-only overrides
    my %session_overrides;
    for my $key (qw(provider model api_base api_key max_iterations)) {
        $session_overrides{$key} = 1
            if exists $ac->{$key} && defined $ac->{$key} && length $ac->{$key};
    }

    my $session_tag = sub { $session_overrides{$_[0]} ? $self->colorize(" (session)", 'SYSTEM') : "" };

    $self->display_key_value("Provider", $provider . $session_tag->('provider'), 16);
    $self->display_key_value("Model",    $model . $session_tag->('model'),       16);
    $self->display_key_value("API Base", $api_base . $session_tag->('api_base'), 16);
    $self->display_key_value("API Key",  $display_key . $session_tag->('api_key'), 16);

    # Anthropic resolves credentials from several places (environment
    # bearer token, environment key, configured key, Workload Identity
    # Federation) and picks the protocol version from the endpoint. Show
    # which one a request will actually use so a 401 does not require
    # guessing, and so the version in effect is visible.
    my $base_provider = eval { $self->{config}->resolve_custom_provider($provider) } // $provider;
    if ($provider && $provider ne 'not set' && $base_provider eq 'anthropic') {
        my $cred_line = eval {
            require CLIO::Core::AnthropicAuth;
            require CLIO::Providers;
            my $def = CLIO::Providers::get_provider($base_provider) || {};
            my $endpoint = $def->{api_base} // 'https://api.anthropic.com/v1/messages';
            my $auth = CLIO::Core::AnthropicAuth->new(
                config        => $self->{config},
                api_base      => $api_base ne 'not set' ? $api_base : $endpoint,
                api_key       => (defined $ac->{api_key} && length $ac->{api_key})
                    ? $ac->{api_key}
                    : $self->{config}->get_provider_key($provider),
                provider_name => $provider,
            );
            $auth->describe($provider);
        };
        $cred_line = 'unavailable' if !defined $cred_line || $@;
        $self->display_key_value("Credential", $cred_line, 16);
    }

    # Resolve the provider's reasoning schema once. Everything below
    # that describes effort/mode/schema depends on it, so computing it
    # here keeps the display consistent and avoids a second resolution.
    my $schema      = $self->_get_current_provider_schema();
    my $schema_mode = ref($schema) eq 'HASH' ? ($schema->{mode} // '') : '';

    # Local inference servers (llama.cpp, LM Studio, Ollama) accept no
    # reasoning parameters. thinking_effort and thinking_mode are never
    # read for them, and the reasoning parameter is never sent. Listing
    # them as live settings implied they did something.
    #
    # With no provider selected at all there is no schema to describe
    # either, and a fresh config showing "Think Effort: medium" invites
    # people to tune a setting that nothing reads yet.
    my $provider_configured = ($provider ne 'not set');

    # No schema at all means the provider definition declares no reasoning
    # parameters, so nothing is ever injected - same practical outcome as
    # an explicit "disabled". Treating undef as "maybe" printed live-looking
    # Thinking rows for llama.cpp and Ollama.
    my $reasoning_suppressed = ($schema_mode eq 'disabled' || !$schema_mode);

    # Show thinking settings
    my $thinking = $self->{config}->get('show_thinking') ? 'on' : 'off';
    my $effort   = $self->{config}->get('thinking_effort');
    my $mode     = $self->{config}->get('thinking_mode');
    $self->display_key_value("Thinking", $thinking, 16);

    if (!$provider_configured) {
        # Nothing selected: the remaining rows all describe a provider.
    } elsif ($reasoning_suppressed) {
        # A value the user deliberately set stays visible, tagged so it
        # does not look like it is silently in effect. Defaults are
        # omitted entirely - they carry no information here.
        my $unused = $self->colorize(" (not used by $provider)", 'SYSTEM');
        if (defined $effort && $effort ne 'medium') {
            $self->display_key_value("Think Effort", $effort . $unused, 16);
        }
        if (defined $mode && $mode ne 'auto') {
            $self->display_key_value("Think Mode", $mode . $unused, 16);
        }
    } else {
        $self->display_key_value("Think Effort", $effort // 'medium', 16);
        $self->display_key_value("Think Mode",   $mode // 'auto', 16);
    }

    # Show the agent iteration limit. An explicit 0 means unlimited, which
    # reads as a bare "0" otherwise and hides the actual behaviour.
    my $iter_limit = $self->{config}->get('max_iterations');
    my $iter_display = defined $iter_limit
        ? ($iter_limit ? $iter_limit : 'unlimited')
        : 'default';
    $self->display_key_value("Max Iterations", $iter_display . $session_tag->('max_iterations'), 16);

    # Show reasoning mode from model capabilities (how the model handles thinking)
    my $reasoning_mode;
    if ($provider_configured && $self->{ai_agent} && $self->{ai_agent}->{api}) {
        my $api_manager = $self->{ai_agent}->{api};
        if ($api_manager->can('get_model_capabilities')) {
            my $caps = eval {
                $api_manager->get_model_capabilities($model)
            };
            $reasoning_mode = $caps->{reasoning_mode} if $caps;
        }
    }

    # Show how reasoning params reach the provider. Suppressed for local
    # inference (there are none) and when the schema is unknown, since
    # "unknown" is a bug report, not a setting.
    my $schema_label;
    if ($schema_mode eq 'native') {
        $schema_label = 'native (handled by provider API)';
    } elsif ($schema_mode eq 'effort') {
        $schema_label = "effort ($schema->{param})";
    } elsif ($schema_mode eq 'nested') {
        $schema_label = "nested ($schema->{param})"
            . ($schema->{values} ? " values: " . join(',', @{$schema->{values}}) : "");
    } elsif ($schema_mode eq 'think_object') {
        $schema_label = "think_object ($schema->{think_param})";
    } elsif ($schema_mode eq 'mixed') {
        $schema_label = "mixed ($schema->{think_param} + $schema->{effort_param})";
    }
    # The schema describes the selected provider. With none selected the
    # resolver returns a generic default, which would read as if that
    # provider were in effect.
    $self->display_key_value("Reasoning", $schema_label, 16)
        if $schema_label && $provider_configured;

    if ($reasoning_mode && $provider_configured && !$reasoning_suppressed) {
        $self->display_key_value("Reason Mode", $reasoning_mode, 16);
    }

    # Show search configuration. The backend is always shown (it is the
    # setting people actually change); the engine and key only when the
    # selected backend uses them, so a direct-HTTP setup does not
    # advertise an unused "not set" key.
    my $search_provider = $self->{config}->get('search_provider') || 'auto';
    my $serpapi_key = $self->{config}->get('serpapi_key') || '';
    $self->display_key_value("Search Provider", $search_provider, 16);

    # search_engine is a SerpAPI parameter. Brave and DuckDuckGo direct
    # take no engine, so showing it next to them implied a setting that
    # had no effect. 'auto' resolves to SerpAPI when a key is present.
    if ($search_provider eq 'serpapi'
        || ($search_provider eq 'auto' && $serpapi_key)) {
        my $search_engine = $self->{config}->get('search_engine') || 'auto';
        $self->display_key_value("Search Engine", $search_engine, 16);
    }

    if ($serpapi_key) {
        my $display_serpapi = substr($serpapi_key, 0, 8) . '...' . substr($serpapi_key, -4);
        $self->display_key_value("SerpAPI Key", $display_serpapi, 16);
    }

    # Show GitHub PAT (only when set)
    my $github_pat = $self->{config}->get('github_pat') || '';
    if ($github_pat) {
        my $display_pat = substr($github_pat, 0, 8) . '...' . substr($github_pat, -4);
        $self->display_key_value("GitHub PAT", $display_pat, 16);
    }

   # Show sampling overrides (only when set). Priority matches what a
    # request will actually use: CLI flag (this run) > session > saved.
    my %sampling_labels = (
        temperature        => 'Temperature',
        top_p              => 'Top P',
        top_k              => 'Top K',
        min_p              => 'Min P',
        presence_penalty   => 'Presence Penalty',
        repetition_penalty => 'Repetition Penalty',
    );
    for my $param (qw(temperature top_p top_k min_p presence_penalty repetition_penalty)) {
        my $key = "sampling_$param";
        my ($val, $tag);
        my $transient = $self->{config}->can('transient_value')
            ? $self->{config}->transient_value($key)
            : undef;
        if (defined $transient) {
            ($val, $tag) = ($transient, ' (this run)');
        }
        elsif (exists $ac->{$key} && defined $ac->{$key} && $ac->{$key} ne '') {
            ($val, $tag) = ($ac->{$key}, ' (session)');
        }
        else {
            my $saved = $self->{config}->get($key);
            ($val, $tag) = ($saved, ' (override)') if defined $saved && $saved ne '';
        }
        if (defined $val) {
            $self->display_key_value($sampling_labels{$param}, $val . $tag, 20);
        }
    }

    # Show capability cap overrides (only when set). A cap equal to the
    # model's own value is not a cap - it is the model default, and
    # printing "256k (cap 256k, model: 256k)" implied a limit that was
    # never applied.
    for my $cap (qw(context_window max_output max_prompt)) {
        my $val = $self->{config}->get("cap_$cap");
        next unless defined $val && $val && $val > 0;

        my $model_default = $self->_get_model_default_for_cap($cap);
        my $suffix;
        if ($model_default && $val == $model_default) {
            $suffix = " (model default)";
        } elsif ($model_default) {
            $suffix = sprintf(" (cap; model reports %s)", _format_token_count($model_default));
        } else {
            $suffix = " (override)";
        }
        $self->display_key_value(
            _humanize_cap_name($cap),
            _format_token_count($val) . $suffix,
            16
        );
    }

    # Show capability force overrides (only when set)
    for my $cap (qw(tools vision reasoning)) {
        my $val = $self->{config}->get("force_$cap");
        if (defined $val && $val ne '') {
            $self->display_key_value(
                "Force $cap",
                $val,
                16
            );
        }
    }

    if (keys %session_overrides) {
        $self->writeline("", markdown => 0);
        $self->display_system_message("(session) = session-only override, use /api set <key> <value> to save globally");
    }

    $self->writeline("", markdown => 0);
}

=head2 _get_model_default_for_cap($cap)

Look up the model's actual default value for a capability cap (context_window,
max_output, max_prompt). Used by /api show to display what the model reports
versus what is currently capped.

Returns: integer token count, or undef if not available.

=cut

sub _get_model_default_for_cap {
    my ($self, $cap) = @_;

    return undef unless $self->{ai_agent} && $self->{ai_agent}->{api};

    my $caps = eval { $self->{ai_agent}->{api}->get_model_capabilities() };
    return undef unless $caps && ref($caps) eq 'HASH';

    my $key = $cap eq 'context_window' ? 'max_context_window_tokens'
           : $cap eq 'max_output'     ? 'max_output_tokens'
           : $cap eq 'max_prompt'     ? 'max_prompt_tokens'
           : undef;

    return undef unless $key;
    return undef unless defined $caps->{$key} && $caps->{$key} > 0;
    return $caps->{$key};
}

sub display_providers {
    my ($self, @args) = @_;

    require CLIO::Providers;

    my $detail_name = $args[0] || '';

    if ($detail_name) {
        $self->_show_provider_details($detail_name);
        return;
    }

    $self->display_command_header("Available Providers");

    my @providers = CLIO::Providers::list_providers();
    my $current = $self->{config}->get('provider') || '';
    my @custom = $self->{config}->list_custom_providers();

    # Column widths are computed from the rows about to print rather than
    # fixed, so a longer provider name added later widens the column instead
    # of overrunning the auth column. Both the id and the display name get a
    # column: the id is what the user types into /api set provider, the name
    # is what the service calls itself. They diverge whenever a provider is
    # rebranded (uberllm renders as "MartLLM") and a list showing only the
    # id is then unrecognisable to someone looking for the brand.
    #
    # Widths are measured in terminal columns, matching how pad_to fills
    # them. Registry ids are ASCII, but a custom alias name is user-supplied
    # and can carry a Wide codepoint.
    my ($id_w, $name_w) = (0, 0);
    for my $name (@providers) {
        my $provider = CLIO::Providers::get_provider($name);
        next unless $provider;
        $id_w = display_width($name) if display_width($name) > $id_w;
        my $display = $provider->{name} || '';
        my $dw = display_width($display);
        $name_w = $dw if $display ne $name && $dw > $name_w;
    }
    for my $cp (@custom) {
        my $n = $cp->{name} // '';
        $id_w = display_width($n) if display_width($n) > $id_w;
    }
    # Floor of 8 keeps a one- or two-provider list from collapsing.
    $id_w   = 8  if $id_w   < 8;
    $name_w = 8  if $name_w < 8;

    # The hint names the left column explicitly. The right column is the
    # provider's display name, which is NOT accepted by these commands, so a
    # bare "<name>" here would invite people to type the brand they can see.
    $self->writeline("  " . $self->colorize('[gateway] routes to models made by other labs - see /api provider <id> (left column)', 'DIM'), markdown => 0);
    $self->writeline("", markdown => 0);

    for my $name (@providers) {
        my $provider = CLIO::Providers::get_provider($name);
        next unless $provider;

        my $display = $provider->{name} || $name;
        my $marker = ($name eq $current) ? $self->colorize(" (active)", 'PROMPT') : '';

        my $has_key = $self->{config}->get_provider_key($name) ? 1 : 0;
        if ($name eq 'github_copilot') {
            eval {
                require CLIO::Core::GitHubAuth;
                my $auth = CLIO::Core::GitHubAuth->new(debug => 0);
                $has_key = $auth->is_authenticated() ? 1 : 0;
            };
        }

        my $auth_status = $has_key
            ? $self->colorize("\x{2713} ", 'SUCCESS')
            : $self->colorize("  ", 'DIM');

        my $auth_req = $self->_format_auth_requirement($provider);

        # Pad plain text first (by display width, not character count), then
        # colorize, to avoid ANSI codes breaking alignment. A name identical
        # to the id is left out rather than printed twice; the column is
        # still consumed so the auth column stays aligned either way.
        my $padded_name = pad_to($name, $id_w);
        my $display_col = ($display eq $name) ? '' : pad_to($display, $name_w);
        my $gw_tag = $self->_gateway_tag($name);

        my $line = "  " . $auth_status . $self->colorize($padded_name, 'USER') . ' ';
        $line .= $display_col eq '' ? ' ' x $name_w : $self->colorize($display_col, 'DIM');
        $line .= ' ' . $self->colorize($auth_req, 'DIM') . $gw_tag . $marker;
        $self->writeline($line, markdown => 0);
    }

    # Show custom provider aliases (if any)
    if (@custom) {
        $self->writeline("", markdown => 0);
        $self->display_command_header("CUSTOM PROVIDERS (" . scalar(@custom) . ")");
        $self->writeline("", markdown => 0);

        for my $cp (@custom) {
            my $name = $cp->{name};
            my $marker = ($name eq $current) ? $self->colorize(" (active)", 'PROMPT') : '';
            my $has_key = $cp->{has_key};

            my $auth_status = $has_key
                ? $self->colorize("\x{2713} ", 'SUCCESS')
                : $self->colorize("  ", 'DIM');

            my $base = $self->colorize($cp->{base_provider}, 'DATA');
            my $padded_name = pad_to($name, $id_w);
            $self->writeline("  " . $auth_status . $self->colorize($padded_name, 'USER') . ' ' . (' ' x $name_w) . ' ' . $self->colorize("alias for $base", 'DIM') . $marker, markdown => 0);
        }
        $self->writeline("", markdown => 0);
        $self->display_system_message("Add: $PROVIDER_ADD_USAGE");
    }
}

sub _show_provider_details {
    my ($self, $name) = @_;

    require CLIO::Providers;
    # Resolve custom aliases so /api providers <alias> shows the alias's
    # own endpoint and credential state rather than "Unknown provider".
    my $is_alias = 0;
    my $provider = CLIO::Providers::get_provider($name);
    if (!$provider) {
        my $base = CLIO::Providers::resolve_custom_provider($name, $self->{config});
        if (defined $base && $base ne $name) {
            $provider = CLIO::Providers::get_provider($base);
            $is_alias = 1;
        }
    }

    unless ($provider) {
        $self->display_error_message("Unknown provider: $name");
        $self->display_system_message("Use /api providers to see available providers");
        return;
    }

    # An alias has its own endpoint and key, so report those instead of the
    # base provider's defaults.
    my $stored_base = $self->{config} ? $self->{config}->get_provider_base($name) : undef;
    my $api_base = $stored_base || $provider->{api_base} || 'N/A';
    my $display_name = $is_alias
        ? "$name (alias for $provider->{name})"
        : ($provider->{name} || $name);

    $self->display_command_header("Provider: " . $display_name);

    $self->display_section_header("INFO");
    $self->display_key_value("Name",     $display_name, 16);
    $self->display_key_value("API Base", $api_base,      16);
    $self->display_key_value("Default Model", $provider->{model} || 'N/A', 16);

    my $auth_req = $self->_format_auth_requirement($provider);
    $self->display_key_value("Auth", $auth_req, 16);

    $self->writeline("", markdown => 0);
    $self->_gateway_disclosure($name, $provider->{name});
    $self->display_section_header("SETUP");
    $self->writeline("  " . $self->colorize("/api set provider $name", 'USER'), markdown => 0);

    my $req = $provider->{requires_auth} // '';
    if ($req eq 'none') {
        # Local-inference providers and their aliases need no credential.
        $self->writeline("  " . $self->colorize("No API key needed", 'DIM'), markdown => 0);
        if ($is_alias) {
            $self->writeline("  "
                . $self->colorize("/api set base <url>", 'USER')
                . "  " . ($stored_base ? "(configured)" : "(none set)")
                . " or " . $self->colorize("/api set key <value>", 'USER'),
                markdown => 0);
        }
    } elsif ($req eq 'copilot') {
        $self->writeline("  " . $self->colorize("/api login", 'USER'), markdown => 0);
    } else {
        my $has_key = $self->{config} ? $self->{config}->get_provider_key($name) : undef;
        $self->writeline("  "
            . $self->colorize("/api set key <your-api-key>", 'USER')
            . ($has_key ? "  (configured)" : "  (not set)"),
            markdown => 0);
    }

    if ($provider->{notes}) {
        $self->writeline("", markdown => 0);
        $self->display_section_header("NOTES");
        for my $note (@{$provider->{notes}}) {
            $self->writeline("  - $note", markdown => 0);
        }
    }

    $self->writeline("", markdown => 0);
}

sub _format_auth_requirement {
    my ($self, $provider) = @_;

    my $req = $provider->{requires_auth} || '';
    return 'API Key'        if $req eq 'apikey';
    return 'OAuth (GitHub)' if $req eq 'copilot';
    return 'None'           if $req eq 'none';
    return 'API Key';  # default for unknown
}

# Disclosure for providers that forward requests to models authored by
# other labs. The user's prompts, and any source code in them, are
# processed by the gateway operator before reaching the upstream lab, so
# the gateway's retention policy applies alongside the upstream's. The
# flag is architectural rather than a trust rating, so the wording stays
# neutral and states the mechanism instead of implying a verdict.
sub _gateway_disclosure {
    my ($self, $name, $display_name) = @_;

    require CLIO::Providers;
    return unless CLIO::Providers::is_third_party_gateway($name);

    my $who = $display_name || $name;
    $self->writeline($self->colorize("  Data path: gateway", 'WARNING'), markdown => 0);
    $self->writeline($self->colorize("  $who forwards requests to models made by other labs.", 'DIM'), markdown => 0);
    $self->writeline($self->colorize("  Your prompts and any code in them are processed by $who", 'DIM'), markdown => 0);
    $self->writeline($self->colorize("  before reaching the upstream provider, and ${who}'s retention", 'DIM'), markdown => 0);
    $self->writeline($self->colorize("  policy applies alongside the upstream's.", 'DIM'), markdown => 0);
    $self->writeline("", markdown => 0);
}

# Short inline tag for the provider list, so gateways are distinguishable
# at a glance without a wall of text per row.
sub _gateway_tag {
    my ($self, $name) = @_;

    require CLIO::Providers;
    return '' unless CLIO::Providers::is_third_party_gateway($name);
    return ' ' . $self->colorize('[gateway]', 'WARNING');
}

sub handle_alias {
    my ($self, @args) = @_;

    my $name = shift @args;

    unless ($name) {
        my %aliases = $self->{config}->list_model_aliases();

        unless (%aliases) {
            $self->display_system_message("No model aliases defined");
            $self->writeline("", markdown => 0);
            $self->display_system_message("Create one: /api alias <name> <model>");
            $self->display_system_message("Example:    /api alias fast gpt-5-mini");
            return;
        }

        $self->display_command_header("MODEL ALIASES");

        my $max_name_len = 0;
        for my $n (keys %aliases) {
            $max_name_len = length($n) if length($n) > $max_name_len;
        }
        $max_name_len = 12 if $max_name_len < 12;

        for my $n (sort keys %aliases) {
            $self->display_command_row($n, $aliases{$n}, $max_name_len + 4);
        }
        $self->writeline("", markdown => 0);
        return;
    }

    unless ($name =~ /^[a-zA-Z][a-zA-Z0-9_-]*$/) {
        $self->display_error_message("Invalid alias name: '$name'");
        $self->display_system_message("Alias names must start with a letter and contain only letters, numbers, hyphens, underscores");
        return;
    }

    my $value = shift @args;

    if ($value && $value eq '--delete') {
        if ($self->{config}->delete_model_alias($name)) {
            $self->{config}->save();
            $self->display_system_message("Alias '$name' removed");
        } else {
            $self->display_error_message("Alias '$name' not found");
        }
        return;
    }

    unless (defined $value && $value ne '') {
        my $existing = $self->{config}->get_model_alias($name);
        if ($existing) {
            $self->display_system_message("$name -> $existing");
        } else {
            $self->display_error_message("Alias '$name' not found");
            $self->display_system_message("Create it: /api alias $name <model>");
        }
        return;
    }

    $self->{config}->set_model_alias($name, $value);
    $self->{config}->save();
    $self->display_system_message("Alias set: $name -> $value");

=head2 handle_remove(@args)

Handle /api remove <provider> - Remove a provider's stored credentials and custom base.

Removes stored API key, custom base URL, and if the provider is the current one,
resets to the default provider.

=cut

sub handle_remove {
    my ($self, @args) = @_;

    my $provider = shift @args // '';

    unless ($provider && $provider !~ /^\s*$/) {
        $self->display_error_message("Usage: /api remove <provider>");
        $self->display_system_message("Removes stored credentials and custom base for a provider");

        # Show which providers have stored data
        my @stored = $self->{config}->list_provider_keys();
        if (@stored) {
            $self->writeline("", markdown => 0);
            $self->display_system_message("Providers with stored keys: " . join(', ', @stored));
        }
        return;
    }

    # Check if it's a custom provider or built-in
    require CLIO::Providers;
    my $is_builtin = CLIO::Providers::provider_exists($provider);
    my $is_custom = $self->{config}->is_custom_provider($provider);

    unless ($is_builtin || $is_custom) {
        $self->display_error_message("Unknown provider: $provider");
        my @providers = CLIO::Providers::list_all_providers();
        $self->display_system_message("Available: " . join(', ', @providers));
        return;
    }

    my $removed = 0;

    # Remove stored API key
    {
        my $api_keys = $self->{config}{config}{api_keys} // {};
        if (exists $api_keys->{$provider}) {
            delete $api_keys->{$provider};
            $removed++;
            $self->display_system_message("Removed API key for '$provider'");
        }
    }

    # Remove stored API base
    {
        my $api_bases = $self->{config}{config}{api_bases} // {};
        if (exists $api_bases->{$provider}) {
            delete $api_bases->{$provider};
            $removed++;
            $self->display_system_message("Removed custom API base for '$provider'");
        }
    }

    unless ($removed) {
        $self->display_system_message("No stored credentials or custom base found for '$provider'");
        return;
    }

    # If the removed provider is the current one, switch to default
    my $current = $self->{config}->get('provider');
    if ($current && $current eq $provider) {
        $self->{config}->set_provider('github_copilot');
        $self->{config}->save();
        $self->display_system_message("Switched to default provider 'github_copilot' (was current)");
    } else {
        $self->{config}->save();
    }
}

# Custom provider removal goes through the dedicated _provider_remove method.

}

# Validation helpers

=head2 handle_provider(@args)

Handle /api provider subcommands for managing custom provider aliases.

Custom providers allow configuring multiple accounts for the same provider
type (e.g., two Anthropic accounts). Each custom provider stores its own
API key and optional base URL override.

Examples:
    $PROVIDER_ADD_USAGE                          Register a custom provider
    /api provider add <name> <base-provider> <api-key> <api-base>  ...with both
    /api provider list                           List all custom providers
    /api provider remove <name>                  Remove a custom provider

The API key and base URL may be passed in either order; a value starting
with a URL scheme (http:// or https://) is detected automatically. A base
URL for a local-inference provider is normalized exactly as
/api set base normalizes it, so a bare host gets /v1/chat/completions.

=cut

sub handle_provider {
    my ($self, @args) = @_;

    my $sub = shift @args // '';

    unless ($sub) {
        $self->display_error_message("Usage: /api provider <add|list|remove> [args...]");
        $self->writeline("", markdown => 0);
        $self->writeline("  $PROVIDER_ADD_USAGE", markdown => 0);
        $self->writeline("    Register a custom provider alias, e.g.:", markdown => 0);
        $self->writeline("    /api provider add anthropic_test anthropic sk-ant-api-...", markdown => 0);
        $self->writeline("    /api provider add nimo llama.cpp http://nimo:9090", markdown => 0);
        $self->writeline("  /api provider list", markdown => 0);
        $self->writeline("    List all custom providers", markdown => 0);
        $self->writeline("  /api provider remove <name>", markdown => 0);
        $self->writeline("    Remove a custom provider", markdown => 0);
        return;
    }

    $sub = lc($sub);

    if ($sub eq 'list' || $sub eq 'ls') {
        $self->_provider_list();
        return;
    }

    if ($sub eq 'add' || $sub eq 'create') {
        $self->_provider_add(@args);
        return;
    }

    if ($sub eq 'remove' || $sub eq 'rm' || $sub eq 'delete') {
        $self->_provider_remove(@args);
        return;
    }

    $self->display_error_message("Unknown subcommand: /api provider $sub");
    $self->display_system_message("Available: add, list, remove");
}

sub _provider_list {
    my ($self) = @_;

    my @custom = $self->{config}->list_custom_providers();

    if (!@custom) {
        $self->display_command_header("CUSTOM PROVIDERS");
        $self->writeline("No custom providers configured.", markdown => 0);
        $self->writeline("", markdown => 0);
        $self->display_system_message("Add one: $PROVIDER_ADD_USAGE");
        return;
    }

    $self->display_command_header("CUSTOM PROVIDERS (" . scalar(@custom) . ")");
    $self->writeline("", markdown => 0);

    for my $cp (@custom) {
        my $key_status = $cp->{has_key}
            ? $self->colorize('configured', 'success_message')
            : $self->colorize('no key', 'warning_message');
        my $base = $self->colorize($cp->{base_provider}, 'DATA');
        my $name = $self->colorize($cp->{name}, 'ASSISTANT');
        $self->writeline("  $name - $base ($key_status)", markdown => 0);
        if ($cp->{api_base}) {
            $self->writeline("    Base: " . $self->colorize($cp->{api_base}, 'DATA'), markdown => 0);
        }
        $self->writeline("", markdown => 0);
    }

    $self->display_system_message("Add: $PROVIDER_ADD_USAGE");
}

sub _provider_add {
    my ($self, @args) = @_;

    my ($name, $base_provider, @rest) = @args;

    # Parse trailing args order-independently: any value matching a URL
    # scheme is treated as api_base, everything else as api_key. This lets
    # users pass them in either order:
    #   /api provider add nimo llama.cpp http://nimo:9090/v1/chat/completions
    #   /api provider add nimo llama.cpp <key> http://nimo:9090/v1/chat/completions
    #   /api provider add nimo llama.cpp http://nimo:9090/v1/chat/completions <key>
    my ($api_key, $api_base);
    for my $val (@rest) {
        next unless defined $val && length($val);
        if ($val =~ m{^[a-z][a-z0-9+\-.]*://}i) {
            $api_base = $val;
        } else {
            $api_key = $val;
        }
    }

    unless ($name && $base_provider) {
        $self->display_error_message("Usage: $PROVIDER_ADD_USAGE");
        $self->writeline("", markdown => 0);
        $self->display_system_message("Example: /api provider add nimo llama.cpp http://nimo:9090/v1/chat/completions");
        $self->display_system_message("Example: /api provider add anthropic_test anthropic sk-ant-api-... https://api.anthropic.com");
        return;
    }

    $name = lc($name);
    $base_provider = lc($base_provider);

    # Validate base provider exists
    require CLIO::Providers;
    unless (CLIO::Providers::provider_exists($base_provider)) {
        $self->display_error_message("Unknown base provider: $base_provider");
        my @providers = CLIO::Providers::list_providers();
        $self->display_system_message("Available providers: " . join(', ', @providers));
        return;
    }

    # Normalize the base URL for local inference providers, the same way
    # /api set base does. Without this an alias registered with a bare host
    # (http://localhost:8000) stores the host verbatim and every request
    # 404s, because llama.cpp and LM Studio serve the chat endpoint at
    # /v1/chat/completions and the provider declares no path suffix.
    if ($api_base) {
        my ($normalized, $note) = $self->_normalize_local_inference_url($api_base, $base_provider);
        if ($note) {
            $api_base = $normalized;
            $self->display_system_message($note);
        }
    }

    # A non-URL argument is an API key. Reject one that looks like a
    # host:port (a base URL typed without its scheme), so a mistyped
    # endpoint is not stored as a credential - the provider would then
    # appear to have a key and every request would send a hostname in the
    # Authorization header.
    if (defined $api_key && $api_key =~ m{^[A-Za-z0-9._-]+:\d+(?:/|\z)}) {
        $self->display_error_message("'$api_key' looks like a host:port, not an API key");
        $self->display_system_message("Pass a base URL with a scheme: http://$api_key");
        return;
    }

    # Prevent collision with built-in provider names
    if (CLIO::Providers::provider_exists($name)) {
        $self->display_error_message("'$name' is already a built-in provider name");
        return;
    }

    # Prevent duplicate custom provider names
    if ($self->{config}->is_custom_provider($name)) {
        $self->display_error_message("Custom provider '$name' already exists");
        $self->display_system_message("Use '/api provider remove $name' to remove it first");
        return;
    }

    eval {
        $self->{config}->add_custom_provider($name, $base_provider, $api_key, $api_base);
    };
    if ($@) {
        $self->display_error_message("Failed to add custom provider: $@");
        return;
    }

    my $base_def = CLIO::Providers::get_provider($base_provider);
    my $display = $base_def ? $base_def->{name} : $base_provider;
    $self->display_success_message("Added custom provider '$name' -> $display");
    if ($api_key) {
        $self->display_system_message("API key stored for '$name'");
    } else {
        $self->display_system_message("Set API key: /api set key <value>  (with provider set to '$name')");
    }
    if ($api_base) {
        $self->display_system_message("Custom API base stored for '$name'");
    }
}

sub _provider_remove {
    my ($self, @args) = @_;

    my $name = shift @args;

    unless ($name) {
        $self->display_error_message("Usage: /api provider remove <name>");
        return;
    }

    $name = lc($name);

    unless ($self->{config}->is_custom_provider($name)) {
        $self->display_error_message("Unknown custom provider: $name");
        return;
    }

    # Capture whether this was the active provider BEFORE removing it.
    # remove_custom_provider clears the provider setting itself, so reading
    # it afterwards always reported "not current" and the reset message
    # never ran - the user was left with no provider configured at all.
    my $was_current = (($self->{config}->get('provider') // '') eq $name) ? 1 : 0;

    # Clean up stored credentials
    my $api_keys = $self->{config}{config}{api_keys} // {};
    my $had_key = exists $api_keys->{$name};
    my $api_bases = $self->{config}{config}{api_bases} // {};
    my $had_base = exists $api_bases->{$name};

    my $result = $self->{config}->remove_custom_provider($name);

    $self->display_success_message("Removed custom provider '$name'");
    if (!$had_key && !$had_base) {
        $self->display_system_message("No stored credentials or base found for '$name'");
    }

    if ($was_current) {
        # remove_custom_provider has already cleared the provider setting.
        # Do not silently pick a different provider here: the user's key
        # was for the alias, so any replacement would be unconfigured and
        # the next request would fail with a missing-API-key error that
        # points nowhere near this command.
        $self->{config}->save();
        $self->display_system_message("'$name' was the active provider - no provider is selected now");
        $self->display_system_message("Pick one with: /api set provider <name>");
    }
}

sub _detect_api_type {
    my ($self, $api_base) = @_;

    my %api_configs = (
        'github_copilot' => ['github_copilot', 'https://api.githubcopilot.com/models'],
        'openai'         => ['openai', 'https://api.openai.com/v1/models'],
        'dashscope-cn'   => ['dashscope', 'https://dashscope.aliyuncs.com/compatible-mode/v1/models'],
        'dashscope-intl' => ['dashscope', 'https://dashscope-intl.aliyuncs.com/compatible-mode/v1/models'],
        'llama.cpp'      => ['llama.cpp', 'http://localhost:8080/v1/models'],
    );

    if (exists $api_configs{$api_base}) {
        return @{$api_configs{$api_base}};
    }

    if ($api_base =~ m{githubcopilot\.com}i) {
        return ('github_copilot', 'https://api.githubcopilot.com/models');
    } elsif ($api_base =~ m{openai\.com}i) {
        return ('openai', 'https://api.openai.com/v1/models');
    } elsif ($api_base =~ m{dashscope.*\.aliyuncs\.com}i) {
        my $base_url = $api_base;
        $base_url =~ s{/+$}{};
        $base_url =~ s{/compatible-mode/v1.*$}{};
        return ('dashscope', "$base_url/compatible-mode/v1/models");
    } elsif ($api_base =~ m{^https?://[^/]+:8080/}i) {
        # llama.cpp conventionally listens on 8080. Use the user-supplied base URL
        # directly so LAN deployments (e.g. http://max:8080) work.
        my $base_url = $api_base;
        $base_url =~ s{/chat/completions$}{};
        $base_url =~ s{/v1$}{};
        $base_url =~ s{/+$}{};
        return ('llama.cpp', "$base_url/v1/models");
    }

    if ($api_base =~ m{^https?://}) {
        my $models_url = $api_base;
        $models_url =~ s{/+$}{};

        if ($models_url =~ m{/chat/completions$}) {
            $models_url =~ s{/chat/completions$}{/models};
        }
        elsif ($models_url =~ m{/v1$}) {
            $models_url .= "/models";
        } elsif ($models_url !~ m{/models$}) {
            $models_url .= "/models";
        }

        return ('generic', $models_url);
    }

    return (undef, undef);
}

sub _validate_url {
    my $self = shift;
    my ($url) = @_;

    unless (defined $url && length($url)) {
        return (0, "URL cannot be empty");
    }

    if ($url =~ m{^https?://[^\s]+$}) {
        return (1, '');
    }

    if ($url =~ m{^[a-z][a-z0-9+\-.]*://[^\s]+$}i) {
        if ($url =~ m{^ws://}i) {
            log_debug('API', "Warning: Using insecure WebSocket (ws://). Consider using wss:// instead.");
        }
        return (1, '');
    }

    return (0, "Invalid URL format: '$url'. Must be a valid URL (e.g., http://example.com)");
}

sub _validate_api_key {
    my $self = shift;
    my ($key, $min_length) = @_;
    $min_length ||= 1;

    unless (defined $key && length($key)) {
        return (0, "API key cannot be empty");
    }

    if (length($key) < $min_length) {
        return (0, "API key too short (minimum $min_length characters)");
    }

    if ($key =~ /^\s+$/) {
        return (0, "API key cannot be only whitespace");
    }

    return (1, '');
}

sub _get_search_engines {
    return qw(google bing duckduckgo);
}

sub _get_search_providers {
    # brave is a live backend in CLIO::Tools::WebOperations and is what
    # 'auto' falls back to when no SerpAPI key is configured. Leaving it
    # out of the enum made the backend 'auto' actually uses unselectable.
    return qw(auto serpapi brave duckduckgo_direct);
}

1;

__END__

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

Same as CLIO.

=cut

1;
