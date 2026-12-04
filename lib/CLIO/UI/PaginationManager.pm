# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::UI::PaginationManager;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use CLIO::Core::Logger qw(log_debug);
use CLIO::UI::Terminal qw(box_char);
use CLIO::Compat::Terminal qw(ReadKey ReadMode);
use CLIO::Util::DisplayWidth qw(display_width);

=head1 NAME

CLIO::UI::PaginationManager - Terminal pagination state and display

=head1 SYNOPSIS

    my $pager = CLIO::UI::PaginationManager->new(ui => $chat);
    $pager->reset();

    # Inline pagination (streaming/writeline)
    if ($pager->should_trigger()) {
        my $response = $pager->pause();
        # 'Q' = quit, 'C' = continue
    }

    # Fullscreen pagination
    $pager->display_list($title, \@items, $formatter);
    $pager->display_content($title, \@lines, $filepath);

=head1 DESCRIPTION

Owns all pagination state and display logic extracted from Chat.pm.
Handles inline line-count pagination during streaming/writeline output,
and fullscreen alternate-screen pagination for lists and file content.

Delegates colorize() and theme access back to the Chat instance via
the C<ui> reference.

=cut

sub new {
    my ($class, %args) = @_;
    croak "ui (Chat instance) required" unless $args{ui};

    my $self = bless {
        ui => $args{ui},
    }, $class;

    $self->reset();
    return $self;
}

=head2 reset

Reset pagination state for a new response cycle.

=cut

sub reset {
    my ($self) = @_;

    $self->{line_count}         = 0;
    $self->{pages}              = [];
    $self->{current_page}       = [];
    $self->{page_index}         = 0;
    $self->{pagination_enabled} = 0;
    $self->{_pagination_hint_shown} ||= 0;  # persist across resets

    return $self;
}

=head2 enable / disable

Toggle pagination on or off.

=cut

sub enable {
    my ($self) = @_;
    $self->{pagination_enabled} = 1;
    $self->{line_count} = 0;
    return $self;
}

sub disable {
    my ($self) = @_;
    $self->{pagination_enabled} = 0;
    return $self;
}

=head2 enabled

Return current pagination enabled state.

=cut

sub enabled { $_[0]->{pagination_enabled} }

=head2 line_count

Get/set current line count.

=cut

sub line_count {
    my ($self, $val) = @_;
    $self->{line_count} = $val if defined $val;
    return $self->{line_count};
}

=head2 increment_lines($n)

Add $n to the line counter (default 1).

=cut

sub increment_lines {
    my ($self, $n) = @_;
    $n //= 1;
    $self->{line_count} += $n;
}

=head2 track_line($line)

Record a line for page navigation and increment counter.

=cut

sub track_line {
    my ($self, $line) = @_;
    push @{$self->{current_page}}, $line;
    $self->{line_count}++;
}

=head2 threshold

Get the pagination threshold (lines per page).

=cut

