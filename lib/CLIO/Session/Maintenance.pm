# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Session::Maintenance;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use File::Spec;
use File::Path qw(remove_tree);
use Fcntl qw(:flock);
use CLIO::Core::Logger qw(log_debug);
use CLIO::Util::AtomicWrite qw(atomic_write);
use CLIO::Util::JSON qw(encode_json decode_json);
use CLIO::Util::PathResolver;
use CLIO::Session::Lock ();

=head1 NAME

CLIO::Session::Maintenance - Reclaim expired session data

=head1 SYNOPSIS

    use CLIO::Session::Maintenance;

    # Startup path: runs at most once per session_maintenance_hours
    my $report = CLIO::Session::Maintenance::run_if_due(
        config             => $config,
        current_session_id => $session_id,
    );

    # Manual path: run now, over one project or every project
    my $dry = CLIO::Session::Maintenance::run(
        config             => $config,
        current_session_id => $session_id,
        sessions_dirs      => [$sessions_dir],
        dry_run            => 1,
    );

=head1 DESCRIPTION

A session is a JSON file plus a directory of the same name holding its
todos, spilled tool results, and session memory. Both halves have to be
removed together: deleting the file alone leaves the directory behind
forever, and deleting the directory alone leaves a session that can be
resumed with half its state missing.

This module is the one place that removes sessions. It answers three
questions before deleting anything:

=over 4

=item * Is it expired? A session is expired when its file is older than
C<session_prune_days>. The current session is never expired.

=item * Is it in use? A session another process holds open is not expired,
whatever its timestamp says. The lock is checked with flock, so a lock file
left behind by a dead process does not protect its session.

=item * Is there anything left to reclaim? A directory whose session file is
gone is an orphan and is removed on the same pass.

=back

Nothing here runs unless C<session_auto_prune> is on. The default is off.

=head1 FUNCTIONS

=head2 run

Remove expired sessions and orphaned session data.

Arguments (all optional except where noted):

- config: CLIO::Core::Config instance. Supplies C<session_prune_days> when
  C<days> is not given.
- days: Age threshold in days, overriding the configured value. Explicit
  callers (C</session trim N>) name the threshold they mean.
- current_session_id: Session to protect from deletion (required in
  practice; see below).
- sessions_dirs: Arrayref of sessions directories to sweep. Defaults to
  every project's sessions directory under the config directory.
- dry_run: When true, report what would be removed without removing it.
- now: Epoch to measure expiry against. Defaults to C<time()>. Tests pass a
  fixed value.

The current session is protected by id, and every session is protected by
its lock. A call without C<current_session_id> refuses to delete anything:
without it there is no way to tell the running session from an expired one,
and the cost of being wrong is someone's conversation.

Returns: Hashref report:

    {
        ran                 => 1,
        pruned              => [ { session_id, sessions_dir, mtime, bytes } ],
        pruned_count        => 4,
        reclaimed_bytes     => 123456,
        orphan_dirs_removed => [ { path, bytes } ],
        stale_locks_removed => [ path ],
        protected_locked    => [ { session_id, sessions_dir } ],
        skipped_current     => 1,
        errors              => [ "..." ],
    }

=cut

