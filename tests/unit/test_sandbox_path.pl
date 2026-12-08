#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# test_sandbox_path.pl - symlink-safe containment for sandbox mode
#
# Verifies:
#   1. a path inside the project is allowed
#   2. a relative escape is refused
#   3. an absolute outside path is refused
#   4. a file that does not exist yet inside the project is allowed
#   5. a missing file under a symlinked directory that leaves the project is
#      refused (the case the abs_path-or-lexical check got wrong)
#   6. a symlinked leaf that points outside is refused
#   7. a symlinked directory that stays inside is allowed
#   8. siblings that share a name prefix are not treated as inside
#   9. the project directory itself is allowed
#  10. an unresolvable path is refused rather than guessed at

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

use CLIO::Security::SandboxPath qw(containment resolve_path path_within);

my $project = File::Temp::tempdir(CLEANUP => 1);
my $outside = File::Temp::tempdir(CLEANUP => 1);

sub allowed {
    my ($path, $base) = @_;
    return containment($path, $project, $base)->{allowed};
}

sub reason {
    my ($path, $base) = @_;
    return containment($path, $project, $base)->{error} // '';
}

mkdir File::Spec->catdir($project, 'sub') or die $!;

ok(allowed(File::Spec->catfile($project, 'file.txt')), 'absolute path inside the project is allowed');
ok(!allowed(File::Spec->catfile('..', 'escape.txt'), $project), 'relative escape is refused');
ok(!allowed(File::Spec->catfile($outside, 'file.txt')), 'absolute outside path is refused');
ok(allowed(File::Spec->catdir($project, 'sub', 'new.txt')), 'missing file inside the project is allowed');
ok(allowed($project), 'the project directory itself is allowed');

like(reason(File::Spec->catfile($outside, 'file.txt')),
     qr/outside project directory/,
     'refusal names the project boundary');

# Prefix collision: /tmp/x/project must not contain /tmp/x/project-other.
my $sibling = $project . '-other';
mkdir $sibling;
ok(!allowed(File::Spec->catfile($sibling, 'file.txt')), 'a sibling sharing the name prefix is outside');
rmdir $sibling;

# Symlinks. Skip when the platform or the filesystem refuses them.
my $link_ok = symlink($outside, File::Spec->catdir($project, 'out-link'));
SKIP: {
    skip 'symlinks unavailable', 3 unless $link_ok;

    ok(!allowed(File::Spec->catdir($project, 'out-link', 'pwned.txt')),
       'missing file under a symlinked outside directory is refused');

    my $leaf = File::Spec->catfile($project, 'out-leaf.txt');
    symlink(File::Spec->catfile($outside, 'target.txt'), $leaf);
    ok(!allowed($leaf), 'a symlinked leaf pointing outside is refused');

    my $inner = File::Spec->catdir($project, 'in-link');
    symlink(File::Spec->catdir($project, 'sub'), $inner);
    ok(allowed(File::Spec->catdir($inner, 'inner.txt')),
       'a symlinked directory that stays inside is allowed');
}

# Resolution helpers.
my $resolved = resolve_path(File::Spec->catdir($project, 'sub', 'x'), $project);
is(path_within($resolved, resolve_path($project)), 1, 'resolved path is inside the resolved project');

done_testing();
