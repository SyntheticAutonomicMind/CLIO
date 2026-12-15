# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Memory::YaRN;

use strict;
use warnings;
use utf8;
use Carp qw(croak);
use CLIO::Core::Logger qw(log_debug log_warning);
use CLIO::Util::JSON qw(decode_json encode_json safe_encode_json safe_decode_json);

=encoding UTF-8

=head1 NAME

CLIO::Memory::YaRN - Yet another Recurrence Navigation (conversation threading)

=head1 DESCRIPTION

YaRN manages conversation threads for CLIO. Each session has a primary thread
that stores ALL messages for persistent recall, even when messages are trimmed
from active context due to token limits.

This enables:
- Full conversation history retention
- Thread-based recall (searchable via LTM/grep)
- Context preservation across session resumption

C<save()> writes the C<threads> hash to a file as JSON. C<load()> reads it back.
Both are exercised by tests/unit/test_yarn_save_carryover.pl. In production,
YaRN state piggybacks on C<Session::State>'s atomic save rather than being
written independently.

=head1 SYNOPSIS

    my $yarn = CLIO::Memory::YaRN->new();
    
    # Create thread for a session
    $yarn->create_thread($session_id);
    
    # Add messages to thread
    $yarn->add_to_thread($session_id, $message_hash);
    
    # Retrieve thread
    my $thread = $yarn->get_thread($session_id);
    
    # List all threads
    my $thread_ids = $yarn->list_threads();
    
    # Get summary
    my $summary = $yarn->summarize_thread($session_id);

=cut

log_debug('YaRN', "CLIO::Memory::YaRN loaded");

sub new {
    my ($class, %args) = @_;
    my $self = {
        threads => $args{threads} // {},
        debug => $args{debug} // 0,
    };
    bless $self, $class;
    return $self;
}

=head2 create_thread

Create a new conversation thread.

Arguments:
- $thread_id: Unique identifier for the thread (typically session ID)

=cut

sub create_thread {
    my ($self, $thread_id) = @_;
    
    log_debug('YaRN', "Creating thread: $thread_id");
    $self->{threads}{$thread_id} = [];
}

=head2 add_to_thread

Add a message to an existing thread. Creates thread if it doesn't exist.

Arguments:
- $thread_id: Thread identifier
- $msg: Message hash {role => "user", content => "text", ...}

=cut

sub add_to_thread {
    my ($self, $thread_id, $msg) = @_;
    
    # Auto-create thread if it doesn't exist
    $self->{threads}{$thread_id} ||= [];
    
    # Handle both hashref and JSON string input
    if (defined $msg && !ref $msg && $msg =~ /^\s*\{.*\}\s*$/) {
        eval { $msg = decode_json($msg); };
        if ($@) {
            log_debug('YaRN', "Failed to decode JSON message: $@");
            return;
        }
    }
    
    push @{$self->{threads}{$thread_id}}, $msg;
    
    log_debug('YaRN', "Added message to thread $thread_id (total: " . scalar(@{$self->{threads}{$thread_id}}) . " messages)");
}

=head2 get_thread

Retrieve all messages in a thread.

Arguments:
- $thread_id: Thread identifier

Returns: Array reference of message hashes, or empty array if thread doesn't exist

=cut

sub get_thread {
    my ($self, $thread_id) = @_;
    
    my $thread = $self->{threads}{$thread_id};
    $thread = [] unless defined $thread;
    
    log_debug('YaRN', "Retrieved thread $thread_id (" . scalar(@$thread) . " messages)");
    
    return $thread;
}

=head2 list_threads

Get list of all thread IDs.

Returns: Array reference of thread IDs

=cut

sub list_threads {
    my ($self) = @_;
    my @keys = sort keys %{$self->{threads}};
    
    log_debug('YaRN', "Listing threads: " . scalar(@keys) . " total");
    
    return \@keys;
}

=head2 summarize_thread

Get summary of a thread (message count, latest message).

Arguments:
- $thread_id: Thread identifier

Returns: Hashref with thread_id, message_count, latest_message

=cut

sub summarize_thread {
    my ($self, $thread_id) = @_;
    my $thread = $self->get_thread($thread_id);
    return {
        thread_id => $thread_id,
        message_count => scalar(@$thread),
        latest_message => $thread->[-1],
    };
}

=head2 save

Save YaRN threads to file.

Arguments:
- $file: File path to save to

=cut

sub save {
    my ($self, $file) = @_;
    open my $fh, '>', $file or croak "Cannot save YaRN: $!";
    my $json = safe_encode_json($self->{threads});
    croak "Cannot serialize YaRN threads" unless defined $json;
    print $fh $json;
    close $fh;
}

=head2 load

Load YaRN threads from file.

Arguments:
- $file: File path to load from
- %args: Additional arguments (debug, etc.)

Returns: New YaRN instance with loaded threads

=cut

sub load {
    my ($class, $file, %args) = @_;
    return unless -e $file;
    open my $fh, '<', $file or return;
    local $/; my $json = <$fh>; close $fh;
    my $threads = safe_decode_json($json);
    return $class->new(threads => $threads, %args);
}

# Truncate text to $max bytes, ending at a word boundary, appending '...'.
#
# Used for DERIVED EXCERPTS only (a sentence picked out of assistant prose).
# Verbatim user messages and interact replies are never passed through
# here - see _render_sections.
sub _truncate {
    my ($text, $max) = @_;
    return '' unless defined $text && length($text);
    return $text unless length($text) > $max;
    my $truncated = substr($text, 0, $max);
    my $trimmed = $truncated;
    $trimmed =~ s/\s+\S*$//;
    # Fall back to a hard cut when the word boundary would discard most of
    # the window: an unbroken token (URL, hash, long log line) has no
    # boundary to find, and blanking the excerpt is worse than cutting it.
    $trimmed = $truncated if length($trimmed) < length($truncated) / 2;
    return $trimmed . '...';
}

