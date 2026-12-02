# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::UI::Commands::Session;

use strict;
use warnings;
use utf8;
use parent 'CLIO::UI::Commands::Base';

use Carp qw(croak);
use CLIO::Util::PathResolver qw(expand_tilde);
use CLIO::Core::Logger qw(should_log log_debug log_warning);
use CLIO::Security::SecretRedactor qw(redact_structure MIN_SECRET_LENGTH);

=head1 NAME

CLIO::UI::Commands::Session - Session commands for CLIO

=head1 SYNOPSIS

  use CLIO::UI::Commands::Session;
  
  my $session_cmd = CLIO::UI::Commands::Session->new(
      chat => $chat_instance,
      session => $session,
      debug => 0
  );
  
  # Handle /session commands
  $session_cmd->handle_session_command('show');
  $session_cmd->handle_session_command('list');
  $session_cmd->handle_switch_command('abc123');

=head1 DESCRIPTION

Handles all session-related commands including:
- /session show - Display current session info
- /session list - List all sessions
- /session switch - Switch to different session
- /session clear - Clear session history

Extracted from Chat.pm to improve maintainability.

=cut

sub new {
    my ($class, %args) = @_;
    
    my $self = {
        chat => $args{chat} || croak "chat instance required",
        debug => $args{debug} // 0,
    };
    
    # Assign object references separately
    $self->{session} = $args{session};
    
    bless $self, $class;
    return $self;
}

=head2 auto_prune_sessions($config, $current_session_id)

Class method to automatically prune old sessions on startup.
Called from Chat.pm during initialization if auto-prune is enabled.

Arguments:
- $config - Config object with session_auto_prune and session_prune_days settings
- $current_session_id - Current session ID to protect from deletion

Returns: Number of sessions deleted (or 0 if disabled/nothing to delete)

=cut

sub auto_prune_sessions {
    my ($class, $config, $current_session_id) = @_;
    
    return 0 unless $config;
    
    # Check if auto-prune is enabled
    my $enabled = $config->get('session_auto_prune');
    return 0 unless $enabled;
    
    my $days = $config->get('session_prune_days') || 30;
    
    my $sessions_dir = do { CLIO::Util::PathResolver::get_sessions_dir() };
    return 0 unless -d $sessions_dir;
    
    opendir(my $dh, $sessions_dir) or return 0;
    my @files = readdir($dh);
    closedir($dh);
    
    my $cutoff = time() - ($days * 86400);
    my $deleted = 0;
    
    for my $file (@files) {
        next unless $file =~ /^(.+)\.json$/;
        my $session_id = $1;
        
        # Never delete current session
        next if $current_session_id && $session_id eq $current_session_id;
        
        my $filepath = "$sessions_dir/$file";
        my $mtime = (stat($filepath))[9] || 0;
        
        if ($mtime < $cutoff) {
            if (unlink($filepath)) {
                $deleted++;
                # Also remove lock file if exists
                my $lock_file = "$sessions_dir/$session_id.lock";
                unlink($lock_file) if -f $lock_file;
                
                log_debug('Session', "Auto-pruned old session: $session_id");
            }
        }
    }
    
    if ($deleted > 0 && should_log('INFO')) {
        log_debug('Session', "Auto-pruned $deleted old sessions (older than $days days)");
    }
    
    return $deleted;
}


=head2 handle_session_command($action, @args)

Main dispatcher for /session commands.

=cut

sub handle_session_command {
    my ($self, $action, @args) = @_;
    
    $action ||= '';
    $action = lc($action);
    
    # /session (no args) - show help
    if ($action eq '' || $action eq 'help') {
        $self->_display_session_help();
        return;
    }
    
    # /session show - display current session info
    if ($action eq 'show') {
        $self->_display_session_info();
        return;
    }
    
    # /session list - list all sessions
    if ($action eq 'list') {
        $self->_list_sessions();
        return;
    }
    
    # /session switch [id] - switch sessions
    if ($action eq 'switch') {
        $self->handle_switch_command(@args);
        return;
    }
    
    # /session name [name] - set or show session name
    if ($action eq 'name') {
        $self->_handle_name_command(@args);
        return;
    }
    
    # /session new - create new session (guidance)
    if ($action eq 'new') {
        $self->display_system_message("To create a new session, exit and run:");
        $self->display_system_message("  ./clio --new");
        return;
    }
    
    # /session clear - clear history
    if ($action eq 'clear') {
        $self->_clear_session_history();
        return;
    }
    
    # /session scrub - replace stored credentials in place
    if ($action eq 'scrub') {
        $self->_scrub_session_credentials();
        return;
    }
    
    # /session trim [days] - prune old sessions
    if ($action eq 'trim' || $action eq 'prune') {
        $self->_trim_sessions(@args);
        return;
    }
    
    # /session export [filename] - export to HTML
    if ($action eq 'export') {
        $self->_export_session(@args);
        return;
    }
    
    # /session view [N|all] - replay session history into the terminal
    if ($action eq 'view' || $action eq 'replay') {
        $self->_handle_view_command(@args);
        return;
    }
    
    # Unknown action
    $self->display_error_message("Unknown action: /session $action");
    $self->_display_session_help();
}

