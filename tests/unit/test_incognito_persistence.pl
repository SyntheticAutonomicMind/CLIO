#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

use strict;
use warnings;
use utf8;
use lib './lib';
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use FindBin;

use CLIO::Util::PathResolver;
use CLIO::Session::Manager;
use CLIO::Logging::ProcessStats;
use CLIO::Logging::ToolLogger;

# docs/MEMORY.md promises that --incognito gives "No session saving" and "No
# memory writes". Those were never true: the skip flags only suppressed prompt
# injection, while Session::State, ProcessStats, and ToolLogger all wrote to
# disk regardless. These tests pin the writers down.

my $tmp = tempdir(CLEANUP => 1);
CLIO::Util::PathResolver::init(base_dir => $tmp);

# A project directory with an LTM file, so consolidation has something to dirty.
my $proj = File::Spec->catdir($tmp, 'proj');
mkdir $proj;
mkdir File::Spec->catdir($proj, '.clio');

# ── Session file persistence ────────────────────────────────────────────────

sub session_file_for {
    my (%args) = @_;
    my $s = CLIO::Session::Manager->create(%args, working_directory => $proj);
    $s->{state}->add_message('user', 'a conversation worth forgetting');
    $s->save();
    return $s->{state}{file};
}

my $saved = session_file_for(persist => 1, persist_ltm => 1);
ok(-e $saved, 'persist=1 writes the session file');

my $unsaved = session_file_for(persist => 0, persist_ltm => 1);
ok(!-e $unsaved, 'persist=0 writes no session file');

# A default-constructed session must still save; the guard cannot accidentally
# treat a missing key as false.
my $default = session_file_for();
ok(-e $default, 'a session with no persist argument still saves');

# ── LTM persistence is its own axis ─────────────────────────────────────────

# --no-session-save must leave memory writes alone, and --incognito must stop
# them. Both are driven through persist_ltm, so exercise it directly. The LTM
# file lives under the config project dir, not the checkout, so resolve the
# target instead of assuming a path.
sub ltm_target {
    my ($dir) = @_;
    require CLIO::Util::PathResolver;
    return CLIO::Util::PathResolver::find_ltm_path($dir);
}

{
    my $target = ltm_target($proj);
    unlink $target if -e $target;
    my $s = CLIO::Session::Manager->create(
        persist => 1, persist_ltm => 1, working_directory => $proj);
    $s->{ltm}->add_discovery('a fact that should outlive nothing', 0.9);
    $s->save();
    ok(-e $target, 'persist_ltm=1 writes the LTM file');
}

my $proj2 = File::Spec->catdir($tmp, 'proj2');
mkdir $proj2;
mkdir File::Spec->catdir($proj2, '.clio');
{
    my $target = ltm_target($proj2);
    unlink $target if -e $target;
    my $s = CLIO::Session::Manager->create(
        persist => 1, persist_ltm => 0, working_directory => $proj2);
    $s->{ltm}->add_discovery('a fact that should not outlive the session', 0.9);
    $s->save();
    ok(!-e $target, 'persist_ltm=0 writes no LTM file');
    ok(-e $s->{state}{file},
        'persist_ltm=0 still saves the session file (axes are independent)');
}

# The memory tools write the LTM file directly through LongTerm, not through
# Session::State, so the policy has to live on the LTM object. This is the case
# a State-level guard would have missed.
{
    my $proj3 = File::Spec->catdir($tmp, 'proj3');
    mkdir $proj3;
    mkdir File::Spec->catdir($proj3, '.clio');
    my $target = ltm_target($proj3);
    unlink $target if -e $target;

    require CLIO::Tools::MemoryOperations;
    my $tool = CLIO::Tools::MemoryOperations->new(debug => 0);

    for my $persist (1, 0) {
        my $ltm = CLIO::Memory::LongTerm->load($target, persist => $persist);
        my $r = $tool->execute(
            { operation => 'add_discovery', fact => 'written by the memory tool' },
            { ltm => $ltm },
        );
        my $exists = -e $target;
        ok($r->{success}, "memory tool add_discovery succeeds with persist=$persist");
        is($exists ? 1 : 0, $persist,
            "memory tool " . ($persist ? 'writes' : 'does not write') . " LTM when persist=$persist");
        unlink $target if -e $target;
    }
}

# ── ProcessStats ────────────────────────────────────────────────────────────

my $ps_dir_on  = File::Spec->catdir($tmp, 'ps_on');
my $ps_dir_off = File::Spec->catdir($tmp, 'ps_off');

