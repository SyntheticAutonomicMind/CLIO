# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Tools::BusOperations;

use strict;
use warnings;
use utf8;

use CLIO::Core::Logger qw(log_debug log_warning);
use parent 'CLIO::Tools::Tool';

use CLIO::Bus::Config;
use CLIO::Bus::Store;
use CLIO::Bus::Adapter;
use CLIO::Bus::Format;
use CLIO::Bus::Wire qw(new_message normalize_id);

=head1 NAME

CLIO::Tools::BusOperations - Talk to peers on the inter-agent bus

=head1 DESCRIPTION

The model-facing surface for the bus: send a message to a peer, read the
inbox, acknowledge a message, see history and status.

Operations (each published as its own callable - bus_send, bus_inbox,
bus_acknowledge, bus_history, bus_status, bus_peers):

  send         peer, text [kind, in_reply_to, thread]
  inbox        [limit]
  acknowledge  id
  history      [peer, limit]
  status       -
  peers        -

Peers are a separate namespace from sub-agents (agent_operations): a peer is
an external participant on the bus, not a process this session spawned.

=cut

sub new {
    my ($class, %opts) = @_;

    return $class->SUPER::new(
        name => 'bus_operations',
        description => <<'EOF',
Talk to peers on the inter-agent bus (another AI or another CLIO instance).

Each operation is published as its own callable: bus_send, bus_inbox,
bus_acknowledge, bus_history, bus_status, bus_peers.

A peer message arrives unprompted with the peer's text inline. You decide
what to do with it:
- reply with bus_send(peer: "<peer>", text: "...") - optionally set kind
- acknowledge with bus_acknowledge(id: "<message id>") - a short threaded ack
- or do nothing. Silence is a valid answer (informational messages often
  need no reply).

MESSAGE KINDS (kind field):
  message        default, a plain message
  informational  a report - an ack or nothing is usually right
  guidance       a direction - may need a reply to clarify, plan or design
  question       expects an answer
  completion     a task finished
  blocked        a task cannot proceed
  ack            a short acknowledgement

A peer is not a sub-agent: do NOT use agent_operations for it, and do NOT
relay sub-agent traffic to a peer unless the person asks you to.

Peer names come from bus_peers config (/bus peers shows them).
EOF
        supported_operations => [qw(send inbox acknowledge history status peers)],
        debug => $opts{debug} || 0,
    )->_init_display_name;
}

# Every bus callable - bus_send, bus_inbox, bus_acknowledge - is shown as
# MESSAGE BUS, so an action on the bus reads the same in the transcript as a
# message arriving on it.
sub _init_display_name {
    my ($self) = @_;
    $self->{display_name} = CLIO::Bus::Format::label();
    return $self;
}

sub dispatch_table {
    return {
        send        => '_dispatch_send',
        inbox       => '_dispatch_inbox',
        acknowledge => '_dispatch_acknowledge',
        history     => '_dispatch_history',
        status      => '_dispatch_status',
        peers       => '_dispatch_peers',
    };
}

sub operation_contract {
    return {
        send        => { required => [qw(peer text)],
                         properties => [qw(peer text kind in_reply_to thread)] },
        inbox       => { required => [],
                         properties => [qw(limit)] },
        acknowledge => { required => [qw(id)],
                         properties => [qw(id)] },
        history     => { required => [],
                         properties => [qw(peer limit)] },
        status      => { required => [],
                         properties => [] },
        peers       => { required => [],
                         properties => [] },
    };
}

sub operation_summaries {
    return {
        send        => 'Send a message to a peer on the bus',
        inbox       => 'Read recent inbound peer messages',
        acknowledge => 'Send a short ack to the peer for one message',
        history     => 'Show recent bus traffic, both directions',
        status      => 'Show the bus state: identity, peers, traffic',
        peers       => 'List configured peers',
    };
}

