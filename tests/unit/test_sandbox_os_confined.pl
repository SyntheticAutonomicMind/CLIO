#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# test_sandbox_os_confined.pl - --sandbox-os-confined behavior
#
# Verifies:
#   terminal_operations
#     1. --sandbox alone still blocks it
#     2. --sandbox-os-confined permits execution
#     3. the override is inert without sandbox mode
#     4. an explicit working_directory outside the project is rejected
#     5. a working_directory inside the project runs normally
#     6. a relative working_directory that escapes the project is rejected
#     7. the constructor stores session_dir (base class discards unknowns)
#   apply_patch
#     8. --sandbox alone still blocks it
#     9. --sandbox-os-confined permits it
#    10. per-hunk containment still rejects a path outside the project
#    11. per-hunk containment still permits a path inside the project

use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use File::Basename qw(dirname);

use Cwd ();
BEGIN {
    my $repo_root = dirname(dirname(dirname(Cwd::abs_path(__FILE__))));
    unshift @INC, "$repo_root/lib";
}

require CLIO::Tools::TerminalOperations;
require CLIO::Tools::ApplyPatch;

# Minimal config stub with the keys the sandbox gates read.
package MockConfig;

sub new {
    my ($class, %values) = @_;
    return bless { %values }, $class;
}

sub get {
    my ($self, $key) = @_;
    return $self->{$key};
}

sub set {
    my ($self, $key, $value) = @_;
    $self->{$key} = $value;
}

package main;

sub ctx {
    my (%values) = @_;
    return { config => MockConfig->new(%values) };
}

my $project = File::Temp::tempdir(CLEANUP => 1);
my $outside = File::Temp::tempdir(CLEANUP => 1);

# ------------------------------------------------------------------ terminal --

my $term = CLIO::Tools::TerminalOperations->new(session_dir => $project);
is($term->{session_dir}, $project, 'terminal_operations constructor stores session_dir');

my $result = $term->execute(
    { operation => 'exec', command => 'true' },
    ctx(sandbox => 1),
);
ok(!$result->{success}, 'sandbox alone blocks terminal_operations');
like($result->{error}, qr/Sandbox mode/, 'error names sandbox mode');
like($result->{error}, qr/--sandbox-os-confined/, 'error names the override');

$result = $term->execute(
    { operation => 'exec', command => 'true' },
    ctx(sandbox => 1, sandbox_os_confined => 1),
);
ok($result->{success}, '--sandbox-os-confined permits terminal_operations');

$result = $term->execute(
    { operation => 'exec', command => 'true' },
    ctx(sandbox_os_confined => 1),
);
ok($result->{success}, 'override without sandbox mode still runs');

$result = $term->execute(
    { operation => 'exec', command => 'true', working_directory => $outside },
    ctx(sandbox => 1, sandbox_os_confined => 1),
);
ok(!$result->{success}, 'outside working_directory is rejected');
like($result->{error}, qr/outside project directory/, 'rejection names the project boundary');

$result = $term->execute(
    { operation => 'exec', command => 'true', working_directory => $project },
    ctx(sandbox => 1, sandbox_os_confined => 1),
);
ok($result->{success}, 'inside working_directory runs');

my $subdir = File::Spec->catdir($project, 'sub');
mkdir $subdir;
$result = $term->execute(
    { operation => 'exec', command => 'true',
      working_directory => File::Spec->catdir($subdir, '..', '..') },
    ctx(sandbox => 1, sandbox_os_confined => 1),
);
ok(!$result->{success}, 'relative working_directory escaping the project is rejected');

# --------------------------------------------------------------- apply_patch --

my $patcher = CLIO::Tools::ApplyPatch->new(session_dir => $project, base_dir => $project);

sub patch_for {
    my ($path) = @_;
    return "*** Begin Patch\n*** Add File: $path\n+hello\n*** End Patch\n";
}

$result = $patcher->execute(
    { patch => patch_for('inside.txt') },
    ctx(sandbox => 1),
);
ok(!$result->{success}, 'sandbox alone blocks apply_patch');
like($result->{error}, qr/apply_patch is disabled/, 'error says apply_patch is disabled');

$result = $patcher->execute(
    { patch => patch_for('inside.txt') },
    ctx(sandbox => 1, sandbox_os_confined => 1),
);
ok($result->{success}, '--sandbox-os-confined permits apply_patch');
ok(-f File::Spec->catfile($project, 'inside.txt'), 'file was actually written');

my $escape_target = File::Spec->catfile($outside, 'escaped.txt');
$result = $patcher->execute(
    { patch => patch_for($escape_target) },
    ctx(sandbox => 1, sandbox_os_confined => 1),
);
ok(!$result->{success}, 'per-hunk containment still rejects an outside path');
like($result->{error}, qr/outside project directory/, 'escape rejection names the boundary');
ok(!-f $escape_target, 'nothing was written outside the project');

my $relative_escape = File::Spec->catfile('..', 'escaped-relative.txt');
$result = $patcher->execute(
    { patch => patch_for($relative_escape) },
    ctx(sandbox => 1, sandbox_os_confined => 1),
);
ok(!$result->{success}, 'relative ../ escape is rejected');

# ------------------------------------------------- symlinked directory escape --

require CLIO::Tools::FileOperations;

my $link_project = File::Temp::tempdir(CLEANUP => 1);
my $link_outside = File::Temp::tempdir(CLEANUP => 1);
my $linked = symlink($link_outside, File::Spec->catdir($link_project, 'link'));

SKIP: {
    skip 'symlinks unavailable', 5 unless $linked;

    # A path that does not exist yet cannot be resolved by abs_path alone. If
    # the check falls back to the lexical path, the write follows the symlink
    # out of the project while every check reports it was inside.
    my $link_patcher = CLIO::Tools::ApplyPatch->new(
        session_dir => $link_project, base_dir => $link_project);
    my $link_ctx = ctx(sandbox => 1, sandbox_os_confined => 1);

    $result = $link_patcher->execute({ patch => patch_for('link/escaped.txt') }, $link_ctx);
    ok(!$result->{success}, 'patch through a symlinked directory is refused');
    ok(!-f File::Spec->catfile($link_outside, 'escaped.txt'),
       'nothing was written through the symlinked directory');

    my $files = CLIO::Tools::FileOperations->new(session_dir => $link_project);
    my $files_ctx = {
        config  => MockConfig->new(sandbox => 1),
        session => { state => { working_directory => $link_project } },
    };
    $result = $files->execute({
        operation => 'write_file',
        path      => File::Spec->catfile($link_project, 'link', 'escaped-write.txt'),
        content   => "owned\n",
    }, $files_ctx);
    ok(!$result->{success}, 'file_operations refuses a write through a symlinked directory');
    ok(!-f File::Spec->catfile($link_outside, 'escaped-write.txt'),
       'file_operations wrote nothing outside the project');

    $result = $files->execute({
        operation => 'write_file',
        path      => File::Spec->catfile($link_project, 'inside.txt'),
        content   => "ok\n",
    }, $files_ctx);
    ok($result->{success}, 'file_operations still writes inside the project');
}

done_testing();
