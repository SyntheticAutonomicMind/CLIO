# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Adapter::HttpInbox;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use CLIO::Core::Logger qw(log_debug);
use CLIO::Compat::HTTP;
use CLIO::Bus::Wire qw(to_wire);
use CLIO::Util::JSON qw(encode_json decode_json);

=head1 NAME

CLIO::Bus::Adapter::HttpInbox - The default HTTP-inbox bus adapter

=head1 DESCRIPTION

The default protocol. A peer is an HTTP endpoint with:

  POST {url}/api/bus/inbox     accept one JSON envelope (bearer token)
  GET  {url}/api/bus           bus view / liveness (JSON, `enabled`, `instance`)

Paths come from the peer (or its profile) and can be overridden; the body
shape is always L<CLIO::Bus::Wire>. The bearer token is the value of the
peer's `token_env` environment variable; an unset token sends no
Authorization header and the peer is expected to refuse it.

=cut

sub new {
    my ($class, %args) = @_;
    my $peer = $args{peer} or croak "peer required";
    return bless {
        peer    => $peer,
        timeout => $args{timeout} || 10,
    }, $class;
}

sub _http {
    my ($self) = @_;
    return $self->{_http} ||= CLIO::Compat::HTTP->new(
        timeout         => $self->{timeout},
        connect_timeout => 5,
        agent           => 'CLIO-Bus/1.0',
    );
}

sub _headers {
    my ($self, %extra) = @_;
    my $token = $self->{peer}->token;
    return {
        %extra,
        (length $token ? ('Authorization' => "Bearer $token") : ()),
    };
}

=head2 send($message)

Deliver one outbound envelope. Never dies: returns `{ ok => 0|1, error }`.

=cut

sub send {
    my ($self, $message) = @_;

    my $peer = $self->{peer};
    my $url  = $peer->inbox_url;
    my $body = encode_json(to_wire($message));

    my $response = eval {
        $self->_http->post($url,
            headers => $self->_headers('Content-Type' => 'application/json'),
            content => $body,
        );
    };
    if ($@) {
        return { ok => 0, error => "request failed: $@" };
    }
    unless ($response) {
        return { ok => 0, error => 'no response' };
    }

    my $status = $response->{status} || 0;
    if ($status >= 200 && $status < 300) {
        return { ok => 1, error => '' };
    }

    my $content = $response->{content} || '';
    $content = substr($content, 0, 200);
    log_debug('Bus', "delivery to $peer->{id} failed: HTTP $status");
    return { ok => 0, error => "HTTP $status: $content" };
}

=head2 probe()

