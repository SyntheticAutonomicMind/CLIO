# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::UI::Commands::Memory;

use strict;
use warnings;
use utf8;
use parent 'CLIO::UI::Commands::Base';

use Carp qw(croak);
use CLIO::UI::Terminal qw(box_char);

=head1 NAME

CLIO::UI::Commands::Memory - Long-term memory commands for CLIO

=head1 SYNOPSIS

  use CLIO::UI::Commands::Memory;
  
  my $memory_cmd = CLIO::UI::Commands::Memory->new(
      chat => $chat_instance,
      session => $session,
      debug => 0
  );
  
  # Handle /memory commands
  $memory_cmd->handle_memory_command('list');
  $memory_cmd->handle_memory_command('list', 'discovery');
  $memory_cmd->handle_memory_command('clear');

=head1 DESCRIPTION

Handles long-term memory (LTM) management commands including:
- /memory [list|ls] [type] - List all patterns
- /memory store <type> [data] - Store a new pattern (via AI)
- /memory corroborate <text> - Add a corroboration to an entry
- /memory promote <text> - Promote an entry to the TRUSTED tier
- /memory tier <text> - Show the trust tier of an entry
- /memory prune [days] - Prune old or low-confidence entries
- /memory stats - Show entry counts
- /memory clear - Clear all LTM patterns

Types: discovery, solution, pattern, workflow, failure, rule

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


=head2 handle_memory_command(@args)

Main handler for /memory commands.

=cut