sub run {
    my (%args) = @_;

    my $config = $args{config};

    my $days = $args{days};
    if (!defined $days) {
        croak "config is required when days is not given" unless $config;
        $days = $config->get('session_prune_days');
    }
    $days = 30 unless defined $days && $days =~ /^\d+$/ && $days > 0;

    my $report = {
        ran                 => 1,
        pruned              => [],
        pruned_count        => 0,
        reclaimed_bytes     => 0,
        orphan_dirs_removed => [],
        orphan_bytes        => 0,
        stale_locks_removed => [],
        protected_locked    => [],
        skipped_current     => 0,
        errors              => [],
    };

    my $current_id = $args{current_session_id};
    unless (defined $current_id && length $current_id) {
        # Declining to delete is the safe answer here. See POD.
        $report->{ran} = 0;
        $report->{reason} = 'no current session id; refusing to prune';
        log_debug('Maintenance', "Prune declined: $report->{reason}");
        return $report;
    }

    my $now    = defined $args{now} ? $args{now} : time();
    my $cutoff = $now - ($days * 86400);
    my $dry    = $args{dry_run} ? 1 : 0;

    my @dirs = $args{sessions_dirs}
        ? @{ $args{sessions_dirs} }
        : CLIO::Util::PathResolver::get_all_project_sessions_dirs();

    # A sessions dir may name a project whose data directory is gone. Sweeping
    # a path that no longer exists is not an error worth reporting.
    @dirs = grep { defined $_ && -d $_ } @dirs;

    for my $sessions_dir (@dirs) {
        _sweep_one_dir(
            sessions_dir => $sessions_dir,
            current_id   => $current_id,
            cutoff       => $cutoff,
            dry          => $dry,
            report       => $report,
        );
    }

    # The file-undo vault lives beside the sessions directory and is bounded
    # by turn count and size in FileVault, but nothing removed turns by age.
    # Age is the only limit that reclaims snapshots belonging to sessions that
    # stopped running, which is why the pass happens here.
    # A dry run reports the sessions and orphan directories it would remove
    # and leaves the vault alone: FileVault has no dry-run mode, so the only
    # honest options are "do not touch it" or "delete during a preview".
    my $vault_days = 7;
    if ($config) {
        my $configured = $config->get('session_vault_days');
        $vault_days = $configured if defined $configured && $configured =~ /^\d+$/ && $configured > 0;
    }
    for my $sessions_dir ($dry ? () : @dirs) {
        my $vault_dir = File::Spec->catdir(_parent_dir($sessions_dir), 'vault');
        next unless -d $vault_dir;
        my $removed = eval {
            require CLIO::Session::FileVault;
            my $vault = CLIO::Session::FileVault->new(vault_dir => $vault_dir);
            $vault->cleanup($vault_days);
        };
        if ($@) {
            push @{ $report->{errors} }, "Vault cleanup failed for $vault_dir: $@";
            next;
        }
        $report->{vault_turns_removed} += ($removed || 0);
    }

    log_debug('Maintenance',
        "Prune pass: " . scalar(@{$report->{pruned}}) . " sessions, "
        . scalar(@{$report->{orphan_dirs_removed}}) . " orphan dirs, "
        . "$report->{reclaimed_bytes} bytes, "
        . scalar(@{$report->{protected_locked}}) . " locked"
        . ($dry ? ' (dry run)' : ''));

    return $report;
}

=head2 run_if_due

Run the maintenance pass only when enough time has passed since the last one.

Enumerating every project's sessions costs a directory walk, so it is not
something to do on every launch. A claim stamp in the config directory
records when the pass last ran; the pass is skipped until
C<session_maintenance_hours> have elapsed.

The stamp is written I<before> the sweep, not after. If a pass dies partway
through, recording that it was attempted is the difference between a bug
that costs one interval and a bug that runs on every launch.

Arguments: Same as L</run>, minus C<now>.

Returns: Hashref report, with C<ran> false and a C<reason> when skipped.

=cut

sub run_if_due {
    my (%args) = @_;

    my $config = $args{config};
    croak "config is required" unless $config;

    unless ($config->get('session_auto_prune')) {
        return { ran => 0, reason => 'session_auto_prune is off' };
    }

    my $hours = $config->get('session_maintenance_hours');
    $hours = 24 unless defined $hours && $hours =~ /^\d+$/ && $hours > 0;

    my $stamp_file = _stamp_file();
    my $now        = time();

    my $last = _read_stamp($stamp_file);
    if ($last && ($now - $last) < ($hours * 3600)) {
        return { ran => 0, reason => 'not due', last_run => $last };
    }

    _write_stamp($stamp_file, $now);

    my %run_args = map { $_ => $args{$_} } grep { exists $args{$_} } qw(current_session_id sessions_dirs dry_run);
    $run_args{config} = $config;

    my $report = eval { run(%run_args) };
    if ($@) {
        log_debug('Maintenance', "Prune pass failed: $@");
        return { ran => 0, reason => 'error', error => $@ };
    }

    return $report;
}

=head2 format_report

Render a report as one plain sentence for the user.

Returns: String, or the empty string when the pass reclaimed nothing.

=cut

sub format_report {
    my ($report) = @_;
    return '' unless ref($report) eq 'HASH' && $report->{ran};

    my @parts;
    if ($report->{pruned_count}) {
        push @parts, $report->{pruned_count} . ' expired session'
            . ($report->{pruned_count} == 1 ? '' : 's');
    }
    my $orphans = scalar @{ $report->{orphan_dirs_removed} || [] };
    push @parts, $orphans . ' orphaned session director' . ($orphans == 1 ? 'y' : 'ies') if $orphans;

    my $vaults = $report->{vault_turns_removed} || 0;
    push @parts, $vaults . ' undo snapshot' . ($vaults == 1 ? '' : 's') if $vaults;

    return '' unless @parts;

    my $bytes = ($report->{reclaimed_bytes} || 0) + ($report->{orphan_bytes} || 0);
    return join(' and ', @parts) . ' removed (' . _format_bytes($bytes) . ' reclaimed)';
}