sub get_additional_parameters {
    return {
        peer => {
            type        => 'string',
            description => '[REQUIRED for send, optional filter for history] Peer id, e.g. "peer-a" (see bus_peers).',
        },
        text => {
            type        => 'string',
            description => '[REQUIRED for send] Message text to send.',
        },
        kind => {
            type        => 'string',
            enum        => [qw(message informational guidance question completion blocked ack)],
            description => '[OPTIONAL for send] Message kind. Default: message.',
        },
        in_reply_to => {
            type        => 'string',
            description => '[OPTIONAL for send] Message id this answers (threads the reply).',
        },
        thread => {
            type        => 'string',
            description => '[OPTIONAL for send] Conversation thread id. Defaults to in_reply_to.',
        },
        id => {
            type        => 'string',
            description => '[REQUIRED for acknowledge] The message id to acknowledge.',
        },
        limit => {
            type        => 'number',
            description => '[OPTIONAL for inbox/history] Maximum messages. Default 20.',
        },
    };
}

sub before_route {
    my ($self, $operation, $params, $context) = @_;

    # Sandbox mode blocks the bus like every other network tool.
    if ($context && $context->{config} && $context->{config}->get('sandbox')) {
        return $self->error_result(
            "Sandbox mode: bus operations are disabled.\n\n" .
            "The --sandbox flag blocks all bus operations."
        );
    }

    unless ($context && $context->{config}) {
        return $self->error_result("Bus operations need a session configuration.");
    }

    my $config = $context->{config};
    my $session_id = ($context->{session} && $context->{session}->can('id'))
        ? $context->{session}->id
        : undef;
    my $working_dir;
    if ($context->{session} && $context->{session}->can('state')) {
        $working_dir = $context->{session}->state()->{working_directory};
    }

    my $bus = CLIO::Bus::Config->new(
        config            => $config,
        session_id        => $session_id,
        working_directory => $working_dir,
    );

    unless ($bus->connect) {
        return $self->error_result(
            "This session is not connected to the inter-agent bus.\n\n" .
            "The bus is opt-in per session: start with --bus-connect, or run /bus connect (or /bus connect --persist for this project)."
        );
    }

    unless ($bus->enabled) {
        return $self->error_result(
            "The inter-agent bus is not configured.\n\n" .
            "Join with /bus join <peer> <url> (or set bus_enabled and bus_peers)."
        );
    }

    $self->{_bus} = $bus;
    $self->{_store} = CLIO::Bus::Store->new(path => $bus->store_path);
    $self->{_store}->refresh;

    return undef;
}

# -- dispatch -----------------------------------------------------------

sub _dispatch_send        { my ($s, $p, $c) = @_; return $s->handle_send($p); }
sub _dispatch_inbox       { my ($s, $p, $c) = @_; return $s->handle_inbox($p); }
sub _dispatch_acknowledge { my ($s, $p, $c) = @_; return $s->handle_acknowledge($p); }
sub _dispatch_history     { my ($s, $p, $c) = @_; return $s->handle_history($p); }
sub _dispatch_status      { my ($s, $p, $c) = @_; return $s->handle_status($p); }
sub _dispatch_peers       { my ($s, $p, $c) = @_; return $s->handle_peers($p); }

# -- operations ---------------------------------------------------------

