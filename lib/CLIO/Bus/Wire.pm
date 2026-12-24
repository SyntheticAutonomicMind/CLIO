# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Wire;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use Exporter 'import';
use Time::HiRes qw(time);

use CLIO::Util::JSON qw(encode_json decode_json);
use CLIO::Util::UUID qw(uuid_v4);
use CLIO::Security::InvisibleCharFilter;

our @EXPORT_OK = qw(
    from_wire to_wire new_message
    normalize_id clean_id kind_or_default
    BUS_KINDS WIRE_FIELDS
);

=head1 NAME

CLIO::Bus::Wire - The inter-agent bus message envelope

=head1 DESCRIPTION

The envelope is a plain JSON message:

    { id, from, to, text, sent_at, in_reply_to, thread, kind }

`from`/`to` are peer identities, `id` is the message id, `kind` says what
sort of message it is (see L</BUS_KINDS>), and `in_reply_to`/`thread` carry
the conversation thread. Any peer that can POST this shape to an inbox and
check a bearer token can join a CLIO bus - this module is the single
definition both the default adapter and the store use.

Validation lives at the boundary so nothing downstream checks fields that
should already be true:

  - `id`: `[A-Za-z0-9_-]`, 1-64 chars, generated when absent
  - `from`, `to`: identity shape, lowercased, `[a-z0-9_-]`, 1-48 chars
  - `text`: required, stripped, invisible characters removed, bounded
  - `sent_at`: wall clock seconds (float), defaults to now

=cut

#: Message kinds. `message` is the default and what a peer that does not send
#: a kind means. The rest are the kinds a manager acts on differently:
#:   informational - a report; an ack or nothing is a fine answer
#:   guidance      - a direction; may need a reply to clarify/plan/design
#:   question      - a question expecting an answer
#:   completion    - a task finished (sub-agent, remote agent)
#:   blocked       - a task cannot proceed
#:   ack           - a short acknowledgement, threaded on what it answers
our @BUS_KINDS = qw(
    message informational guidance question completion blocked ack
);
my %KNOWN_KIND = map { $_ => 1 } @BUS_KINDS;

our @WIRE_FIELDS = qw(id from to text sent_at in_reply_to thread kind);

my $MAX_IDENTITY_LEN = 48;
my $MAX_ID_LEN        = 64;

#: Refuse a message body larger than this. A peer is authenticated, but a
#: buggy or looping peer must not be able to fill the store or blow the
#: context window with one payload.
our $MAX_TEXT_BYTES = 1024 * 1024;

=head2 normalize_id($raw)

The identity shape used for `from`/`to`: lowercased, `[a-z0-9_-]`, capped at
48 characters.

Returns the cleaned identity (possibly the empty string, which the caller
treats as "missing").

=cut

sub normalize_id {
    my ($raw) = @_;
    my $s = defined $raw ? "$raw" : '';
    $s =~ s/^\s+|\s+$//g;
    $s = lc $s;
    $s =~ s/[^a-z0-9_-]//g;
    $s = substr($s, 0, $MAX_IDENTITY_LEN);
    return $s;
}

=head2 clean_id($raw)

The message-id shape: `[A-Za-z0-9_-]`, capped at 64 (case preserved).

Returns the cleaned id (possibly the empty string).

=cut

sub clean_id {
    my ($raw) = @_;
    my $s = defined $raw ? "$raw" : '';
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/[^A-Za-z0-9_-]//g;
    $s = substr($s, 0, $MAX_ID_LEN);
    return $s;
}

=head2 kind_or_default($raw)

Map a kind onto the known set. An absent, empty or unrecognised kind reads as
`message` so a peer sending something new is not refused.

=cut

sub kind_or_default {
    my ($raw) = @_;
    my $k = defined $raw ? lc("$raw") : '';
    $k =~ s/^\s+|\s+$//g;
    return $KNOWN_KIND{$k} ? $k : 'message';
}

=head2 from_wire($payload, %opts)

Parse one posted JSON body into a message hashref. Dies with a message on
anything malformed.

Options:
  direction - 'in' (default) or 'out'
  self_id   - this instance's identity; when given, `from` must not be
              self_id and `to` must be self_id

A broadcast is an outbound fan-out, not a wire address: the identity
normaliser strips `*`, so the wire only ever carries a peer id.
`new_message()` still accepts `to => '*'` as the outbound addressing token.

Returns: hashref with the message fields plus `direction`, `delivered_at`,
`attempts`, `last_error`.

=cut

