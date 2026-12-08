#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# test_sandbox_os.pl - OS sandbox launch construction
#
# Verifies:
#  1. the macOS profile denies by default and allows writes in the project
#  2. credential locations are denied reads
#  3. the terminal pty is writable and ioctl-able
#  4. the model network scope allows only the configured ports
#  5. the none scope allows no network
#  6. the loopback scope allows localhost only
#  7. port validation rejects nonsense
#  8. bubblewrap argv unshares, mounts the project writable, and clears env
#  9. bubblewrap shares the network for every scope except none
# 10. the process environment whitelist keeps CLIO variables and drops secrets
# 11. exec_sandboxed refuses to nest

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

use CLIO::Sandbox::OS;

my $project = File::Temp::tempdir(CLEANUP => 1);
my $config  = File::Temp::tempdir(CLEANUP => 1);

# The profile names resolved paths: macOS reports /private/var for /var, and
# a rule written against the unresolved spelling matches nothing.
my $real_project = Cwd::abs_path($project) || $project;
my $real_config  = Cwd::abs_path($config)  || $config;

my $clio    = File::Spec->catfile($project, 'clio');
open my $fh, '>', $clio or die $!;
print $fh "#!/bin/sh\nexit 0\n";
close $fh;
chmod 0755, $clio;

my %base = (
    project  => $project,
    config_dir => $config,
    clio_src => $project,
    net      => 'model',
    ports    => [ 443, 8080 ],
    home     => $project,
    clio_bin => $clio,
    perl     => $^X,
    args     => [ '--new' ],
);

my $profile = CLIO::Sandbox::OS::build_profile(%base);

like($profile, qr/^\(version 1\)/m, 'profile declares a version');
like($profile, qr/^\(deny default\)/m, 'profile denies by default');
like($profile, qr/^\(deny file-write\*\)/m, 'profile denies writes by default');
like($profile, qr{\Q(allow file-write* (subpath "$real_project"))\E}, 'profile allows writes in the project');
like($profile, qr{\Q(allow file-write* (subpath "$real_config"))\E}, 'profile allows writes in the config directory');
like($profile, qr{\Q(deny file-read* (subpath "$real_project/.ssh"))\E}, 'profile denies reads of credential locations');
like($profile, qr/file-ioctl .*dev\/tty/, 'profile allows tty ioctl');
like($profile, qr/network-outbound \(remote ip "\*:443"\)/, 'model scope allows port 443');
like($profile, qr/network-outbound \(remote ip "\*:8080"\)/, 'model scope allows port 8080');
unlike($profile, qr/network-outbound \(remote ip "\*:22"\)/, 'model scope does not allow other ports');

my $none = CLIO::Sandbox::OS::build_profile(%base, net => 'none');
like($none, qr/^\(deny network\*\)/m, 'none scope denies network');
unlike($none, qr/^\(allow network-outbound/m, 'none scope allows no outbound network');

my $loop = CLIO::Sandbox::OS::build_profile(%base, net => 'loopback');
like($loop, qr/remote ip "localhost:\*"/, 'loopback scope allows localhost');

eval { CLIO::Sandbox::OS->plan(%base, ports => [ 'abc' ]) };
like($@, qr/numeric/, 'non-numeric port is rejected');

eval { CLIO::Sandbox::OS->plan(%base, ports => [ 70000 ]) };
like($@, qr/out of range/, 'out-of-range port is rejected');

# bubblewrap construction is pure argument building; run it on any platform.
my %bwrap_plan = (%base, backend => 'bwrap');
my @argv = CLIO::Sandbox::OS::_bwrap_argv(%bwrap_plan);
my $joined = join(' ', @argv);

like($joined, qr/--unshare-all/, 'bwrap unshares namespaces');
like($joined, qr/--die-with-parent/, 'bwrap dies with the parent');
like($joined, qr/--new-session/, 'bwrap starts a new session');
like($joined, qr/--clearenv/, 'bwrap clears the environment');
like($joined, qr/--share-net/, 'model scope shares the network under bwrap');
like($joined, qr/\Q--bind $project $project\E/, 'bwrap mounts the project writable');
like($joined, qr/\Q--bind $config $config\E/, 'bwrap mounts the config directory writable');
like($joined, qr/--chdir \Q$project\E/, 'bwrap changes into the project');
is($argv[-3], $^X, 'bwrap runs the perl interpreter');
is($argv[-2], $clio, 'bwrap runs the clio entry point');
is($argv[-1], '--new', 'bwrap forwards the caller arguments');

my @argv_none = CLIO::Sandbox::OS::_bwrap_argv(%bwrap_plan, net => 'none');
unlike(join(' ', @argv_none), qr/--share-net/, 'none scope does not share the network');

# Environment whitelist.
local $ENV{CLIO_API_KEY}   = 'secret-value';
local $ENV{MY_TOKEN}       = 'do-not-leak';
local $ENV{CLIO_LOG_LEVEL} = 'DEBUG';
my %env = CLIO::Sandbox::OS::_child_env();
is($env{CLIO_API_KEY}, 'secret-value', 'CLIO variables are passed through');
is($env{CLIO_LOG_LEVEL}, 'DEBUG', 'log level is passed through');
ok(!exists $env{MY_TOKEN}, 'unrelated secrets are not passed through');
ok(!exists $env{CLIO_SANDBOX_ACTIVE}, 'the sandbox marker is not inherited');

# Nesting guard.
{
    local $ENV{CLIO_SANDBOX_ACTIVE} = 1;
    eval { CLIO::Sandbox::OS->exec_sandboxed(%base, clio_bin => $clio, perl => $^X, args => []) };
    like($@, qr/already running inside/, 'a nested launch is refused');
}

done_testing();
