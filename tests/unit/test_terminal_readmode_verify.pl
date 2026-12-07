#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# ReadMode used to return success unconditionally. When an OS sandbox
# denies the termios ioctl, tcsetattr() is accepted but has no effect,
# leaving the terminal in cooked mode with echo on. This test covers the
# lflag verdict that decides whether a mode change actually took effect.

use strict;
use warnings;
use Test::More;
use lib './lib';

require POSIX;
POSIX->import(qw(:termios_h));

use CLIO::Compat::Terminal qw(terminal_control_available);

sub lflags {
    my $f = 0;
    $f |= $_ for @_;
    return $f;
}

# cbreak: echo and canonical input must be gone. Signals stay enabled.
ok(!CLIO::Compat::Terminal::_lflag_matches_mode(1, lflags(POSIX::ECHO())),
    'cbreak rejects a still-echoing terminal');
ok(!CLIO::Compat::Terminal::_lflag_matches_mode(1, lflags(POSIX::ICANON())),
    'cbreak rejects a canonical terminal');
ok(CLIO::Compat::Terminal::_lflag_matches_mode(1, lflags(POSIX::ISIG())),
    'cbreak permits ISIG');
ok(CLIO::Compat::Terminal::_lflag_matches_mode(1, 0),
    'cbreak accepts cleared flags');

# raw: signal processing must also be off.
ok(!CLIO::Compat::Terminal::_lflag_matches_mode(2, lflags(POSIX::ISIG())),
    'raw rejects ISIG');
ok(CLIO::Compat::Terminal::_lflag_matches_mode(2, lflags(POSIX::IEXTEN())),
    'raw permits IEXTEN');

# ultra-raw: extended processing off too.
ok(!CLIO::Compat::Terminal::_lflag_matches_mode(3, lflags(POSIX::IEXTEN())),
    'ultra-raw rejects IEXTEN');

# The exact macOS state seen when sandbox-exec denies file-ioctl:
# lflag 0x5cb = ECHO | ICANON | ISIG.
ok(!CLIO::Compat::Terminal::_lflag_matches_mode(1, 0x5cb),
    'denied tcsetattr (0x5cb) is reported as failure');

# No failure has been observed yet in this process.
ok(terminal_control_available(), 'terminal control reported available by default');

done_testing();