=head2 _display_session_help

Display help for /session commands using unified style.

=cut

sub _display_session_help {
    my ($self) = @_;
    
    $self->display_command_header("SESSION");
    
    $self->display_section_header("COMMANDS");
    $self->display_command_row("/session show", "Display current session info", 30);
    $self->display_command_row("/session list", "List all available sessions", 30);
    $self->display_command_row("/session switch", "Interactive session picker", 30);
    $self->display_command_row("/session switch <id>", "Switch to specific session", 30);
    $self->display_command_row("/session name [name]", "Show or set session name", 30);
    $self->display_command_row("/session new", "Show how to create new session", 30);
    $self->display_command_row("/session clear", "Clear current session history", 30);
    $self->display_command_row("/session scrub", "Replace stored credentials in this session", 30);
    $self->display_command_row("/session view [N|all]", "Replay history (alias: replay)", 30);
    $self->display_command_row("/session trim [days]", "Remove old sessions (alias: prune)", 30);
    $self->display_command_row("/session export [file]", "Export current session to HTML", 30);
    $self->writeline("", markdown => 0);
    
    $self->display_section_header("EXAMPLES");
    $self->display_command_row("/session show", "See current session", 35);
    $self->display_command_row("/session list", "See all sessions", 35);
    $self->display_command_row("/session switch abc123", "Switch by ID", 35);
    $self->display_command_row("/session name \"My project\"", "Set friendly name", 35);
    $self->display_command_row("/session view 50", "Replay last 50 messages", 35);
    $self->display_command_row("/session view all", "Replay full session history", 35);
    $self->display_command_row("/session scrub", "Clean a session that captured an API key", 35);
    $self->writeline("", markdown => 0);
}

=head2 _display_session_info

Display current session information

=cut

sub _display_session_info {
    my ($self) = @_;
    
    my $session_id = $self->{session} ? $self->{session}->{session_id} : 'unknown';
    my $state = $self->{session} ? $self->{session}->state() : {};
    
    $self->display_command_header("SESSION INFORMATION");
    
    $self->display_key_value("Session ID", $session_id);
    
    # Session name
    my $session_name = $self->{session} ? $self->{session}->session_name() : undef;
    if ($session_name) {
        $self->display_key_value("Name", $session_name);
    }
    
    # Working directory
    my $workdir = $state->{working_directory} || '.';
    $self->display_key_value("Working Dir", $workdir);
    
    # Created at
    if ($state->{created_at}) {
        my $created = localtime($state->{created_at});
        $self->display_key_value("Created", $created);
    }
    
    # History count
    my $history_count = $state->{history} ? scalar(@{$state->{history}}) : 0;
    $self->display_key_value("History", "$history_count messages");
    
    # API config (session-specific)
    if ($state->{api_config} && %{$state->{api_config}}) {
        $self->writeline("", markdown => 0);
        $self->display_section_header("SESSION API CONFIG");
        for my $key (sort keys %{$state->{api_config}}) {
            $self->display_key_value($key, $state->{api_config}{$key});
        }
    }
    
    # Billing info
    if ($state->{billing}) {
        $self->writeline("", markdown => 0);
        $self->display_section_header("SESSION USAGE");
        my $billing = $state->{billing};
        $self->display_key_value("Requests", $billing->{total_requests} || 0);
        $self->display_key_value("Input tokens", $billing->{total_prompt_tokens} || 0);
        $self->display_key_value("Output tokens", $billing->{total_completion_tokens} || 0);
    }
    
    $self->writeline("", markdown => 0);
}