sub handle_send {
    my ($self, $params) = @_;

    my $bus = $self->{_bus};
    my $peer_id = normalize_id($params->{peer});
    my $text = defined $params->{text} ? "$params->{text}" : '';
    $text =~ s/^\s+|\s+$//g;

    return $self->error_result("Missing required parameter: peer") unless length $peer_id;
    return $self->error_result("Missing required parameter: text") unless length $text;

    my $peer = $bus->peer($peer_id);
    unless ($peer) {
        my $known = join(', ', sort keys %{ $bus->peers });
        return $self->error_result(
            "Unknown peer '$peer_id'." . ($known ? " Known peers: $known." : ' No peers configured.')
        );
    }

    my $message = new_message(
        from        => $bus->identity,
        to          => $peer_id,
        text        => $text,
        kind        => $params->{kind},
        in_reply_to => $params->{in_reply_to},
        thread      => $params->{thread},
    );

    my $store = $self->{_store};
    $store->add($message) unless $store->get($message->{id});

    my $adapter = CLIO::Bus::Adapter->for_peer($peer, timeout => 10);
    return $self->error_result("Peer '$peer_id' has no usable adapter ('$peer->{adapter}')")
        unless $adapter;

    my $result = eval { $adapter->send($message) };
    $result = { ok => 0, error => "$@" } if $@ || !$result;

    if ($result->{ok}) {
        $store->mark_delivered($message->{id});
        return {
            success => 1,
            output  => "Sent to $peer_id (delivered, id $message->{id}).",
            metadata => { message_id => $message->{id}, delivered => 1 },
            action_description => CLIO::Bus::Format::sent_headline($peer_id, 1),
        };
    }

    $store->mark_attempt($message->{id}, $result->{error} || 'delivery failed');
    return {
        success => 1,
        output  => "Queued for $peer_id (not delivered yet: "
            . ($result->{error} || 'delivery failed')
            . "). The bus service retries it; id $message->{id}.",
        metadata => { message_id => $message->{id}, delivered => 0 },
        action_description => CLIO::Bus::Format::sent_headline($peer_id, 0),
    };
}

sub handle_inbox {
    my ($self, $params) = @_;

    my $limit = ($params->{limit} || 20);
    $limit = 50 if $limit > 50;

    my $store = $self->{_store};
    $store->refresh;

    # recent() is newest-first; keep the first $limit rows, not the last
    # ones (the tail is the oldest traffic).
    my @in = grep { ($_->{direction} || '') eq 'in' } @{ $store->recent(500) };
    @in = @in[0 .. $limit - 1] if @in > $limit;

    unless (@in) {
        return { success => 1, output => 'No inbound bus messages.',
                 action_description => CLIO::Bus::Format::inbox_headline(0) };
    }

    my @lines;
    my $total = scalar @in;
    my $index = 0;
    for my $m (@in) {
        $index++;
        my $text = $m->{text};
        $text = substr($text, 0, 400) . '...' if length($text) > 400;
        push @lines, CLIO::Bus::Format::inbox_row(
            index => $index, total => $total,
            from  => $m->{from} || 'peer',
            kind  => $m->{kind} || 'message',
            id    => $m->{id},
            text  => $text,
        );
    }

    return {
        success => 1,
        output  => "Inbound bus messages (newest first):\n" . join("\n", @lines),
        action_description => CLIO::Bus::Format::inbox_headline($total),
    };
}

sub handle_acknowledge {
    my ($self, $params) = @_;

    my $id = $params->{id};
    return $self->error_result("Missing required parameter: id") unless defined $id && length $id;

    my $store = $self->{_store};
    $store->refresh;
    my $m = $store->get($id);
    unless ($m) {
        return $self->error_result("No message with id '$id'.");
    }

    my $bus = $self->{_bus};
    # Validate the peer before queueing anything: an ack row for a peer
    # that does not exist stays pending forever.
    if (defined $m->{from} && $m->{from} eq $bus->identity) {
        return $self->error_result("Cannot acknowledge a message from this instance ('$m->{from}').");
    }
    my $peer = $bus->peer($m->{from});
    return $self->error_result("Peer '$m->{from}' is not configured (cannot ack).") unless $peer;

    my $ack = new_message(
        from        => $bus->identity,
        to          => $m->{from},
        text        => 'ack',
        kind        => 'ack',
        in_reply_to => $m->{id},
        thread      => $m->{thread} || $m->{id},
    );

    $store->add($ack) unless $store->get($ack->{id});

    my $adapter = CLIO::Bus::Adapter->for_peer($peer, timeout => 10);
    my $result = $adapter ? eval { $adapter->send($ack) } : { ok => 0, error => 'no adapter' };
    $result = { ok => 0, error => "$@" } if $@ || !$result;

    if ($result->{ok}) {
        $store->mark_delivered($ack->{id});
        return {
            success => 1,
            output  => "Acknowledged $id to $m->{from} (short ack sent, id $ack->{id}).",
            action_description => CLIO::Bus::Format::ack_headline($m->{from}, $id),
        };
    }

    $store->mark_attempt($ack->{id}, $result->{error} || 'delivery failed');
    return {
        success => 1,
        output  => "Ack queued for $m->{from} (not delivered yet: "
            . ($result->{error} || 'delivery failed') . ").",
        action_description => CLIO::Bus::Format::ack_pending_headline($m->{from}),
    };
}