sub threshold {
    my ($self) = @_;
    my $ui = $self->{ui};
    return ($ui->{terminal_height} // 24) - 2;
}

=head2 should_trigger(%opts)

Check if pagination should fire.

The C<_tools_invoked_this_request> flag on the UI is always checked. If
the model is actively calling tools, pagination is suppressed so the user
does not have to press space during tool workflows. The flag persists
across iterations of a multi-step tool workflow until the next user input.

Options:

=over 4

=item force - if true, bypass pagination_enabled check

=back

=cut

sub should_trigger {
    my ($self, %opts) = @_;

    return 0 unless $self->{is_terminal} // (-t STDIN);
    return 0 unless $self->{pagination_enabled} || $opts{force};

    # Tool invocation always suppresses pagination - the model is actively
    # working and the user shouldn't have to press space during streaming
    # or tool output. This applies to both streaming (agent text) and
    # non-streaming (tool output) paths. The flag persists across iterations
    # of a tool workflow until the next user input.
    return 0 if $self->{ui}{_tools_invoked_this_request};

    return 1 if $self->{line_count} >= $self->threshold();
    return 0;
}

=head2 save_page

Save the current page buffer before pausing.

=cut

sub save_page {
    my ($self) = @_;
    push @{$self->{pages}}, [@{$self->{current_page}}];
    $self->{page_index} = scalar(@{$self->{pages}}) - 1;
}

=head2 reset_page

Clear line count and current page after pagination continues.

=cut

sub reset_page {
    my ($self) = @_;
    $self->{line_count} = 0;
    $self->{current_page} = [];
}

=head2 pause($streaming)

Pause for user input during inline pagination.

In streaming mode: simple prompt, any key continues.
In non-streaming mode: arrow key navigation between pages.

Returns: 'Q' to quit output, any other key to continue.

=cut

sub pause {
    my ($self, $streaming) = @_;
    $streaming ||= 0;
    my $ui = $self->{ui};

    # Refresh terminal size before pagination
    $ui->refresh_terminal_size();

    my $show_hint    = !$self->{_pagination_hint_shown};
    my $hint_shown   = 0;
    my $total_pages  = scalar(@{$self->{pages}}) || 1;
    my $current      = ($self->{page_index} || 0) + 1;

    if ($streaming) {
        # Show hint line if theme provides one and we haven't shown it yet
        if ($show_hint) {
            my $hint = $ui->{theme_mgr}->get_pagination_hint(1);
            if (defined $hint && $hint ne '') {
                print $hint . "\n";
                $hint_shown = 1;
            }
            $self->{_pagination_hint_shown} = 1;
        }

        my $prompt = $ui->{theme_mgr}->get_pagination_prompt($current, 1, 0, 1);
        print $prompt;

        my $key = ReadKey(0);

        # Clear prompt (and hint line above if one was shown)
        if ($hint_shown) {
            print "\e[2K";
            print "\e[" . $ui->{terminal_width} . "D";
            print "\e[1A";
            print "\e[2K";
        } else {
            print "\e[2K\e[" . $ui->{terminal_width} . "D";
        }

        $key = uc($key) if $key;
        return $key || 'C';
    }

    # Non-streaming: full arrow navigation
    while (1) {
        if ($show_hint) {
            my $hint = $ui->{theme_mgr}->get_pagination_hint(0);
            if (defined $hint && $hint ne '') {
                print $hint . "\n";
                $hint_shown = 1;
            }
            $self->{_pagination_hint_shown} = 1;
            $show_hint = 0;
        }

        my $prompt = $ui->{theme_mgr}->get_pagination_prompt(
            $current, $total_pages, ($total_pages > 1), 0
        );
        print $prompt;

        my $key = ReadKey(0);

        # Arrow key handling
        if ($key eq "\e") {
            my $seq = ReadKey(0) . ReadKey(0);

            print "\e[2K\e[" . $ui->{terminal_width} . "D";

            if ($seq eq '[A' && $self->{page_index} > 0) {
                $self->{page_index}--;
                $current = $self->{page_index} + 1;
                $ui->redraw_page();
                next;
            }
            elsif ($seq eq '[B' && $self->{page_index} < $total_pages - 1) {
                $self->{page_index}++;
                $current = $self->{page_index} + 1;
                $ui->redraw_page();
                next;
            }
        }

        # Clear prompt
        if ($hint_shown) {
            print "\e[2K";
            print "\e[" . $ui->{terminal_width} . "D";
            print "\e[1A";
            print "\e[2K";
        } else {
            print "\e[2K\e[" . $ui->{terminal_width} . "D";
        }

        $key = uc($key) if $key;
        return $key || 'C';
    }
}

=head2 display_list($title, \@items, $formatter)

Fullscreen paginated list display using alternate screen buffer.

Arguments:
- $title: Header text
- $items: Arrayref of items
- $formatter: Optional coderef($item, $index) returning formatted string

=cut

sub display_list {
    my ($self, $title, $items, $formatter) = @_;
    my $ui = $self->{ui};

    $ui->refresh_terminal_size();
    $formatter ||= sub { return $_[0] };

    my $total = scalar @$items;
    if ($total == 0) {
        $ui->display_system_message("No items to display");
        return;
    }

    # Format once up front: the frame width tracks the widest rendered
    # row, so a short list gets a short frame instead of a rule that
    # trails off past the content.
    my @rendered = map { '  ' . $formatter->($items->[$_], $_) } 0 .. $total - 1;

    $self->_paginate(
        title   => $title,
        total   => $total,
        width   => $self->_frame_width(\@rendered),
        render  => sub {
            my ($start, $end) = @_;
            print $rendered[$_], "\n" for $start .. $end;
        },
        summary => "Total: $total items",
    );
}

=head2 display_content($title, \@lines, $filepath)

Fullscreen paginated content display (file viewer).

Arguments:
- $title: Header text
- $lines: Arrayref of content lines
- $filepath: Optional filepath shown in footer

=cut

sub display_content {
    my ($self, $title, $lines, $filepath) = @_;
    my $ui = $self->{ui};

    $ui->refresh_terminal_size();

    my $total_lines = scalar @$lines;
    my $summary = "$total_lines lines";
    $summary .= " | $filepath" if $filepath;

    $self->_paginate(
        title    => $title,
        total    => $total_lines,
        width    => $self->_frame_width($lines),
        render   => sub {
            my ($start, $end) = @_;
            print $lines->[$_], "\n" for $start .. $end;
        },
        summary  => $summary,
        status_of => sub {
            my ($start, $end, $total) = @_;
            my $status = sprintf("Lines %d-%d of %d", $start + 1, $end + 1, $total);
            $status .= " | $filepath" if $filepath;
            return $status;
        },
    );
}

=head2 _frame_width(\@lines) (Internal)

Width of the header and footer rules: the widest rendered row, clamped
to the terminal (a rule as wide as the terminal wraps and pushes every
page down a line) and to a readable floor so a list of three-word rows
does not get a stub frame.

ANSI sequences are stripped before measuring, so colour codes do not
count as columns.

=cut

sub _frame_width {
    my ($self, $lines) = @_;

    my $ui  = $self->{ui};
    my $max = ($ui->{terminal_width} || 80) - 1;
    $max = 120 if $max > 120;
    $max = 40  if $max < 40;

    my $ansi = $ui->{ansi};
    my $widest = 0;
    for my $line (@$lines) {
        next unless defined $line && length $line;
        my $plain = $ansi ? $ansi->strip_ansi($line) : $line;
        $plain =~ s/\e\[[0-9;?]*[A-Za-z]//g unless $ansi;
        for my $part (split /\n/, $plain) {
            my $w = display_width($part);
            $widest = $w if $w > $widest;
        }
    }

    $widest = 40 if $widest < 40;
    my $width = $widest > $max ? $max : $widest;
    log_debug('PaginationManager',
        "frame width $width (widest=$widest max=$max terminal="
        . ($ui->{terminal_width} // '?') . ")");
    return $width;
}

1;

=head2 _paginate(%args) (Internal)

Shared frame-and-page engine behind C<display_list> and
C<display_content>. Both render the same header rule, body, and footer
so a paged list and a paged file look like the same UI.

Arguments:
- title: header text
- total: number of rows
- render: coderef($start, $end) that prints rows C<$start..$end>
- summary: footer text used when the whole thing fits on one page
- status_of: optional coderef($start, $end, $total) for the paged footer;
  defaults to C<Showing a-b of N>

Non-interactive callers get the entire body followed by the summary
footer. Interactive callers get the alternate-screen pager.

=cut

sub _paginate {
    my ($self, %args) = @_;
    my $ui    = $self->{ui};
    my $title = $args{title} // '';
    my $total = $args{total} // 0;
    my $render = $args{render} || sub { };
    my $status_of = $args{status_of} || sub {
        my ($start, $end, $count) = @_;
        return sprintf("Showing %d-%d of %d", $start + 1, $end + 1, $count);
    };

    my $rule = box_char('hhorizontal') x ($args{width} // 54);
    my $page_size = $self->_page_size(0);

    my $total_pages = int(($total + $page_size - 1) / $page_size);
    $total_pages = 1 if $total_pages < 1;

    my $is_interactive = -t STDIN;

    if (!$is_interactive || $total <= $page_size) {
        print "\n", $rule, "\n";
        print $ui->colorize($title, 'DATA'), "\n";
        print $rule, "\n\n";
        $render->(0, $total - 1) if $total;
        print "\n", $rule, "\n";
        print $ui->colorize($args{summary} // '', 'DIM'), "\n\n";
        return;
    }

    my $current_page = 0;
    my $show_hint = !$self->{_pagination_hint_shown};
    $page_size = $self->_page_size($show_hint);
    $total_pages = int(($total + $page_size - 1) / $page_size);
    $total_pages = 1 if $total_pages < 1;

    print "\e[?1049h";
    while (1) {
        my $start = $current_page * $page_size;
        my $end   = $start + $page_size - 1;
        $end = $total - 1 if $end >= $total;

        print "\e[2J\e[H";
        print "\n", $rule, "\n";
        print $ui->colorize($title, 'DATA'), "\n";
        print $rule, "\n\n";
        $render->($start, $end);
        print "\n", $rule, "\n";
        print $ui->colorize($status_of->($start, $end, $total), 'DIM'), "\n";

        if ($show_hint) {
            my $hint = $ui->{theme_mgr}->get_pagination_hint(0);
            print $hint . "\n" if defined $hint && $hint ne '';
            $self->{_pagination_hint_shown} = 1;
            $show_hint = 0;
        }

        print $ui->{theme_mgr}->get_pagination_prompt(
            $current_page + 1, $total_pages, ($total_pages > 1), 0
        );

        my $action = $self->_read_page_key($current_page, $total_pages);
        last if $action eq 'quit';
        if ($action eq 'prev') {
            $current_page--;
            next;
        }
        if ($action eq 'next') {
            $current_page++;
            next;
        }

        last if $current_page >= $total_pages - 1;
        $current_page++;
    }

    ReadMode('restore');
    print "\e[?1049l";
}

=head2 _page_size($show_hint) (Internal)

Rows of body that fit on one screen.

The frame costs a fixed number of rows around the body: blank, rule,
title, rule, blank (5), then blank, rule, status (3), plus the
first-page hint (1, optional) and the key prompt (1). A page that does
not reserve all of them scrolls the frame by a line and desynchronises
the status line, which is what makes a pager look like it is flickering.

Returns: body rows, never fewer than 10.

=cut

sub _page_size {
    my ($self, $show_hint) = @_;

    my $chrome = 9 + ($show_hint ? 1 : 0);
    my $rows = $self->{ui}{terminal_height} || 24;
    my $page_size = $rows - $chrome;
    $page_size = 10 if $page_size < 10;
    return $page_size;
}

=head2 _read_page_key($current_page, $total_pages) (Internal)

Read one pager keystroke and translate it into an action.

Returns: C<'quit'>, C<'prev'>, C<'next'>, or C<'stay'>.

=cut

sub _read_page_key {
    my ($self, $current_page, $total_pages) = @_;

    ReadMode('cbreak');
    my $key = ReadKey(0);

    if (!defined $key) {
        ReadMode('normal');
        return 'quit';
    }
    if ($key eq "\e") {
        my $seq = ReadKey(0) . ReadKey(0);
        ReadMode('normal');
        print "\e[2K\e[" . ($self->{ui}{terminal_width} || 80) . "D";
        return 'prev' if $seq eq '[A' && $current_page > 0;
        return 'next' if $seq eq '[B' && $current_page < $total_pages - 1;
        return 'quit';
    }

    ReadMode('normal');
    return 'quit' if $key =~ /^[qQ]$/;
    return 'stay';
}

__END__

=head1 SEE ALSO

L<CLIO::UI::Chat> - parent module that delegates pagination

=cut

1;
