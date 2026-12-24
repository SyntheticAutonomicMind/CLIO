# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Bus::Profile;

use strict;
use warnings;
use utf8;

use CLIO::Core::Logger qw(log_debug);
use CLIO::Bus::Wire;

=head1 NAME

CLIO::Bus::Profile - Named peer profiles for the bus

=head1 DESCRIPTION

A profile describes a kind of peer so onboarding is one command instead of a
hand-written config entry:

  name            profile name (used as the peer id for `/bus join <name>`)
  description     one line
  adapter         adapter name (default "http-inbox")
  default_url     URL used when `/bus join` is called without one
  token_env       env var holding the token the PEER accepts
  inbox_path      default "/api/bus/inbox"
  view_path       default "/api/bus"
  setup_template  the text the user pastes on the peer's side; placeholders
                  {{identity}}, {{listen}}, {{token_env}}
  setup_note      one line shown with the template (e.g. "restart the peer")
  instructions    optional text appended to the model-facing bus block

Profiles come from plugins (`bus_profiles` in plugin.json); when no plugin
is installed there is only the generic `http-inbox` profile, which covers any
peer that speaks the default protocol.

=cut

sub new {
    my ($class, %args) = @_;

    my $name = CLIO::Bus::Wire::normalize_id($args{name});
    die "profile name required\n" unless length $name;

    my $self = {
        name        => $name,
        description => $args{description} || '',
        adapter     => $args{adapter}     || 'http-inbox',
        default_url => $args{default_url} || '',
        token_env   => $args{token_env}   || '',
        inbox_path  => $args{inbox_path}  || '/api/bus/inbox',
        view_path   => $args{view_path}   || '/api/bus',
        setup_template => $args{setup_template},
        setup_note  => $args{setup_note}  || '',
        instructions => $args{instructions} || '',
        builtin     => $args{builtin} ? 1 : 0,
    };
    return bless $self, $class;
}

=head2 default_profile()

The built-in generic profile (the http-inbox protocol).

=cut

sub default_profile {
    return __PACKAGE__->new(
        name        => 'http-inbox',
        description => 'Generic HTTP-inbox peer (JSON envelope, bearer token)',
        adapter     => 'http-inbox',
        token_env   => 'PEER_BUS_TOKEN',
        builtin     => 1,
    );
}

=head2 all()

Every known profile: plugin-contributed profiles first, then the built-in
default. A plugin's profile may use any name; when a name collides with a
built-in, the plugin wins.

=cut

sub all {
    my ($class) = @_;

    my %profiles;
    my $default = $class->default_profile;
    $profiles{$default->{name}} = $default;

    for my $p ($class->_plugin_profiles) {
        $profiles{$p->{name}} = $p;
    }
    return \%profiles;
}

=head2 get($name)

One profile by name, or undef.

=cut

sub get {
    my ($class, $name) = @_;
    return undef unless defined $name && length $name;
    $name = CLIO::Bus::Wire::normalize_id($name);
    return $class->all->{$name};
}

=head2 setup_text(%args)

Render this profile's setup text for this instance. Uses setup_template when
the profile has one (with {{identity}} / {{listen}} / {{token_env}}
substituted); otherwise the default adapter's generic setup.

=cut

sub setup_text {
    my ($self, %args) = @_;

    my $identity  = $args{identity}  || '<this-instance>';
    my $listen    = $args{listen}    || '127.0.0.1:8199';
    my $token_env = $args{token_env} || 'CLIO_BUS_TOKEN';

    my $notes = [];
    push @$notes, $self->{setup_note} if length $self->{setup_note};

    if (defined $self->{setup_template} && length $self->{setup_template}) {
        my $text = $self->{setup_template};
        $text =~ s/\{\{identity\}\}/$identity/g;
        $text =~ s/\{\{listen\}\}/$listen/g;
        $text =~ s/\{\{token_env\}\}/$token_env/g;
        return { text => $text, notes => $notes };
    }

    require CLIO::Bus::Adapter;
    require CLIO::Bus::Peer;
    my $adapter = CLIO::Bus::Adapter->for_peer(
        CLIO::Bus::Peer->new(
            id      => $self->{name},
            url     => ($self->{default_url} || 'http://127.0.0.1'),
            adapter => $self->{adapter},
        )
    );
    if ($adapter && $adapter->can('setup')) {
        my $generic = $adapter->setup(
            identity  => $identity,
            listen    => $listen,
            token_env => $token_env,
        );
        push @$notes, @{ $generic->{notes} || [] };
        return { text => $generic->{text}, notes => $notes };
    }

    return { text => '', notes => $notes };
}

=head2 _plugin_profiles

Profiles contributed by enabled plugins via `bus_profiles` in plugin.json.
Returns a list of CLIO::Bus::Profile objects. Never dies: a broken plugin is
logged and skipped.

=cut

sub _plugin_profiles {
    my ($class) = @_;

    my @profiles;
    my $pm = eval {
        require CLIO::Core::PluginManager;
        my $inst = CLIO::Core::PluginManager->instance();
        if (!$inst) {
            # The bus command can run before the plugin system is started
            # (a session with no AI agent yet, or --input mode). Profiles are
            # needed then too, so load plugins on first ask.
            $inst = CLIO::Core::PluginManager->new();
            $inst->load_plugins();
        }
        $inst;
    };
    return @profiles unless $pm;

    my $raw = eval { $pm->can('bus_profiles') ? $pm->bus_profiles() : {} };
    return @profiles unless ref($raw) eq 'HASH';

    for my $name (sort keys %$raw) {
        my $spec = $raw->{$name};
        next unless ref($spec) eq 'HASH';
        my $profile = eval { __PACKAGE__->new(%$spec, name => ($spec->{name} || $name)) };
        if (!$profile) {
            log_debug('Bus', "skipping invalid bus profile '$name': $@");
            next;
        }
        push @profiles, $profile;
    }
    return @profiles;
}

1;