sub handle_memory_command {
    my ($self, @args) = @_;
    
    unless ($self->{session}) {
        $self->display_error_message("No active session");
        return;
    }
    
    # Get LTM from session
    my $ltm = eval { $self->{session}->get_long_term_memory() };
    if ($@ || !$ltm) {
        $self->display_error_message("Long-term memory not available: $@");
        return;
    }
    
    # Parse subcommand
    my $subcmd = @args ? lc($args[0]) : 'list';
    
    if ($subcmd eq 'help' || $subcmd eq '-h' || $subcmd eq '--help') {
        $self->_print_usage();
    }
    elsif ($subcmd eq 'list' || $subcmd eq 'ls' || $subcmd eq '') {
        my $filter_type = $args[1] ? lc($args[1]) : undef;
        $self->_list_patterns($ltm, $filter_type);
    }
    elsif ($subcmd eq 'store') {
        return $self->_store_pattern(@args[1..$#args]);
    }
    elsif ($subcmd eq 'clear') {
        $self->_clear_patterns($ltm);
    }
    elsif ($subcmd eq 'prune') {
        $self->_prune_patterns($ltm, @args[1..$#args]);
    }
    elsif ($subcmd eq 'stats') {
        $self->_show_stats($ltm);
    }
    elsif ($subcmd eq 'corroborate') {
        $self->_corroborate_entry($ltm, @args[1..$#args]);
    }
    elsif ($subcmd eq 'promote') {
        $self->_promote_entry($ltm, @args[1..$#args]);
    }
    elsif ($subcmd eq 'tier') {
        $self->_show_tier($ltm, @args[1..$#args]);
    }
    else {
        $self->display_error_message("Unknown subcommand: $subcmd");
        $self->_print_usage();
    }
}

=head2 _print_usage

Print the /memory subcommand list. Shared by /memory help and the
unknown-subcommand error so the two cannot list different commands.

=cut

sub _print_usage {
    my ($self) = @_;

    $self->writeline("Usage:", markdown => 0);
    $self->display_list_item("/memory [list|ls] [type] - List patterns");
    $self->display_list_item("/memory store <type> [data] - Store pattern (requires AI)");
    $self->display_list_item("/memory corroborate <search_text> - Add corroboration to entry");
    $self->display_list_item("/memory promote <search_text> - Promote entry to TRUSTED tier");
    $self->display_list_item("/memory tier <search_text> - Show trust tier of entry");
    $self->display_list_item("/memory prune [max_age_days] - Prune old/low-confidence entries");
    $self->display_list_item("/memory stats - Show LTM statistics");
    $self->display_list_item("/memory clear - Clear all patterns");
}

=head2 _list_patterns($ltm, $filter_type)

List all LTM patterns with proper formatting and pagination.

=cut

sub _list_patterns {
    my ($self, $ltm, $filter_type) = @_;
    
    # Gather all patterns by type
    my %by_type = (
        discovery => eval { $ltm->query_discoveries() } || [],
        solution  => eval { $ltm->query_solutions() } || [],
        pattern   => eval { $ltm->query_patterns() } || [],
        workflow  => eval { $ltm->query_workflows() } || [],
        failure   => eval { $ltm->query_failures() } || [],
        rule      => eval { $ltm->query_context_rules() } || [],
    );
    
    # Filter by type if specified
    if ($filter_type) {
        my %filtered;
        $filtered{$filter_type} = $by_type{$filter_type} if exists $by_type{$filter_type};
        %by_type = %filtered;
    }
    
    # Count total items
    my $total = 0;
    for my $type (keys %by_type) {
        $total += scalar(@{$by_type{$type}});
    }
    
    $self->display_command_header("LONG-TERM MEMORY");
    
    if ($total == 0) {
        $self->display_info_message("No patterns stored");
        $self->writeline("", markdown => 0);
        $self->writeline("Use " . $self->colorize("/memory store <type>", 'help_command') . " to add patterns:", markdown => 0);
        $self->display_list_item("Types: discovery, solution, pattern, workflow, failure, rule");
        $self->writeline("", markdown => 0);
        return;
    }
    
    # Build summary line
    my @counts;
    for my $type (qw(discovery solution pattern workflow failure rule)) {
        my $count = scalar(@{$by_type{$type} || []});
        push @counts, "$count $type" . ($count == 1 ? '' : 's') if $count > 0;
    }
    
    $self->writeline($self->colorize("Total: ", 'LABEL') . $self->colorize($total, 'DATA') . " entries (" . join(", ", @counts) . ")", markdown => 0);
    $self->writeline("", markdown => 0);
    
    # Display each type as a section
    my %type_labels = (
        discovery => 'DISCOVERIES',
        solution  => 'SOLUTIONS',
        pattern   => 'PATTERNS',
        workflow  => 'WORKFLOWS',
        failure   => 'FAILURES',
        rule      => 'CONTEXT RULES',
    );
    
    for my $type (qw(discovery solution pattern workflow failure rule)) {
        my $items = $by_type{$type} || [];
        next unless @$items;
        
        $self->{chat}->display_section_header($type_labels{$type});
        
        for my $i (0 .. $#$items) {
            my $item = $items->[$i];
            $self->_display_pattern_compact($type, $item, $i + 1);
        }
        
        $self->writeline("", markdown => 0);
    }
}

=head2 _display_pattern_compact($type, $data, $index)

Display a single pattern entry in compact format.

=cut

sub _display_pattern_compact {
    my ($self, $type, $data, $index) = @_;
    
    # Format index
    my $idx = $self->colorize(sprintf("%2d)", $index), 'DIM');
    
    if ($type eq 'discovery') {
        # Discovery: show the fact, truncated
        my $fact = $data->{fact} || $data->{content} || '(no content)';
        $fact =~ s/\n.*//s;  # First line only
        $fact = substr($fact, 0, 70) . '...' if length($fact) > 70;
        
        my $confidence = $data->{confidence} ? sprintf(" [%.0f%%]", $data->{confidence} * 100) : "";
        $self->writeline("$idx " . $self->colorize($fact, 'command_value') . $self->colorize($confidence, 'DIM'), markdown => 0);
    }
    elsif ($type eq 'solution') {
        # Solution: show problem/solution pair
        my $problem = $data->{error} || $data->{problem} || '(no problem specified)';
        $problem =~ s/\n.*//s;
        $problem = substr($problem, 0, 60) . '...' if length($problem) > 60;
        
        my $solution = $data->{solution} || '(no solution)';
        $solution =~ s/\n.*//s;
        $solution = substr($solution, 0, 50) . '...' if length($solution) > 50;
        
        $self->writeline("$idx " . $self->colorize("Problem: ", 'LABEL') . $problem, markdown => 0);
        $self->writeline("    " . $self->colorize("Fix: ", 'SUCCESS') . $solution, markdown => 0);
    }
    elsif ($type eq 'pattern') {
        # Pattern: show the pattern description
        my $pattern = $data->{pattern} || '(no pattern)';
        $pattern =~ s/\n.*//s;
        $pattern = substr($pattern, 0, 70) . '...' if length($pattern) > 70;
        
        my $confidence = $data->{confidence} ? sprintf(" [%.0f%%]", $data->{confidence} * 100) : "";
        $self->writeline("$idx " . $self->colorize($pattern, 'command_value') . $self->colorize($confidence, 'DIM'), markdown => 0);
    }
    elsif ($type eq 'workflow') {
        # Workflow: show title and step count
        my $title = $data->{title} || $data->{name} || '(untitled workflow)';
        my $steps = $data->{steps} || [];
        my $step_count = ref($steps) eq 'ARRAY' ? scalar(@$steps) : 0;
        
        $self->writeline("$idx " . $self->colorize($title, 'command_value') . 
                         $self->colorize(" ($step_count steps)", 'DIM'), markdown => 0);
    }
    elsif ($type eq 'failure') {
        # Failure: show mistake and lesson
        my $mistake = $data->{mistake} || '(no mistake)';
        $mistake =~ s/\n.*//s;
        $mistake = substr($mistake, 0, 50) . '...' if length($mistake) > 50;
        
        my $lesson = $data->{lesson} || '(no lesson)';
        $lesson =~ s/\n.*//s;
        $lesson = substr($lesson, 0, 50) . '...' if length($lesson) > 50;
        
        $self->writeline("$idx " . $self->colorize("Mistake: ", 'ERROR') . $mistake, markdown => 0);
        $self->writeline("    " . $self->colorize("Lesson: ", 'SUCCESS') . $lesson, markdown => 0);
    }
    elsif ($type eq 'rule') {
        # Rule: show condition and action
        my $condition = $data->{condition} || '(no condition)';
        $condition =~ s/\n.*//s;
        $condition = substr($condition, 0, 50) . '...' if length($condition) > 50;
        
        my $action = $data->{action} || '(no action)';
        $action =~ s/\n.*//s;
        $action = substr($action, 0, 50) . '...' if length($action) > 50;
        
        $self->writeline("$idx " . $self->colorize("When: ", 'LABEL') . $condition, markdown => 0);
        $self->writeline("    " . $self->colorize("Then: ", 'SUCCESS') . $action, markdown => 0);
    }
}

=head2 _store_pattern(@args)

Store a new pattern (returns prompt for AI).

=cut

sub _store_pattern {
    my ($self, @args) = @_;
    
    my $type = $args[0] || '';
    my $data_text = join(' ', @args[1..$#args]);
    
    my $prompt = "Please store this in long-term memory:\n";
    $prompt .= "Type: $type\n" if $type;
    $prompt .= "Data: $data_text\n" if $data_text;
    $prompt .= "\nUse the memory_operations tool to store this pattern.";
    
    $self->display_info_message("Requesting AI to store pattern in long-term memory...");
    return (1, $prompt);  # Return prompt to be sent to AI
}

=head2 _clear_patterns($ltm)

Clear all LTM patterns after confirmation.

=cut

sub _clear_patterns {
    my ($self, $ltm) = @_;
    
    $self->writeline("", markdown => 0);
    $self->display_warning_message("This will clear ALL long-term memory patterns for this project!");

    if ($self->confirm_yes_no("Clear all patterns?")) {
        eval {
            require CLIO::Memory::LongTerm;
            my $new_ltm = CLIO::Memory::LongTerm->new(
                project_root => $ltm->{project_root},
                debug => $ltm->{debug}
            );
            $new_ltm->save();
            $self->{session}{ltm} = $new_ltm;
        };
        
        if ($@) {
            $self->display_error_message("Failed to clear LTM: $@");
        } else {
            $self->display_success_message("Long-term memory cleared successfully");
        }
    } else {
        $self->display_info_message("Cancelled - no changes made");
    }
}

=head2 _prune_patterns($ltm, @args)

Prune old and low-confidence LTM entries.

=cut

sub _prune_patterns {
    my ($self, $ltm, @args) = @_;
    
    # Parse optional max_age_days argument
    my $max_age_days = 90;
    if (@args && $args[0] =~ /^\d+$/) {
        $max_age_days = int($args[0]);
    }
    
    # get_stats reports the storage keys (problem_solutions, code_patterns).
    # Reading solutions/patterns here returned undef and made every total
    # a meaningless sum of zeros.
    my @stat_keys = qw(discoveries problem_solutions code_patterns workflows failures);
    my $sum_stats = sub {
        my ($stats) = @_;
        my $total = 0;
        $total += $stats->{$_} // 0 for @stat_keys;
        return $total;
    };

    my $before = $ltm->get_stats();
    my $before_total = $sum_stats->($before);
    
    $self->display_command_header("LTM PRUNING");
    $self->writeline("Before: $before_total entries", markdown => 0);
    $self->writeline("Settings: max_age_days=$max_age_days, min_confidence=0.3", markdown => 0);
    $self->writeline("", markdown => 0);
    
    # Perform pruning
    my $removed = $ltm->prune(max_age_days => $max_age_days);
    
    # Get stats after
    my $after = $ltm->get_stats();
    my $after_total = $sum_stats->($after);
    
    # Display results
    $self->writeline("Removed:", markdown => 0);
    $self->writeline("  Discoveries: $removed->{discoveries}", markdown => 0) if $removed->{discoveries};
    $self->writeline("  Solutions:   $removed->{solutions}", markdown => 0) if $removed->{solutions};
    $self->writeline("  Patterns:    $removed->{patterns}", markdown => 0) if $removed->{patterns};
    $self->writeline("  Workflows:   $removed->{workflows}", markdown => 0) if $removed->{workflows};
    $self->writeline("  Failures:    $removed->{failures}", markdown => 0) if $removed->{failures};
    
    my $total_removed = $removed->{discoveries} + $removed->{solutions} + 
                        $removed->{patterns} + $removed->{workflows} + $removed->{failures};
    
    if ($total_removed == 0) {
        $self->display_info_message("No entries needed pruning");
    } else {
        # Save the pruned LTM
        eval {
            my $ltm_file = $ltm->{_file_path} || do { require CLIO::Util::PathResolver; CLIO::Util::PathResolver::get_project_ltm_file() };
            $ltm->save($ltm_file);
        };
        
        if ($@) {
            $self->display_error_message("Pruned but failed to save: $@");
        } else {
            $self->display_success_message("Pruned $total_removed entries (now $after_total total)");
        }
    }
}

=head2 _corroborate_entry($ltm, @args)

Add a corroboration to an LTM entry.

=cut

sub _corroborate_entry {
    my ($self, $ltm, @args) = @_;

    my $search_text = join(' ', @args);
    return $self->display_error_message("Usage: /memory corroborate <search_text>") unless $search_text;

    # Resolve corroboration identity from env vars, falling back to the
    # active session if env vars were never set. Without this, the slash
    # command collapses every corroboration to "unknown:unknown" and the
    # dedup logic in LongTerm.pm silently prevents reaching the 2-source
    # promotion threshold. See tests/unit/test_ltm_corroboration.pl.
    my $source_agent   = $ENV{CLIO_AGENT_ID};
    my $source_session = $ENV{CLIO_SESSION_ID};
    unless ($source_session) {
        my $sess = $self->{session};
        $source_session = $sess->{session_id} if ref($sess) eq 'HASH' && $sess->{session_id};
    }
    $source_agent //= 'main';

    my $result = $ltm->add_corroboration($search_text, $source_agent, $source_session);

    if ($result->{found}) {
        $self->display_success_message("Corroboration added to entry");
        $self->writeline("  Tier: " . $self->colorize($result->{tier}, $result->{tier} eq 'trusted' ? 'SUCCESS' : 'WARNING'), markdown => 0);
        $self->writeline("  Corroboration count: " . $self->colorize($result->{corroboration_count}, 'DATA'), markdown => 0);
        $self->writeline("  Category: " . $self->colorize($result->{category}, 'DATA'), markdown => 0);
        $self->writeline("  Text: " . $self->colorize(substr($result->{text}, 0, 80), 'command_value'), markdown => 0);
        
        if ($result->{promoted}) {
            $self->display_success_message("Entry promoted to TRUSTED tier!");
        }
        
        # Save LTM
        eval {
            my $ltm_file = $ltm->{_file_path} || do { require CLIO::Util::PathResolver; CLIO::Util::PathResolver::get_project_ltm_file() };
            $ltm->save($ltm_file);
        };
        $self->display_warning_message("Corroborated but failed to save: $@") if $@;
    } else {
        $self->display_error_message("No LTM entry matching '$search_text' found");
    }
}

=head2 _promote_entry($ltm, @args)

Manually promote an LTM entry to TRUSTED tier.

=cut

sub _promote_entry {
    my ($self, $ltm, @args) = @_;
    
    my $search_text = join(' ', @args);
    return $self->display_error_message("Usage: /memory promote <search_text>") unless $search_text;
    
    my $result = $ltm->promote_entry($search_text);
    
    if ($result->{found}) {
        $self->display_success_message("Entry promoted to TRUSTED tier");
        $self->writeline("  Category: " . $self->colorize($result->{category}, 'DATA'), markdown => 0);
        $self->writeline("  Text: " . $self->colorize(substr($result->{text}, 0, 80), 'command_value'), markdown => 0);
        
        # Save LTM
        eval {
            my $ltm_file = $ltm->{_file_path} || do { require CLIO::Util::PathResolver; CLIO::Util::PathResolver::get_project_ltm_file() };
            $ltm->save($ltm_file);
        };
        $self->display_warning_message("Promoted but failed to save: $@") if $@;
    } else {
        $self->display_error_message("No LTM entry matching '$search_text' found");
    }
}

=head2 _show_tier($ltm, @args)

Show the trust tier of an LTM entry.

=cut

sub _show_tier {
    my ($self, $ltm, @args) = @_;
    
    my $search_text = join(' ', @args);
    return $self->display_error_message("Usage: /memory tier <search_text>") unless $search_text;
    
    my $result = $ltm->get_entry_tier($search_text);
    
    if ($result->{found}) {
        my $tier_color = $result->{tier} eq 'trusted' ? 'SUCCESS' : 'WARNING';
        $self->display_command_header("LTM ENTRY TIER");
        $self->writeline("  Tier: " . $self->colorize($result->{tier}, $tier_color), markdown => 0);
        $self->writeline("  Corroboration count: " . $self->colorize($result->{corroboration_count}, 'DATA'), markdown => 0);
        $self->writeline("  Corroboration sources: " . $self->colorize(join(', ', @{$result->{corroboration_sources}}), 'DATA'), markdown => 0);
        $self->writeline("  Category: " . $self->colorize($result->{category}, 'DATA'), markdown => 0);
        $self->writeline("  Text: " . $self->colorize(substr($result->{text}, 0, 120), 'command_value'), markdown => 0);
    } else {
        $self->display_error_message("No LTM entry matching '$search_text' found");
    }
}

=head2 _show_stats($ltm)

Show LTM statistics.

=cut

sub _show_stats {
    my ($self, $ltm) = @_;
    
    my $stats = $ltm->get_stats();
    
    $self->display_command_header("LTM STATISTICS");
    
    $self->writeline("Entries:", markdown => 0);
    $self->writeline(sprintf("  Discoveries:    %3d", $stats->{discoveries} // 0), markdown => 0);
    $self->writeline(sprintf("  Solutions:      %3d", $stats->{problem_solutions} // 0), markdown => 0);
    $self->writeline(sprintf("  Code Patterns:  %3d", $stats->{code_patterns} // 0), markdown => 0);
    $self->writeline(sprintf("  Workflows:      %3d", $stats->{workflows} // 0), markdown => 0);
    $self->writeline(sprintf("  Failures:       %3d", $stats->{failures} // 0), markdown => 0);
    $self->writeline(sprintf("  Context Rules:  %3d", $stats->{context_rules} // 0), markdown => 0);
    
    my $total = ($stats->{discoveries} // 0) + ($stats->{problem_solutions} // 0)
              + ($stats->{code_patterns} // 0) + ($stats->{workflows} // 0)
              + ($stats->{failures} // 0);
    $self->writeline("  " . box_char('horizontal') x 20, markdown => 0);
    $self->writeline(sprintf("  Total:          %3d", $total), markdown => 0);
    $self->writeline("", markdown => 0);
    
    # Timestamps get_stats actually reports.
    for my $t_key (
        ['Last updated',    $stats->{last_updated}],
        ['Last consolidated', $stats->{last_consolidated}],
    ) {
        my ($label, $epoch) = @$t_key;
        next unless $epoch;
        my @t = localtime($epoch);
        $self->writeline(sprintf("  %-18s %04d-%02d-%02d %02d:%02d",
            "$label:", $t[5]+1900, $t[4]+1, $t[3], $t[2], $t[1]), markdown => 0);
    }
    
    $self->writeline("", markdown => 0);
    $self->display_info_message("Use '/memory prune [days]' to remove old entries");
}

1;

__END__

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

Same as CLIO.

=cut

1;