# ------------------------------------------------------------- internals ----

sub _stamp_file {
    my $config_dir = CLIO::Util::PathResolver::get_config_dir();
    return undef unless defined $config_dir && length $config_dir;
    return File::Spec->catfile($config_dir, 'session_maintenance.json');
}

sub _parent_dir {
    my ($path) = @_;
    # dirname handles a trailing separator; splitdir does not, and a caller
    # passing one would silently point at the sessions directory itself.
    require File::Basename;
    return File::Basename::dirname($path);
}

sub _read_stamp {
    my ($file) = @_;
    return undef unless defined $file && -f $file;

    open my $fh, '<:encoding(UTF-8)', $file or return undef;
    my $content = do { local $/; <$fh> };
    close $fh;

    my $data = eval { decode_json($content) };
    return undef unless ref($data) eq 'HASH';

    # last_run is written when a pass starts; started_at is the same value
    # under the name that says what it means if the pass never finished.
    return $data->{last_run} || $data->{started_at};
}

sub _write_stamp {
    my ($file, $when) = @_;
    return unless defined $file && defined $when;

    eval {
        atomic_write(
            $file,
            encode_json({ last_run => $when, pid => $$ }),
            encoding => 'UTF-8',
            mode     => 0600,
        );
    };
    log_debug('Maintenance', "Could not write maintenance stamp: $@") if $@;
}

