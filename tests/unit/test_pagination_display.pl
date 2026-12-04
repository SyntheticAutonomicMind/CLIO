#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# test_pagination_display.pl - shared frame for display_list and
# display_content
#
# Both entry points were once separate code paths with their own border
# characters and widths (54-column heavy lines for lists, 80-column
# double lines for content). They now share _paginate, so a paged list
# and a paged file render identically. These tests pin the single page
# path, which is reached whether or not STDIN is a terminal.

use strict;
use warnings;
use utf8;
use Test::More;
use Encode qw(decode);
use FindBin;
use lib "$FindBin::Bin/../../lib";

use CLIO::UI::PaginationManager;

package StubUI;

sub new {
    my ($class, %args) = @_;
    return bless {
        terminal_width  => $args{width}  || 100,
        terminal_height => $args{height} || 40,
        system_messages => [],
    }, $class;
}

sub colorize { my ($self, $text) = @_; return defined $text ? $text : '' }
sub refresh_terminal_size { return 1 }
sub display_system_message { my ($self, $t) = @_; push @{$self->{system_messages}}, $t }

package main;

sub run_pager {
    my ($method, @args) = @_;
    my $ui = StubUI->new();
    my $pager = CLIO::UI::PaginationManager->new(ui => $ui);

    my $out = '';
    {
        # The frame is drawn with wide box characters. Give the capture
        # handle the same UTF-8 layer the terminal has, otherwise every
        # print warns about a wide character.
        local *STDOUT;
        open STDOUT, '>:encoding(UTF-8)', \$out or die "capture: $!";
        $pager->$method(@args);
        close STDOUT;
    }
    return ($ui, $out);
}

sub lines_of { return split /\n/, decode('UTF-8', $_[0]), -1 }

{
    my ($ui, $out) = run_pager('display_list', 'ITEMS',
        [qw(alpha beta gamma)],
        sub { "item $_[0]" });

    my @lines = lines_of($out);
    ok((grep { /^━+$/ } @lines), 'list frame uses the heavy rule');
    ok((grep { /^ITEMS$/ } @lines), 'list title rendered');
    ok((grep { /^  item alpha$/ } @lines), 'rows get the two-column gutter');
    ok((grep { /^Total: 3 items$/ } @lines), 'list footer reports the count');
    is(scalar(grep { /^━+$/ } @lines), 3, 'list frame draws top, title underline, and footer rules');
}

{
    my ($ui, $out) = run_pager('display_content', 'README',
        [map { "line $_" } 1 .. 5]);

    my @lines = lines_of($out);
    ok((grep { /^━+$/ } @lines), 'content frame uses the heavy rule');
    ok((grep { /^README$/ } @lines), 'content title rendered');
    ok((grep { /^line 1$/ } @lines), 'content lines printed');
    ok((grep { /^5 lines$/ } @lines), 'content footer reports the count');
    is(scalar(grep { /^━+$/ } @lines), 3, 'content frame draws top, title underline, and footer rules');
}

{
    my (undef, $list_out) = run_pager('display_list', 'T', [qw(a b)], sub { "$_[0]" });
    my (undef, $content_out) = run_pager('display_content', 'T', [qw(a b)]);

    my $list_rule = (grep { /^━+$/ } lines_of($list_out))[0] // '';
    my $content_rule = (grep { /^━+$/ } lines_of($content_out))[0] // '';
    is($content_rule, $list_rule, 'list and content share the same frame');
    is(length($list_rule), 40, 'short rows get the minimum frame width');
}

{
    # The rule brackets the body instead of being a fixed width: 30
    # rows of short text should not be framed at 54 columns while the
    # rows run to 70.
    my $wide = 'x' x 70;
    my (undef, $out) = run_pager('display_content', 'T', [$wide]);
    my ($rule) = grep { /^━+$/ } lines_of($out);
    is(length($rule // ''), 70, 'frame widens to the widest row');

    my (undef, $narrow_out) = run_pager('display_list', 'T', [qw(a)], sub { 'item ' . $_[0] });
    my ($narrow_rule) = grep { /^━+$/ } lines_of($narrow_out);
    is(length($narrow_rule // ''), 40, 'display_list floors the frame too');
}

{
    # Colour codes are not columns.
    my $colored = "\e[32m" . ('y' x 50) . "\e[0m";
    my (undef, $out) = run_pager('display_content', 'T', [$colored]);
    my ($rule) = grep { /^━+$/ } lines_of($out);
    is(length($rule // ''), 50, 'ANSI sequences excluded from frame width');
}

{
    # A row wider than the terminal would wrap, which pushes every page
    # down and desynchronises the status line.
    my $ui = StubUI->new(width => 50);
    my $pager = CLIO::UI::PaginationManager->new(ui => $ui);
    my $out = '';
    {
        local *STDOUT;
        open STDOUT, '>:encoding(UTF-8)', \$out or die "capture: $!";
        $pager->display_content('T', ['z' x 200]);
        close STDOUT;
    }
    my ($rule) = grep { /^━+$/ } lines_of($out);
    is(length($rule // ''), 49, 'frame clamped one column below terminal width');
}

{
    my ($ui, $out) = run_pager('display_content', 'FILE', [qw(a)], '/tmp/file.txt');
    ok((grep { /^1 lines \| \/tmp\/file\.txt$/ } lines_of($out)),
        'content footer appends the file path');
}

{
    # Every page must fit the terminal. The frame spends 9 rows around
    # the body (blank/rule/title/rule/blank, body, blank/rule/status)
    # plus the hint and prompt; a page that ignores them scrolls and
    # leaves the status line where the header should be.
    for my $rows (24, 30, 40) {
        my $ui = StubUI->new(height => $rows);
        my $pager = CLIO::UI::PaginationManager->new(ui => $ui);
        is($pager->_page_size(1) + 10, $rows > 19 ? $rows : 20,
            "hint page plus chrome fills a $rows-row terminal");
        is($pager->_page_size(0) + 9, $rows > 19 ? $rows : 20,
            "plain page plus chrome fills a $rows-row terminal");
    }
}

done_testing();