=head2 _list_sessions

List all available sessions

=cut

sub _list_sessions {
    my ($self) = @_;
    
    my $sessions_dir = do { CLIO::Util::PathResolver::get_sessions_dir() };
    unless (-d $sessions_dir) {
        $self->display_error_message("Sessions directory not found");
        return;
    }
    
    opendir(my $dh, $sessions_dir) or do {
        $self->display_error_message("Cannot read sessions directory: $!");
        return;
    };
    
    my @sessions = grep { /\.json$/ && -f "$sessions_dir/$_" } readdir($dh);
    closedir($dh);
    
    unless (@sessions) {
        $self->display_system_message("No sessions found");
        return;
    }
    
    # Get session info including friendly names
    my @session_info;
    for my $session_file (@sessions) {
        my $id = $session_file;
        $id =~ s/\.json$//;
        
        my $filepath = "$sessions_dir/$session_file";
        my $mtime = (stat($filepath))[9] || 0;
        my $size = (stat($filepath))[7] || 0;
        
        # Read session name and model from file
        my $name = undef;
        my $model = undef;
        my $msg_count = 0;
        my $total_tokens = 0;
        eval {
            open my $fh, '<', $filepath or die;
            local $/;
            my $json = <$fh>;
            close $fh;
            require CLIO::Util::JSON;
            my $data = CLIO::Util::JSON::decode_json($json);
            $name = $data->{session_name} if $data->{session_name};
            $msg_count = scalar(@{$data->{history} || []});
            if ($data->{billing}) {
                $model = $data->{billing}{model};
                $total_tokens = $data->{billing}{total_tokens} || 0;
            }
        };
        
        push @session_info, {
            id => $id,
            name => $name,
            model => $model,
            mtime => $mtime,
            size => $size,
            msg_count => $msg_count,
            total_tokens => $total_tokens,
            is_current => ($self->{session} && $self->{session}->{session_id} eq $id),
        };
    }
    
    # Sort by modification time (most recent first)
    @session_info = sort { $b->{mtime} <=> $a->{mtime} } @session_info;
    
    # Create formatted items for paginated display
    my $chat = $self->{chat};
    my @items;
    for my $i (0 .. $#session_info) {
        my $sess = $session_info[$i];
        my $time = _format_relative_time($sess->{mtime});
        my $raw_name = $sess->{name} || '';
        
        # Display full session name (no truncation - needed for /session switch)
        my $display_name;
        if ($raw_name) {
            $display_name = $raw_name;
        } else {
            $display_name = '(unnamed)';
        }
        
        # Format model name
        my $short_model = '';
        if ($sess->{model}) {
            $short_model = $sess->{model};
            $short_model =~ s/-20\d{6}$//;
            $short_model =~ s{^[a-z][a-z0-9_.-]*/}{}i;
        }
        
        # Format token count
        my $tk_fmt = '';
        if ($sess->{total_tokens} > 0) {
            my $tk = $sess->{total_tokens};
            if ($tk >= 1_000_000) {
                $tk_fmt = sprintf("%.1fM tokens", $tk / 1_000_000);
            } elsif ($tk >= 1_000) {
                $tk_fmt = sprintf("%.0fK tokens", $tk / 1_000);
            } else {
                $tk_fmt = "$tk tokens";
            }
        }
        
        # Line 1: number + name (green if current)
        my $num = sprintf("%3d)", $i + 1);
        my $name_color = $sess->{is_current} ? 'GREEN' : 'BOLD';
        my $current_tag = $sess->{is_current} ? $chat->colorize(' (current)', 'GREEN') : '';
        my $line1 = "$num " . $chat->colorize($display_name, $name_color) . $current_tag;
        
        # Line 2: time, model, tokens
        my @details;
        push @details, $time;
        push @details, "via $short_model" if $short_model;
        push @details, $tk_fmt if $tk_fmt;
        my $line2 = "     " . $chat->colorize(join(", ", @details), 'DIM');
        
        # Line 3: session ID
        my $line3 = "     " . $chat->colorize("ID: $sess->{id}", 'DIM');
        
        push @items, "$line1\n$line2\n$line3";
    }
    
    # Use standard pagination
    my $formatter = sub {
        my ($item, $idx) = @_;
        return $item;  # Already formatted
    };
    
    $self->display_paginated_list("AVAILABLE SESSIONS", \@items, $formatter);
    
    $self->writeline("", markdown => 0);
    $self->display_system_message("Use '/session switch <number>' or '/session switch <name>' to switch");
}