my $ps_on = CLIO::Logging::ProcessStats->new(
    session_id => 'on', log_dir => $ps_dir_on, persist => 1);
$ps_on->capture('session_start');
ok(-d $ps_dir_on, 'persist=1 creates the stats log directory');
ok((grep { -f } glob(File::Spec->catfile($ps_dir_on, '*'))),
    'persist=1 writes a stats log file');

my $ps_off = CLIO::Logging::ProcessStats->new(
    session_id => 'off', log_dir => $ps_dir_off, persist => 0);
$ps_off->capture('session_start');
ok(!-d $ps_dir_off, 'persist=0 creates no stats log directory');

# The /stats command reads the in-memory summary, so turning logging off must
# not turn the command off.
my $summary = $ps_off->summary();
ok($summary, 'persist=0 still returns a stats summary');
is($summary->{captures}, 1, 'and it counts the suppressed captures');
ok(defined $summary->{current_rss_mb}, 'and it reports RSS');

# ── ToolLogger ──────────────────────────────────────────────────────────────

my $tl_dir_on  = File::Spec->catdir($tmp, 'tl_on');
my $tl_dir_off = File::Spec->catdir($tmp, 'tl_off');

my $tl_on = CLIO::Logging::ToolLogger->new(
    session_id => 'on', log_dir => $tl_dir_on, persist => 1);
$tl_on->log({ tool_name => 'terminal_operations', operation => 'exec',
              parameters => { command => 'ls' } });
ok(-d $tl_dir_on, 'persist=1 creates the tool log directory');
my @on_files = grep { -f } glob(File::Spec->catfile($tl_dir_on, '*'));
is(scalar @on_files, 1, 'persist=1 writes a tool log file');
if (@on_files) {
    open my $fh, '<', $on_files[0] or die $!;
    local $/; my $body = <$fh>; close $fh;
    like($body, qr/terminal_operations/, 'and the entry is real');
}

my $tl_off = CLIO::Logging::ToolLogger->new(
    session_id => 'off', log_dir => $tl_dir_off, persist => 0);
is($tl_off->log({ tool_name => 'terminal_operations', operation => 'exec',
                  parameters => { command => 'ls' } }),
   1, 'persist=0 log() reports success without writing');
ok(!-d $tl_dir_off, 'persist=0 creates no tool log directory');

# ── The CLI flags reach the writers ─────────────────────────────────────────

my $clio = File::Spec->catfile($FindBin::Bin, '..', '..', 'clio');
plan skip_all => "clio executable not found at $clio" unless -f $clio;

sub run_clio {
    my (@flags) = @_;
    my $home = tempdir(CLEANUP => 1);
    my $cfg  = tempdir(CLEANUP => 1);
    my $work = tempdir(CLEANUP => 1);
    my $rc = system("HOME=$home $clio --config $cfg @flags "
        . "--dir $work --input 'hello' --exit --no-banner --no-color "
        . ">/dev/null 2>&1");
    return ($rc, $home, $cfg, $work);
}

# --incognito: no session file, no logs.
{
    my ($rc, $home, $cfg, $work) = run_clio('--incognito');
    my @sessions = glob(File::Spec->catfile($cfg, 'projects', '*', 'sessions', '*.json'));
    is(scalar @sessions, 0, '--incognito writes no session file');
    my @logs = glob(File::Spec->catfile($cfg, 'projects', '*', 'logs', '*'));
    is(scalar @logs, 0, '--incognito writes no log files');
}

# Baseline: without the flags the session file is written, so the assertion
# above is measuring something.
{
    my ($rc, $home, $cfg, $work) = run_clio('--new');
    my @sessions = glob(File::Spec->catfile($cfg, 'projects', '*', 'sessions', '*.json'));
    cmp_ok(scalar @sessions, '>=', 1, '--new writes a session file');
}

# --no-session-save: session gone, logs still fine.
{
    my ($rc, $home, $cfg, $work) = run_clio('--no-session-save');
    my @sessions = glob(File::Spec->catfile($cfg, 'projects', '*', 'sessions', '*.json'));
    is(scalar @sessions, 0, '--no-session-save writes no session file');
}

# --no-log: logs gone, session still saved.
{
    my ($rc, $home, $cfg, $work) = run_clio('--no-log');
    my @logs = glob(File::Spec->catfile($cfg, 'projects', '*', 'logs', '*'));
    is(scalar @logs, 0, '--no-log writes no log files');
    my @sessions = glob(File::Spec->catfile($cfg, 'projects', '*', 'sessions', '*.json'));
    cmp_ok(scalar @sessions, '>=', 1, '--no-log still saves the session');
}

done_testing();