Ask the peer for its bus view (`GET {url}{view_path}`). Returns a hashref:

  reachable => 0|1
  enabled   => 0|1|undef     (the peer's own `enabled` flag, when reported)
  instance  => '...'         (the peer's instance id)
  peers     => [ ... ]       (peer ids the peer lists, when reported)
  ours      => 0|1|undef     (whether this instance's identity is in that list)
  error     => '...'

=cut

sub probe {
    my ($self, %args) = @_;
    my $our_id = $args{our_id};

    my $peer = $self->{peer};
    my $url  = $peer->view_url;

    my $response = eval { $self->_http->get($url, headers => $self->_headers) };
    if ($@ || !$response) {
        return { reachable => 0, error => ($@ || 'no response') };
    }

    my $status = $response->{status} || 0;
    if (!$status || $status == 599) {
        my $reason = $response->{reason} || $response->{content} || 'connection failed';
        $reason =~ s/\s+/ /g;
        return { reachable => 0, error => $reason };
    }
    if ($status == 404) {
        return { reachable => 1, error => "HTTP 404 at $url (no bus view route)" };
    }
    if ($status < 200 || $status >= 300) {
        return { reachable => 1, error => "HTTP $status at $url" };
    }

    my $data = eval { decode_json($response->{content} || '{}') };
    unless (ref($data) eq 'HASH') {
        return { reachable => 1, error => 'view route did not return a JSON object' };
    }

    my @peers;
    my $raw_peers = $data->{peers};
    if (ref($raw_peers) eq 'ARRAY') {
        for my $p (@$raw_peers) {
            push @peers, ref($p) eq 'HASH' ? ($p->{id} // '') : "$p";
        }
    } elsif (ref($raw_peers) eq 'HASH') {
        @peers = sort keys %$raw_peers;
    }
    my $participants = $data->{participants};
    if (ref($participants) eq 'ARRAY') {
        for my $p (@$participants) {
            next unless ref($p) eq 'HASH';
            next unless ($p->{role} || '') eq 'peer';
            push @peers, $p->{id} if defined $p->{id};
        }
    }
    my %seen;
    @peers = grep { defined $_ && length $_ && !$seen{$_}++ } @peers;

    my $result = {
        reachable => 1,
        enabled   => (defined $data->{enabled} ? ($data->{enabled} ? 1 : 0) : undef),
        instance  => $data->{instance},
        peers     => \@peers,
        error     => '',
    };
    if (defined $our_id && length $our_id) {
        $result->{ours} = (grep { $_ eq $our_id } @peers) ? 1 : 0;
    }
    return $result;
}

=head2 setup(%args)

The snippet the user pastes on the peer's side to add this instance as a
peer. A profile overrides this with the peer's own config format; this is
the generic form.

Arguments:
- identity   - this instance's identity
- listen     - this instance's listen address (host:port)
- token_env  - the env var the peer should send (the token this instance accepts)

Returns: { text => '...', notes => [...] }

=cut

sub setup {
    my ($self, %args) = @_;

    my $identity  = $args{identity}  || '<this-instance>';
    my $listen    = $args{listen}    || '127.0.0.1:8199';
    my $token_env = $args{token_env} || 'CLIO_BUS_TOKEN';

    my $text = join("\n",
        'On the peer, add this instance as a bus peer:',
        '',
        '  [[bus.peers]]',
        qq{  id = "$identity"},
        qq{  url = "http://$listen"},
        qq{  token_env = "$token_env"},
        '',
        "And set the peer's token named by its own token_env in its environment.",
    );

    return {
        text  => $text,
        notes => [
            'The peer reads its bus configuration at process start - restart it after editing.',
        ],
    };
}

=head2 watch(%args)

Read the peer's bus view and return the messages it sent to us that are
newer than a cursor. This is how CLIO receives from a peer that does not
push to a CLIO listener (or pushed to some other endpoint): the connection is
made by CLIO, to the peer's listener.

Arguments:
- our_id - this instance's identity; a message addressed to it (or `*`) is ours
- since  - only messages with sent_at greater than this

Returns: { messages => [ ... ], error => '' } - each message is a wire
payload (id, from, to, text, sent_at, in_reply_to, thread, kind).

=cut

sub watch {
    my ($self, %args) = @_;

    my $our_id = $args{our_id};
    my $since  = $args{since} || 0;
    my $peer   = $self->{peer};
    my $url    = $peer->view_url;

    my $response = eval { $self->_http->get($url, headers => $self->_headers) };
    if ($@ || !$response) {
        return { messages => [], error => ($@ || 'no response') };
    }

    my $status = $response->{status} || 0;
    if (!$status || $status == 599) {
        my $reason = $response->{reason} || $response->{content} || 'connection failed';
        $reason =~ s/\s+/ /g;
        return { messages => [], error => $reason };
    }
    if ($status < 200 || $status >= 300) {
        return { messages => [], error => "HTTP $status at $url" };
    }

    my $data = eval { decode_json($response->{content} || '{}') };
    unless (ref($data) eq 'HASH') {
        return { messages => [], error => 'view route did not return a JSON object' };
    }

    my $raw = $data->{messages};
    return { messages => [], error => '' } unless ref($raw) eq 'ARRAY';

    my @ours;
    for my $m (@$raw) {
        next unless ref($m) eq 'HASH';
        # From the peer's point of view an outbound row is one it sent. We
        # want the ones addressed to us.
        next unless (($m->{direction} // '') eq 'out');
        next if (($m->{from} // '') eq ($our_id // ''));
        next unless defined $our_id && length $our_id
            && (($m->{to} // '') eq $our_id || ($m->{to} // '') eq '*');
        next unless ($m->{sent_at} || 0) > $since;

        push @ours, {
            id          => $m->{id},
            from        => $m->{from},
            to          => $m->{to},
            text        => $m->{text},
            sent_at     => $m->{sent_at},
            in_reply_to => $m->{in_reply_to},
            thread      => $m->{thread},
            (defined $m->{kind} ? (kind => $m->{kind}) : ()),
        };
    }

    return { messages => \@ours, error => '' };
}

=head2 close()

No persistent connection to close for this adapter.

=cut

sub close { return 1 }

1;