=head2 _clear_session_history

Clear the current session's conversation history

=cut

sub _clear_session_history {
    my ($self) = @_;
    
    unless ($self->{session}) {
        $self->display_error_message("No active session");
        return;
    }
    
    # Confirm
    unless ($self->confirm_yes_no("Clear all conversation history?")) {
        $self->display_system_message("Cancelled");
        return;
    }
    
    # Clear history
    my $state = $self->{session}->state();
    $state->{history} = [];
    $self->{session}->save();
    
    $self->display_system_message("Session history cleared");
}

=head2 _scrub_session_credentials

Replace configured credential values that are already stored in this
session with labelled tokens, and save.

This is the repair path for a transcript that captured a key before the
tool-output scrub existed, or while C<redact_level> allowed it. The egress
guard refuses requests built from such a transcript, and the only other
remedies are discarding the conversation or disarming the guard. Scrubbing
the stored copies resolves the condition instead of working around it.

Both persisted copies are covered: C<history>, which conversation history
is read from, and C<yarn>, which holds the compression threads. C<stm>,
C<input_history>, and C<context_files> are included for the same reason.
C<api_config>, C<security>, C<billing>, and C<api_keys> are skipped - they
hold the credentials the process needs, and rewriting them would destroy
the configuration rather than clean the transcript.

Only values this config already knows are matched, so detection does not
depend on a key's format. Short values are ignored for the same reason the
tool-output scrub ignores them: a four-character local placeholder would
rewrite unrelated text.

=cut

sub _scrub_session_credentials {
    my ($self) = @_;

    my $session = $self->{session} || $self->{chat}->{session};
    unless ($session && $session->can('state')) {
        $self->display_error_message("No active session");
        return;
    }

    my $config = $self->{chat}->{config};
    unless ($config && $config->can('credential_values')) {
        $self->display_error_message("No configuration available");
        return;
    }

    my %secrets = eval { $config->credential_values };
    if ($@) {
        $self->display_error_message("Could not read configured credentials: $@");
        return;
    }
    unless (%secrets) {
        $self->display_info_message("No credentials are configured - nothing to scrub");
        return;
    }

    my $state = $session->state();

    # Containers that carry conversation text. Everything else is left alone,
    # including the config-shaped keys named in skip_keys below.
    my @containers = grep { defined $state->{$_} }
                     qw(history yarn stm input_history context_files);

    my %skip_keys = map { $_ => 1 }
                    qw(api_config security billing api_keys credential_labels);

    my $total = 0;
    my %per_container;

    for my $name (@containers) {
        my $hits = eval {
            redact_structure(
                $state->{$name},
                secrets   => \%secrets,
                skip_keys => \%skip_keys,
            );
        };
        if ($@) {
            log_warning('Session', "Scrub of $name failed: $@");
            next;
        }
        next unless $hits;
        $per_container{$name} = $hits;
        $total += $hits;
    }

    if (!$total) {
        $self->display_info_message(
            "No configured credentials found in this session - nothing to scrub");
        return;
    }

    unless ($session->save()) {
        $self->display_error_message(
            "Credentials were scrubbed in memory but the session could not be saved");
        return;
    }

    my $labels = join(', ', sort grep { length $secrets{$_} >= MIN_SECRET_LENGTH }
                           keys %secrets);
    $self->display_success_message(
        "Scrubbed $total credential occurrence(s) from this session");
    $self->display_key_value("Replaced", $labels, 22);
    for my $name (sort keys %per_container) {
        $self->display_key_value(ucfirst($name), $per_container{$name}, 22);
    }
    $self->display_info_message(
        "The session file was rewritten. Values are now [REDACTED:label].");

    my $session_id = $session->can('session_id') ? $session->session_id : 'unknown';
    log_debug('Session',
        "Scrubbed $total credential occurrence(s) from session $session_id");
}

=head2 _trim_sessions($days)

=head2 _export_session(@args)

Export current session to HTML file.

Arguments:
- $filename - Optional output filename (default: session-<id>.html)

=cut

