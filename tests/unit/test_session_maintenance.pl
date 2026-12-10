#!/usr/bin/env perl

# Session maintenance: expired sessions are reclaimed whole, live ones are not.
#
# Problem: the prune settings existed and nothing read them. The prune code
# that did exist unlinked the session JSON and its lock and left the session
# directory behind, so todos, spilled tool results, and session memory stayed
# on disk permanently. Two sessions could also not be told apart from
# expired ones: a session another process had open was deleted on timestamp
# alone.
#
# This pins the contract: a session is removed with its directory, the current
# session and any session a live process holds are protected, a directory
# whose session file is gone is reclaimed, and the automatic pass runs at most
# once per interval.

use strict;
use warnings;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path remove_tree);
use File::Spec;
use Cwd qw(getcwd);
use Test::More;

my $root    = tempdir(CLEANUP => 1);
my $project = File::Spec->catdir($root, 'project');
make_path(File::Spec->catdir($project, '.clio'));
my $config_dir = File::Spec->catdir($root, 'config');

my $orig_cwd = getcwd();
END { chdir $orig_cwd if defined $orig_cwd && -d $orig_cwd }
chdir $project or die "chdir $project: $!";

$ENV{CLIO_CONFIG_DIR} = $config_dir;
delete $ENV{CLIO_HOME};
{
    no warnings 'once';
    $CLIO::Util::PathResolver::BASE_DIR              = undef;
    $CLIO::Util::PathResolver::CONFIG_DIR            = undef;
    $CLIO::Util::PathResolver::PROJECT_DATA_DIR      = undef;
    $CLIO::Util::PathResolver::PROJECT_UUID          = undef;
    $CLIO::Util::PathResolver::PROJECT_RESOLVED_ROOT = undef;
    $CLIO::Util::PathResolver::PROJECT_RESOLVED_CWD  = undef;
}
require CLIO::Util::PathResolver;
CLIO::Util::PathResolver::init();

require CLIO::Session::Maintenance;
require CLIO::Session::Lock;

my $sessions_dir = CLIO::Util::PathResolver::get_sessions_dir();

# Config stand-in. Maintenance only asks for the keys it needs.
my $config = bless {
    session_auto_prune        => 1,
    session_prune_days        => 30,
    session_maintenance_hours => 24,
    session_vault_days        => 7,
}, 'TestConfig';

sub TestConfig::get { my ($self, $key) = @_; return $self->{$key} }

sub make_session {
    my ($id, $age_days, %opts) = @_;

    my $json = File::Spec->catfile($sessions_dir, "$id.json");
    open my $fh, '>', $json or die "write $json: $!";
    print $fh '{"history":[]}';
    close $fh;

    my $dir = File::Spec->catdir($sessions_dir, $id);
    make_path(File::Spec->catdir($dir, 'tool_results'));
    make_path(File::Spec->catdir($dir, 'memory'));

    for my $rel (['todos.json', '[]'], ['tool_results/big.txt', 'x' x 4096],
                 ['memory/note.json', '{"content":"kept"}']) {
        my $path = File::Spec->catfile($dir, split m{/}, $rel->[0]);
        open my $f, '>', $path or die "write $path: $!";
        print $f $rel->[1];
        close $f;
    }

    my $when = time() - int($age_days * 86400);
    utime $when, $when, $json;
    utime $when, $when, $dir;

    return $dir;
}

sub exists_session {
    my ($id) = @_;
    return -f File::Spec->catfile($sessions_dir, "$id.json")
        || -d File::Spec->catdir($sessions_dir, $id);
}

# ---------------------------------------------------------------- setup ----

my $old_dir    = make_session('expired-old', 40);
my $fresh_dir  = make_session('recent-new', 2);
my $current_dir = make_session('current-mine', 40);
my $locked_dir = make_session('held-open', 40);

# An orphan: a directory with no session file, which is exactly what the
# previous prune left behind.
my $orphan_dir = File::Spec->catdir($sessions_dir, 'orphan-dir');
make_path(File::Spec->catdir($orphan_dir, 'memory'));
my $orphan_when = time() - 40 * 86400;
utime $orphan_when, $orphan_when, $orphan_dir;

# Declared before the dry run below, which checks that it survives.
our ($main_test_vault, $main_test_turn);

# A stale lock with no session file.
my $stale_lock = File::Spec->catfile($sessions_dir, 'ghost-session.lock');
open my $lf, '>', $stale_lock or die "write lock: $!";
print $lf '{"pid":999999,"session_id":"ghost-session"}';
close $lf;
my $stale_when = time() - 40 * 86400;
utime $stale_when, $stale_when, $stale_lock;

# A live lock held by another process. flock is per open file description, so
# a real second process is the only honest way to test this.
my $child_pid;
{
    # pipe(READER, WRITER)
    pipe(my $read_end, my $write_end) or die "pipe: $!";
    $child_pid = fork();
    die "fork: $!" unless defined $child_pid;

    if ($child_pid == 0) {
        close $read_end;
        my $lock = CLIO::Session::Lock->acquire('held-open');
        print {$write_end} $lock ? "locked\n" : "failed\n";
        close $write_end;
        # Hold the lock until the parent is done.
        sleep 30;
        exit 0;
    }

    close $write_end;
    my $line = <$read_end>;
    close $read_end;
    die "child failed to take the lock" unless defined $line && $line =~ /locked/;
}

# ---------------------------------------------------------------- dry run ----

note 'a dry run reports without deleting';

