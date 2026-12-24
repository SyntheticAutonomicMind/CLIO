# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Adapter;

use strict;
use warnings;
use utf8;

use Carp qw(croak);

=head1 NAME

CLIO::Bus::Adapter - Transport contract for one bus peer

=head1 DESCRIPTION

An adapter turns a peer's native protocol into CLIO bus messages. Four
calls:

  send($message)   -> { ok => 0|1, error => '' }
  probe()          -> { reachable => 0|1, enabled => ..., instance => ...,
                        peers => [...], error => '' }
  setup(%args)     -> { text => '...', notes => [...] }
  close()          -> ()

The built-in adapter is `http-inbox`: POST the JSON envelope to
`{url}{inbox_path}` with a bearer token, and probe `{url}{view_path}` for a
JSON bus view. A peer whose protocol is not HTTP at all can be served by a
script adapter (plugin `bus_adapters`), which implements the same four calls.

=cut

my %ADAPTERS = (
    'http-inbox' => 'CLIO::Bus::Adapter::HttpInbox',
);

=head2 register($name, $class)

Register an adapter class by name (used by plugin script adapters).

=cut

sub register {
    my ($class, $name, $impl) = @_;
    croak "adapter name required" unless defined $name && length $name;
    $ADAPTERS{$name} = $impl;
    return 1;
}

=head2 names()

Known adapter names.

=cut

sub names {
    return sort keys %ADAPTERS;
}

=head2 for_peer($peer, %opts)

Build the adapter for one peer: the peer's `adapter` name selects the class,
descending to `http-inbox` when unset. Returns undef when the adapter name
is unknown (the caller reports that as a configuration error).

=cut

sub for_peer {
    my ($class, $peer, %opts) = @_;

    croak "peer required" unless $peer && ref($peer);
    my $name = $peer->{adapter} || 'http-inbox';

    my $impl = $ADAPTERS{$name};
    if (!defined $impl) {
        # A plugin-declared adapter (bus_adapters) runs a script.
        my $spec = eval { $class->_plugin_adapter($name) };
        if ($spec && $spec->{script}) {
            require CLIO::Bus::Adapter::Script;
            return CLIO::Bus::Adapter::Script->new(peer => $peer, spec => $spec, %opts);
        }
        return undef;
    }

    my $loaded = eval {
        (my $file = $impl) =~ s{::}{/}g;
        require "$file.pm";
        1;
    };
    return undef unless $loaded;

    return $impl->new(peer => $peer, %opts);
}

# A plugin adapter spec (bus_adapters) by name, or undef.
sub _plugin_adapter {
    my ($class, $name) = @_;
    return undef unless defined $name && length $name;
    my $pm = eval {
        require CLIO::Core::PluginManager;
        CLIO::Core::PluginManager->instance();
    };
    return undef unless $pm;
    my $all = eval { $pm->can('bus_adapters') ? $pm->bus_adapters() : {} };
    return undef unless ref($all) eq 'HASH';
    return $all->{$name};
}

1;
