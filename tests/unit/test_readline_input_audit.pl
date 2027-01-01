#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Regression tests for five defects in the readline input system.
#
# 1. Cross-row cursor movement used absolute CUP built from a base row
#    that is unknown when the DSR probe goes unanswered, so Home (fn-Left)
#    jumped to the top of the screen on any multi-row input.
# 2. _compute_display_lines counted an extra row when prompt + input ended
#    exactly on a column boundary, shifting every derived screen row.
# 3. SS3 (application cursor-key mode) sequences left their final byte in
#    the input as literal text.
# 4. A multi-line bracketed paste inserted newlines, which the layout model
#    counts as one column while the terminal starts a new row.
# 5. scroll_offset was recomputed downward after the terminal had already
#    scrolled, putting every derived cursor row above the input.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;

our @KEYS;
our $COLS = 80;
our $ROWS = 24;

# The stubs must be installed BEFORE CLIO::Core::ReadLine is compiled:
# ReadLine imports ReadKey/ReadMode/GetTerminalSize by name, so redefining
# them in the source package afterwards has no effect on the imported
# aliases.
BEGIN {
    no warnings 'redefine', 'prototype';
    require CLIO::Compat::Terminal;
    *CLIO::Compat::Terminal::GetTerminalSize = sub { return ($main::COLS, $main::ROWS) };
    *CLIO::Compat::Terminal::ReadMode        = sub { return 1 };
    *CLIO::Compat::Terminal::ReadKey         = sub {
        die "KEYS_EXHAUSTED\n" unless @main::KEYS;
        return shift @main::KEYS;
    };
}

use CLIO::Core::ReadLine;

my $PROMPT = 'CLIO (main): ';

# ---------------------------------------------------------------
# A scrolling virtual terminal with deferred autowrap, matching
# xterm. Used to verify where the cursor really lands.
# ---------------------------------------------------------------
package VT;
sub new {
    my ($class, %o) = @_;
    my @buf = map { [(' ') x $o{cols}] } (1 .. $o{rows});
    return bless { cols => $o{cols}, rows => $o{rows}, row => 0, col => 0,
                   pending => 0, buf => \@buf, scrolls => 0 }, $class;
}
sub _scroll { my $s = shift; shift @{$s->{buf}}; push @{$s->{buf}}, [(' ') x $s->{cols}]; $s->{scrolls}++ }
sub _nl {
    my $s = shift;
    if ($s->{row} >= $s->{rows} - 1) { $s->_scroll() } else { $s->{row}++ }
    $s->{col} = 0; $s->{pending} = 0;
}
sub feed {
    my ($s, $b) = @_;
    my $i = 0;
    while ($i < length($b)) {
        my $ch = substr($b, $i, 1);
        if ($ch eq "\e") {
            if (substr($b, $i + 1, 1) eq '[') {
                my $j = $i + 2;
                $j++ while $j < length($b) && substr($b, $j, 1) =~ /[\d;?]/;
                my $p = substr($b, $i + 2, $j - $i - 2);
                my $cmd = substr($b, $j, 1);
                $i = $j + 1;
                next if $p =~ /\?/;
                if ($cmd eq 'H' || $cmd eq 'f') {
                    my @q = split /;/, $p;
                    my $r = (@q && $q[0] ne '') ? $q[0] : 1;
                    my $c = (@q && defined $q[1] && $q[1] ne '') ? $q[1] : 1;
                    $s->{row} = $r - 1; $s->{col} = $c - 1; $s->{pending} = 0;
                } else {
                    my $n = ($p =~ /^(\d+)/) ? $1 : 1; $n = 1 if $n == 0;
                    if ($cmd eq 'A') { $s->{row} -= $n; $s->{row} = 0 if $s->{row} < 0 }
                    elsif ($cmd eq 'B') { $s->{row} += $n; $s->{row} = $s->{rows}-1 if $s->{row} > $s->{rows}-1 }
                    elsif ($cmd eq 'C') { $s->{col} += $n; $s->{col} = $s->{cols}-1 if $s->{col} >= $s->{cols} }
                    elsif ($cmd eq 'D') { $s->{col} -= $n; $s->{col} = 0 if $s->{col} < 0 }
                    elsif ($cmd eq 'K') { for my $c ($s->{col} .. $s->{cols}-1) { $s->{buf}[$s->{row}][$c] = ' ' } }
                }
            } else { $i += 2 }
        } elsif ($ch eq "\r") { $s->{col} = 0; $i++ }
        elsif ($ch eq "\n") { $s->_nl(); $i++ }
        elsif ($ch eq "\b") { $s->{col}--; $s->{col} = 0 if $s->{col} < 0; $i++ }
        elsif (ord($ch) >= 32) {
            if ($s->{pending}) { $s->_nl(); $s->{pending} = 0 }
            $s->{buf}[$s->{row}][$s->{col}] = $ch;
            $s->{col}++;
            if ($s->{col} >= $s->{cols}) { $s->{pending} = 1; $s->{col} = $s->{cols}-1 }
            $i++;
        } else { $i++ }
    }
}
sub cursor { my $s = shift; return ($s->{row}, $s->{col}, $s->{pending}) }
sub rows { my $s = shift; return map { join('', @$_) } @{$s->{buf}} }
sub find_prompt_row {
    my ($s, $prompt) = @_;
    my @r = $s->rows();
    for my $i (0 .. $s->{rows} - 1) {
        return $i if index($r[$i], $prompt) >= 0;
    }
    return -1;
}