# An old vault turn sits beside the sessions directory. A preview must not
# remove it: FileVault has no dry-run mode, so the pass leaves the vault alone.
{
    require CLIO::Session::FileVault;
    # The vault the pass sweeps for this project, so the assertion is about
    # the code path and not just about a directory nobody looks at.
    my $vault_dir = CLIO::Util::PathResolver::get_project_vault_dir();
    my $vault = CLIO::Session::FileVault->new(vault_dir => $vault_dir, work_tree => $project);
    my $turn = $vault->start_turn('old work');
    my $manifest = File::Spec->catfile($vault_dir, $turn, 'manifest.json');
    my $content = do { open my $fh, '<', $manifest or die; local $/; <$fh> };
    my $when = time() - 60 * 86400;
    $content =~ s/"timestamp"\s*:\s*\d+/"timestamp": $when/;
    open my $out, '>', $manifest or die "rewrite manifest: $!";
    print $out $content;
    close $out;
    $main_test_vault = $vault;
    $main_test_turn  = $turn;
}

my $dry = CLIO::Session::Maintenance::run(
    config             => $config,
    current_session_id => 'current-mine',
    sessions_dirs      => [$sessions_dir],
    dry_run            => 1,
);

is(scalar @{ $dry->{pruned} }, 1, 'dry run finds one expired session');
is($dry->{pruned}[0]{session_id}, 'expired-old', 'and names it');
ok(-f File::Spec->catfile($sessions_dir, 'expired-old.json'), 'dry run deletes nothing');
ok(-d $old_dir, 'dry run keeps the session directory');
ok($main_test_vault->has_turn($main_test_turn),
    'dry run leaves the undo vault alone');

# ------------------------------------------------------------- real pass ----

note 'an expired session is removed with its directory';

my $report = CLIO::Session::Maintenance::run(
    config             => $config,
    current_session_id => 'current-mine',
    sessions_dirs      => [$sessions_dir],
);

is($report->{pruned_count}, 1, 'one session pruned');
ok(!-f File::Spec->catfile($sessions_dir, 'expired-old.json'), 'session file removed');
ok(!-d $old_dir, 'session directory removed, not left behind');
ok(!-e File::Spec->catfile($old_dir, 'memory', 'note.json'), 'session memory removed');
ok($report->{reclaimed_bytes} > 0, 'reclaimed bytes are reported');

note 'undo snapshots past the retention window are reclaimed too';

is($report->{vault_turns_removed}, 1, 'the old vault turn was removed');
ok(!$main_test_vault->has_turn($main_test_turn), 'and it is gone from the vault');

note 'nothing that is not expired is touched';

ok(exists_session('recent-new'), 'a recent session survives');
ok(-d $fresh_dir, 'including its directory');
ok(exists_session('current-mine'), 'the current session survives even when expired');
ok(-d $current_dir, 'including its directory');

note 'a session another process holds open is protected';

ok(exists_session('held-open'), 'the locked session survives its timestamp');
ok(-d $locked_dir, 'including its directory');
is(scalar @{ $report->{protected_locked} }, 1, 'the report says why');

note 'orphaned directories and stale locks are reclaimed';

ok(!-d $orphan_dir, 'orphan directory removed');
is(scalar @{ $report->{orphan_dirs_removed} }, 1, 'orphan counted');
ok(!-f $stale_lock, 'stale lock removed');
is(scalar @{ $report->{stale_locks_removed} }, 1, 'stale lock counted');

note 'a pass without a current session id deletes nothing';

make_session('another-expired', 40);
my $refused = CLIO::Session::Maintenance::run(
    config        => $config,
    sessions_dirs => [$sessions_dir],
);
ok(!$refused->{ran}, 'the pass declined to run');
ok(exists_session('another-expired'), 'nothing was deleted');
like($refused->{reason} // '', qr/current session/i, 'and says why');

# Clean up the fork before the interval tests.
kill 'KILL', $child_pid if $child_pid;
waitpid($child_pid, 0) if $child_pid;

# -------------------------------------------------------------- interval ----

note 'the automatic pass runs at most once per interval';

# A separate config dir keeps the stamp away from the one above.
my $interval_cfg = File::Spec->catdir($root, 'interval-config');
make_path($interval_cfg);
$ENV{CLIO_CONFIG_DIR} = $interval_cfg;
{
    no warnings 'once';
    $CLIO::Util::PathResolver::CONFIG_DIR            = undef;
    $CLIO::Util::PathResolver::PROJECT_DATA_DIR      = undef;
    $CLIO::Util::PathResolver::PROJECT_UUID          = undef;
    $CLIO::Util::PathResolver::PROJECT_RESOLVED_ROOT = undef;
    $CLIO::Util::PathResolver::PROJECT_RESOLVED_CWD  = undef;
}
CLIO::Util::PathResolver::init();

my $first = CLIO::Session::Maintenance::run_if_due(
    config             => $config,
    current_session_id => 'current-mine',
);
ok($first->{ran}, 'the first call runs');

my $second = CLIO::Session::Maintenance::run_if_due(
    config             => $config,
    current_session_id => 'current-mine',
);
ok(!$second->{ran}, 'the second call is skipped');
is($second->{reason}, 'not due', 'because the interval has not elapsed');

my $stamp = File::Spec->catfile($interval_cfg, 'session_maintenance.json');
ok(-f $stamp, 'a stamp records the run');
is(((stat($stamp))[2] & 0777), 0600, 'the stamp is not world readable');

{
    my $disabled = bless { %$config, session_auto_prune => 0 }, 'TestConfig';
    my $never = CLIO::Session::Maintenance::run_if_due(
        config             => $disabled,
        current_session_id => 'current-mine',
    );
    ok(!$never->{ran}, 'nothing runs while session_auto_prune is off');
    like($never->{reason} // '', qr/session_auto_prune/, 'and the reason names the setting');
}

done_testing();
