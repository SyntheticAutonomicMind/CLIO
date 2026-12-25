# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Format;

use strict;
use warnings;
use utf8;

=head1 NAME

CLIO::Bus::Format - The one wording for bus events

=head1 DESCRIPTION

Every bus event - a peer message arriving, a send, an acknowledge, an inbox
listing, a status check - is shown with the same label and the same shape:

    ∙ MESSAGE BUS -> new from mandy (question) 1/5
        <the peer's text>

The label is C<MESSAGE BUS>. The breadcrumb after the arrow is the headline
built here. The transcript line is put together by Chat from that headline,
and the text the model receives (the peer message pointer and the bus_*
tool results) is built from the same headline, so a person reading the
terminal and the model reading its context see the same words for the same
event.

Headlines are lower case after the arrow, matching every other tool
description ("read lib/foo.pm", "searching git history").

=cut

my $LABEL = 'MESSAGE BUS';

# The sentence that opens the hint we append to a peer message.
my $HINT_PREFIX = 'Peer message (not the user).';

=head2 label

The inline label of every bus line.

=cut

sub label { return $LABEL }

=head2 short_id($id)

The id shortened to fit a transcript line.

Arguments: $id - message id (may be undef)
Returns: the first 12 characters of the id, or '' when there is no id.

Use the full id when acknowledging; this is for display only.

=cut

sub short_id {
    my ($id) = @_;
    return '' unless defined $id;
    $id = "$id";
    return length($id) > 12 ? substr($id, 0, 12) : $id;
}

=head2 inbound_headline(%args)

The headline for an arriving peer message.

Arguments:
- from: peer id
- kind: message kind (question, guidance, informational, ...)
- index, total: position in the batch delivered together (total > 1 only)

Returns: e.g. "new from mandy (question) 1/5"

=cut

sub inbound_headline {
    my (%a) = @_;

    my $from = $a{from} || 'peer';
    my $kind = $a{kind};
    $kind = 'message' unless defined $kind && length $kind;

    my $headline = "new from $from ($kind)";
    if ($a{total} && $a{total} > 1 && defined $a{index}) {
        $headline .= " $a{index}/$a{total}";
    }
    return $headline;
}

=head2 reply_hint($peer)

The hint appended to a peer message the model receives: it is a peer, not
the user, and here is how to answer it.

=cut

sub reply_hint {
    my ($peer) = @_;
    $peer = 'the peer' unless defined $peer && length $peer;
    return sprintf(
        '%s Reply with bus_send(peer: "%s", text: "..."), acknowledge with '
        . 'bus_acknowledge, or ignore it.',
        $HINT_PREFIX, $peer
    );
}

=head2 inbound_block(%args)

The text the model receives for one arriving peer message.

Arguments: from, kind, text, index, total (as inbound_headline)

Returns: "[MESSAGE BUS] new from mandy (question)\n<text>\n\n<hint>"

=cut

sub inbound_block {
    my (%a) = @_;

    my $text = defined $a{text} ? "$a{text}" : '';
    return '[' . $LABEL . '] ' . inbound_headline(%a) . "\n"
        . $text . "\n\n"
        . reply_hint($a{from} || 'peer');
}

=head2 sent_headline($peer, $delivered)

The headline for a send: "sent to mandy (delivered)" or "queued for mandy
(pending)".

=cut

sub sent_headline {
    my ($peer, $delivered) = @_;
    return $delivered
        ? "sent to $peer (delivered)"
        : "queued for $peer (pending)";
}

=head2 ack_headline($peer, $id)

The headline for an acknowledge: "acknowledged mandy (4c3e951086bc)".

=cut

sub ack_headline {
    my ($peer, $id) = @_;
    return "acknowledged $peer (" . short_id($id) . ")";
}

=head2 ack_pending_headline($peer)

The headline for an acknowledge that did not reach the peer yet.

=cut

sub ack_pending_headline {
    my ($peer) = @_;
    return "queued an ack for $peer (pending)";
}

=head2 inbox_headline($count)

The headline for an inbox listing: "inbox: 3 messages" or "inbox: empty".

=cut

sub inbox_headline {
    my ($count) = @_;
    return 'inbox: empty' unless $count;
    return 'inbox: ' . $count . ($count == 1 ? ' message' : ' messages');
}

=head2 inbox_row(%args)

One inbound message as a list row.

Arguments: index, total, from, kind, id, text

Returns: "  1/3  mandy (question)  4c3e951086bc: <text>"

=cut

sub inbox_row {
    my (%a) = @_;

    my $row = sprintf('%d/%d  %s (%s)  %s',
        $a{index} || 1, $a{total} || 1,
        $a{from} || 'peer', $a{kind} || 'message', $a{id} || '?');

    my $text = defined $a{text} ? "$a{text}" : '';
    $text =~ s/\s+/ /g;
    $text =~ s/^\s+|\s+$//g;
    $row .= ": $text" if length $text;

    return '  ' . $row;
}

=head2 history_headline($count)

The headline for a history listing: "history: 5 messages" or "history:
empty".

=cut

sub history_headline {
    my ($count) = @_;
    return 'history: empty' unless $count;
    return 'history: ' . $count . ($count == 1 ? ' message' : ' messages');
}

=head2 history_row(%args)

One message as a history row.

Arguments: index, total, direction ('in'/'out'), peer, kind, id, text,
pending

Returns: "  1/3  -> mandy (message)  4c3e951086bc: <text> [pending]"

=cut

sub history_row {
    my (%a) = @_;

    my $out = (($a{direction} || '') eq 'out');
    my $row = sprintf('%d/%d  %s %s (%s)  %s',
        $a{index} || 1, $a{total} || 1,
        $out ? '->' : '<-',
        $a{peer} || '?', $a{kind} || 'message', $a{id} || '?');

    my $text = defined $a{text} ? "$a{text}" : '';
    $text =~ s/\s+/ /g;
    $text =~ s/^\s+|\s+$//g;
    $row .= ": $text" if length $text;
    $row .= ' [pending]' if $a{pending};

    return '  ' . $row;
}

=head2 peers_headline($ids)

The headline for a peer listing: "peers: mandy" or "peers: none".

=cut

sub peers_headline {
    my ($ids) = @_;
    return 'peers: ' . (($ids && @$ids) ? join(', ', @$ids) : 'none');
}

=head2 status_headline(%args)

The headline for a status check.

Arguments: identity, listen, peers (arrayref), in, out, pending

Returns: "identity clio, listening on 127.0.0.1:8199, peers: mandy, 3 in /
5 out / 1 pending"

=cut

sub status_headline {
    my (%a) = @_;

    my $peers = ($a{peers} && @{$a{peers}}) ? join(', ', @{$a{peers}}) : 'none';
    return sprintf('identity %s, listening on %s, peers: %s, %d in / %d out / %d pending',
        ($a{identity} || '?'), ($a{listen} || '?'), $peers,
        ($a{in} || 0), ($a{out} || 0), ($a{pending} || 0));
}

1;
