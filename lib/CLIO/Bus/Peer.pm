# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Peer;

use strict;
use warnings;
use utf8;

use Carp qw(croak);

=head1 NAME

CLIO::Bus::Peer - One configured peer on the inter-agent bus

=head1 DESCRIPTION

A peer is an address on the bus: an id, a base URL, a token env var, and the
adapter that speaks its protocol. The default adapter (`http-inbox`) posts the
JSON envelope to `{url}{inbox_path}` and probes `{url}{view_path}`.

=cut

sub new {
    my ($class, %args) = @_;

    my $id = defined $args{id} ? "$args{id}" : '';
    require CLIO::Bus::Wire;
    $id = CLIO::Bus::Wire::normalize_id($id);
    croak "peer id required" unless length $id;

    croak "peer url required" unless defined $args{url} && length "$args{url}";

    my $url = "$args{url}";
    $url =~ s{/+$}{};

    my $self = {
        id          => $id,
        url         => $url,
        token_env   => $args{token_env} || '',
        adapter     => $args{adapter}    || 'http-inbox',
        inbox_path  => $args{inbox_path} || '/api/bus/inbox',
        view_path   => $args{view_path}  || '/api/bus',
        enabled     => defined $args{enabled} ? ($args{enabled} ? 1 : 0) : 1,
        # Watch the peer's bus view for messages addressed to us (client side)
        # instead of waiting for the peer to push to our listener. Default on
        # for adapters that expose a view; `watch => 0` turns it off.
        watch       => defined $args{watch} ? ($args{watch} ? 1 : 0) : 1,
        profile     => $args{profile}    || '',
    };
    return bless $self, $class;
}

=head2 from_hash($id, $hash)

Build a peer from a config entry. Accepts either a string (the URL) or a
hash with url / token_env / adapter / paths.

=cut

sub from_hash {
    my ($class, $id, $spec) = @_;
    if (!ref($spec)) {
        return $class->new(id => $id, url => $spec);
    }
    croak "peer '$id': url required" unless defined $spec->{url} && length "$spec->{url}";
    return $class->new(id => $id, %$spec, id => $id);
}

=head2 to_hash

The plain config representation (round-trips through config).

=cut

sub to_hash {
    my ($self) = @_;
    return {
        url        => $self->{url},
        token_env  => $self->{token_env},
        adapter    => $self->{adapter},
        inbox_path => $self->{inbox_path},
        view_path  => $self->{view_path},
        enabled    => $self->{enabled} ? 1 : 0,
        watch      => $self->{watch} ? 1 : 0,
        ($self->{profile} ? (profile => $self->{profile}) : ()),
    };
}

=head2 token

The bearer token for this peer, read from the env var named by token_env,
then from the `~/.clio/bus.env` file (0600, shell `export NAME='value'`
lines). The file fallback exists because a session is usually started from a
shell that never sourced it: the var is missing, the peer answers 401, and
the only symptom is a pending outbox.

An unset token_env means no token - the adapter sends no Authorization
header and the peer is expected to refuse it (fail closed on the peer side).

=cut

sub token {
    my ($self) = @_;
    my $name = $self->{token_env};
    return '' unless defined $name && length $name;

    my $v = $ENV{$name};
    return $v if defined $v && length $v;

    return _token_from_env_file($name);
}

=head2 _token_from_env_file($name)

Read one `export NAME='value'` (or `NAME=value`) line from `~/.clio/bus.env`.

=cut

sub _token_from_env_file {
    my ($name) = @_;

    require File::Spec;
    my $home = $ENV{HOME} || $ENV{USERPROFILE} || '';
    return '' unless length $home;
    my $file = File::Spec->catfile($home, '.clio', 'bus.env');
    return '' unless -f $file;

    open my $fh, '<:encoding(UTF-8)', $file or return '';
    while (my $line = <$fh>) {
        chomp $line;
        $line =~ s/^\s+|\s+$//g;
        next unless length $line && $line !~ /^#/;
        $line =~ s/^export\s+//;
        my ($key, $val) = $line =~ /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/ or next;
        next unless $key eq $name;
        $val =~ s/^['"]//;
        $val =~ s/['"]$//;
        close $fh;
        return $val;
    }
    close $fh;
    return '';
}

=head2 endpoint($path)

The peer URL plus a path (with or without a leading slash).

=cut

sub endpoint {
    my ($self, $path) = @_;
    return $self->{url} unless defined $path && length $path;
    $path = "/$path" unless $path =~ m{^/};
    return $self->{url} . $path;
}

=head2 inbox_url / view_url

Convenience accessors for the default protocol paths.

=cut

sub inbox_url { my ($self) = @_; return $self->endpoint($self->{inbox_path}); }
sub view_url  { my ($self) = @_; return $self->endpoint($self->{view_path});  }

1;