sub _export_session {
    my ($self, @args) = @_;
    
    my $session = $self->{chat}->{session};
    unless ($session) {
        $self->display_error_message("No active session to export.");
        return;
    }
    
    my $state = $session->state();
    unless ($state && $state->{history} && @{$state->{history}}) {
        $self->display_error_message("Session has no messages to export.");
        return;
    }
    
    # Determine output filename
    my $filename = $args[0] || '';
    unless ($filename) {
        my $session_id = $session->{session_id} || 'unknown';
        my $short_id = substr($session_id, 0, 8);
        $filename = "session-$short_id.html";
    }
    
    # Ensure .html extension
    $filename .= '.html' unless $filename =~ /\.html?$/i;
    
    # Expand tilde to home directory
    $filename = expand_tilde($filename);
    
    eval {
        require CLIO::Session::Export;
        my $exporter = CLIO::Session::Export->new(
            debug => $self->{debug},
            include_tool_results => 1,
        );
        
        # Ensure session_id is available to the exporter
        $state->{session_id} ||= $session->{session_id};
        
        $exporter->export_to_file($state, $filename);
    };
    
    if ($@) {
        $self->display_error_message("Export failed: $@");
        return;
    }
    
    $self->display_system_message("Session exported to: $filename");
}

=head2 _handle_view_command([N|all])

Replay session history into the terminal.

Arguments:
- $arg: Optional. A number N to show the last N messages, or "all" for
  the full history (no pagination limit).

=cut

sub _handle_view_command {
    my ($self, $arg) = @_;
    
    my $session = $self->{chat}->{session};
    unless ($session) {
        $self->display_error_message("No active session to view.");
        return;
    }
    
    my $state = $session->state();
    unless ($state && $state->{history} && @{$state->{history}}) {
        $self->display_error_message("Session has no messages to view.");
        return;
    }
    
    my $history = $state->{history};
    my $total = scalar(@$history);
    
    my $max;
    if (!defined $arg || $arg eq '' || $arg eq 'all') {
        $max = $total;  # No limit
    } elsif ($arg =~ /^(\d+)$/) {
        $max = $1;
        if ($max > $total) {
            $max = $total;
        }
    } else {
        $self->display_error_message("Usage: /session view [N|all]");
        $self->writeline("  N    - Show last N messages", markdown => 0);
        $self->writeline("  all  - Show all messages (no limit)", markdown => 0);
        return;
    }
    
    eval {
        require CLIO::UI::SessionReplay;
        my $replay = CLIO::UI::SessionReplay->new(
            chat => $self->{chat},
            debug => $self->{debug},
        );
        
        my $rendered = $replay->render_history($history, max_messages => $max);
        
        if ($rendered > 0) {
            $self->writeline("", markdown => 0);
            $self->display_system_message("Replaying $rendered message" . ($rendered == 1 ? '' : 's') . ".");
        } else {
            $self->display_system_message("No messages to replay.");
        }
    };
    if ($@) {
        $self->display_error_message("Replay failed: $@");
    }
}

=head2 _trim_sessions($days_arg)

Remove sessions older than the specified number of days.

Arguments:
- $days - Number of days (default: 30)

=cut

