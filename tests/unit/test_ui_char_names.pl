#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: every symbol name the code passes to ui_char() and box_char() exists.
#
# Both functions fall through to '?' for a name they do not know, so a call
# site that asks for the wrong name (a theme key like tool_bullet, say) is
# not an error - it is a literal '?' in the transcript. This test reads the
# symbol maps out of CLIO::UI::Terminal and checks every literal name used in
# lib/ against them, so a new call site cannot quietly ship a placeholder.

use strict;
use warnings;
use utf8;

use FindBin qw($RealBin);
use File::Basename qw(dirname);
use File::Find qw(find);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

use Test::More;

# ---------------------------------------------------------------------------
# The maps, read from Terminal.pm
# ---------------------------------------------------------------------------

sub _map_keys {
    my ($file, @map_names) = @_;

    open my $fh, '<:encoding(UTF-8)', $file or die "open $file: $!";
    my @lines = <$fh>;
    close $fh;

    my %keys;
    my $in_map = 0;
    for my $line (@lines) {
        if ($line =~ /^my %(\w+)\s*=\s*\(/) {
            my $name = $1;
            $in_map = (grep { $_ eq $name } @map_names) ? 1 : 0;
            next;
        }
        if ($in_map && $line =~ /^\);/) {
            $in_map = 0;
            next;
        }
        if ($in_map && $line =~ /^\s*(\w+)\s*=>/) {
            $keys{$1} = 1;
        }
    }
    return \%keys;
}

my $terminal_pm = "$repo_root/lib/CLIO/UI/Terminal.pm";
ok(-f $terminal_pm, 'Terminal.pm is where the symbol maps live');

my $ui_names  = _map_keys($terminal_pm, qw(UI_UNICODE UI_CP437 UI_ASCII));
my $box_names = _map_keys($terminal_pm, qw(BOX_UNICODE BOX_CP437 BOX_ASCII));

ok($ui_names->{bullet} && $ui_names->{separator},
    'the ui_char() map was read (bullet, separator)');
ok($box_names->{horizontal} && $box_names->{topleft},
    'the box_char() map was read (horizontal, topleft)');
ok(!$ui_names->{tool_bullet},
    'tool_bullet is a theme key, not a ui_char() name');

# ---------------------------------------------------------------------------
# Every literal call in lib/
# ---------------------------------------------------------------------------

my @unknown;
my $scanned = 0;

find(
    sub {
        return unless -f $_ && /\.pm$/;
        my $path = $File::Find::name;
        $scanned++;
        my $rel = $path;
        $rel =~ s/^\Q$repo_root\E\///;

        open my $fh, '<:encoding(UTF-8)', $path or die "open $path: $!";
        my $lineno = 0;
        while (my $line = <$fh>) {
            $lineno++;
            next if $line =~ /^\s*#/;
            while ($line =~ /\b(ui_char|box_char)\(\s*['"]([a-z_]+)['"]\s*\)/g) {
                my ($fn, $name) = ($1, $2);
                my $known = $fn eq 'ui_char' ? $ui_names : $box_names;
                push @unknown, "$rel:$lineno $fn('$name')"
                    unless $known->{$name};
            }
        }
        close $fh;
    },
    "$repo_root/lib",
);

ok($scanned > 100, "scanned the library ($scanned modules)");
is(scalar(@unknown), 0,
    'every literal ui_char()/box_char() name is one the function knows')
    or diag("Unknown symbol names (these print '?' at runtime):\n  "
        . join("\n  ", @unknown));

# ---------------------------------------------------------------------------
# The guard itself: a made-up name is caught
# ---------------------------------------------------------------------------

my $probe = q{ my $b = ui_char('tool_bullet'); };
ok($probe =~ /\bui_char\(\s*['"]([a-z_]+)['"]\s*\)/ && !$ui_names->{$1},
    'the check flags a theme key passed to ui_char()');

done_testing();
