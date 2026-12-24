# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Store;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use Fcntl qw(LOCK_EX LOCK_SH LOCK_UN);
use File::Path qw(make_path);
use Time::HiRes qw(time);

use CLIO::Util::JSON qw(encode_json decode_json);

=head1 NAME

CLIO::Bus::Store - Durable inbox/outbox for the inter-agent bus

=head1 DESCRIPTION

An append-only JSONL log, one record per line, last line per message id
wins. A state change (delivered, attempt) is another append, so the file is
never rewritten and a crash mid-write can lose at most the last line, not
the store.

The store is the record, the wire is best-effort: an outbound message is
written before the first delivery attempt and stays pending until the peer
acknowledges it, and an inbound message is written before it becomes a turn
and stays pending until the turn has run. Duplicate delivery is a no-op by
id.

=cut

sub new {
    my ($class, %args) = @_;
    my $path = $args{path} or croak "path required";

    my $self = bless {
        path     => $path,
        messages => {},
        order    => [],
        seq      => {},
        next_seq => 0,
        _offset  => 0,
    }, $class;

    $self->_load;
    return $self;
}

sub _load {
    my ($self) = @_;
    my $path = $self->{path};
    return unless -e $path;

    open my $fh, '<:raw', $path
        or croak "cannot read $path: $!";
    my $chunk = do { local $/; <$fh> };
    close $fh;
    $chunk = '' unless defined $chunk;

    $self->_ingest($chunk);
    $self->{_offset} = length($chunk);
}

=head2 refresh()

Read any records appended to the file since this Store last read (or wrote)
it. A Store is opened by more than one process - the service delivers, the
tool and the command handler queue - so the in-memory view must be re-synced
before a read decides what is pending.

Returns: the number of new records seen.

=cut

sub refresh {
    my ($self) = @_;
    my $path = $self->{path};
    return 0 unless -e $path;

    my $size = -s $path;
    my $offset = $self->{_offset} || 0;
    return 0 if !defined $size || $size <= $offset;

    open my $fh, '<:raw', $path or return 0;
    seek($fh, $offset, 0);
    my $chunk = do { local $/; <$fh> };
    close $fh;
    $chunk = '' unless defined $chunk;

    my $last_nl = rindex($chunk, "\n");
    return 0 if $last_nl < 0;
    my $consumed = substr($chunk, 0, $last_nl + 1);
    $self->{_offset} = $offset + length($consumed);

    return $self->_ingest($consumed);
}

sub _ingest {
    my ($self, $chunk) = @_;
    my $seen = 0;
    for my $line (split /\n/, $chunk) {
        next unless length $line;
        my $m = eval { decode_json($line) };
        next unless ref($m) eq 'HASH' && defined $m->{id} && length $m->{id};
        $self->_remember($m);
        $seen++;
    }
    return $seen;
}

# A state change is an append of the whole message; the last line for an id
# wins and the id keeps its first-seen position for ordering.
sub _remember {
    my ($self, $msg) = @_;
    my $id = $msg->{id};
    if (!exists $self->{seq}{$id}) {
        push @{ $self->{order} }, $id;
        $self->{seq}{$id} = ++$self->{next_seq};
    }
    $self->{messages}{$id} = $msg;
}

sub _append {
    my ($self, $msg) = @_;
    my $path = $self->{path};

    (my $dir = $path) =~ s{/[^/]+$}{};
    make_path($dir) if length($dir) && !-d $dir;

    open my $fh, '>>:encoding(UTF-8)', $path
        or croak "cannot append to $path: $!";
    flock($fh, LOCK_EX) or croak "cannot lock $path: $!";
    print $fh encode_json($msg), "\n";
    $fh->flush if $fh->can('flush');
    close $fh;

    # Our own write moved the file forward; the next refresh() must not
    # re-read it as if another process had appended it.
    my @st = stat($path);
    $self->{_offset} = $st[7] if @st;

    $self->_remember($msg);
}

=head2 add($message)

Insert a message. Returns 1 when the id is new, 0 when it already exists.

Idempotent on purpose: at-least-once delivery means the same message can
arrive twice, and the second arrival must not become a second row or a
second turn.

=cut

sub add {
    my ($self, $msg) = @_;
    croak "message must be a hashref" unless ref($msg) eq 'HASH';
    my $id = $msg->{id};
    croak "message id required" unless defined $id && length $id;
    return 0 if exists $self->{messages}{$id};
    $self->_append($msg);
    return 1;
}

=head2 get($id)

The current state of one message, or undef.

=cut

sub get {
    my ($self, $id) = @_;
    return $self->{messages}{$id};
}

=head2 pending($direction, $limit)

Messages of one direction (`in` or `out`) that are not delivered yet,
oldest first: by `sent_at`, then first-seen order for the tie a float
timestamp leaves.

=cut

sub pending {
    my ($self, $direction, $limit) = @_;
    $limit ||= 50;

    my @rows = grep { ($_->{direction} || '') eq $direction && !defined $_->{delivered_at} }
        values %{ $self->{messages} };

    @rows = sort {
        ($a->{sent_at} <=> $b->{sent_at})
            || ($self->{seq}{ $a->{id} } <=> $self->{seq}{ $b->{id} })
    } @rows;

    splice(@rows, $limit) if @rows > $limit;
    return \@rows;
}

=head2 recent($limit)

Every message this instance has sent or received, newest first.

=cut

sub recent {
    my ($self, $limit) = @_;
    $limit ||= 100;

    my @rows = values %{ $self->{messages} };
    @rows = sort {
        ($b->{sent_at} <=> $a->{sent_at})
            || ($self->{seq}{ $b->{id} } <=> $self->{seq}{ $a->{id} })
    } @rows;

    splice(@rows, $limit) if @rows > $limit;
    return \@rows;
}

=head2 mark_delivered($id, $at)

Record the peer's acknowledgement (outbound) or that the turn ran (inbound).

=cut

sub mark_delivered {
    my ($self, $id, $at) = @_;
    my $m = $self->get($id) or return 0;
    my %next = (%$m, delivered_at => (defined $at ? 0 + $at : time()), last_error => '');
    $self->_append(\%next);
    return 1;
}

=head2 mark_attempt($id, $error)

Record a failed attempt. The error is bounded to 500 characters so a peer's
stack trace cannot grow the log without limit.

=cut

sub mark_attempt {
    my ($self, $id, $error) = @_;
    my $m = $self->get($id) or return 0;
    my $err = defined $error ? "$error" : '';
    $err = substr($err, 0, 500);
    my %next = (
        %$m,
        attempts   => ($m->{attempts} || 0) + 1,
        last_error => $err,
    );
    $self->_append(\%next);
    return 1;
}

=head2 count()

Total number of messages held.

=cut

sub count {
    my ($self) = @_;
    return scalar keys %{ $self->{messages} };
}

1;