# Extract plain text from message content, handling both scalar strings
# and arrayref (multimodal) content. For arrayref content (e.g. image
# uploads), concatenates the text parts and skips non-text parts (image_url,
# image, etc.). Returns '' for empty/undefined content.
sub _extract_content_text {
    my ($content) = @_;
    return '' unless defined $content;
    return $content unless ref($content) eq 'ARRAY';

    my $text = '';
    for my $part (@$content) {
        next unless ref($part) eq 'HASH';
        if (($part->{type} // '') eq 'text' && defined $part->{text}) {
            $text .= $part->{text};
        }
    }
    return $text;
}

# ---------------------------------------------------------------------------
# Context-aware compression parameters
# ---------------------------------------------------------------------------

# Default limits (designed for 128K-context models). _compute_limits()
# scales these down for smaller contexts and up for larger ones.
our $DEFAULT_MAX_DECISIONS         = 8;
our $DEFAULT_MAX_COLLABORATION     = 10;
our $DEFAULT_MAX_FILES             = 50;
our $DEFAULT_MAX_COMMITS           = 30;
our $DEFAULT_MAX_DISCOVERIES       = 8;
our $DEFAULT_MAX_BLOCKERS          = 4;

# Length caps that remain are for DERIVED EXCERPTS only - sentences the
# compressor picks out of assistant prose (a decision, a finding, the
# next action). Those are excerpts by construction, and _truncate cuts
# them at a word boundary.
#
# There is deliberately no equivalent cap for VERBATIM content: user
# messages and interact Q/A answers. A user message cut at a fixed
# character offset loses its tail, and the tail is where acceptance
# criteria, "do not do X" constraints, and a sub-agent's conclusion
# live. Verbatim items are rendered whole or dropped whole; see
# _render_sections. The previous $DEFAULT_USER_REQUEST_LEN (600) and
# $DEFAULT_COLLABORATION_LEN (1500) were removed for exactly that
# reason.
our $DEFAULT_DECISION_LEN          = 500;
our $DEFAULT_DISCOVERY_LEN         = 400;
our $DEFAULT_NEXT_ACTION_LEN       = 300;

# Summary cap bounds (characters). The actual cap is derived from the
# model's context window via _compute_summary_cap(); these prevent
# pathological values.
our $MIN_SUMMARY_CAP = 4000;    # ~1K-2K tokens — usable for 32K local models
our $MAX_SUMMARY_CAP = 60000;   # ~15-20K tokens — enough for extreme contexts

=head2 _default_context_window

Return the default context window in tokens (from CLIO::Core::Defaults).

=cut

sub _default_context_window {
    require CLIO::Core::Defaults;
    return CLIO::Core::Defaults::DEFAULT_CONTEXT_WINDOW();
}

=head2 _get_chars_per_token

Return the current characters-per-token ratio from TokenEstimator
(learned ratio if available, else the default of 4.0).

=cut

sub _get_chars_per_token {
    require CLIO::Memory::TokenEstimator;
    return CLIO::Memory::TokenEstimator::get_effective_ratio();
}

=head2 _compute_summary_cap

Compute the maximum character count for a thread_summary based on the
model's context window. Reserves ~2.5% of the context window in tokens,
converted to characters:

    32K ctx  -> ~800 tokens  -> ~2,400 chars
    64K ctx  -> ~1,600 tokens -> ~6,400 chars
    128K ctx -> ~3,200 tokens -> ~12,800 chars
    256K ctx -> ~6,400 tokens -> ~25,600 chars
    1M ctx   -> ~15,000 tokens (capped) -> ~60,000 chars (capped)

Bounded by $MIN_SUMMARY_CAP / $MAX_SUMMARY_CAP so the summary never
consumes so much context that it harms the current task.

=cut

sub _compute_summary_cap {
    my ($context_window) = @_;
    $context_window //= _default_context_window();
    $context_window = _default_context_window() unless $context_window && $context_window > 0;

    my $ratio = _get_chars_per_token();

    my $cap_tokens = int($context_window * 0.025);
    $cap_tokens = 1000  if $cap_tokens < 1000;
    $cap_tokens = 15000 if $cap_tokens > 15000;

    my $cap_chars = int($cap_tokens * $ratio);
    $cap_chars = $MIN_SUMMARY_CAP if $cap_chars < $MIN_SUMMARY_CAP;
    $cap_chars = $MAX_SUMMARY_CAP if $cap_chars > $MAX_SUMMARY_CAP;
    return $cap_chars;
}

=head2 _compute_limits

Compute context-aware compression limits (counts and text lengths).
128K is the baseline. Scales DOWN for smaller contexts (< 128K,
local models) and UP for larger contexts (>= 256K). See DESIGN NOTES.

=cut

sub _compute_limits {
    my ($context_window) = @_;
    $context_window //= _default_context_window();
    $context_window = _default_context_window() unless $context_window && $context_window > 0;

    my %limits = (
        requests           => 12,
        decisions          => $DEFAULT_MAX_DECISIONS,
        collaboration      => $DEFAULT_MAX_COLLABORATION,
        files              => $DEFAULT_MAX_FILES,
        commits            => $DEFAULT_MAX_COMMITS,
        discoveries        => $DEFAULT_MAX_DISCOVERIES,
        blockers           => $DEFAULT_MAX_BLOCKERS,
        decision_len       => $DEFAULT_DECISION_LEN,
        discovery_len      => $DEFAULT_DISCOVERY_LEN,
        next_action_len    => $DEFAULT_NEXT_ACTION_LEN,
    );

    if ($context_window < 131072) {
        my $scale = $context_window / 131072;
        for my $k (qw(requests decisions collaboration files commits discoveries)) {
            $limits{$k} = int($limits{$k} * $scale);
        }
        $limits{requests}        = 4  if $limits{requests}        < 4;
        $limits{decisions}       = 2  if $limits{decisions}       < 2;
        $limits{collaboration}   = 2  if $limits{collaboration}   < 2;
        $limits{files}           = 10 if $limits{files}           < 10;
        $limits{commits}         = 5  if $limits{commits}         < 5;
        $limits{discoveries}     = 2  if $limits{discoveries}     < 2;
        $limits{blockers}        = 1  if $limits{blockers}        < 1;
    }
    elsif ($context_window >= 262144) {
        my $scale = 1.5;  # 256K and above: start at 1.5x
        $scale = 2.0 if $context_window >= 524288;
        $scale = 4.0 if $context_window >= 1048576;
        for my $k (qw(requests decisions collaboration files commits
                      decision_len discovery_len next_action_len)) {
            $limits{$k} = int($limits{$k} * $scale);
        }
    }

    return \%limits;
}

=head2 compress_messages

Compress a sequence of messages into a summary message.

Strategy:
- Extracts key information: user requests, decisions, files touched,
  commits, collaboration Q/A pairs, and tool operation counts
- Preserves semantic meaning while reducing token count
- Uses context-aware limits (scales with model context window)
- Uses CLIO::Memory::TokenEstimator for token estimation

Arguments:
- $messages: Array reference of message hashes to compress
- %opts: Optional parameters
  * original_task:  Most recent user message (for current task context)
  * previous_summary: Prior thread_summary text (for cross-cycle carryover)
  * context_window:  Model context window in tokens (for scaling)
  * max_chars:       Explicit character cap (overrides context_window-derived cap)

Returns: Hashref with compressed summary message
{
    role => 'system',
    content => '<compressed summary>',
    _metadata => { compressed_count => N, original_tokens => X, compressed_tokens => Y }
}

=cut

sub compress_messages {
    my ($self, $messages, %opts) = @_;

    return undef unless $messages && ref($messages) eq 'ARRAY' && @$messages;

    my $original_task    = $opts{original_task}    || '';
    my $previous_summary = $opts{previous_summary} || '';
    my $context_window   = $opts{context_window}   || _default_context_window();
    my $message_count    = scalar(@$messages);

    log_debug('YaRN', "Compressing $message_count messages (ctx=$context_window)");

    # Compute context-aware limits and summary cap.
    my $limits = _compute_limits($context_window);
    my $max_chars = _compute_summary_cap($context_window);
    $max_chars = $opts{max_chars} if exists $opts{max_chars} && defined $opts{max_chars} && $opts{max_chars} > 0;

    my $max_decisions      = $limits->{decisions};
    my $max_collaboration  = $limits->{collaboration};
    my $max_requests       = $limits->{requests};
    my $max_files          = $limits->{files};
    my $max_commits        = $limits->{commits};
    my $max_decision_len   = $limits->{decision_len};
    my $max_discoveries    = $limits->{discoveries};
    my $max_blockers       = $limits->{blockers};
    my $max_discovery_len  = $limits->{discovery_len};
    my $max_next_action_len = $limits->{next_action_len};
    # NOTE: tool-operation counts are intentionally NOT tracked. They are
    # non-deterministic (increment every turn as the agent makes more tool
    # calls) and surfacing them in the compressed_tail breaks OpenRouter's
    # prefix cache (the count appears in the thread_summary, which is
    # folded into the user message at the end of the array — but it still
    # causes unnecessary divergence in any comparison or carryover path).

    # Extraction buckets
    my @user_requests;
    my @commits;
    my @files_touched;
    my @decisions;
    my @collaboration_exchanges;  # Agent question + user response pairs
    my @discoveries;               # Key findings, conclusions, discoveries
    my @blockers;                  # Current blockers / unresolved issues
    my $next_action = '';

    # Optional opts for richer work-state preservation.
    # - active_todos: arrayref of {status, content} — used to surface
    #   completed objectives and current blockers.
    # - unresolved:   arrayref of strings — surfaced as blockers.
    # - ltm_entries:  arrayref of {content, type, confidence} —
    #   discoveries/conclusions from prior sessions.
    my $active_todos   = $opts{active_todos}  || [];
    my $unresolved     = $opts{unresolved}    || [];
    my $ltm_entries    = $opts{ltm_entries}   || [];

    # Track collaboration tool_call IDs so we can pair them with responses
    my %collab_tool_calls;  # tool_call_id => agent's question text

    # Track state-changing calls until their result arrives, so the summary
    # can say what was actually DONE rather than only what was asked for.
    # An agent that resumes after a trim and sees only the user's requests
    # has no way to tell finished work from pending work, so it repeats
    # work that already landed. See _classify_work_change.
    my %pending_changes;    # tool_call_id => { verb => Str, path => Str }
    my @work_completed;     # [ { verb => Str, path => Str } ]
    my @verifications;      # [ { command => Str, detail => Str } ]
    my @carried_work;       # work recorded by an earlier cycle
    my @carried_verify;     # verification runs recorded by an earlier cycle

    # Seed buckets from previous summary so accumulated history isn't lost
    # across trim cycles. _parse_previous_summary parses ALL sections
    # (commits, files, decisions, collaboration, discoveries, blockers,
    # work completed, verifications, next_action) — not just user
    # requests — so no historical information is silently dropped
    # between compression cycles.
    if ($previous_summary) {
        _parse_previous_summary($previous_summary, {
            commits                 => \@commits,
            files_touched           => \@files_touched,
            decisions               => \@decisions,
            user_requests           => \@user_requests,
            collaboration_exchanges => \@collaboration_exchanges,
            discoveries             => \@discoveries,
            blockers                => \@blockers,
            work_completed          => \@carried_work,
            verifications           => \@carried_verify,
        });
        # Extract carried forward next_action. Read through the same
        # continuation-aware field reader the writer produces, so a
        # multi-line value survives the cycle.
        my $carried_next = _extract_indented_field($previous_summary, 'Next action');
        $next_action = $carried_next if defined $carried_next && length $carried_next;
    }

    # Carry forward the original task marker. The [original] bullet is
    # parsed by _parse_previous_summary into @user_requests with its
    # anchor flag intact, so the text comes from there rather than from a
    # second regex pass. The old regexes bounded the capture at
    # user_request_len, which meant the carried original was silently
    # shortened on the first cycle and then again on every cycle after
    # it - the requirement eroded a little each time it was carried.
    my ($anchor_req) = grep { ref($_) eq 'HASH' && $_->{anchor} } @user_requests;
    if ($anchor_req) {
        $opts{_carried_original} = $anchor_req->{text};
    } else {
        # Legacy "Original task:" header (pre-current format).
        my $legacy = _extract_indented_field($previous_summary, 'Original task');
        if (defined $legacy && length $legacy) {
            $opts{_carried_original} = $legacy;
        } else {
            # No explicit anchor survived. The previous cycle's current
            # task is the best evidence available for the session's
            # original request, and re-anchoring from it keeps the chain
            # intact across cycles instead of letting the label drift to
            # whichever request happens to be oldest.
            my $prev = _extract_indented_field($previous_summary, 'Current task');
            if (defined $prev && length $prev) {
                # The rendered line carries the [original] marker. Strip it
                # here: carried text is re-rendered with a marker of its
                # own, and leaving it on produced "[original] [original]"
                # plus a duplicate of the whole request on every cycle.
                $prev =~ s/^\[original\]\s*//;
                $opts{_carried_original} = $prev if length $prev;
            }
        }
    }

    # Carry forward the Current task line (used when caller's
    # original_task is too short to be substantive). A task line that
    # carries the [original] marker is the session's original request -
    # that identity survives here even when the bullet was folded into
    # the task line to avoid rendering the same text twice.
    if (!$original_task || length($original_task) < 50) {
        my $prev_task = _extract_indented_field($previous_summary, 'Current task');
        if (defined $prev_task && length $prev_task) {
            if ($prev_task =~ s/^\[original\]\s*//) {
                $opts{_carried_original} = $prev_task
                    unless $opts{_carried_original};
            }
            $opts{_carried_task} = $prev_task if length $prev_task;
        } elsif (!$opts{_carried_task}) {
            my $legacy = _extract_indented_field($previous_summary, 'Original task');
            $opts{_carried_task} = $legacy if defined $legacy && length $legacy;
        }
    }

    # A carried task is the accumulated direction, not a frozen one. A new
    # user message replaces it unless the message is only an acknowledgement
    # ("continue", "yes"). A short instruction ("rename the helper") is
    # still direction; the old rule required 50 characters, so a concise
    # request never updated the task line and the summary kept describing
    # work the user had already moved past.
    if (defined $original_task && length $original_task
        && !_is_acknowledgement($original_task)) {
        $opts{_carried_task} = $original_task;
    }

    for my $msg (@$messages) {
        my $role    = $msg->{role}    || '';
        my $content = _extract_content_text($msg->{content});

        if ($role eq 'user') {
            # Verbatim. A user message is the one thing in the context a
            # character cap must never touch: its tail is where the
            # acceptance criteria and the "do not do X" constraints live,
            # and slicing at a fixed offset drops exactly that. Size is
            # governed later by whole-item eviction under the summary
            # budget (_render_sections), which keeps an item intact or
            # drops it whole - it never renders half of one.
            push @user_requests, { text => $content, anchor => 0 }
                if length $content;
        }
        elsif ($role eq 'assistant') {
            # Collaboration/decision messages (identified by metadata or
            # legacy text prefix)
            my $collab_type = $msg->{metadata} && $msg->{metadata}{collaboration};
            if ($collab_type) {
                my $dec = $content;
                $dec =~ s/\s+/ /g;
                push @decisions, _truncate($dec, $max_decision_len);
            } elsif ($content =~ /\[COLLABORATION\](.+)/s) {
                # Legacy: [COLLABORATION] text prefix (backward compat)
                my $dec = $1;
                $dec =~ s/\s+/ /g;
                push @decisions, _truncate($dec, $max_decision_len);
            }

            # Tool calls - extract paths, count operations, pair interact calls
            if ($msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY') {
                for my $tc (@{$msg->{tool_calls}}) {
                    my $name     = $tc->{function}{name}      || 'unknown';
                    my $args_str = $tc->{function}{arguments} || '{}';

                    # Track interact calls to pair with responses
                    if ($name eq 'interact' && $tc->{id}) {
                        my $question = '';
                        if ($args_str =~ /"message"\s*:\s*"((?:[^"\\]|\\.)*)"/s) {
                            $question = $1;
                            $question =~ s/\\n/\n/g;
                            $question =~ s/\\"/"/g;
                            $question =~ s/\\\\/\\/g;
                        }
                        $collab_tool_calls{$tc->{id}} = $question;
                    }

                    # Capture file paths for file operations and patches.
                    # Calls arrive under the emitted callable name
                    # (write_file, replace_string, apply_patch), but history
                    # recorded before the split carries the grouping name plus
                    # an operation. Resolve both forms through the registry.
                    my ($op_in_args) = $args_str =~ /"operation"\s*:\s*"([^"]*)"/;
                    my $owner = eval {
                        require CLIO::Tools::Registry;
                        CLIO::Tools::Registry->classify_callable($name, $op_in_args);
                    };
                    # 'file_operations' is not a callable, but a recorded call
                    # under that name is still a file operation - failed calls
                    # and history predating the split carry it with no
                    # operation field to resolve.
                    if ($name eq 'apply_patch'
                        || $name eq 'file_operations'
                        || ($owner && $owner->{tool} eq 'file_operations')) {
                        while ($args_str =~ /"(?:path|new_path|old_path)"\s*:\s*"([^"]+)"/g) {
                            push @files_touched, $1 unless $1 =~ /^\./;
                        }
                    }

                    # Record a state-changing call so its outcome can be
                    # reported once the result arrives. Nothing is claimed
                    # here: the call is only a candidate until the tool
                    # reports success.
                    if ($tc->{id}) {
                        if (my $change = _classify_work_change($name, $op_in_args, $args_str)) {
                            $pending_changes{$tc->{id}} = $change;
                        }
                        if (my $verify = _classify_verification($name, $args_str)) {
                            $pending_changes{$tc->{id}} = $verify;
                        }
                    }
                }
            }

            # Extract discoveries / key findings from assistant content.
            # Looks for natural-language patterns indicating findings,
            # conclusions, or important observations. These are surfaced
            # as "Discoveries" so the model can see what it already
            # investigated without reconstructing it from scratch.
            if (length $content >= 30) {
                # Match sentences containing discovery-related keywords
                for my $sent (split /[.!\n]\s+/, $content) {
                    next if length($sent) < 20;
                    if ($sent =~ /\b(discovered|found that|conclusion|key finding|important|significant|revealed|shows that|indicates that|turns out|actually)\b/i) {
                        $sent =~ s/\s+/ /g;
                        next unless _is_informative($sent);
                        push @discoveries, _truncate($sent, $max_discovery_len);
                    }
                }
            }

            # Extract next intended action from assistant content.
            # We always update $next_action — the LAST assistant message
            # in the array overwrites earlier ones, so the most recent
            # intended action wins. This tells the model what it was
            # about to do when interrupted by compaction.
            if (length $content >= 20) {
                if ($content =~ /\b(?:next[^\n]*?,?\s*(?:I'll|we should|will)\b|\bnext step[^\n]*:|\bafter that[^\n]*,?\s*(?:I'll|we'll|let's|will)\b|\bthen[^\n]*,?\s*(?:I'll|we'll|let's|will)\b)/i) {
                    my ($m) = $content =~ /\b((?:next[^\n]*?,?\s*(?:I'll|we should|will)[^.]{0,80}|next step[^\n]*:[^\n]{0,80}|after that[^\n]*,?\s*(?:I'll|we'll|let's|will)[^.]{0,80}|then[^\n]*,?\s*(?:I'll|we'll|let's|will)[^.]{0,80}))/i;
                    if ($m) {
                        $m =~ s/\s+/ /g;
                        $next_action = _truncate($m, $max_next_action_len);
                    }
                }
            }
        }
        elsif ($role eq 'tool') {
            # Resolve a pending state change now that its result is in.
            # The call alone proves intent; only a successful result
            # proves the work was done, and claiming otherwise would make
            # the summary lie about its own state.
            if ($msg->{tool_call_id} && exists $pending_changes{$msg->{tool_call_id}}) {
                my $pending = delete $pending_changes{$msg->{tool_call_id}};
                if (_tool_result_succeeded($msg, $content)) {
                    if ($pending->{kind} eq 'change') {
                        for my $item (@{ $pending->{items} }) {
                            # write_file covers both create and overwrite;
                            # only its result says which happened. "written"
                            # stays the answer when the result does not say,
                            # because it is true either way.
                            my $verb = $item->{verb};
                            if ($verb eq 'written'
                                && $content =~ /\bFile created successfully\b/) {
                                $verb = 'created';
                            }
                            push @work_completed, { verb => $verb, path => $item->{path} };
                        }
                    } elsif ($pending->{kind} eq 'verify') {
                        push @verifications, {
                            command => $pending->{command},
                            detail  => _verification_detail($content),
                        };
                    }
                }
            }

            # Pair collaboration responses with their questions
            if ($msg->{tool_call_id} && exists $collab_tool_calls{$msg->{tool_call_id}}) {
                # Verbatim, like user messages. An interact reply is the
                # human's answer or a sub-agent's report, and the part
                # that matters (the conclusion, the decision, the fix) is
                # at the end. Capping it at a fixed length kept the
                # preamble and dropped the finding.
                push @collaboration_exchanges, {
                    question => $collab_tool_calls{$msg->{tool_call_id}},
                    response => $content,
                };
                delete $collab_tool_calls{$msg->{tool_call_id}};
            }

            # Git commit results. git emits the hash inside a bracketed
            # prefix that also names the branch and, for the first commit
            # in a repo, the (root-commit) marker:
            #
            #   [main 756733e9] fix(yarn): ...
            #   [main (root-commit) 7d3347bd] chore(release): ...
            #   [detached HEAD a1b2c3d] ...
            #
            # The previous pattern required the hash immediately after the
            # bracket, so none of those matched and the Commits section was
            # populated only by incidental `git log` output.
            while ($content =~ /^\[[^\]\n]{0,60}?([0-9a-f]{7,40})\]\s+(.+)$/mg) {
                my $entry = "$1: " . _clean_commit_subject($2);
                push @commits, $entry unless grep { $_ eq $entry } @commits;
            }
            # git log --oneline output
            while ($content =~ /^([0-9a-f]{7,40})\s+(.+)$/mg) {
                my $entry = "$1: " . _clean_commit_subject($2);
                push @commits, $entry unless grep { $_ eq $entry } @commits;
            }
        }
    }

    # Integrate LTM entries and unresolved state into discovery/blocker
    # buckets. LTM discoveries (type=discovery, confidence>=0.5) and
    # conclusions (from assistant extraction) are merged so the summary
    # preserves important findings from prior sessions AND the current
    # session's analysis.
    if (ref($ltm_entries) eq 'ARRAY') {
        for my $entry (@$ltm_entries) {
            next unless ref($entry) eq 'HASH';
            my $type = $entry->{type} // '';
            next unless $type =~ /^(discovery|solution|failure|pattern)$/;
            my $conf = $entry->{confidence};
            next if defined $conf && $conf < 0.5;
            my $content = $entry->{content} // '';
            next unless length $content;
            $content =~ s/\s+/ /g;
            push @discoveries, _truncate($content, $max_discovery_len);
        }
    }

    # Carry forward carried-over discoveries from previous summary
    # (already seeded via _parse_previous_summary into @discoveries).

    # Add unresolved state as blockers
    if (ref($unresolved) eq 'ARRAY') {
        for my $item (@$unresolved) {
            next unless defined $item && length($item);
            my $b = $item;
            $b =~ s/\s+/ /g;
            push @blockers, _truncate($b, $max_discovery_len);
        }
    }

    # Deduplicate and limit each bucket.
    # Files: dedup, cap at max_files.
    my %seen;
    @files_touched = grep { !$seen{$_}++ } @files_touched;
    splice(@files_touched, $max_files) if @files_touched > $max_files;

    # Commits: dedup BY HASH (keeping most recent subject for each hash),
    # then cap at max_commits. Dedup by full string would miss same-hash
    # different-subject entries (e.g. truncated subjects that vary).
    @commits = do {
        my %by_hash;
        my @ordered;
        for my $c (reverse @commits) {
            my ($hash) = $c =~ /^([a-f0-9]{7,12})/;
            # Guard against commit strings that don't start with a hex
            # hash (e.g. legacy prose or malformed entries) — without this,
            # $hash is undef, $by_hash{undef}++ triggers an
            # uninitialized-value warning under strict, and the entry gets
            # silently dropped from dedup (kept only by chance of ordering).
            next unless defined $hash;
            next if $by_hash{$hash}++;
            unshift @ordered, $c;
        }
        @ordered;
    };
    splice(@commits, $max_commits) if @commits > $max_commits;

    # Decisions: keep most recent N (reverse, dedup, reverse back).
    @decisions = reverse(@decisions);
    @decisions = do { my %s; grep { !$s{$_}++ } @decisions };
    @decisions = reverse(@decisions);
    splice(@decisions, $max_decisions) if @decisions > $max_decisions;

    # Collaboration exchanges: keep last N (most recent).
    splice(@collaboration_exchanges, 0,
        @collaboration_exchanges > $max_collaboration
            ? @collaboration_exchanges - $max_collaboration : 0);

    # User requests are NOT capped by count here. A count cap dropped
    # items that would have fit, and it dropped them silently. The
    # renderer below evicts an item only when the character budget
    # actually forces it, and records every eviction in an omission
    # marker.
    my @request_items = _coerce_request_items(\@user_requests);

    # An [original] anchor from a previous cycle arrives as a flagged
    # item. If nothing is anchored, restore the carried original as an
    # anchored item - unless its text is already in the list, so this
    # cannot duplicate a request.
    my $has_anchor = scalar(grep { $_->{anchor} } @request_items);
    if (!$has_anchor && $opts{_carried_original}) {
        my $key = _normalize_for_dedupe($opts{_carried_original});
        unless (grep { _normalize_for_dedupe($_->{text}) eq $key } @request_items) {
            unshift @request_items, {
                text   => $opts{_carried_original},
                anchor => 1,
            };
            $has_anchor = 1;
        }
    }
    if (!$has_anchor && @request_items) {
        $request_items[0]{anchor} = 1;
    }

    # Find effective task: prefer carried task, then most recent
    # substantive user request, falling back to the caller's
    # original_task. Short acknowledgements ("yes", "go ahead")
    # do not replace a meaningful current task.
    my @all_requests = map { $_->{text} } @request_items;

    my $effective_task;
    if ($opts{_carried_task} && length($opts{_carried_task})) {
        $effective_task = $opts{_carried_task};
    } elsif (length($original_task) >= 50) {
        # The original_task (raw user input) is substantive — use it
        # directly as the current task. Do NOT scan dropped messages
        # for a "better" task: the dropped user requests are OLD, not
        # the current task. Using them would overwrite the current
        # task with outdated work — the context-loss bug.
        $effective_task = $original_task;
    } else {
        $effective_task = find_substantive_task(
            $original_task,
            \@all_requests
        );
    }

    # Discoveries and blockers: dedup, then keep the most recent N.
    # These are derived excerpts, so a count cap is appropriate - the
    # budget-driven eviction below handles the rest.
    @discoveries = reverse(@discoveries);
    @discoveries = do { my %s; grep { !$s{$_}++ } @discoveries };
    @discoveries = reverse(@discoveries);
    splice(@discoveries, 0,
        @discoveries > $max_discoveries
            ? @discoveries - $max_discoveries : 0);

    @blockers = do { my %s; grep { !$s{$_}++ } @blockers };
    splice(@blockers, 0,
        @blockers > $max_blockers
            ? @blockers - $max_blockers : 0);

    # Work recorded by an earlier cycle describes calls that have already
    # been dropped from history, so this batch cannot rebuild it. Append it
    # after this batch's records: the per-verb path cap then keeps the
    # freshest paths and lets carried ones fill the remaining slots.
    push @work_completed, @carried_work;

    # A verification carried from an earlier cycle is older than any run in
    # this batch. Put it first so the last-wins map below keeps the newest
    # verdict for a command that was run again.
    unshift @verifications, @carried_verify;

    # Work completed ----------------------------------------------------
    # Collapse the per-call records to one entry per path. The verb kept is
    # the most informative one seen, not the most recent: a file that was
    # created and then edited is still "created", and a file that was
    # edited and then deleted is "deleted".
    my $VERB_RANK = { edited => 1, written => 2, moved => 3, created => 4, deleted => 5 };

    my %work_by_path;
    my @work_order;
    for my $item (@work_completed) {
        next unless $item->{path};
        my $verb = $item->{verb} // 'edited';
        unless (exists $work_by_path{ $item->{path} }) {
            push @work_order, $item->{path};
            $work_by_path{ $item->{path} } = $verb;
            next;
        }
        my $current = $work_by_path{ $item->{path} };
        $work_by_path{ $item->{path} } = $verb
            if ($VERB_RANK->{$verb} // 0) > ($VERB_RANK->{$current} // 0);
    }

    # Group by verb so a run of edits reads as one line rather than N.
    # A long run is truncated: a refactor touching hundreds of files would
    # otherwise spend the whole budget listing them.
    my $MAX_PATHS_PER_VERB = 8;
    my @work_items;
    my %verb_group;      # verb => index into @work_items
    my %verb_count;
    for my $path (@work_order) {
        my $verb = $work_by_path{$path};
        if (exists $verb_group{$verb}) {
            $verb_count{$verb}++;
            next if $verb_count{$verb} > $MAX_PATHS_PER_VERB;
            $work_items[ $verb_group{$verb} ]{text} .= ", $path";
        } else {
            $verb_group{$verb} = scalar @work_items;
            $verb_count{$verb} = 1;
            push @work_items, { text => "$verb: $path" };
        }
    }
    for my $verb (sort keys %verb_count) {
        next unless $verb_count{$verb} > $MAX_PATHS_PER_VERB;
        $work_items[ $verb_group{$verb} ]{text} .=
            sprintf(' (+%d more)', $verb_count{$verb} - $MAX_PATHS_PER_VERB);
    }

    # Verification runs: keep the most recent outcome per command so a
    # suite run twice reports its final state, not both. Order is
    # chronological (oldest first) so the newest runs survive the cap.
    my %verify_by_cmd;
    my @verify_order;
    for my $v (@verifications) {
        next unless defined $v->{command} && length $v->{command};
        push @verify_order, $v->{command}
            unless exists $verify_by_cmd{ $v->{command} };
        $verify_by_cmd{ $v->{command} } = $v->{detail} // '';
    }
    my $MAX_VERIFICATIONS = 5;
    splice(@verify_order, 0, @verify_order - $MAX_VERIFICATIONS)
        if @verify_order > $MAX_VERIFICATIONS;
    my $verify_omitted = @verify_order
        ? scalar(keys %verify_by_cmd) - scalar(@verify_order) : 0;
    push @work_items, map {
        { text => 'verified: ' . $_ . (length($verify_by_cmd{$_}) ? " ($verify_by_cmd{$_})" : '') }
    } @verify_order;
    push @work_items, {
        text => "[$verify_omitted earlier verification(s) omitted]"
    } if $verify_omitted > 0;

    # A path in the completion list is not also "worked on": the model
    # reads the first as done and the second as context, and repeating it
    # in both spends budget to say one thing twice.
    if (%work_by_path) {
        @files_touched = grep { !exists $work_by_path{$_} } @files_touched;
    }

    # Build the summary from sections. Collaboration exchanges are
    # included in a self-consistent format that _parse_previous_summary
    # can round-trip.
    #
    # Note: tool-operation counts are intentionally NOT included — they
    # are non-deterministic (they change every turn as the agent makes
    # more tool calls) and break OpenRouter's prefix cache stability.
    #
    # Double-charge guard: when the current task is also one of the
    # request bullets, emit it once (as "Current task:") and drop the
    # duplicate bullet. Emitting both spent half the budget on a second
    # copy of the same fragment. If the dropped bullet was the [original]
    # anchor, the marker moves onto the task line so the identity of the
    # original request is not lost.
    my $task_is_original = 0;
    if (defined $effective_task && length $effective_task) {
        my $task_key = _normalize_for_dedupe($effective_task);
        my @kept;
        for my $item (@request_items) {
            if (_normalize_for_dedupe($item->{text}) eq $task_key) {
                $task_is_original = 1 if $item->{anchor};
                next;
            }
            push @kept, $item;
        }
        @request_items = @kept;
    }

    # Recent user requests: collapse exact duplicates and cap the number
    # carried forward. Requests are verbatim by contract, but an uncapped
    # list grows without bound: in a long session it saturates the summary
    # and every other section is evicted to make room for it. The anchor is
    # always kept, the most recent requests are kept, and the drop is
    # reported in the section's omission marker.
    my $requests_omitted = 0;
    {
        my %seen_idx;
        my @deduped;
        for my $item (reverse @request_items) {
            my $key = _normalize_for_dedupe($item->{text});
            if (length $key && exists $seen_idx{$key}) {
                # An exact repeat says nothing new. Keep the anchor flag
                # when the repeat is the occurrence that carried it.
                $deduped[ $seen_idx{$key} ]{anchor} ||= $item->{anchor};
                next;
            }
            $seen_idx{$key} = scalar @deduped if length $key;
            push @deduped, { %$item };
        }
        @request_items = reverse @deduped;
    }
    if (@request_items > $max_requests) {
        my @anchored   = grep { $_->{anchor} } @request_items;
        my @unanchored = grep { !$_->{anchor} } @request_items;
        my $room = $max_requests - scalar(@anchored);
        $room = 0 if $room < 0;
        if (@unanchored > $room) {
            $requests_omitted = @unanchored - $room;
            @unanchored = $room ? @unanchored[-$room .. -1] : ();
        }
        # The anchor leads; the kept requests stay in chronological order.
        @request_items = (@anchored, @unanchored);
    }

    # Section order and priority. Priority decides what is evicted when
    # the summary exceeds its cap: the larger the number, the sooner the
    # section gives up items. Verbatim human content (user requests,
    # interact Q/A) outranks derived excerpts (findings, commits, paths).
    # "Current task" is protected outright - it is never evicted.
    my @sections = (
        {
            label     => 'Current task',
            priority  => 0,
            protected => 1,
            inline    => 1,
            items     => (defined $effective_task && length $effective_task)
                            ? [ {
                                  text => ($task_is_original
                                            ? '[original] ' . $effective_task
                                            : $effective_task),
                              } ]
                            : [],
        },
        {
            label    => 'Recent user requests',
            priority => 10,
            omitted  => $requests_omitted,
            items    => \@request_items,
        },
        {
            # Placed directly after the user's own words: the pair
            # "what was asked" + "what is already done" is the minimum an
            # agent needs to avoid repeating finished work.
            label    => 'Work completed',
            priority => 45,
            items    => \@work_items,
        },
        {
            label    => 'Discussion',
            priority => 20,
            items    => [
                map {
                    { text => 'Q: ' . ($_->{question} // '')
                              . "\nA: " . ($_->{response} // '') }
                } @collaboration_exchanges
            ],
        },
        {
            label    => 'Next action',
            priority => 30,
            inline   => 1,
            items    => $next_action ? [ { text => $next_action } ] : [],
        },
        {
            label    => 'Current blockers',
            priority => 40,
            items    => [ map { { text => $_ } } @blockers ],
        },
        {
            label    => 'Key decisions',
            priority => 50,
            items    => [ map { { text => $_ } } @decisions ],
        },
        {
            label    => 'Discoveries',
            priority => 60,
            items    => [ map { { text => $_ } } @discoveries ],
        },
        {
            label    => 'Commits',
            priority => 70,
            items    => [ map { { text => $_ } } @commits ],
        },
        {
            label    => 'Files worked on',
            priority => 80,
            items    => [ map { { text => $_ } } @files_touched ],
        },
    );

    my $summary_content = _render_sections(\@sections, $max_chars);

    # Estimate token counts using TokenEstimator (learned ratio).
    require CLIO::Memory::TokenEstimator;
    my $original_tokens = 0;
    for my $msg (@$messages) {
        $original_tokens += CLIO::Memory::TokenEstimator::estimate_tokens($msg->{content} || '');
    }
    my $compressed_tokens = CLIO::Memory::TokenEstimator::estimate_tokens($summary_content);

    if ($original_tokens > 0) {
        log_debug('YaRN', "Compression: $original_tokens -> $compressed_tokens tokens (" .
            sprintf("%.1f", 100 * ($original_tokens - $compressed_tokens) / $original_tokens) . "% reduction");
    }

    return {
        role    => 'system',
        content => $summary_content,
        _metadata => {
            compressed_count   => $message_count,
            original_tokens    => $original_tokens,
            compressed_tokens  => $compressed_tokens,
            compression_ratio  => $original_tokens > 0
                ? $compressed_tokens / $original_tokens : 0,
        },
    };
}

=head2 _normalize_for_dedupe

Collapse whitespace and trim, so a task string and the same text rendered
as a bullet compare equal. Used to avoid emitting the current task twice
(once as C<Current task:>, once as a request bullet).

=cut

sub _normalize_for_dedupe {
    my ($text) = @_;
    return '' unless defined $text;
    my $norm = "$text";
    $norm =~ s/\s+/ /g;
    $norm =~ s/^\s+//;
    $norm =~ s/\s+\z//;
    return $norm;
}

=head2 _coerce_request_items

Normalise a user-request bucket to a list of C<< { text, anchor } >> items.

Callers (and tests) may seed the bucket with plain strings; those become
un-anchored items. Hashref items keep their anchor flag, which is how the
C<[original]> marker survives across compression cycles.

=cut

sub _coerce_request_items {
    my ($requests) = @_;
    return () unless $requests && ref($requests) eq 'ARRAY';

    my @items;
    for my $entry (@$requests) {
        if (ref($entry) eq 'HASH') {
            next unless defined $entry->{text} && length $entry->{text};
            push @items, {
                text   => $entry->{text},
                anchor => $entry->{anchor} ? 1 : 0,
            };
        } elsif (defined $entry && length $entry) {
            push @items, { text => $entry, anchor => 0 };
        }
    }
    return @items;
}

# ---------------------------------------------------------------------------
# Summary rendering under a character budget
# ---------------------------------------------------------------------------

=head2 _render_sections

Render the summary sections, then evict whole items until the result fits
C<$max_chars>.

The governing rule is that verbatim content is never sliced. An item is
either rendered in full or removed in full, and every removal is counted
in the section's omission marker so the model can see that material was
dropped rather than silently reading a half-message. Previously the
assembled summary was passed through C<_truncate>, which cut the end of
the text - the position where C<Next action:> and C<Current blockers:>
are rendered. The least replaceable lines were the first to go.

Eviction order: lowest-priority section first, oldest item first, with
anchored items ([original]) evicted only after everything else in their
section. A section marked C<protected> is never evicted. If protected
content alone exceeds the cap, the summary is returned oversized and a
debug line records the overrun: an oversized summary is recoverable,
whereas a sliced requirement is not.

Arguments:
- $sections: ArrayRef of section hashrefs. Each is
    { label => Str, priority => Int, items => [ { text => Str, anchor => Bool } ],
      inline => Bool, protected => Bool }
  Items are in chronological order (oldest first).
- $max_chars: Character cap for the rendered summary.

Returns: the rendered summary string, tags included.

=cut

sub _render_sections {
    my ($sections, $max_chars) = @_;

    $max_chars = 4000 unless defined $max_chars && $max_chars > 0;

    # Copy the item lists: eviction must not mutate the caller's buckets.
    my @work;
    for my $sec (@$sections) {
        next unless ref($sec) eq 'HASH';
        my @items = grep { defined $_->{text} && length $_->{text} }
                    map { { %$_ } } @{ $sec->{items} || [] };
        next unless @items;
        # Keep a count the caller already established (a count cap applied
        # before rendering), then add budget evictions to it below.
        push @work, { %$sec, items => \@items, omitted => ($sec->{omitted} || 0) };
    }
    return "<thread_summary>\n\n</thread_summary>" unless @work;

    my $text = _join_sections(\@work);

    # Every iteration removes one item permanently, so the loop is bounded
    # by the total item count - no arbitrary guard is needed to terminate.
    my $evictable = 0;
    $evictable += scalar(@{ $_->{items} }) for grep { !$_->{protected} } @work;

    my $evicted = 0;
    while (length($text) > $max_chars && $evicted <= $evictable) {
        my $victim = _next_eviction_candidate(\@work);
        last unless $victim;
        splice(@{ $work[$victim->{section}]{items} }, $victim->{index}, 1);
        $work[$victim->{section}]{omitted}++;
        $evicted++;
        $text = _join_sections(\@work);
    }

    if (length($text) > $max_chars) {
        log_debug('YaRN',
            "thread_summary exceeds its cap by " . (length($text) - $max_chars)
            . " chars: protected verbatim content (current task) is kept whole "
            . "rather than sliced");
    }

    if ($evicted) {
        log_debug('YaRN',
            "thread_summary: evicted $evicted item(s) to fit $max_chars chars");
    }

    return $text;
}

=head2 _join_sections

Render the working section list to a summary string. C<inline> sections
render as C<Label: value>; the rest render as a header followed by
indented bullets. Sections with no items are omitted entirely.

=cut

sub _join_sections {
    my ($work) = @_;

    my @parts = ('<thread_summary>', '');
    for my $sec (@$work) {
        my $items = $sec->{items};
        next unless $items && @$items;

        if ($sec->{inline}) {
            # "Current task:" / "Next action:" stay a single field so the
            # reader can find them by label. Continuation lines are
            # indented, same as bullets.
            push @parts, _render_inline($sec->{label}, $items->[0]{text});
        } else {
            push @parts, "$sec->{label}:";
            push @parts, map { _render_bullet($_) } @$items;
        }
        push @parts, _omission_marker($sec->{omitted}) if $sec->{omitted};
        push @parts, '';
    }
    push @parts, '</thread_summary>';
    return join("\n", @parts);
}

=head2 _render_inline

Render a labelled single value (C<Current task:>, C<Next action:>).
Continuation lines are indented by two spaces, the same encoding
L</_render_bullet> uses, so a multi-line value round-trips.

=cut

sub _render_inline {
    my ($label, $text) = @_;
    my $out = _indent_block($label . ': ', $text);
    return $out;
}

=head2 _render_bullet

Render one item as a bullet. Continuation lines are indented by two
spaces so that a verbatim user message containing newlines round-trips
through L</_parse_previous_summary> without being cut at the first line
that resembles a section header (a pasted stack trace, or an
C<Error: ...> line, for example).

=cut

sub _render_bullet {
    my ($item) = @_;
    my $prefix = $item->{anchor} ? '- [original] ' : '- ';
    return _indent_block($prefix, $item->{text});
}

# Shared prefix+continuation renderer. Trailing blank lines are dropped so
# no dangling indentation is emitted.
sub _indent_block {
    my ($prefix, $text) = @_;
    $text = '' unless defined $text;
    my @lines = split /\n/, $text, -1;
    pop @lines while @lines && $lines[-1] =~ /^\s*$/;
    return $prefix unless @lines;
    my $out = $prefix . shift @lines;
    for my $line (@lines) {
        $out .= "\n" . ($line =~ /^\s*$/ ? '' : '  ' . $line);
    }
    return $out;
}

=head2 _omission_marker

Text appended to a section that had items evicted to fit the budget. It
is the only signal the model gets that material is missing, so it states
the count explicitly.

=cut

sub _omission_marker {
    my ($count) = @_;
    return '' unless $count;
    return sprintf('- [%d item%s omitted to fit the summary budget]',
        $count, $count == 1 ? '' : 's');
}

=head2 _next_eviction_candidate

Pick the next item to evict: the lowest-priority section that still has
an evictable item, and within it the oldest non-anchored item. Anchored
items are evicted only once everything else in the section is gone.
Protected sections are never chosen.

Returns a hashref C<< { section => $index, index => $item_index } >> or
undef when nothing is evictable.

=cut

sub _next_eviction_candidate {
    my ($work) = @_;

    my @candidates = grep {
        !$work->[$_]{protected} && @{ $work->[$_]{items} }
    } 0 .. $#$work;
    return undef unless @candidates;

    # Highest priority number drains first.
    @candidates = sort {
        ($work->[$b]{priority} // 0) <=> ($work->[$a]{priority} // 0)
    } @candidates;

    my $si    = $candidates[0];
    my $items = $work->[$si]{items};

    for my $i (0 .. $#$items) {
        next if $items->[$i]{anchor};
        return { section => $si, index => $i };
    }

    # Only anchored items remain: the oldest anchor goes last.
    return { section => $si, index => 0 };
}

=head2 _classify_work_change

Turn a tool call into a list of pending state changes, or return undef when
the call does not change repository state.

Only calls that write, delete, move, or create something are classified.
Reads, searches, and queries are not work completed - reporting them would
drown the signal the section exists to carry.

Arguments:
- $name: the callable the model emitted (write_file, replace_string, ...)
  or a grouping name (file_operations) for history predating the split
- $operation: the C<operation> argument when the call carries one
- $args_json: the raw arguments string

Returns a hashref C<< { kind => 'change', items => [ { verb, path }, ... ] } >>
or undef. A patch or a multi-file replace yields one item per path.

=cut

sub _classify_work_change {
    my ($name, $operation, $args_json) = @_;

    return undef unless defined $name && length $name;
    my $args = _decode_args($args_json);

    # A patch describes its own intent. The hunk headers name every path it
    # touches, which a single "path" field would not.
    if ($name eq 'apply_patch'
        || (($name eq 'file_operations') && ($operation // '') eq 'apply_patch')) {
        my $text = ref($args) eq 'HASH' ? ($args->{patch} // '') : '';
        # Fall back to the raw string when the arguments did not decode.
        $text = $args_json // '' if !length $text && defined $args_json;
        my @items;
        while ($text =~ /\*\*\* (Add|Update|Delete) File:[ \t]*([^\s\\]+)/g) {
            my $kind = lc $1;
            my $verb = $kind eq 'add'    ? 'created'
                     : $kind eq 'delete' ? 'deleted'
                     :                     'edited';
            push @items, { verb => $verb, path => _normalize_work_path($2) };
        }
        @items = grep { defined $_->{path} } @items;
        return @items ? { kind => 'change', items => \@items } : undef;
    }

    my %verbs = (
        replace_string       => 'edited',
        multi_replace_string => 'edited',
        insert_at_line       => 'edited',
        delete_file          => 'deleted',
        create_directory     => 'created',
        rename_file          => 'moved',
        write_file           => 'written',
    );

    # Grouping-name form from older history: file_operations + operation.
    my $resolved = $name eq 'file_operations' ? ($operation // '') : $name;
    my $verb = $verbs{$resolved};
    return undef unless defined $verb;

    my @paths;
    if (ref($args) eq 'HASH') {
        if ($resolved eq 'multi_replace_string' && ref($args->{replacements}) eq 'ARRAY') {
            for my $r (@{ $args->{replacements} }) {
                push @paths, $r->{path} if ref($r) eq 'HASH' && defined $r->{path};
            }
        } else {
            push @paths, $args->{new_path} if defined $args->{new_path};
            push @paths, $args->{path}     if defined $args->{path};
        }
    } elsif (defined $args_json && length $args_json) {
        # Arguments did not decode. Take the raw path fields; a mangled
        # call still names the file it meant to touch.
        if ($resolved eq 'multi_replace_string') {
            while ($args_json =~ /"path"\s*:\s*"((?:[^"\\]|\\.)*)"/g) {
                push @paths, $1;
            }
        } elsif ($args_json =~ /"(?:new_path|path)"\s*:\s*"((?:[^"\\]|\\.)*)"/) {
            push @paths, $1;
        }
    }

    my @items;
    for my $path (@paths) {
        next unless defined $path;
        $path =~ s/\\"/"/g;
        $path =~ s/\\\\/\\/g;
        my $clean = _normalize_work_path($path);
        push @items, { verb => $verb, path => $clean } if defined $clean;
    }
    return @items ? { kind => 'change', items => \@items } : undef;
}

=head2 _decode_args

Decode a tool call's argument string. Returns the decoded hashref, or undef
when the string is not a JSON object.

Arguments are JSON, so field values contain escapes - a patch's newlines
appear as a literal backslash-n. Reading a path or a command out of the raw
string therefore needs the decoded value; regexing the raw string captures
the escape along with the path.

=cut

sub _decode_args {
    my ($args_json) = @_;
    return undef unless defined $args_json && length $args_json;
    require CLIO::Util::JSON;
    my $decoded = eval { CLIO::Util::JSON::decode_json($args_json) };
    return ref($decoded) eq 'HASH' ? $decoded : undef;
}

=head2 _normalize_work_path

Normalise a path for the completion record: strip a leading C<./>, and drop
absolute paths. An absolute path leaks the user's directory layout into the
transcript without adding any state a relative path would not.

Returns the cleaned path, or undef when the path should not be recorded.

=cut

sub _normalize_work_path {
    my ($path) = @_;
    return undef unless defined $path && length $path;
    $path =~ s{^\./}{};
    return undef if $path =~ m{^/};
    return $path;
}

=head2 _classify_verification

Recognise a command whose result is evidence about the state of the work
(does it build, do the tests pass) rather than a one-off inspection.

Arguments:
- $name: the callable name
- $args_json: the raw arguments string

Returns a hashref C<< { kind => 'verify', command => Str } >> or undef.

=cut

# Command shapes that produce a pass/fail verdict. Anchored on word
# boundaries so "contest" or "latest" do not match "test".
my @VERIFICATION_PATTERNS = (
    qr/\bprove\b/,
    qr/\bperl\s+\S*tests?\//,
    qr/\bperl\s+-I\S*\s+\S*tests?\//,
    qr/\bpytest\b/,
    qr/\bnpm\s+(?:run\s+)?test\b/,
    qr/\bcargo\s+(?:test|build|check)\b/,
    qr/\bgo\s+test\b/,
    qr/\bmake\s+(?:test|check)\b/,
    qr/\bnode\s+--test\b/,
    qr/\b(?:composer|phpunit|rspec|jest|vitest|mocha|tox)\b/,
    qr/\bswift\s+(?:test|build)\b/,
    qr/\bxcodebuild\b/,
    qr/\bperl\s+-c\b/,
    qr/\brun_all_tests\.pl\b/,
);

sub _classify_verification {
    my ($name, $args_json) = @_;

    return undef unless defined $name;
    return undef unless ($name eq 'terminal_operations' || $name eq 'execute_remote');

    my $args = _decode_args($args_json);
    my $command = '';
    if (ref($args) eq 'HASH') {
        $command = $args->{command} // '';
    } elsif (defined $args_json && $args_json =~ /"command"\s*:\s*"((?:[^"\\]|\\.)*)"/s) {
        $command = $1;
    }
    return undef unless length $command;

    for my $re (@VERIFICATION_PATTERNS) {
        next unless $command =~ $re;
        return {
            kind    => 'verify',
            command => _truncate($command, 160),
        };
    }
    return undef;
}

=head2 _clean_commit_subject

Normalise a commit subject lifted out of git output: collapse whitespace
and drop the trailing marker git adds to rebased or amended commits.

=cut

sub _clean_commit_subject {
    my ($subject) = @_;
    return '' unless defined $subject;
    my $clean = $subject;
    $clean =~ s/\s+$//;
    $clean =~ s/\s*\((?:cherry picked from commit [0-9a-f]+|rebased)\)\s*$//;
    return $clean;
}

=head2 _tool_result_succeeded

Decide whether a tool result reports success.

Three signals, in order of authority:

1. C<is_error> metadata. C<WorkflowOrchestrator> stamps it on every tool
   message it saves, so it is the tool layer's own verdict. History saved
   before that field existed has to be judged on content.
2. An explicit C<[exit:N]> footer. C<TerminalOperations> appends one to
   every captured command, and it is the only reliable failure signal for
   a command that ran to completion.
3. Absence of error language, for tools that report success in prose.

Arguments:
- $msg: the tool message hash
- $content: its text content

Returns 1 for success, 0 for failure.

=cut

sub _tool_result_succeeded {
    my ($msg, $content) = @_;

    return 0 if ref($msg) eq 'HASH' && $msg->{is_error};

    my $text = defined $content ? "$content" : '';

    if ($text =~ /\[exit:(\d+)/) {
        return $1 == 0 ? 1 : 0;
    }

    # No explicit status. Treat a result that reads as an error report as
    # one; anything else is the tool's success message.
    return 0 if $text =~ /\A\s*(?:error|failed|cannot|could not|refused|denied|not found)\b/i;
    return 1;
}

=head2 _verification_detail

Extract the pass/fail line from a verification command's output. Returns ''
when the output carries no recognisable verdict, in which case the caller
records the command without a detail rather than inventing one.

=cut

sub _verification_detail {
    my ($content) = @_;

    my $text = defined $content ? "$content" : '';

    # `not ok` / `1..N` is TAP. A run with failures is not a passing run.
    if ($text =~ /^not ok\b/m) {
        my $failed = () = $text =~ /^not ok\b/mg;
        return "$failed test(s) failed";
    }
    if ($text =~ /^1\.\.(\d+)\s*$/m) {
        return "$1 tests, all passed";
    }
    if ($text =~ /All tests passed/i) {
        return 'all tests passed';
    }
    if ($text =~ /^OK\b/m) {
        return 'ok';
    }
    if ($text =~ /\[exit:(\d+)/) {
        return $1 == 0 ? 'exit 0' : "exit $1";
    }
    return '';
}

=head2 _is_informative

Reject a candidate discovery sentence that carries no usable content.

Discovery extraction lifts sentences containing words like "important" or
"actually" out of assistant prose, and that trigger list also matches
process narration ("Let me look at what's important here") and remarks
about the context machinery itself ("the summary budget is important").
Handing those back as findings teaches the model nothing about the work.

The test is a set of rejections, not a requirement for a citation: a real
finding is prose, and demanding a file path would discard most of them.

=cut

sub _is_informative {
    my ($sentence) = @_;
    return 0 unless defined $sentence;

    my $s = $sentence;
    $s =~ s/^\s+//;
    $s =~ s/\s+\z//;
    return 0 if length($s) < 30;

    # A fragment, not a sentence: too few words to carry a finding.
    my @words = split /\s+/, $s;
    return 0 if @words < 5;

    # Process narration about what the assistant is doing.
    return 0 if $s =~ /\A(?:I(?:'ll| will| need| should| can| am)|Let me|Now (?:I|we)|Next,? (?:I|we)|Then (?:I|we)|First,? I)\b/i;

    # Remarks about the context machinery. The model talking about its own
    # summary, trimming, or budget is not a discovery about the code.
    return 0 if $s =~ /\b(?:thread_summary|compressed_tail|compressed tail|summary budget|token budget|context window|trim target|eviction marker)\b/i;

    # Structural fragments: an assertion line, a bullet, or a stray quote
    # left over from splitting prose that quoted code.
    return 0 if $s =~ /\A(?:ok \d+|not ok \d+|#|- |\* |> )/;
    return 0 if $s =~ /\A[`'"]/;

    # Ends in a colon: a heading introducing content that is not here.
    return 0 if $s =~ /:\z/;

    return 1;
}

=head2 find_substantive_task

Class method. Given a candidate task string and a source of user messages,
returns a substantive task description (>= 50 chars). Falls back to the
candidate if no better option is found.

The messages parameter accepts either:
- An arrayref of message hashes ({role => 'user', content => '...'})
- An arrayref of plain strings (treated as user messages)

    my $task = CLIO::Memory::YaRN::find_substantive_task($candidate, \@messages);

=cut

sub find_substantive_task {
    my ($candidate, $messages) = @_;

    # Scan messages newest-first for the most recent SUBSTANTIVE user
    # message (>= 50 chars). Short acknowledgements like "yes", "go ahead",
    # "do it" are skipped — they do not represent a meaningful current
    # task and would cause the compressed summary to lose the real task
    # context. This matches the documented contract (">= 50 chars").
    if ($messages && ref($messages) eq 'ARRAY') {
        for my $item (reverse @$messages) {
            if (ref($item) eq 'HASH') {
                next unless ($item->{role} // '') eq 'user';
                my $content = _extract_content_text($item->{content});
                return $content if length($content) >= 50;
            } else {
                # Plain string (e.g. from @user_requests)
                return $item if defined $item && length($item) >= 50;
            }
        }
    }

    # No substantive user message (>= 50 chars) found. Fall back to
    # any non-empty user message, so we still surface *something*
    # rather than silently losing all task context.
    if ($messages && ref($messages) eq 'ARRAY') {
        for my $item (reverse @$messages) {
            if (ref($item) eq 'HASH') {
                next unless ($item->{role} // '') eq 'user';
                my $content = _extract_content_text($item->{content});
                return $content if length($content) > 0;
            } else {
                return $item if defined $item && length($item) > 0;
            }
        }
    }

    # No user message found at all - fall back to candidate
    # (which may be the active_task from session goals or the
    # current user input)
    return $candidate || '';
}

=head2 _is_acknowledgement

Decide whether a user message is an acknowledgement or a short follow-up
rather than a new direction.

The compressed summary's C<Current task:> line should follow the live
conversation. Treating every message under 50 characters as noise froze
the line on an old request, so a concise instruction ("rename the helper")
never replaced the task it superseded. This returns true only for an exact
acknowledgement phrase or a short question, which are the shapes that do
not carry a new task.

Arguments:
- $text: the user message

Returns: 1 for an acknowledgement or short question, 0 for direction

=cut

sub _is_acknowledgement {
    my ($text) = @_;
    return 0 unless defined $text;

    my $t = "$text";
    $t =~ s/^\s+//;
    $t =~ s/\s+\z//;
    $t =~ s/[.!]+\z//;
    return 1 unless length $t;
    return 0 if length $t >= 80;

    # A short question is a follow-up to the current task, not a new one.
    return 1 if length($t) < 40 && $t =~ /\?\z/;

    my $lc = lc $t;
    $lc =~ s/\s+/ /g;
    return 1 if $lc =~ /\A(?:y|yes|yeah|yep|yup|sure|ok|okay|k|go|go ahead|go on|continue|proceed|do it|please do|sounds good|perfect|thanks|thank you|great|cool|next|next step|carry on|keep going|yes please|no|nope|stop|wait)\z/;

    # A short message that opens with a continuation verb is a
    # continuation, not a new direction ("continue doing the thing
    # please"). Leave the carried task in place.
    return 1 if length($t) < 60
        && $lc =~ /\A(?:continue|proceed|go ahead|go on|carry on|keep going|next|ok|okay|yes|yeah|sure)\b/;

    return 0;
}

=head2 recover_substantive_task

Class method. Anchor-recovery fallback for CLIO::Core::ContextBuilder
when the source history has been trimmed past the original user task.
Walks the session's durable YaRN thread (which is never trimmed) and
returns the oldest substantive user message found.

Arguments:
- $session_or_yarn: Either a session object (with ->yarn accessor)
                    or a YaRN instance directly. If undef, returns ''.
- $thread_id: The thread ID to query (usually the session ID).
              If undef and $session_or_yarn is a session, falls back
              to $session->id().

Returns:
- Scalar: the original user task (>= 50 chars), or '' if nothing is
  recoverable from the durable thread.

The returned string is suitable for use as a synthetic anchor in a
projection when no live history is available. The ContextBuilder
turns it into a one-message synthetic turn (a role:user message) so
the model still sees the original task.

=cut

sub recover_substantive_task {
    my ($session_or_yarn, $thread_id) = @_;
    return '' unless $session_or_yarn;

    my $yarn;
    if (ref($session_or_yarn) && $session_or_yarn->isa('CLIO::Memory::YaRN')) {
        $yarn = $session_or_yarn;
        $thread_id //= $ENV{CLIO_SESSION_ID} // '';
    } else {
        return '' unless $session_or_yarn->can('yarn');
        $yarn = $session_or_yarn->yarn;
        $thread_id //= ($session_or_yarn->can('id') ? $session_or_yarn->id() : ($ENV{CLIO_SESSION_ID} // ''));
    }
    return '' unless $yarn && ref($yarn) && $yarn->can('get_thread');

    my $thread = $yarn->get_thread($thread_id);
    return '' unless $thread && ref($thread) eq 'ARRAY' && @$thread;

    # Walk oldest-first looking for a substantive user message.
    # YaRN stores the full message history of the session in this
    # thread, so even messages that got trimmed out of state->{history}
    # are still here.
    my $min_len = 50;
    for my $item (@$thread) {
        next unless ref($item) eq 'HASH';
        next unless ($item->{role} // '') eq 'user';
        my $content = _extract_content_text($item->{content});
        return $content if length($content) >= $min_len;
    }

    # Fall back to whatever user message we have, even if short.
    for my $item (@$thread) {
        next unless ref($item) eq 'HASH';
        next unless ($item->{role} // '') eq 'user';
        my $content = _extract_content_text($item->{content});
        return $content if length $content;
    }

    return '';
}

# Parse ALL structured sections from a previous thread_summary to seed
# extraction buckets. This is the cross-cycle carryover mechanism: without
# parsing commits, files, decisions, tool counts, and collaboration
# exchanges, those sections would be silently lost between trim cycles (only
# user_requests were parsed previously, causing progressive information loss).
#
# Supports both the current format (produced by this function's output) and
# legacy formats ("Original task:", "Files created/modified:",
# "Tool usage:", "Tools:") for backward compatibility with existing
# serialized YaRN state.
sub _parse_previous_summary {
    my ($summary_text, $buckets) = @_;

    return unless $summary_text && $buckets;

    # Strip thread_summary tags
    $summary_text =~ s/<\/?thread_summary>//g;

    my $user_requests          = $buckets->{user_requests}          || [];
    my $decisions              = $buckets->{decisions}              || [];
    my $files_touched          = $buckets->{files_touched}          || [];
    my $commits                = $buckets->{commits}                || [];
    my $collaboration_exchanges = $buckets->{collaboration_exchanges} || [];
    my $discoveries            = $buckets->{discoveries}            || [];
    my $blockers               = $buckets->{blockers}               || [];
    my $work_completed         = $buckets->{work_completed}         || [];
    my $verifications          = $buckets->{verifications}          || [];

    # Parse a bulleted section: lines starting with "- " begin an item,
    # two-space indented lines continue it, and the block ends at the next
    # "Label:" header. The indentation protocol is what lets a verbatim
    # user message containing newlines survive a compression cycle: a
    # pasted log line such as "Error: connection refused" is indented, so
    # it is read as item content instead of being mistaken for the start
    # of the next section.
    my $parse_bullets = sub {
        my ($text, $header_re) = @_;
        my $block = _extract_section_block($text, $header_re);
        return unless defined $block;
        return _parse_indented_bullets($block);
    };

    # Parse a comma-separated file list (legacy format: "path1, path2")
    my $parse_file_list = sub {
        my ($text, $header_re) = @_;
        return unless $text =~ /(?:^|\n)$header_re:\s*\n([^\n]+)/s;
        my $line = $1;
        return unless $line =~ /,/;
        my @items;
        for my $f (split /,\s*/, $line) {
            push @items, $f if length $f;
        }
        return @items;
    };

    # --- Recent user requests (current + legacy headers) ---
    my @items = $parse_bullets->($summary_text, qr/Recent user requests/i);
    for my $item (@items) {
        # The [original] marker designates the session's first request.
        # Keep the flag with the text so it survives the next cycle
        # instead of degrading into "whichever request is oldest".
        my $anchor = ($item =~ s/^\[original\]\s*//) ? 1 : 0;
        push @$user_requests, { text => $item, anchor => $anchor }
            if length $item;
    }

    # --- Key decisions ---
    @items = $parse_bullets->($summary_text, qr/Key decisions/i);
    push @$decisions, @items if @items;

    # --- Files touched (current one-per-line + legacy comma-separated) ---
    # Try one-per-line format first, then comma-separated
    @items = $parse_bullets->($summary_text, qr/Files worked on/i);
    push @$files_touched, @items if @items;
    if (!@items) {
        # Legacy: "Files created/modified:" with one-per-line bullets
        @items = $parse_bullets->($summary_text, qr/Files created\/modified/i);
        push @$files_touched, @items if @items;
    }
    if (!@items) {
        # Legacy: "Files:" with comma-separated list
        @items = $parse_file_list->($summary_text, qr/^Files:/m);
        push @$files_touched, @items if @items;
    }

    # --- Commits (current "Commits:" + legacy "Git commits made during compressed period:") ---
    for my $hdr (qr/Commits/i, qr/Git commits made during compressed period/i) {
        @items = $parse_bullets->($summary_text, $hdr);
        if (@items) {
            push @$commits, @items;
            last;
        }
    }

    # --- Discussion / collaboration Q&A ---
    # A Q and an A can each span several lines now that they are stored
    # verbatim. Question continuation lines are indented two spaces, the
    # answer's first line is "  A: ", and further answer lines are
    # indented two spaces. A question continuation beginning exactly with
    # "A: " would be read as the answer boundary; that collision is
    # accepted rather than encoding the text.
    my $disc_block = _extract_section_block($summary_text, qr/Discussion/);
    if (defined $disc_block) {
        my (@pairs, $q, $a, $field);
        for my $line (split /\n/, $disc_block) {
            if ($line =~ /^- Q:[ \t]*(.*)$/) {
                push @pairs, [ $q, $a ] if defined $q;
                $q = $1;
                undef $a;
                $field = 'q';
            } elsif ($line =~ /^  A:[ \t]*(.*)$/) {
                $a = $1;
                $field = 'a';
            } elsif ($line =~ /^  (.*)$/) {
                if (defined $field && $field eq 'q') {
                    $q .= "\n" . $1;
                } elsif (defined $field && $field eq 'a') {
                    $a .= "\n" . $1;
                }
            } elsif ($line =~ /^\s*$/) {
                if (defined $field && $field eq 'q') {
                    $q .= "\n";
                } elsif (defined $field && $field eq 'a') {
                    $a .= "\n";
                }
            } else {
                # Unindented non-bullet line: legacy item boundary.
                push @pairs, [ $q, $a ] if defined $q;
                undef $q;
                undef $a;
                undef $field;
            }
        }
        push @pairs, [ $q, $a ] if defined $q;

        for my $pair (@pairs) {
            my ($question, $response) = @$pair;
            next unless defined $question;
            $question =~ s/\s+\z//;
            $response = '' unless defined $response;
            $response =~ s/\s+\z//;
            my @lines = grep { length } split /\n/, $question;
            push @$collaboration_exchanges, {
                question => (@lines ? join("\n", @lines) : ''),
                response => $response,
            };
        }
    }

    # --- Discoveries (key findings, conclusions) ---
    @items = $parse_bullets->($summary_text, qr/Discoveries/i);
    push @$discoveries, @items if @items;

    # --- Current blockers ---
    @items = $parse_bullets->($summary_text, qr/Current blockers/i);
    push @$blockers, @items if @items;

    # --- Work completed + verification runs ---
    # These are the only record of calls whose messages have already been
    # dropped. Without reading them back here the section lives for exactly
    # one compression cycle, and completed paths - removed from "Files
    # worked on" at render time - disappear from the summary entirely.
    @items = $parse_bullets->($summary_text, qr/Work completed/i);
    for my $item (@items) {
        for my $line (split /\n/, $item) {
            $line =~ s/^\s+//;
            $line =~ s/\s+\z//;
            if ($line =~ /\Averified:\s*(.*?)\s*\((all tests passed|ok|exit \d+|\d+ tests?,? all passed|\d+ test\(s\) failed)\)\s*\z/) {
                push @$verifications, { command => $1, detail => $2 };
            }
            elsif ($line =~ /\Averified:\s*(.+?)\s*\z/) {
                push @$verifications, { command => $1, detail => '' };
            }
            elsif ($line =~ /\A(created|written|edited|moved|deleted):\s*(.+)\z/) {
                my $verb  = $1;
                my $paths = $2;
                $paths =~ s/\s*\(\+\d+ more\)\s*\z//;
                for my $path (split /,\s*/, $paths) {
                    push @$work_completed, { verb => $verb, path => $path }
                        if length $path;
                }
            }
        }
    }

    # --- Next action ---
    my $na = _extract_indented_field($summary_text, 'Next action');
    if (defined $na && length $na) {
        $buckets->{next_action} = $na;
    }

    return 1;
}

=head2 _extract_section_block

Return the body of a labelled section: the lines between a C<Label:>
header and the next C<Label:> header (or end of text).

A section header is an unindented line whose whole content is
C<Cap words colon>. Indented lines cannot match, which is what keeps a
verbatim item's continuation lines (including ones that look like
C<Error: ...>) inside the block they belong to.

=cut

sub _extract_section_block {
    my ($text, $header_re) = @_;
    return undef unless defined $text && length $text && defined $header_re;
    return undef unless $text =~ /(?:^|\n)(?:$header_re):[ \t]*\n(.*?)(?=\n[A-Z][\w ]*:|\z)/s;
    return $1;
}

=head2 _parse_indented_bullets

Split a section block into items using the indentation protocol written by
L</_render_bullet>: C<- > starts an item, two leading spaces continue the
current one, and a blank line inside an item is preserved as a paragraph
break. Trailing whitespace is stripped from each item.

Returns a list of item strings, in chronological order.

=cut

sub _parse_indented_bullets {
    my ($block) = @_;
    return () unless defined $block;

    my @items;
    my $current;
    for my $line (split /\n/, $block) {
        if ($line =~ /^- (.*)$/) {
            push @items, $current if defined $current;
            $current = $1;
        } elsif ($line =~ /^  (.*)$/) {
            $current = '' unless defined $current;
            $current .= "\n" . $1;
        } elsif ($line =~ /^\s*$/) {
            $current .= "\n" if defined $current;
        } else {
            # Legacy format: an unindented line is its own item.
            push @items, $current if defined $current;
            $current = $line;
        }
    }
    push @items, $current if defined $current;

    for my $item (@items) {
        $item =~ s/\s+\z//;
    }
    return grep { length } @items;
}

=head2 _extract_indented_field

Read a single labelled value written as C<Label: value>, absorbing
two-space indented continuation lines. Returns undef when the label is
absent.

Used for C<Current task:> and C<Next action:>, which are fields rather
than bullet lists. Reading them line-by-line with a C<(.+)> capture (the
previous approach) silently dropped everything after the first newline.

=cut

sub _extract_indented_field {
    my ($text, $label) = @_;
    return undef unless defined $text && length $text && defined $label;

    my $quoted = quotemeta($label);
    return undef unless $text =~ /^$quoted:[ \t]*(.*)$/m;

    my $value = $1;
    my $end   = $+[0];
    return $value unless defined $end;

    my @rest = split /\n/, substr($text, $end), -1;
    # Drop the first (empty) fragment produced by splitting at the newline.
    shift @rest if @rest && $rest[0] eq '';

    # Continue while the line is blank or indented. A blank line inside a
    # value is a paragraph break, not the end of the field - stopping at
    # the first blank line truncated multi-paragraph tasks.
    for my $line (@rest) {
        last if $line =~ /\S/ && $line !~ /^  /;
        $value .= "\n" . ($line =~ /^  (.*)$/ ? $1 : '');
    }
    $value =~ s/\s+\z//;
    return $value;
}

=head2 compress_for_context_recovery

Unified entry point for all context compression paths (proactive trim,
session trim, recovery, projection). Extracts the most recent
C<< <thread_summary> >> block from the message array — if present —
and passes it as C<previous_summary> to L</compress_messages>, enabling
cross-cycle carryover.

The caller should pass the messages that are being compressed (the
"dropped" set). If those messages include a prior thread_summary
system message, its content is harvested for carryover and the message
itself is filtered out before compression so it is not double-counted.

Arguments:
- C<$messages> : ArrayRef of message hashes to compress
- C<%opts>      : Optional parameters
  * C<original_task>   : Most recent user message text (for current task context)
  * C<previous_summary>: Pre-extracted summary text. When provided,
    overrides the internal scan. Callers use this when the summary
    lives in the *kept* (non-dropped) set.
  * C<context_window>  : Model context window in tokens (for context-aware
    scaling of limits and summary cap). Defaults to DEFAULT_CONTEXT_WINDOW.
  * C<max_chars>       : Explicit character cap for the summary. When
    provided, overrides the context-window-derived cap.

Returns: Hashref as from L</compress_messages>

    my $result = $yarn->compress_for_context_recovery(\@dropped,
        original_task => $task, context_window => 128000);

=cut

sub compress_for_context_recovery {
    my ($self, $messages, %opts) = @_;

    return unless $messages && ref($messages) eq 'ARRAY' && @$messages;

    # Extract previous_summary — prefer an explicit opt, otherwise
    # scan the message array for system messages containing a
    # <thread_summary> block.
    my $previous_summary = $opts{previous_summary};
    unless (defined $previous_summary && length $previous_summary) {
        $previous_summary = $self->_extract_thread_summary_from_messages($messages);
    }

    # Filter out old thread_summary messages so they are not
    # processed as regular content during compression (system messages
    # are skipped by compress_messages' role loop anyway, but filtering
    # avoids inflating the compressed_count / token estimate). Also
    # filters user messages that carry a thread_summary for local
    # inference providers.
    my @compress_msgs = grep {
        my $m = $_;
        !(ref($m) eq 'HASH'
          && ($m->{content} // '') =~ /<thread_summary>/);
    } @$messages;

    return $self->compress_messages(\@compress_msgs,
        previous_summary => $previous_summary,
        original_task    => $opts{original_task} || '',
        context_window   => $opts{context_window},
        max_chars        => $opts{max_chars},
        active_todos     => $opts{active_todos},
        unresolved       => $opts{unresolved},
        ltm_entries      => $opts{ltm_entries},
    );
}

=head2 _extract_thread_summary_from_messages (Internal)

Scan a message array (newest-last) in reverse for system messages
whose content contains a C<< <thread_summary> >> block. Returns the
content of the most recent such block (including the tags), or an
empty string when none is found.

This is the carryover mechanism that lets C<compress_for_context_recovery>
find a summary injected by a previous trim cycle — even when the
summary lives in the "dropped" set that was passed in for compression.

=cut

sub _extract_thread_summary_from_messages {
    my ($self, $messages) = @_;

    return '' unless $messages && ref($messages) eq 'ARRAY';

    for my $msg (reverse @$messages) {
        next unless ref($msg) eq 'HASH';
        # Scan ALL message roles, not just system: local-inference
        # providers fold thread_summary into the user message.
        my $content = _extract_content_text($msg->{content});
        if ($content =~ /<thread_summary>.*?<\/thread_summary>/s) {
            return $content;
        }
    }
    return '';
}

1;

__END__

=head1 DESIGN NOTES

**Context Recovery via Compression:**

C<compress_for_context_recovery()> is the unified entry point used by all
compression paths:
1. B<MessageValidator> (proactive): C<_role_based_tail_walk> compresses
   dropped messages before an API call when the projected payload exceeds
   the token budget.
2. B<State> (session trim): removed — storage-level trimming was
   eliminated; the projection compresses dropped turns into
   compressed_tail instead of mutating session history.
3. B<WorkflowOrchestrator> (reactive): C<_compress_dropped_for_recovery>
   compresses dropped messages after a token-limit error from the provider.

All paths produce a single C<< <thread_summary> >> message (the
compression format marker) that preserves:
- User requests, verbatim and bounded by count (the first/original
  request is marked C<<- [original] >> and is always kept)
- Work completed (per-path outcomes and verification verdicts carried
  forward from earlier cycles, plus this batch's confirmed calls)
- Key decisions (collaboration exchanges; capped at 8 for 128K+)
- Files worked on (path-only, deduplicated; capped at 50 for 128K+)
- Commits (deduped, most recent kept; capped at 30 for 128K+)
- Discussion (collaboration Q/A pairs from interact calls, verbatim and
  uncapped; limited to 10 exchanges for 128K+)

Verbatim content (user messages and interact Q/A) is never sliced to a
character count. An item is rendered whole or dropped whole, and every
drop is counted in an omission marker. See L</_render_sections>.

The current task line ("Current task:") reflects the most recent
direction. A new instruction replaces it, including a short one
("rename the helper"). Exact acknowledgements and short continuation
phrases ("yes", "go ahead", "continue doing the thing please") leave
the carried task in place.

=head2 Context-Aware Budgeting

The summary size and extraction limits scale with the model's context
window (passed as C<context_window> tokens). This replaces the previous
hardcoded cap (C<UC_CAP = 4000>) and fixed limits.

Summary cap (C<_compute_summary_cap>): ~2.5% of the context window in
tokens, converted to characters via the TokenEstimator ratio. Bounded
by C<$MIN_SUMMARY_CAP> (4,000) and C<$MAX_SUMMARY_CAP> (60,000).

    32K ctx  -> ~2,400 chars
    64K ctx  -> ~6,400 chars
    128K ctx -> ~12,800 chars
    256K ctx -> ~25,600 chars
    1M ctx   -> ~60,000 chars (capped)

Extraction limits (C<_compute_limits>): 128K is the baseline
(8 decisions, 10 discussion pairs, 50 files, 30 commits). Scales DOWN
for contexts below 128K
(local models, 64K and smaller) and UP for 256K+ contexts.

User requests are bounded by count (12 at 128K, scaling with the
context window) as well as by the summary budget. An uncapped list
grew without bound across cycles and saturated the summary, evicting
every other section; the count cap keeps the anchor and the most
recent requests, collapses exact duplicates, and records the drop in
the section's omission marker.

Callers that know the model's context window should pass it:
C<ContextBuilder> (via C<build_projection>), C<MessageValidator>
(via C<$caps>), and C<WorkflowOrchestrator> (via C<api_manager>).
When C<context_window> is not provided, the default is
C<DEFAULT_CONTEXT_WINDOW> (128K). An explicit C<max_chars> option
overrides the computed cap.

=head2 Large-Context Scaling

The design target is 128K contexts with a summary budget of ~12K-16K
chars. For 256K+ contexts, limits scale proportionally so the
historical projection grows richer without requiring code changes.
For 1M-context models (MiniMax-M3, Z.A.I. GLM-5), the summary cap
reaches its 60K ceiling while extraction limits scale 4x.

For contexts below 128K (local inference at 64K/32K), limits scale
down proportionally with floors that ensure usable recall even on
small windows.

=head2 Cross-Cycle Carryover and Lossless Durable History

C<compress_for_context_recovery()> extracts the most recent
C<< <thread_summary> >> block from the message array (via
C<_extract_thread_summary_from_messages>) and feeds it as
C<previous_summary> to C<compress_messages>, so accumulated summaries
survive successive trim cycles instead of being reset each time.
C<compress_messages> is designed to be called repeatedly as the
session progresses and the proactive/reactive trims drop older turns
into the compressed_tail. Each call receives the C<previous_summary>
from the prior cycle (extracted from the C<< <thread_summary> >> block
in the message array via C<_extract_thread_summary_from_messages>),
so accumulated summaries survive successive trim cycles instead of
being reset each time. C<_parse_previous_summary> parses ALL sections
(user requests, work completed, verification runs, decisions, files,
commits, discussion) — not just user requests — so no historical
information is silently dropped between cycles. Work completed is the
section that most needs this: its tool calls have already been dropped,
so the previous summary is the only place the record can come from.

C<YaRN> is the durable, lossless record. C<State::add_message> stores
every message in both C<$self->{history}> (active window) and
C<$self->{yarn}> (durable thread). C<get_thread> returns the full
history; C<add_to_thread> appends without ever removing. The
C<< <thread_summary> >> is a lossy projection — a disposable view
over the durable truth — and is never written back to the thread.
C<recover_substantive_task> walks the durable thread to find the
original task when active history has been trimmed past it.

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

GPL-3.0-only

=cut

1;
