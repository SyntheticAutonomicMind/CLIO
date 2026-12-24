# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Config;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use File::Spec;
use Digest::MD5 qw(md5_hex);
use Time::HiRes qw(time);

use CLIO::Bus::Wire;
use CLIO::Bus::Peer;

=head1 NAME

CLIO::Bus::Config - Bus configuration, identity, token, and peers

=head1 DESCRIPTION

The bus is off unless `bus_enabled` is set. Configuration keys:

  bus_enabled         1 = join the bus when a session starts (default 0)
  bus_identity        fixed identity; empty = per-session clio-<short>
  bus_identity_prefix prefix for a generated identity (default "clio")
  bus_listen          listen address (default "127.0.0.1:8199")
  bus_token_env       env var holding the token this instance ACCEPTS
                      (default "CLIO_BUS_TOKEN")
  bus_peers           map: peer id => { url, token_env, adapter, ... }

The token this instance accepts is read from the environment first
(`bus_token_env`) and, when that is unset, from `~/.clio/bus.token`
(mode 0600, one line). A secret never comes from config.json.

=cut

my $DEFAULT_LISTEN   = '127.0.0.1:8199';
my $DEFAULT_TOKEN_ENV = 'CLIO_BUS_TOKEN';
my $DEFAULT_PREFIX   = 'clio';

sub new {
    my ($class, %args) = @_;

    my $config = $args{config};

    my $self = bless {
        config      => $config,
        session_id  => $args{session_id},
        overrides   => {},
        _identity   => undef,
        _token_file => $args{token_file},
    }, $class;

    # Explicit overrides (tests, the command handler)
    $self->{overrides}{identity} = $args{identity} if defined $args{identity};
    $self->{overrides}{listen}   = $args{listen}   if defined $args{listen};
    $self->{overrides}{token}    = $args{token}    if defined $args{token};
    $self->{overrides}{peers}    = $args{peers}    if defined $args{peers};

    return $self;
}

sub _get {
    my ($self, $key, $default) = @_;
    if ($self->{config} && $self->{config}->can('get')) {
        my $v = $self->{config}->get($key);
        return $v if defined $v;
    }
    return $default;
}

=head2 enabled

True when `bus_enabled` is set.

=cut

sub enabled {
    my ($self) = @_;
    return $self->_get('bus_enabled', 0) ? 1 : 0;
}

=head2 identity

This session's identity on the bus: the configured `bus_identity` when set,
otherwise a per-session `clio-<4>` derived from the session id (or random).

=cut

sub identity {
    my ($self) = @_;

    return $self->{_identity} if defined $self->{_identity};

    if (defined $self->{overrides}{identity}) {
        return $self->{_identity} = CLIO::Bus::Wire::normalize_id($self->{overrides}{identity});
    }

    my $fixed = $self->_get('bus_identity', '');
    if (defined $fixed && length $fixed) {
        return $self->{_identity} = CLIO::Bus::Wire::normalize_id($fixed);
    }

    my $prefix = CLIO::Bus::Wire::normalize_id($self->_get('bus_identity_prefix', $DEFAULT_PREFIX));
    $prefix = $DEFAULT_PREFIX unless length $prefix;

    my $suffix;
    if (defined $self->{session_id} && length $self->{session_id}) {
        $suffix = substr(md5_hex($self->{session_id}), 0, 4);
    } else {
        $suffix = substr(md5_hex(time() . $$), 0, 4);
    }

    return $self->{_identity} = CLIO::Bus::Wire::normalize_id("$prefix-$suffix");
}

=head2 listen

The listen address, "host:port" (or just "port" meaning 127.0.0.1).

=cut

sub listen {
    my ($self) = @_;
    return $self->{overrides}{listen} if defined $self->{overrides}{listen};
    my $listen = $self->_get('bus_listen', $DEFAULT_LISTEN);
    $listen = $DEFAULT_LISTEN unless defined $listen && length $listen;
    return $listen;
}

=head2 listen_host / listen_port