sub handle_history {
    my ($self, $params) = @_;

    my $limit = ($params->{limit} || 20);
    $limit = 50 if $limit > 50;
    my $peer = defined $params->{peer} ? normalize_id($params->{peer}) : undef;

    my $store = $self->{_store};
    $store->refresh;
    # recent() is newest-first: keep the newest $limit rows.
    my @rows = @{ $store->recent(500) };
    if (defined $peer && length $peer) {
        @rows = grep { $_->{from} eq $peer || $_->{to} eq $peer } @rows;
    }
    @rows = @rows[0 .. $limit - 1] if @rows > $limit;

    unless (@rows) {
        return { success => 1, output => 'No bus traffic.',
                 action_description => CLIO::Bus::Format::history_headline(0) };
    }

    my @lines;
    my $total = scalar @rows;
    my $index = 0;
    for my $m (@rows) {
        $index++;
        my $text = $m->{text};
        $text = substr($text, 0, 200) . '...' if length($text) > 200;
        push @lines, CLIO::Bus::Format::history_row(
            index     => $index,
            total     => $total,
            direction => $m->{direction} || 'in',
            peer      => (($m->{direction} || '') eq 'out' ? $m->{to} : $m->{from}),
            kind      => $m->{kind} || 'message',
            id        => $m->{id},
            text      => $text,
            pending   => (defined $m->{delivered_at} ? 0 : 1),
        );
    }

    return {
        success => 1,
        output  => "Bus history (newest first):\n" . join("\n", @lines),
        action_description => CLIO::Bus::Format::history_headline($total),
    };
}

sub handle_status {
    my ($self, $params) = @_;

    my $bus = $self->{_bus};
    my $store = $self->{_store};
    $store->refresh;

    my $peers = $bus->peers;
    my @peer_ids = sort keys %$peers;
    my @in = grep { ($_->{direction} || '') eq 'in' } @{ $store->recent(500) };
    my @out = grep { ($_->{direction} || '') eq 'out' } @{ $store->recent(500) };
    my $pending = scalar grep { !defined $_->{delivered_at} } @out;

    my $out = "Bus: enabled\n"
        . "  identity: ${\ $bus->identity }\n"
        . "  listen:   ${\ $bus->listen }\n"
        . '  peers:    ' . (@peer_ids ? join(', ', @peer_ids) : '(none)') . "\n"
        . '  traffic:  ' . scalar(@in) . " in, " . scalar(@out) . " out, $pending pending\n";

    return {
        success => 1,
        output => $out,
        action_description => CLIO::Bus::Format::status_headline(
            identity => $bus->identity,
            listen   => $bus->listen,
            peers    => \@peer_ids,
            in       => scalar(@in),
            out      => scalar(@out),
            pending  => $pending,
        ),
    };
}

sub handle_peers {
    my ($self, $params) = @_;

    my $bus = $self->{_bus};
    my $peers = $bus->peers;
    my @ids = sort keys %$peers;

    unless (@ids) {
        return { success => 1, output => 'No peers configured.',
                 action_description => CLIO::Bus::Format::peers_headline([]) };
    }

    my @lines;
    for my $id (@ids) {
        my $p = $peers->{$id};
        push @lines, sprintf('  %s  %s  (adapter %s, token_env %s)',
            $id, $p->{url}, $p->{adapter}, ($p->{token_env} || '-'));
    }

    return {
        success => 1,
        output  => "Bus peers:\n" . join("\n", @lines),
        action_description => CLIO::Bus::Format::peers_headline(\@ids),
    };
}

1;