sub _trim_sessions {
    my ($self, $days_arg) = @_;
    
    # Parse days argument (default: 30)
    my $days = 30;
    if (defined $days_arg && $days_arg =~ /^\d+$/) {
        $days = int($days_arg);
    } elsif (defined $days_arg && $days_arg ne '') {
        $self->display_error_message("Invalid days argument: $days_arg (must be a number)");
        return;
    }
    
    my $sessions_dir = do { CLIO::Util::PathResolver::get_sessions_dir() };
    unless (-d $sessions_dir) {
        $self->display_error_message("Sessions directory not found");
        return;
    }
    
    opendir(my $dh, $sessions_dir) or do {
        $self->display_error_message("Cannot read sessions directory: $!");
        return;
    };
    
    my @all_files = readdir($dh);
    closedir($dh);
    
    # Get current session ID to protect it
    my $current_id = $self->{session} ? $self->{session}->{session_id} : '';
    
    # Find sessions to delete
    my $cutoff = time() - ($days * 86400);
    my @to_delete;
    my @protected;
    my $total_bytes = 0;
    
    for my $file (@all_files) {
        next unless $file =~ /^(.+)\.json$/;
        my $session_id = $1;
        
        my $filepath = "$sessions_dir/$file";
        my $mtime = (stat($filepath))[9] || 0;
        my $size = (stat($filepath))[7] || 0;
        
        # Skip current session
        if ($session_id eq $current_id) {
            push @protected, { id => $session_id, reason => 'current session' };
            next;
        }
        
        # Check age
        if ($mtime < $cutoff) {
            push @to_delete, {
                id => $session_id,
                file => $filepath,
                lock_file => "$sessions_dir/$session_id.lock",
                mtime => $mtime,
                size => $size,
            };
            $total_bytes += $size;
        }
    }
    
    if (!@to_delete) {
        $self->display_system_message("No sessions older than $days days found.");
        if (@protected) {
            $self->display_system_message("  (1 protected: current session)");
        }
        return;
    }
    
    # Show what will be deleted
    $self->display_command_header("SESSION CLEANUP");
    $self->display_key_value("Sessions to remove", scalar(@to_delete));
    $self->display_key_value("Space to reclaim", _format_bytes($total_bytes));
    $self->display_key_value("Age threshold", "$days days");
    
    $self->writeline("", markdown => 0);
    $self->display_section_header("SESSIONS TO DELETE");
    
    for my $sess (sort { $a->{mtime} <=> $b->{mtime} } @to_delete) {
        my $age = _format_relative_time($sess->{mtime});
        my $size = _format_bytes($sess->{size});
        $self->writeline(sprintf("  %s [%s, %s]", 
            substr($sess->{id}, 0, 36) . "...",
            $age, $size), markdown => 0);
    }
    
    # Confirm
    $self->writeline("", markdown => 0);
    
    unless ($self->confirm_yes_no("Delete these sessions?")) {
        $self->display_system_message("Cancelled");
        return;
    }
    
    # Delete sessions
    my $deleted = 0;
    my $failed = 0;
    my $bytes_freed = 0;
    
    for my $sess (@to_delete) {
        my $ok = 1;
        
        # Delete JSON file
        if (-f $sess->{file}) {
            if (unlink($sess->{file})) {
                $bytes_freed += $sess->{size};
            } else {
                log_debug('SessionCmd', "Failed to delete $sess->{file}: $!");
                $ok = 0;
            }
        }
        
        # Delete lock file if exists
        if (-f $sess->{lock_file}) {
            unlink($sess->{lock_file});  # Best effort
        }
        
        if ($ok) {
            $deleted++;
        } else {
            $failed++;
        }
    }
    
    $self->writeline("", markdown => 0);
    $self->display_success_message("Deleted $deleted sessions (" . _format_bytes($bytes_freed) . " freed)");
    
    if ($failed > 0) {
        $self->display_error_message("Failed to delete $failed sessions (check permissions)");
    }
}

=head2 _handle_name_command(@args)

Set or display the current session's friendly name.

=cut

sub _handle_name_command {
    my ($self, @args) = @_;
    
    unless ($self->{session}) {
        $self->display_error_message("No active session");
        return;
    }
    
    my $name = join(' ', @args);
    $name =~ s/^\s+//;
    $name =~ s/\s+$//;
    
    if (length($name) == 0) {
        # Show current name
        my $current_name = $self->{session}->session_name();
        if ($current_name) {
            $self->display_key_value("Session name", $current_name);
        } else {
            $self->display_system_message("No session name set. Use '/session name <name>' to set one.");
        }
        return;
    }
    
    # Set the name
    $self->{session}->session_name($name);
    $self->{session}->save();
    
    $self->display_success_message("Session name set: $name");
}

# Helper to format bytes in human-readable form
sub _format_bytes {
    my ($bytes) = @_;
    
    return "0 B" unless $bytes;
    
    if ($bytes < 1024) {
        return "$bytes B";
    } elsif ($bytes < 1024 * 1024) {
        return sprintf("%.1f KB", $bytes / 1024);
    } elsif ($bytes < 1024 * 1024 * 1024) {
        return sprintf("%.1f MB", $bytes / (1024 * 1024));
    } else {
        return sprintf("%.2f GB", $bytes / (1024 * 1024 * 1024));
    }
}

=head2 handle_switch_command

Switch to a different session

=cut