Split of L</listen>.

=cut

sub listen_host {
    my ($self) = @_;
    my $listen = $self->listen;
    my ($host, $port) = $listen =~ /^([^:]*):(\d+)$/;
    if (!defined $port) {
        ($host, $port) = ('127.0.0.1', $listen);
    }
    $host = '127.0.0.1' unless defined $host && length $host;
    return $host;
}

sub listen_port {
    my ($self) = @_;
    my $listen = $self->listen;
    my ($host, $port) = $listen =~ /^([^:]*):(\d+)$/;
    return defined $port ? $port : $listen;
}

=head2 token_env

The env var holding the token this instance accepts.

=cut

sub token_env {
    my ($self) = @_;
    my $env = $self->_get('bus_token_env', $DEFAULT_TOKEN_ENV);
    return defined $env && length $env ? $env : $DEFAULT_TOKEN_ENV;
}

=head2 token_file

Path to the 0600 token file used as the env fallback.

=cut

sub token_file {
    my ($self) = @_;
    return $self->{_token_file} if $self->{_token_file};
    my $home = $ENV{HOME} || '.';
    return File::Spec->catfile($home, '.clio', 'bus.token');
}

=head2 token

The token this instance accepts: environment first, then the token file.
Returns the empty string when neither is set (the listener fails closed).

=cut

sub token {
    my ($self) = @_;
    return $self->{overrides}{token} if defined $self->{overrides}{token};

    my $env = $ENV{ $self->token_env };
    return $env if defined $env && length $env;

    my $file = $self->token_file;
    if (-f $file) {
        open my $fh, '<:encoding(UTF-8)', $file or return '';
        my $line = <$fh>;
        close $fh;
        $line = '' unless defined $line;
        $line =~ s/^\s+|\s+$//g;
        return $line;
    }
    return '';
}

=head2 token_source

"env", "file", "override", or undef - where the token came from (for status
output; the token value itself is never printed).

=cut

sub token_source {
    my ($self) = @_;
    return 'override' if defined $self->{overrides}{token};
    return 'env' if defined $ENV{ $self->token_env } && length $ENV{ $self->token_env };
    return 'file' if -f $self->token_file;
    return undef;
}

=head2 peers

Hashref of peer id => CLIO::Bus::Peer, from `bus_peers` config plus any
override supplied at construction.

=cut

sub peers {
    my ($self) = @_;

    my %peers;
    my $raw = defined $self->{overrides}{peers}
        ? $self->{overrides}{peers}
        : $self->_get('bus_peers', {});

    if (ref($raw) eq 'HASH') {
        for my $id (sort keys %$raw) {
            my $peer = eval { CLIO::Bus::Peer->from_hash($id, $raw->{$id}) };
            next unless $peer;
            $peers{$peer->{id}} = $peer;
        }
    }

    return \%peers;
}

=head2 peer($id)

One peer, or undef.

=cut

sub peer {
    my ($self, $id) = @_;
    $id = CLIO::Bus::Wire::normalize_id($id) if defined $id;
    return $self->peers->{$id};
}

=head2 ready

True when the bus is enabled, this instance has a token to accept, and at
least one enabled peer is configured.

=cut

sub ready {
    my ($self) = @_;
    return 0 unless $self->enabled;
    return 0 unless length $self->token;
    my $peers = $self->peers;
    return 0 unless grep { $_->{enabled} } values %$peers;
    return 1;
}

=head2 state_dir / store_path

Where this instance keeps its durable bus record. Per identity
(`~/.clio/bus/<identity>.jsonl`) so a fixed bus_identity keeps the record
across sessions and a per-session identity starts fresh.

=cut

sub state_dir {
    my ($self) = @_;
    my $home = $ENV{HOME} || '.';
    return File::Spec->catdir($home, '.clio', 'bus');
}

sub store_path {
    my ($self) = @_;
    return File::Spec->catfile($self->state_dir, $self->identity . '.jsonl');
}

1;