# Capture ReadLine's output and feed it into a VT.
package TiedSTDOUT;
our $VT;
sub TIEHANDLE { return bless {}, shift }
sub PRINT { my ($self, @a) = @_; my $s = join('', @a); $VT->feed($s) if $VT; return 1 }
sub PRINTF { my $self = shift; my $fmt = shift; return $self->PRINT(sprintf($fmt, @_)) }
sub FILENO { return 1 }
sub CLOSE { 1 }

package main;

sub run_line {
    my (%a) = @_;
    my $base  = $a{base};
    my $known = defined $a{known} ? $a{known} : 1;
    my $keys  = $a{keys};
    my $prompt = $a{prompt} // $PROMPT;

    local $main::COLS = $a{cols} // $COLS;
    local $main::ROWS = $a{rows} // $ROWS;

    my $rl = CLIO::Core::ReadLine->new(prompt => $prompt);
    $rl->{_term_size_cache} = [$main::COLS, $main::ROWS];
    $rl->{_term_size_time} = time();
    $rl->{_prompt_disp_cache} = length($prompt);
    $rl->{base_cursor_row}   = $known ? $base : 0;
    $rl->{base_cursor_known} = $known;

    my $vt = VT->new(cols => $main::COLS, rows => $main::ROWS);
    for my $i (1 .. $base) { $vt->feed("prior output $i\r\n") }

    tie *STDOUT, 'TiedSTDOUT';
    $TiedSTDOUT::VT = $vt;

    @main::KEYS = @$keys;
    my $line;
    eval { $line = $rl->readline($prompt); };

    untie *STDOUT;
    $TiedSTDOUT::VT = undef;

    return ($vt, $rl, $line);
}

