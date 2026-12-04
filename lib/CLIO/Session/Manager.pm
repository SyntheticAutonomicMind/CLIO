# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

if ($ENV{CLIO_DEBUG}) {
    log_debug('SessionManager', "CLIO::Session::Manager loaded");
}
package CLIO::Session::Manager;

use strict;
use warnings;
use utf8;
use Carp qw(croak);
use CLIO::Core::Logger qw(log_warning log_debug);
use CLIO::Session::State;
use CLIO::Session::Lock;
use CLIO::Memory::ShortTerm;
use CLIO::Memory::LongTerm;
use CLIO::Memory::YaRN;
use File::Spec;
use File::Basename;
use Cwd;
use CLIO::Util::UUID qw(uuid_v4);

=head1 NAME

CLIO::Session::Manager - Session lifecycle management for CLIO

=head1 SYNOPSIS

  use CLIO::Session::Manager;
  
  # Create new session
  my $session = CLIO::Session::Manager->create(
      debug => 1,
      working_directory => '/path/to/project'
  );
  
  # Load existing session
  my $session = CLIO::Session::Manager->load(
      $session_id,
      debug => 1
  );
  
  # Access memory systems
  my $stm = $session->stm;    # Short-term memory
  my $ltm = $session->ltm;    # Long-term memory
  my $yarn = $session->yarn;  # YaRN context manager
  
  # Manage conversation history
  $session->add_message('user', 'Hello CLIO');
  $session->add_message('assistant', 'Hello! How can I help?');
  my $history = $session->get_conversation_history();
  
  # Save and cleanup
  $session->save();
  $session->cleanup();  # Releases locks

=head1 DESCRIPTION

Session::Manager orchestrates the complete session lifecycle for CLIO,
including:

- Session creation with unique UUIDs
- Session loading and locking (prevents concurrent access)
- Memory system initialization (STM, LTM, YaRN)
- Conversation history management
- Billing/usage tracking
- Session persistence and cleanup

Each session has:
- Unique ID (UUID v4 format)
- State object (history, config, metadata)
- Three memory systems (STM, LTM, YaRN)
- Lock file (prevents multi-process conflicts)
- Working directory context

=head1 METHODS

=head2 new(%args)

Create new session manager instance.

Arguments:
- session_id: UUID (auto-generated if not provided)
- debug: Enable debug logging
- working_directory: Project path (default: cwd)

=head2 create(%args)

Create new session (alias for new).

=head2 load($session_id, %args)

Load existing session from disk.

Arguments:
- session_id: Session UUID to load
- debug: Enable debug logging

Returns: Session::Manager instance or undef if load fails

Throws: Dies if session is locked by another process

=head2 save()

Persist session state to disk.

=head2 cleanup()

Release session lock and cleanup resources.

=head2 stm()

Get short-term memory instance.

Returns: CLIO::Memory::ShortTerm object

=head2 ltm()

Get long-term memory instance.

Returns: CLIO::Memory::LongTerm object

=head2 yarn()

Get YaRN context manager instance.

Returns: CLIO::Memory::YaRN object

=head2 state()

Get session state object.

Returns: CLIO::Session::State object

=head2 add_message($role, $content, $opts)

Add message to conversation history and STM.

Arguments:
- role: 'user' or 'assistant'
- content: Message text
- opts: Optional metadata hash

=head2 get_conversation_history()

Get full conversation history.

Returns: ArrayRef of message hashes

=head2 record_api_usage($usage, $model, $provider)

Record API usage for billing tracking.

=head2 get_billing_summary()

Get session billing summary.

Returns: HashRef with usage statistics

=cut