sub _sweep_one_dir {
    my (%args) = @_;

    my $sessions_dir = $args{sessions_dir};
    my $current_id   = $args{current_id};
    my $cutoff       = $args{cutoff};
    my $dry          = $args{dry};
    my $report       = $args{report};

    opendir my $dh, $sessions_dir or do {
        push @{ $report->{errors} }, "Cannot read $sessions_dir: $!";
        return;
    };
    my @entries = grep { !/^\.\.?$/ } readdir($dh);
    closedir $dh;

    my %json = map { (/^(.+)\.json$/)[0] => 1 } grep { /\.json$/ } @entries;

    # --- Expired sessions: remove the file and its directory together -------
    for my $id (sort keys %json) {
        my $json_path = File::Spec->catfile($sessions_dir, "$id.json");

        my @stat = stat($json_path);
        unless (@stat) {
            push @{ $report->{errors} }, "Cannot stat $json_path: $!";
            next;
        }
        my $mtime = $stat[9] || 0;

        if ($id eq $current_id) {
            $report->{skipped_current}++;
            next;
        }

        next if $mtime >= $cutoff;

        if (CLIO::Session::Lock->is_locked_in($sessions_dir, $id)) {
            push @{ $report->{protected_locked} }, {
                session_id   => $id,
                sessions_dir => $sessions_dir,
            };
            next;
        }

        my $session_dir = File::Spec->catdir($sessions_dir, $id);
        my $dir_bytes   = -d $session_dir ? _dir_size($session_dir) : 0;
        my $bytes       = ($stat[7] || 0) + $dir_bytes;

        unless ($dry) {
            my ($removed, $reason) = _remove_session($sessions_dir, $id, $session_dir);
            if (!$removed && ($reason // '') eq 'locked') {
                # Another process opened it between the check and the
                # delete. That is a live session, not an expired one.
                push @{ $report->{protected_locked} }, {
                    session_id   => $id,
                    sessions_dir => $sessions_dir,
                };
                next;
            }
            unless ($removed) {
                push @{ $report->{errors} }, "Failed to remove session $id in $sessions_dir"
                    . ($reason && $reason ne 'locked' ? " ($reason)" : '');
                next;
            }
        }

        push @{ $report->{pruned} }, {
            session_id   => $id,
            sessions_dir => $sessions_dir,
            mtime        => $mtime,
            bytes        => $bytes,
        };
        $report->{pruned_count}++;
        $report->{reclaimed_bytes} += $bytes;
    }

    # --- Orphans: a directory or lock whose session file is gone -----------
    # This is what the previous prune left behind: it unlinked the JSON and
    # the lock and walked away from the directory, which holds the todos,
    # spilled tool results, and session memory.
    for my $entry (sort @entries) {
        next if $json{$entry};
        my $path = File::Spec->catdir($sessions_dir, $entry);
        next unless -d $path;
        next if $entry eq $current_id;

        my @stat = stat($path);
        next unless @stat;
        next if ($stat[9] || 0) >= $cutoff;

        # A directory can be created before the session file is first
        # written. A lock means a process is in the middle of doing exactly
        # that, so leave it alone.
        if (CLIO::Session::Lock->is_locked_in($sessions_dir, $entry)) {
            push @{ $report->{protected_locked} }, {
                session_id   => $entry,
                sessions_dir => $sessions_dir,
            };
            next;
        }

        my $bytes = _dir_size($path);
        unless ($dry) {
            # Take the lock before deleting. The check above is a snapshot;
            # between it and remove_tree a process can start using the
            # directory.
            my $lock = CLIO::Session::Lock->acquire(
                $entry, sessions_dir => $sessions_dir, timeout => 0);
            unless ($lock) {
                push @{ $report->{protected_locked} }, {
                    session_id   => $entry,
                    sessions_dir => $sessions_dir,
                };
                next;
            }
            remove_tree($path, { error => \my $err });
            if ($err && @$err) {
                $lock->release();
                push @{ $report->{errors} }, "Failed to remove orphan $path";
                next;
            }
            $lock->release();
        }

        push @{ $report->{orphan_dirs_removed} }, { path => $path, bytes => $bytes };
        $report->{orphan_bytes} += $bytes;
    }

    # --- Stale locks: no session file, no process holding them -------------
    for my $entry (sort @entries) {
        next unless $entry =~ /^(.+)\.lock$/;
        my $id = $1;
        next if $json{$id};
        next if $id eq $current_id;

        my $path = File::Spec->catfile($sessions_dir, $entry);
        next unless -f $path;
        next if CLIO::Session::Lock->is_locked_in($sessions_dir, $id);

        unless ($dry) {
            # Acquire and release rather than unlink directly: a process
            # may be in the middle of taking this lock, and unlinking the
            # file under it would let a third process take a second lock
            # on the same session. release() unlinks while we hold it.
            my $lock = CLIO::Session::Lock->acquire(
                $id, sessions_dir => $sessions_dir, timeout => 0);
            unless ($lock) {
                next;
            }
            $lock->release();
        }
        push @{ $report->{stale_locks_removed} }, $path;
    }
}

sub _remove_session {
    my ($sessions_dir, $id, $session_dir) = @_;

    my $json_path = File::Spec->catfile($sessions_dir, "$id.json");

    # Hold the lock for the whole removal. A session can be resumed
    # between the caller's check and this point; deleting the file under
    # a live process loses its conversation.
    my $lock = CLIO::Session::Lock->acquire(
        $id, sessions_dir => $sessions_dir, timeout => 0);
    return (0, 'locked') unless $lock;

    my $ok = 1;
    my $error = '';
    unless (unlink $json_path) {
        log_debug('Maintenance', "Failed to unlink $json_path: $!");
        $ok = 0;
        $error = "$!";
    }

    if (-d $session_dir) {
        remove_tree($session_dir, { error => \my $err });
        if ($err && @$err) {
            log_debug('Maintenance', "Failed to remove $session_dir");
            $ok = 0;
            $error = 'could not remove session directory';
        }
    }

    # release() unlinks the lock file while we still hold it.
    $lock->release();

    return ($ok, $error);
}

sub _dir_size {
    my ($dir) = @_;
    return 0 unless -d $dir;

    my $total = 0;
    opendir my $dh, $dir or return 0;
    my @entries = grep { !/^\.\.?$/ } readdir($dh);
    closedir $dh;

    for my $entry (@entries) {
        my $path = File::Spec->catfile($dir, $entry);
        if (-d $path && !-l $path) {
            $total += _dir_size($path);
        } else {
            my @stat = stat($path);
            $total += $stat[7] || 0 if @stat;
        }
    }
    return $total;
}

sub _format_bytes {
    my ($bytes) = @_;
    return '0 B' unless $bytes;
    return sprintf('%d B', $bytes) if $bytes < 1024;
    return sprintf('%.1f KB', $bytes / 1024) if $bytes < 1048576;
    return sprintf('%.1f MB', $bytes / 1048576) if $bytes < 1073741824;
    return sprintf('%.2f GB', $bytes / 1073741824);
}

1;

__END__

=head1 LIMITS

Sessions are stored per project, so the startup pass walks every project
under the config directory. That walk is why C<run_if_due> gates the pass on
C<session_maintenance_hours>.

The vault directory is not touched here: it is bounded by turn count and
size inside C<CLIO::Session::FileVault>, not by session age.