sub handle_switch_command {
    my ($self, @args) = @_;
    
    require CLIO::Session::Manager;
    
    # List available sessions
    my $sessions_dir = do { CLIO::Util::PathResolver::get_sessions_dir() };
    unless (-d $sessions_dir) {
        $self->display_error_message("Sessions directory not found");
        return;
    }
    
    opendir(my $dh, $sessions_dir) or do {
        $self->display_error_message("Cannot read sessions directory: $!");
        return;
    };
    
    my @session_files = grep { /\.json$/ && -f "$sessions_dir/$_" } readdir($dh);
    closedir($dh);
    
    unless (@session_files) {
        $self->display_system_message("No sessions available");
        return;
    }
    
    # Extract session IDs and get info including friendly names
    my @sessions = map { 
        my $id = $_;
        $id =~ s/\.json$//;
        my $file = "$sessions_dir/$_";
        my $mtime = (stat($file))[9];
        
        # Read session name
        my $name = undef;
        eval {
            open my $fh, '<', $file or die;
            local $/;
            my $json = <$fh>;
            close $fh;
            require CLIO::Util::JSON;
            my $data = CLIO::Util::JSON::decode_json($json);
            $name = $data->{session_name} if $data->{session_name};
        };
        
        { id => $id, file => $file, mtime => $mtime, name => $name }
    } @session_files;
    
    # Sort by most recent first
    @sessions = sort { $b->{mtime} <=> $a->{mtime} } @sessions;
    
    my $target_session_id;
    
    # If session ID provided as argument, use it
    if (@args && $args[0]) {
        my $identifier = join(' ', @args);  # Support multi-word names
        
        # Check if it's a number (selecting from list)
        if ($identifier =~ /^\d+$/) {
            my $idx = $identifier - 1;
            if ($idx >= 0 && $idx < @sessions) {
                $target_session_id = $sessions[$idx]{id};
            } else {
                $self->display_error_message("Invalid session number: $identifier (valid: 1-" . scalar(@sessions) . ")");
                return;
            }
        }
        
        # Try exact UUID match
        if (!$target_session_id) {
            my ($found) = grep { $_->{id} eq $identifier } @sessions;
            $target_session_id = $found->{id} if $found;
        }
        
        # Try UUID prefix match
        if (!$target_session_id) {
            my @matches = grep { index($_->{id}, $identifier) == 0 } @sessions;
            if (@matches == 1) {
                $target_session_id = $matches[0]->{id};
            }
        }
        
        # Try exact name match (case-insensitive)
        if (!$target_session_id) {
            my ($found) = grep { $_->{name} && lc($_->{name}) eq lc($identifier) } @sessions;
            $target_session_id = $found->{id} if $found;
        }
        
        # Try name prefix/substring match (case-insensitive)
        if (!$target_session_id) {
            my $lc_id = lc($identifier);
            my @matches = grep { $_->{name} && index(lc($_->{name}), $lc_id) >= 0 } @sessions;
            if (@matches == 1) {
                $target_session_id = $matches[0]->{id};
            } elsif (@matches > 1) {
                $self->display_error_message("Ambiguous name '$identifier'. Matches:");
                for my $m (@matches) {
                    $self->display_list_item("$m->{name} (" . substr($m->{id}, 0, 12) . ")");
                }
                return;
            }
        }
        
        unless ($target_session_id) {
            $self->display_error_message("Session not found: $identifier");
            return;
        }
    } else {
        # Display sessions and ask for choice
        $self->writeline("", markdown => 0);
        $self->display_command_header("AVAILABLE SESSIONS");
        
        my $current_id = $self->{session} ? $self->{session}->{session_id} : '';
        my $chat = $self->{chat};
        
        for my $i (0..$#sessions) {
            my $s = $sessions[$i];
            my $current = ($s->{id} eq $current_id) ? ' ' . $self->colorize('(current)', 'SUCCESS') : "";
            my $time = _format_relative_time($s->{mtime});
            my $display = $s->{name} || substr($s->{id}, 0, 20) . "...";
            $self->writeline(sprintf("  %d) %-40s %s%s", 
                $i + 1, 
                $display,
                $self->colorize("[$time]", 'DIM'),
                $current), markdown => 0);
        }
        
        $self->writeline("", markdown => 0);
        $self->display_system_message("Enter session number or name to switch:");
        $self->display_system_message("  /session switch 1");
        $self->display_system_message("  /session switch \"my session name\"");
        return;
    }
    
    # Don't switch to current session
    if ($self->{session} && $self->{session}->{session_id} eq $target_session_id) {
        $self->display_system_message("Already in session: $target_session_id");
        return;
    }
    
    # Perform the switch
    $self->display_system_message("Switching to session: $target_session_id...");
    
    # 1. Save current session
    if ($self->{session}) {
        $self->display_system_message("  Saving current session...");
        $self->{session}->save();
        
        # Release lock if possible
        if ($self->{session}->{lock} && $self->{session}->{lock}->can('release')) {
            $self->{session}->{lock}->release();
        }
    }
    
    # 2. Load new session
    my $new_session = eval {
        CLIO::Session::Manager->load($target_session_id, debug => $self->{debug});
    };
    
    if ($@ || !$new_session) {
        my $err = $@ || "Unknown error";
        $self->display_error_message("Failed to load session: $err");
        
        # Re-acquire lock on original session
        if ($self->{session}) {
            $self->display_system_message("Staying in current session");
        }
        return;
    }
    
    # 3. Update Chat's session reference
    $self->{chat}->{session} = $new_session;
    $self->{session} = $new_session;
    
    # 4. Reload theme/style from new session
    my $state = $new_session->state();
    my $chat = $self->{chat};
    if ($state->{style} && $chat->{theme_mgr}) {
        $chat->{theme_mgr}->set_style($state->{style});
    }
    if ($state->{theme} && $chat->{theme_mgr}) {
        $chat->{theme_mgr}->set_theme($state->{theme});
    }
    
    # 5. Success
    my $display_name = $new_session->session_name() || $target_session_id;
    $self->writeline("", markdown => 0);
    $self->display_success_message("Switched to session: $display_name");
    
    # Show session info
    my $history_count = $state->{history} ? scalar(@{$state->{history}}) : 0;
    $self->display_system_message("  Messages in history: $history_count");
    $self->display_system_message("  Working directory: " . ($state->{working_directory} || '.'));
    if ($new_session->session_name()) {
        $self->display_system_message("  Session ID: " . substr($target_session_id, 0, 12) . "...");
    }
    
    # Render session history into the terminal (if enabled and interactive)
    $self->_maybe_replay_session_history();
}