sub from_wire {
    my ($payload, %opts) = @_;

    my $direction = $opts{direction} || 'in';
    my $self_id   = defined $opts{self_id} ? normalize_id($opts{self_id}) : undef;

    croak "message must be an object" unless ref($payload) eq 'HASH';

    my $text = defined $payload->{text} ? "$payload->{text}" : '';
    $text =~ s/^\s+|\s+$//g;
    croak "text is required" unless length $text;

    # Untrusted text, before it can reach a model or the transcript. The
    # filter is about invisible payloads, not about the sender.
    $text = CLIO::Security::InvisibleCharFilter::filter_invisible_chars($text);
    croak "text is required" unless length $text;
    croak "text is too long" if length($text) > $MAX_TEXT_BYTES;

    my $from_id = normalize_id($payload->{from});
    my $to_id   = normalize_id($payload->{to});
    croak "from and to are required" unless length $from_id && length $to_id;

    my $id = clean_id($payload->{id});
    if (!length $id) {
        $id = uuid_v4();
        $id =~ s/-//g;
    }

    if ($self_id) {
        croak "a message from this instance cannot be its own inbox"
            if $direction eq 'in' && $from_id eq $self_id;
        croak "message is addressed to '$to_id', not '$self_id'"
            if $direction eq 'in' && $to_id ne $self_id;
    }

    my $sent_at = $payload->{sent_at};
    $sent_at = (defined $sent_at && $sent_at =~ /^\d+(?:\.\d+)?$/)
        ? 0 + $sent_at
        : time();

    return {
        id           => $id,
        from         => $from_id,
        to           => $to_id,
        text         => $text,
        sent_at      => $sent_at,
        in_reply_to  => _maybe_id($payload->{in_reply_to}),
        thread       => _maybe_id($payload->{thread}),
        kind         => kind_or_default($payload->{kind}),
        direction    => $direction,
        delivered_at => undef,
        attempts     => 0,
        last_error   => '',
    };
}

=head2 to_wire($message)

The payload one instance posts to a peer's inbox.

=cut

sub to_wire {
    my ($msg) = @_;
    croak "message must be a hashref" unless ref($msg) eq 'HASH';

    my %wire = (
        id      => $msg->{id},
        from    => $msg->{from},
        to      => $msg->{to},
        text    => $msg->{text},
        sent_at => 0 + $msg->{sent_at},
        kind    => kind_or_default($msg->{kind}),
    );
    $wire{in_reply_to} = $msg->{in_reply_to} if defined $msg->{in_reply_to};
    $wire{thread}      = $msg->{thread}      if defined $msg->{thread};
    return \%wire;
}

=head2 new_message(%args)

Build an outbound message with a fresh id and a wall-clock `sent_at`.
`thread` defaults to `in_reply_to` when omitted.

Required: from, to, text. Optional: id, sent_at, in_reply_to, thread, kind,
direction. `to => '*'` is the outbound broadcast token - the caller fans it
out into one copy per peer (fresh id each) before `to_wire()`.

=cut

sub new_message {
    my (%args) = @_;

    my $from_id = normalize_id($args{from});
    my $to_raw  = defined $args{to} ? "$args{to}" : '';
    $to_raw =~ s/^\s+|\s+$//g;
    my $to_id = $to_raw eq '*' ? '*' : normalize_id($to_raw);
    croak "from and to are required" unless length $from_id && length $to_id;

    my $text = defined $args{text} ? "$args{text}" : '';
    $text =~ s/^\s+|\s+$//g;
    croak "text is required" unless length $text;
    croak "text is too long" if length($text) > $MAX_TEXT_BYTES;

    my $in_reply_to = _maybe_id($args{in_reply_to});
    my $thread      = _maybe_id($args{thread});
    $thread = $in_reply_to if !defined $thread && defined $in_reply_to;

    my $id = clean_id($args{id});
    if (!length $id) {
        $id = uuid_v4();
        $id =~ s/-//g;
    }

    return {
        id           => $id,
        from         => $from_id,
        to           => $to_id,
        text         => $text,
        sent_at      => defined $args{sent_at} ? 0 + $args{sent_at} : time(),
        in_reply_to  => $in_reply_to,
        thread       => $thread,
        kind         => kind_or_default($args{kind}),
        direction    => $args{direction} || 'out',
        delivered_at => undef,
        attempts     => 0,
        last_error   => '',
    };
}

sub _maybe_id {
    my ($value) = @_;
    return undef unless defined $value && length "$value";
    my $cleaned = clean_id($value);
    return length($cleaned) ? $cleaned : undef;
}

1;