sub new {
    my ($class, %args) = @_;
    if ($ENV{CLIO_DEBUG} || $args{debug}) {
        log_debug('SessionManager', "Entered Manager::new");
        log_debug('SessionManager', "Manager::new] called with args: " . join(", ", map { "$_=$args{$_}" } keys %args));
    }

    # A new session starts with no approvals. Grants survive a *resume* (see
    # load below) but never leak from a previous session in the same process,
    # which is what made "allow this category" outlive the conversation that
    # granted it.
    require CLIO::Security::GrantStore;
    CLIO::Security::GrantStore::reset();

    # Determine working directory for loading project LTM
    my $working_dir = $args{working_directory} || Cwd::getcwd();
    
    my $self = {
        session_id => $args{session_id} // uuid_v4(),
        state      => undef,
        debug      => $args{debug} // 0,
        stm        => undef,
        ltm        => undef,
        yarn       => undef,
    };
    bless $self, $class;
    
    # Load project-level LTM from .clio/ltm.json (shared across all sessions in this project).
    # Use PathResolver::find_ltm_path so the load target converges with the write target
    # used by MemoryOperations - prevents shadow LTM files when sessions start in subdirs.
    require CLIO::Util::PathResolver;
    my $ltm_file = CLIO::Util::PathResolver::find_ltm_path($working_dir);
    # persist_ltm governs the project memory file independently of the session
    # file: --incognito stops both, --no-session-save stops only the session.
    # The flag is set on the LTM object itself because the memory tools and
    # consolidation write that file directly, not through Session::State.
    my $ltm = CLIO::Memory::LongTerm->load($ltm_file,
        debug => $self->{debug}, persist => $args{persist_ltm} // 1);

    # Run LTM consolidation at session start. This prunes stale entries,
    # promotes high-confidence discoveries, and prevents the indefinite
    # accumulation of low-quality entries that get scored into the
    # dynamic userContext. maybe_consolidate gates on age (24h) and
    # entry count (20+), so it's a no-op for new/small sessions.
    eval { $ltm->maybe_consolidate() };
    log_debug('SessionManager', "LTM consolidation: $@") if $@;

    my $stm  = CLIO::Memory::ShortTerm->new(debug => $self->{debug});
    my $yarn = CLIO::Memory::YaRN->new(debug => $self->{debug});
    $self->{stm}  = $stm;
    $self->{ltm}  = $ltm;
    $self->{yarn} = $yarn;
    $self->{state} = CLIO::Session::State->new(
        session_id => $self->{session_id},
        debug      => $self->{debug},
        working_directory => $working_dir,
        stm        => $stm,
        ltm        => $ltm,
        yarn       => $yarn,
        persist    => $args{persist} // 1,
    );
    if ($ENV{CLIO_DEBUG} || $self->{debug}) {
        log_debug('SessionManager', "[MANAGER] yarn object ref: $self->{yarn}");
        log_debug('Manager::new', "returning self: $self");
    }
    return $self;
}

sub create {
    my ($class, %args) = @_;
    if ($ENV{CLIO_DEBUG} || $args{debug}) {
        log_debug('SessionManager', "Entered Manager::create");
        log_debug('SessionManager', "Manager::create] called with args: " . join(", ", map { "$_=$args{$_}" } keys %args));
    }
    my $obj = $class->new(%args);
    if ($ENV{CLIO_DEBUG} || $obj->{debug}) {
        log_debug('Manager::create', "returning: $obj");
    }
    return $obj;
}

sub load {
    my ($class, $session_id, %args) = @_;
    
    my $lock = CLIO::Session::Lock->acquire($session_id, force => 1);
    
    unless ($lock) {
        # Session is locked by another process
        my $lock_info = CLIO::Session::Lock->get_lock_info($session_id);
        
        if ($lock_info) {
            croak "Session '$session_id' is locked by another process\n" .
                "  Process: $lock_info->{pid} on $lock_info->{hostname}\n" .
                "  Since: " . scalar(localtime($lock_info->{timestamp})) . "\n" .
                "  Use --force to override (not recommended)\n";
        } else {
            croak "Session '$session_id' is locked by another process";
        }
    }
    
    my $state = CLIO::Session::State->load($session_id, debug => $args{debug},
        persist => $args{persist} // 1, persist_ltm => $args{persist_ltm} // 1);
    
    unless ($state) {
        # Failed to load state, release lock
        $lock->release();
        return;
    }
    
    my $self = {
        session_id => $session_id,
        state      => $state,
        debug      => $args{debug} // 0,
        lock       => $lock,  # Store lock object
        stm        => undef,
        ltm        => undef,
        yarn       => undef,
    };
    bless $self, $class;
    
    # Restore the approvals recorded with this session. Replacing the table
    # (rather than merging) is deliberate: when /session switch loads another
    # session, the grants that apply are that session's, not the ones the user
    # just left behind.
    require CLIO::Security::GrantStore;
    CLIO::Security::GrantStore::reset();
    my $saved_grants = ($state->{security} || {})->{grants};
    if (ref($saved_grants) eq 'ARRAY' && @$saved_grants) {
        my $restored = CLIO::Security::GrantStore::restore(
            $saved_grants,
            conversation_id => $session_id,
        );
        log_debug('SessionManager', "Restored approval grants for $session_id: "
            . "restored=$restored->{restored} expired=$restored->{dropped_expired} "
            . "other_conversation=$restored->{dropped_other} "
            . "unknown_scope=$restored->{dropped_unknown}");
    }

    # Load STM, LTM, YaRN from persistent storage
    my $stm  = $state->stm;
    my $ltm  = $state->ltm;
    my $yarn = $state->yarn;
    $self->{stm}  = $stm;
    $self->{ltm}  = $ltm;
    $self->{yarn} = $yarn;
    $state->{stm}  = $stm;
    $state->{ltm}  = $ltm;
    $state->{yarn} = $yarn;
    log_debug('SessionManager', "yarn object ref (load): $self->{yarn}");
    
    # Cleanup old tool results (older than 24 hours) to prevent disk bloat
    # This runs once when session is resumed - non-critical if it fails
    eval {
        require CLIO::Session::ToolResultStore;
        my $tool_store = CLIO::Session::ToolResultStore->new(debug => $self->{debug});
        my $cleanup_result = $tool_store->cleanupOldResults($session_id, 24);
        
        if ($cleanup_result->{deleted_count} > 0) {
            my $mb_reclaimed = sprintf("%.2f", $cleanup_result->{reclaimed_bytes} / 1_048_576);
            log_debug('Manager', "Cleaned up $cleanup_result->{deleted_count} old tool results (${mb_reclaimed}MB reclaimed)");
        }
    };
    if ($@) {
        # Don't fail session load if cleanup fails - just log warning
        log_debug('Manager', "Tool result cleanup failed: $@");
    }
    
    return $self;
}

# Accessors for memory modules
sub stm  { $_[0]->{stm} }
sub ltm  { $_[0]->{ltm} }
sub yarn { $_[0]->{yarn} }
sub id   { $_[0]->{session_id} }
sub state { $_[0]->{state} }
sub working_directory { $_[0]->{state}->{working_directory} }
sub session_name {
    my ($self, $name) = @_;
    return $self->{state}->session_name($name);
}

# Alias for consistency with Chat.pm
sub get_long_term_memory { $_[0]->{ltm} }

sub save {
    my ($self) = @_;
    $self->{state}->save();
}

sub cleanup {
    my ($self) = @_;
    
    # Release session lock if held
    if ($self->{lock}) {
        $self->{lock}->release();
        delete $self->{lock};
    }
    
    $self->{state}->cleanup();
}

sub release_lock {
    my ($self) = @_;
    
    if ($self->{lock}) {
        $self->{lock}->release();
        delete $self->{lock};
        log_debug('Manager', 'Session lock released');
    }
}

sub get_history {
    my ($self) = @_;
    return $self->{stm}->get_context();
}

sub get_conversation_history {
    my ($self) = @_;
    log_debug('SessionManager', "Session::Manager] get_conversation_history called, count: " . scalar(@{$self->{state}->{history}}));
    return $self->{state}->{history} || [];
}

sub add_message {
    my ($self, $role, $content, $opts) = @_;
    log_debug('SessionManager', "add_message called: role=$role, content_len=" . length($content) .
        ", opts=" . (defined $opts ? "HASH" : "undef"));
    $self->{state}->add_message($role, $content, $opts);
    $self->{stm}->add_message($role, $content); # Keep STM in sync with session history
    log_debug('SessionManager', "Session::Manager] History count after add: " . scalar(@{$self->{state}->{history}}));
}

# Forward billing methods to State
sub record_api_usage {
    my ($self, $usage, $model, $provider) = @_;
    $self->{state}->record_api_usage($usage, $model, $provider);
}

sub get_billing_summary {
    my ($self) = @_;
    return $self->{state}->get_billing_summary();
}

1;