=head2 _maybe_replay_session_history

Render the current session's history into the terminal if session_replay
is enabled and we are in interactive mode. Also prints a system message
indicating how many messages were replayed.

=cut

sub _maybe_replay_session_history {
    my ($self) = @_;
    
    my $config = $self->{chat}->{config} || return;
    
    # Read session_replay config (default: on)
    my $replay_enabled = $config->get('session_replay');
    $replay_enabled = 1 unless defined $replay_enabled;
    
    # Auto-disable in non-interactive mode (--input / piped stdin)
    return if $self->{chat}->{non_interactive};
    
    return unless $replay_enabled;
    
    my $state = $self->{session}->state();
    my $history = $state->{history} || [];
    return unless @$history;
    
    my $max = $config->get('session_replay_max') // 100;
    $max = 100 unless defined $max;
    
    eval {
        require CLIO::UI::SessionReplay;
        my $replay = CLIO::UI::SessionReplay->new(
            chat => $self->{chat},
            debug => $self->{debug},
            max_messages => $max,
        );
        
        my $rendered = $replay->render_history($history, max_messages => $max);
        
        if ($rendered > 0) {
            my $remaining = scalar(@$history) - $rendered;
            if ($remaining > 0) {
                $self->display_system_message(
                    "Replaying last $rendered of " . scalar(@$history) . " messages "
                    . "($remaining more available via /session view all)"
                );
            } else {
                $self->display_system_message("Replaying $rendered messages from history.");
            }
            $self->writeline("", markdown => 0);
        }
    };
    if ($@) {
        log_warning('Session', "Session replay failed: $@");
    }
}

# Helper to format relative time
sub _format_relative_time {
    my ($timestamp) = @_;
    
    my $now = time();
    my $diff = $now - $timestamp;
    
    if ($diff < 60) {
        return "just now";
    } elsif ($diff < 3600) {
        my $mins = int($diff / 60);
        return "$mins min ago";
    } elsif ($diff < 86400) {
        my $hours = int($diff / 3600);
        return "$hours hr ago";
    } elsif ($diff < 604800) {
        my $days = int($diff / 86400);
        return "$days day" . ($days > 1 ? "s" : "") . " ago";
    } else {
        my @t = localtime($timestamp);
        return sprintf("%04d-%02d-%02d", $t[5]+1900, $t[4]+1, $t[3]);
    }
}

1;

__END__

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

Same as CLIO.

=cut

1;