# ==========================================================
# Bug 1: base row unknown -> cross-row move must stay relative
# ==========================================================
{
    my $text  = 'a' x 170;
    my $base  = 18;
    my $vt_before = VT->new(cols => $COLS, rows => $ROWS);

    my ($vt, $rl) = run_line(
        base  => $base,
        known => 0,
        keys  => [ (split //, $text), split //, "\e[H" ],
    );

    my $prompt_row = $vt->find_prompt_row($PROMPT);
    my ($r, $c) = $vt->cursor();
    is($r, $prompt_row,
       "bug1: Home with unknown base row lands on the prompt row (got $r, prompt at $prompt_row)");
    is($c, length($PROMPT),
       'bug1: Home with unknown base row lands at the start of the input');
    isnt($r, 0,
       'bug1: Home with unknown base row does not jump to the top of the screen');
}

# Same shape, with the base row measured — must still work.
{
    my ($vt) = run_line(
        base => 18, known => 1,
        keys => [ (split //, 'a' x 170), split //, "\e[H" ],
    );
    my $prompt_row = $vt->find_prompt_row($PROMPT);
    my ($r, $c) = $vt->cursor();
    is($r, $prompt_row, 'bug1: Home with a measured base row lands on the prompt row');
    is($c, length($PROMPT), 'bug1: Home with a measured base row lands at the input start');
}

# Cross-row move with the base unknown must also work upward from a
# multi-row input that has scrolled off the screen.
{
    my ($vt) = run_line(
        base => 10, known => 0,
        keys => [ (split //, 'b' x 600), split //, "\e[H" ],
    );
    my $prompt_row = $vt->find_prompt_row($PROMPT);
    my ($r, $c) = $vt->cursor();
    is($r, $prompt_row, 'bug1: Home with unknown base row on scrolled input lands on the prompt');
}

# ==========================================================
# Bug 2: display_lines at an exact column boundary
# ==========================================================
{
    my $rl = CLIO::Core::ReadLine->new(prompt => '> ');
    $rl->{_term_size_cache} = [80, 24];
    $rl->{_term_size_time} = time();
    $rl->{_prompt_disp_cache} = 2;

    # total_disp exactly 80, 160, 240 on an 80-col terminal.
    for my $total (80, 160, 240) {
        my $input = 'a' x ($total - 2);
        my $dl = $rl->_compute_display_lines($total);
        my ($row) = $rl->_cursor_at_codepoint($input, length($input), '> ');
        # pending-wrap: the cursor stays on the last row it reached
        my $expect_rows = int(($total - 1) / 80) + 1;
        is($dl, $expect_rows,
           "bug2: display_lines($total) on 80 cols is $expect_rows");
        is($dl, $row + 1,
           "bug2: display_lines($total) agrees with the cursor row + 1");
    }

    is($rl->_compute_display_lines(79), 1, 'bug2: one short of the boundary is 1 row');
    is($rl->_compute_display_lines(80), 1, 'bug2: exactly the boundary is 1 row (pending wrap)');
    is($rl->_compute_display_lines(81), 2, 'bug2: one past the boundary is 2 rows');
}

# Home at an exact row boundary must land on the prompt row.
{
    my $text = 'a' x 467;   # 13 + 467 = 480 = 6 * 80
    my ($vt) = run_line(
        base => 18, known => 1,
        keys => [ (split //, $text), split //, "\e[H" ],
    );
    my $prompt_row = $vt->find_prompt_row($PROMPT);
    my ($r, $c) = $vt->cursor();
    is($r, $prompt_row,
       "bug2: Home at an exact row boundary lands on the prompt row (got $r, prompt at $prompt_row)");
    is($c, length($PROMPT), 'bug2: Home at an exact row boundary lands at the input start');
}

# Ctrl-K at an exact row boundary must not erase the line above the prompt.
{
    my ($vt) = run_line(
        base => 18, known => 1,
        keys => [ (split //, 'a' x 467), split //, "\x0b" ],
    );
    my @rows = $vt->rows();
    my $lost = 0;
    for my $i (1 .. 18) {
        $lost++ unless grep { index($_, "prior output $i") >= 0 } @rows;
    }
    is($lost, 0,
       'bug2: Ctrl-K at an exact row boundary leaves the scrollback above the prompt intact');
}

# ==========================================================
# Bug 3: SS3 (application cursor-key mode) sequences
# ==========================================================
{
    my $rl = CLIO::Core::ReadLine->new(prompt => '> ');
    my $input = 'abcd';
    my $cp = length($input);
    $rl->handle_escape_sequence("\eOD", \$input, \$cp, '> ');
    is($input, 'abcd', 'bug3: ESC O D (app Left) does not insert text');
    is($cp, 3, 'bug3: ESC O D moves the cursor left one character');
}
{
    my $rl = CLIO::Core::ReadLine->new(prompt => '> ');
    my $input = 'abcd';
    my $cp = length($input);
    $rl->handle_escape_sequence("\eOH", \$input, \$cp, '> ');
    is($cp, 0, 'bug3: ESC O H (app Home) moves the cursor to the start of the input');
    is($input, 'abcd', 'bug3: ESC O H does not insert text');
}
{
    my $rl = CLIO::Core::ReadLine->new(prompt => '> ');
    my $input = 'abcd';
    my $cp = 0;
    $rl->handle_escape_sequence("\eOF", \$input, \$cp, '> ');
    is($cp, 4, 'bug3: ESC O F (app End) moves the cursor to the end of the input');
}
{
    # The ESC reader must capture the whole SS3 sequence, not stop at 'O'.
    my $src = do {
        open(my $fh, '<', "$FindBin::Bin/../../lib/CLIO/Core/ReadLine.pm")
            or die "Cannot read ReadLine.pm: $!";
        local $/;
        <$fh>;
    };
    like($src, qr/if \(length\(\$seq\) == 2 && \$next eq 'O'\)/,
         'bug3: the escape reader continues past the SS3 introducer');
    like($src, qr/print "\\e\[\?1l"/,
         'bug3: readline disables application cursor-key mode on entry');
}

# ==========================================================
# Bug 4: multi-line bracketed paste collapses to one line
# ==========================================================
{
    my $rl = CLIO::Core::ReadLine->new(prompt => '> ');
    my $pasted = $rl->_read_bracketed_paste_from("\e[200~line one\nline two\nline three\e[201~");
    is($pasted, 'line one line two line three',
       'bug4: newlines in a bracketed paste collapse to spaces');
    unlike($pasted, qr/\n/, 'bug4: pasted text contains no newline');
}
{
    my $rl = CLIO::Core::ReadLine->new(prompt => '> ');
    my $pasted = $rl->_read_bracketed_paste_from("\e[200~a\r\nb\e[201~");
    is($pasted, 'a b', 'bug4: CRLF in a bracketed paste collapses to one space');
}

# ==========================================================
# Bug 5: scroll_offset is a high-water mark for the call
# ==========================================================
{
    my $rl = CLIO::Core::ReadLine->new(prompt => '> ');
    $rl->{_term_size_cache} = [80, 24];
    $rl->{_term_size_time} = time();
    $rl->{_prompt_disp_cache} = 2;
    $rl->{base_cursor_row} = 18;
    $rl->{scroll_offset} = 0;

    # 18 + 6 rows = 24 rows -> no scroll yet
    $rl->_refresh_geometry('a' x 400, 400, '> ');
    my $before = $rl->{scroll_offset};

    # Grow past the screen so the terminal scrolls
    $rl->_refresh_geometry('a' x 900, 900, '> ');
    my $after_grow = $rl->{scroll_offset};
    cmp_ok($after_grow, '>', $before, 'bug5: scroll_offset rises when the input overflows');

    # Shrink again — the terminal cannot un-scroll
    $rl->_refresh_geometry('a' x 100, 100, '> ');
    is($rl->{scroll_offset}, $after_grow,
       'bug5: scroll_offset does not fall back when the input shrinks');

    # A new readline() call resets it (DSR re-measures the position).
    my $fresh = CLIO::Core::ReadLine->new(prompt => '> ');
    $fresh->{_term_size_cache} = [80, 24];
    $fresh->{_term_size_time} = time();
    $fresh->{_prompt_disp_cache} = 2;
    $fresh->{base_cursor_row} = 18;
    $fresh->_refresh_geometry('a' x 100, 100, '> ');
    is($fresh->{scroll_offset}, 0, 'bug5: a fresh readline starts at scroll_offset 0');
}

# Home after overflow-then-shrink must land on the prompt row.
{
    my @keys = ((split //, 'a' x 700), (split //, "\x7f") x 600, split //, "\e[H");
    my ($vt) = run_line(base => 18, known => 1, keys => \@keys);
    my $prompt_row = $vt->find_prompt_row($PROMPT);
    my ($r, $c) = $vt->cursor();
    is($r, $prompt_row,
       "bug5: Home after overflow-then-shrink lands on the prompt row (got $r, prompt at $prompt_row)");
    is($c, length($PROMPT), 'bug5: Home after overflow-then-shrink lands at the input start');
}

# ==========================================================
# Related: pending-wrap resolution on the bottom screen row scrolls
# ==========================================================
{
    # prompt on row 22, 2 rows of input -> pending wrap on the bottom row.
    # Resolving the pending wrap emits a character, which scrolls.
    my ($vt) = run_line(
        base => 22, known => 1,
        keys => [ (split //, 'a' x 147), split //, "\e[H" ],
    );
    my $prompt_row = $vt->find_prompt_row($PROMPT);
    my ($r, $c) = $vt->cursor();
    is($r, $prompt_row,
       'pending-wrap scroll: Home lands on the prompt row after the wrap scrolls (got '
       . "$r, prompt at $prompt_row)");
    is($c, length($PROMPT), 'pending-wrap scroll: Home lands at the input start');
}

done_testing();
