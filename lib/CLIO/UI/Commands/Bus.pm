# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::UI::Commands::Bus;

use strict;
use warnings;
use utf8;

use Carp qw(croak);
use File::Path qw(make_path);
use Time::HiRes qw(time);

use parent 'CLIO::UI::Commands::Base';

use CLIO::Core::Logger qw(log_debug log_warning);
use CLIO::Util::AtomicWrite qw(atomic_write);
use CLIO::Bus::Config;
use CLIO::Bus::Peer;
use CLIO::Bus::Profile;
use CLIO::Bus::Store;
use CLIO::Bus::Adapter;
use CLIO::Bus::Launch;
use CLIO::Bus::Wire qw(new_message normalize_id);

=head1 NAME

CLIO::UI::Commands::Bus - Join and manage the inter-agent bus

=head1 DESCRIPTION

Commands:

  /bus [status]                     Show bus state: identity, listen, peers, traffic
  /bus join <peer> [url]            Join the bus and add a peer (prints the peer-side snippet)
  /bus leave                        Stop the bus service for this session
  /bus peers                        List peers and their live state
  /bus peer add <id> <url>          Add one peer (no service start)
  /bus peer rm <id>                 Remove one peer
  /bus peer test <id>               Liveness check against a peer's bus view
  /bus send <peer> <text>           Send one message now (--kind <kind>, --thread <id>)
  /bus inbox [n]                    Recent inbound messages
  /bus read <id>                    Full text of one message
  /bus ack <id>                     Send a short ack message back, threaded on <id>
  /bus history [peer] [n]           Recent traffic, both directions
  /bus log [n]                      Pending / failed outbound with last errors
  /bus identity [--set <id>|--rotate]  Show or change this session's identity
  /bus token [--show|--generate]    Token status; generate the 0600 token file
  /bus help                         This help

=cut

my $DEFAULT_TOKEN_ENV = 'CLIO_BUS_TOKEN';

sub new {
    my ($class, %args) = @_;

    my $self = {
        chat  => $args{chat} || croak "chat instance required",
        debug => $args{debug} || 0,
    };
    bless $self, $class;
    return $self;
}

sub handle {
    my ($self, @args) = @_;

    my $sub = lc(shift(@args) // '');
    $sub = 'status' unless length $sub;

    if ($sub eq 'help' || $sub eq '?') { return $self->cmd_help; }
    if ($sub eq 'status' || $sub eq 'st') { return $self->cmd_status; }
    if ($sub eq 'join') { return $self->cmd_join(@args); }
    if ($sub eq 'connect') { return $self->cmd_connect(@args); }
    if ($sub eq 'leave' || $sub eq 'disconnect') { return $self->cmd_leave(@args); }
    if ($sub eq 'peers') { return $self->cmd_peers; }
    if ($sub eq 'peer') { return $self->cmd_peer(@args); }
    if ($sub eq 'send') { return $self->cmd_send(@args); }
    if ($sub eq 'inbox') { return $self->cmd_inbox(@args); }
    if ($sub eq 'read') { return $self->cmd_read(@args); }
    if ($sub eq 'ack' || $sub eq 'acknowledge') { return $self->cmd_ack(@args); }
    if ($sub eq 'history') { return $self->cmd_history(@args); }
    if ($sub eq 'log') { return $self->cmd_log(@args); }
    if ($sub eq 'identity' || $sub eq 'id') { return $self->cmd_identity(@args); }
    if ($sub eq 'token') { return $self->cmd_token(@args); }

    $self->display_error_message("Unknown /bus subcommand: $sub");
    $self->cmd_help;
    return;
}

# -- helpers ------------------------------------------------------------

sub _config { return $_[0]->{chat}{config} }

sub _session_id {
    my ($self) = @_;
    my $session = $self->{chat}{session};
    return $session && $session->can('id') ? $session->id : undef;
}

sub _working_directory {
    my ($self) = @_;
    my $chat = $self->{chat};
    return $chat->_bus_working_directory() if $chat && $chat->can('_bus_working_directory');
    return undef;
}

sub _bus_config {
    my ($self) = @_;
    return $self->{_bus_config} ||= CLIO::Bus::Config->new(
        config            => $self->_config,
        session_id        => $self->_session_id,
        working_directory => $self->_working_directory,
    );
}

sub _reload_bus_config {
    my ($self) = @_;
    delete $self->{_bus_config};
    return $self->_bus_config;
}

sub _store {
    my ($self) = @_;
    my $bus = $self->_bus_config;
    my $store = CLIO::Bus::Store->new(path => $bus->store_path);
    $store->refresh;
    return $store;
}

sub _lock_file {
    my ($self) = @_;
    my $bus = $self->_bus_config;
    return $bus->state_dir . '/listen-' . $bus->listen_port . '.lock';
}

sub _token_env_for {
    my ($self, $peer_id) = @_;
    my $profile = CLIO::Bus::Profile->get($peer_id);
    return $profile->{token_env} if $profile && length $profile->{token_env};
    my $guess = uc($peer_id);
    $guess =~ s/[^A-Z0-9]/_/g;
    return $guess . '_BUS_TOKEN';
}

sub _generate_token {
    my ($self) = @_;
    my $raw = '';
    if (open my $fh, '<:raw', '/dev/urandom') {
        read($fh, $raw, 24);
        close $fh;
    }
    if (defined $raw && length($raw) >= 16) {
        return unpack('H*', $raw);
    }
    require CLIO::Util::UUID;
    my $t = CLIO::Util::UUID::uuid_v4() . CLIO::Util::UUID::uuid_v4();
    $t =~ s/-//g;
    return $t;
}

sub _write_token_file {
    my ($self, $path, $token) = @_;
    (my $dir = $path) =~ s{/[^/]+$}{};
    make_path($dir) if length($dir) && !-d $dir;
    atomic_write($path, "$token\n", mode => 0600);
    return 1;
}

sub _send_now {
    my ($self, $message) = @_;
    my $bus = $self->_bus_config;
    my $store = $self->_store;

    $store->add($message) if !$store->get($message->{id});

    my $peer = $bus->peer($message->{to});
    return { ok => 0, error => "unknown peer '$message->{to}' (use /bus peer add)", pending => 1 }
        unless $peer;

    my $adapter = CLIO::Bus::Adapter->for_peer($peer, timeout => 10);
    return { ok => 0, error => "no adapter '$peer->{adapter}'", pending => 1 } unless $adapter;

    my $result = eval { $adapter->send($message) };
    $result = { ok => 0, error => "$@" } if $@ || !$result;

    if ($result->{ok}) {
        $store->mark_delivered($message->{id});
        return { ok => 1 };
    }
    $store->mark_attempt($message->{id}, $result->{error} || 'delivery failed');
    return { ok => 0, error => $result->{error} || 'delivery failed', pending => 1 };
}

# -- status -------------------------------------------------------------

sub cmd_status {
    my ($self) = @_;

    my $bus = $self->_bus_config;
    my $store = $self->_store;

    $self->display_command_header('INTER-AGENT BUS');

    my $connected = $bus->connect;

    my $state = 'disabled';
    my $note  = '';

    if (!$bus->enabled) {
        $state = 'not configured';
        $note  = '/bus join <peer> <url>';
    } elsif (!$connected) {
        $state = 'configured, not connected in this session';
        $note  = '/bus connect (this session), /bus connect --persist (this project), or --bus-connect';
    } elsif (!length $bus->token) {
        $state = 'no token';
        $note  = '/bus token';
    } elsif (!grep { $_->{enabled} } values %{ $bus->peers }) {
        $state = 'connected, no peers';
        $note  = '/bus join <peer> <url>';
    } else {
        my $rec = CLIO::Bus::Launch->service_record($self->_lock_file);
        $state = $rec ? 'active' : 'connected, service not running';
        $note  = $rec ? '' : 'start a session with --bus-connect (or /bus connect)';
    }

    my $scope = $bus->connect_persistent
        ? 'project (' . $bus->project_file . ')'
        : ($self->{chat}{config} && $self->{chat}{config}->get('bus_connect')
            ? 'this session only' : 'not connected');
    $self->display_key_value('session',   $connected ? 'connected' : 'not connected', 18);
    $self->display_key_value('scope',     $scope, 18);
    $self->display_key_value('state',     $state, 18);
    $self->display_key_value('identity',  $bus->identity, 18);
    $self->display_key_value('listen',    $bus->listen, 18);

    my $src = $bus->token_source;
    my $token_line = $src
        ? "set ($src: ${\ $bus->token_env })"
        : 'not set (' . $bus->token_env . ' or ' . $bus->token_file . ')';
    $self->display_key_value('token', $token_line, 18);

    my $rec = CLIO::Bus::Launch->service_record($self->_lock_file);
    if ($rec) {
        $self->display_key_value('service',
            "pid $rec->{pid}, session " . ($rec->{session_id} || '?'), 18);
    }

    my $peers = $bus->peers;
    my $recent = $store->recent(500);

    if (%$peers) {
        $self->display_section_header('PEERS');
        for my $id (sort keys %$peers) {
            my $peer = $peers->{$id};
            my @in  = grep { $_->{from} eq $id } @$recent;
            my @out = grep { $_->{to}   eq $id } @$recent;
            my $pending = scalar grep { !defined $_->{delivered_at} } @out;

            my $last_in = @in  ? $in[-1]{sent_at}  : undef;
            my $last_out = @out ? $out[-1]{sent_at} : undef;

            my $line = sprintf('  %-10s %-28s', $id, $peer->{url});
            $line .= sprintf(' in %d out %d', scalar(@in), scalar(@out));
            $line .= " pending $pending" if $pending;
            $line .= '  last in: ' . _age($last_in) if defined $last_in;
            $line .= '  last out: ' . _age($last_out) if defined $last_out;
            $self->writeline($self->colorize($line, 'command_value'), markdown => 0);
        }
    }

    my @in  = grep { ($_->{direction} || '') eq 'in' }  @$recent;
    my @out = grep { ($_->{direction} || '') eq 'out' } @$recent;
    my $pending_out = scalar grep { !defined $_->{delivered_at} } @out;
    $self->display_section_header('TRAFFIC');
    $self->display_key_value('messages', scalar(@$recent) . ' total (' . scalar(@in) . ' in, ' . scalar(@out) . ' out, ' . $pending_out . ' pending)', 18);

    if ($note) {
        $self->display_tip("next: $note");
    }
    return;
}

sub _age {
    my ($t) = @_;
    return 'never' unless defined $t;
    my $d = time() - $t;
    return 'now' if $d < 60;
    return int($d / 60) . 'm' if $d < 3600;
    return int($d / 3600) . 'h' if $d < 86400;
    return int($d / 86400) . 'd';
}

# -- join ---------------------------------------------------------------

sub cmd_join {
    my ($self, $peer_id, $url) = @_;

    unless (defined $peer_id && length $peer_id) {
        $self->display_error_message("Usage: /bus join <peer> [url]");
        return;
    }
    $peer_id = normalize_id($peer_id);
    unless (length $peer_id) {
        $self->display_error_message("Invalid peer id");
        return;
    }

    my $profile = CLIO::Bus::Profile->get($peer_id);
    $url = $profile->{default_url} if (!defined $url || !length $url) && $profile;
    unless (defined $url && length $url) {
        $self->display_error_message("URL required: /bus join $peer_id <url>");
        return;
    }
    $url =~ s{/+$}{};

    my $token_env = $self->_token_env_for($peer_id);

    my $config = $self->_config;
    my $bus = $self->_bus_config;

    # Our own token: generate one when none exists so the peer has something
    # to present. The value never enters the transcript.
    my $generated_token = 0;
    if (!length $bus->token) {
        my $token = $self->_generate_token;
        $self->_write_token_file($bus->token_file, $token);
        $generated_token = 1;
    }

    # Write the peer + enable the bus.
    my $peers_cfg = $config->get('bus_peers') || {};
    $peers_cfg = {} unless ref($peers_cfg) eq 'HASH';
    $peers_cfg->{$peer_id} = {
        url       => $url,
        token_env => $token_env,
        ($profile && $profile->{adapter} ? (adapter => $profile->{adapter}) : ()),
        ($profile && $profile->{inbox_path} ? (inbox_path => $profile->{inbox_path}) : ()),
        ($profile && $profile->{view_path}  ? (view_path  => $profile->{view_path})  : ()),
    };

    $config->set('bus_peers', $peers_cfg);
    $config->set('bus_enabled', 1);
    eval { $config->save };

    $bus = $self->_reload_bus_config;

    $self->display_command_header('BUS JOIN');
    $self->display_key_value('identity', $bus->identity, 14);
    $self->display_key_value('listen',   $bus->listen, 14);
    $self->display_key_value('peer',     "$peer_id -> $url", 14);
    $self->display_key_value('peer token', $token_env, 14);

    if ($generated_token) {
        $self->display_system_message(
            "Generated a token for this instance: ${\ $bus->token_file } (0600).");
        $self->display_system_message(
            "Copy that value into the peer's environment as ${\ $bus->token_env }.");
    } else {
        $self->display_system_message(
            "This instance accepts the token from ${\ $bus->token_env } (or ${\ $bus->token_file }).");
    }

    # Start this session on the bus (a session action; a later session must
    # ask again with --bus-connect, /bus connect, or the project opt-in).
    $self->_session_connect();

    # What the user pastes on the peer side.
    my $setup;
    if ($profile && $profile->can('setup_text')) {
        $setup = $profile->setup_text(
            identity  => $bus->identity,
            listen    => $bus->listen,
            token_env => $bus->token_env,
        );
    }
    if (!$setup || !length($setup->{text} // '')) {
        my $adapter = CLIO::Bus::Adapter->for_peer(
            CLIO::Bus::Peer->new(id => $peer_id, url => $url)
        );
        $setup = $adapter ? $adapter->setup(
            identity  => $bus->identity,
            listen    => $bus->listen,
            token_env => $bus->token_env,
        ) : { text => '', notes => [] };
    }

    $self->display_section_header('ON THE PEER');
    $self->writeline($setup->{text}, markdown => 0) if length($setup->{text} // '');
    for my $note (@{ $setup->{notes} || [] }) {
        $self->display_system_message($note);
    }

    $self->display_system_message(
        "Also set $token_env in this shell (CLIO sends it to the peer), then: /bus peer test $peer_id");

    return;
}

# -- connect / leave ----------------------------------------------------

=head2 _session_connect

Connect THIS session to the configured bus: set the runtime switch, offer the
bus tool to the model, start the broker (the relay target) and the service.

=cut

sub _session_connect {
    my ($self) = @_;

    my $bus = $self->_bus_config;
    unless ($bus->enabled) {
        $self->display_error_message("The bus is not configured. Use: /bus join <peer> <url>");
        return 0;
    }

    # The --input path has no chat loop to deliver a peer message into; there
    # is nothing to connect to.
    if ($self->{chat}{non_interactive}) {
        $self->display_system_message(
            "Configuration saved. The bus service starts when an interactive session runs (headless is not supported yet).");
        return 0;
    }

    $self->_config->set('bus_connect', 1, 0);  # session only, never persisted
    my $registered = eval { $self->{chat}->_set_bus_tool(1) };
    if ($registered && !$self->{chat}{_bus_tool_noted}) {
        $self->{chat}{_bus_tool_noted} = 1;
        $self->display_system_message("Connected in this session: bus_send / bus_inbox / bus_acknowledge are available to the model.");
    }

    my $subagent_cmd = $self->{chat}{command_handler}
        && $self->{chat}{command_handler}{subagent_cmd};
    if ($subagent_cmd) {
        eval { $subagent_cmd->ensure_broker($self->_session_id) };
    }
    # _start_bus_service is idempotent: if this session already has a live
    # service it says so instead of forking a second listener.
    eval { $self->{chat}->_start_bus_service() };

    return 1;
}

=head2 cmd_connect

`/bus connect` - connect this session to the configured bus.
`/bus connect --persist` - also record a project-scoped opt-in
(`<project>/.clio/bus.json` `connect: true`), so sessions started in this
project join automatically.

=cut

sub cmd_connect {
    my ($self, @args) = @_;
    my $persist = grep { $_ eq '--persist' } @args;

    my $bus = $self->_bus_config;
    unless ($bus->enabled) {
        $self->display_error_message("The bus is not configured. Use: /bus join <peer> <url>");
        return;
    }

    if ($persist) {
        unless ($self->_write_project_connect(1)) {
            $self->display_error_message("Could not write " . $bus->project_file);
            return;
        }
        $self->display_success_message("Project bus opt-in saved: " . $bus->project_file);
        $self->display_system_message("Sessions started in this project will connect to the bus.");
    }

    $self->display_key_value('identity', $bus->identity, 14);
    $self->display_key_value('listen',   $bus->listen, 14);
    $self->_session_connect();
    return;
}

# Write the project-scoped connect switch into <project>/.clio/bus.json.
sub _write_project_connect {
    my ($self, $on) = @_;

    my $file = $self->_bus_config->project_file;
    (my $dir = $file) =~ s{/[^/]+$}{};
    make_path($dir) if length($dir) && !-d $dir;

    my $data = {};
    if (-f $file) {
        open my $fh, '<:encoding(UTF-8)', $file or return 0;
        my $json = do { local $/; <$fh> };
        close $fh;
        my $parsed = eval { CLIO::Util::JSON::decode_json($json || '{}') };
        $data = $parsed if ref($parsed) eq 'HASH';
    }

    $data->{connect} = $on ? \1 : \0;

    my $json = eval { CLIO::Util::JSON::encode_json_pretty($data) };
    $json = CLIO::Util::JSON::encode_json($data) unless defined $json && length $json;
    atomic_write($file, $json, encoding => 'UTF-8');

    $self->_bus_config->reload_project;
    $self->{chat}{_bus_config}->reload_project if $self->{chat}{_bus_config};
    return 1;
}

sub cmd_leave {
    my ($self, @args) = @_;
    my $persist = grep { $_ eq '--persist' } @args;

    if ($persist) {
        if ($self->_write_project_connect(0)) {
            $self->display_success_message("Project bus opt-in removed: " . $self->_bus_config->project_file);
        }
    }

    my $lock = $self->_lock_file;
    my $stopped = CLIO::Bus::Launch->stop_service($lock);
    if ($stopped) {
        $self->display_success_message("Bus service stopped for this session.");
    } else {
        $self->display_system_message("No bus service was running for this session.");
    }
    $self->{chat}{_bus_started} = 0;
    $self->{chat}{_bus_joined}  = 0;

    # Leaving is a session action: clear the runtime connect switch and take
    # the bus tool away from the model for the rest of this session.
    if ($self->_config) {
        $self->_config->set('bus_connect', 0, 0);
    }
    eval { $self->{chat}->_set_bus_tool(0) };

    $self->display_system_message("This session is no longer connected to the bus (peers stay configured).");
    $self->display_system_message("Messages sent to this identity while offline stay pending on the peer and arrive when a session with --bus-connect listens again.");
    return;
}

# -- peers --------------------------------------------------------------

sub cmd_peers {
    my ($self) = @_;
    my $bus = $self->_bus_config;
    my $store = $self->_store;
    my $peers = $bus->peers;

    unless (%$peers) {
        $self->display_system_message("No peers configured. Use: /bus join <peer> <url>");
        return;
    }

    $self->display_command_header('BUS PEERS');
    my $recent = $store->recent(500);

    for my $id (sort keys %$peers) {
        my $peer = $peers->{$id};
        my $in  = scalar grep { $_->{from} eq $id } @$recent;
        my $out = scalar grep { $_->{to}   eq $id } @$recent;
        my $pending = scalar grep { ($_->{to} || '') eq $id && !defined $_->{delivered_at} } @$recent;

        $self->display_key_value($id, $peer->{url}, 14);
        $self->writeline(
            $self->colorize(sprintf("              adapter %s  token_env %s  in %d  out %d  pending %d",
                $peer->{adapter}, ($peer->{token_env} || '-'), $in, $out, $pending), 'DIM'),
            markdown => 0);
    }
    return;
}

sub cmd_peer {
    my ($self, $action, @args) = @_;
    $action = lc($action // '');

    return $self->cmd_peers if $action eq '' || $action eq 'list';
    return $self->cmd_peer_add(@args) if $action eq 'add';
    return $self->cmd_peer_rm(@args)  if $action eq 'rm' || $action eq 'remove';
    return $self->cmd_peer_test(@args) if $action eq 'test';

    $self->display_error_message("Unknown /bus peer action: $action (add|rm|test|list)");
    return;
}

sub cmd_peer_add {
    my ($self, $id, $url) = @_;

    unless (defined $id && defined $url) {
        $self->display_error_message("Usage: /bus peer add <id> <url>");
        return;
    }
    $id = normalize_id($id);
    $url =~ s{/+$}{};
    my $token_env = $self->_token_env_for($id);

    my $config = $self->_config;
    my $peers_cfg = $config->get('bus_peers') || {};
    $peers_cfg = {} unless ref($peers_cfg) eq 'HASH';
    $peers_cfg->{$id} = { url => $url, token_env => $token_env };
    $config->set('bus_peers', $peers_cfg);
    eval { $config->save };
    $self->_reload_bus_config;

    $self->display_success_message("Peer '$id' added: $url (token env $token_env)");
    return;
}

sub cmd_peer_rm {
    my ($self, $id) = @_;

    unless (defined $id && length $id) {
        $self->display_error_message("Usage: /bus peer rm <id>");
        return;
    }
    $id = normalize_id($id);

    my $config = $self->_config;
    my $peers_cfg = $config->get('bus_peers') || {};
    $peers_cfg = {} unless ref($peers_cfg) eq 'HASH';
    unless (exists $peers_cfg->{$id}) {
        $self->display_error_message("No such peer: $id");
        return;
    }
    delete $peers_cfg->{$id};
    $config->set('bus_peers', $peers_cfg);
    eval { $config->save };
    $self->_reload_bus_config;

    $self->display_success_message("Peer '$id' removed.");
    return;
}

sub cmd_peer_test {
    my ($self, $id) = @_;

    unless (defined $id && length $id) {
        $self->display_error_message("Usage: /bus peer test <id>");
        return;
    }
    $id = normalize_id($id);

    my $bus = $self->_bus_config;
    my $peer = $bus->peer($id);
    unless ($peer) {
        $self->display_error_message("No such peer: $id (add with /bus peer add)");
        return;
    }

    my $adapter = CLIO::Bus::Adapter->for_peer($peer, timeout => 8);
    unless ($adapter) {
        $self->display_error_message("Peer '$id' uses unknown adapter '$peer->{adapter}'");
        return;
    }

    my $probe = $adapter->probe(our_id => $bus->identity);

    $self->display_command_header("BUS PEER TEST: $id");
    if (!$probe->{reachable}) {
        $self->display_error_message("unreachable: " . ($probe->{error} || 'no response'));
        return;
    }
    $self->display_key_value('reachable', 'yes', 14);
    $self->display_key_value('enabled', defined $probe->{enabled} ? ($probe->{enabled} ? 'yes' : 'no') : 'unknown', 14);
    $self->display_key_value('instance', $probe->{instance} // 'unknown', 14);
    my @peers = @{ $probe->{peers} || [] };
    $self->display_key_value('peers', (@peers ? join(', ', @peers) : '(none listed)'), 14);

    if (defined $probe->{ours}) {
        if ($probe->{ours}) {
            $self->display_success_message("${\ $bus->identity } is listed as a peer on $id");
        } else {
            $self->display_warning_message("${\ $bus->identity } is NOT listed as a peer on $id - add the peer block there and restart it");
        }
    }
    if (length($probe->{error} // '')) {
        $self->display_system_message("note: $probe->{error}");
    }
    return;
}

# -- send / inbox / read / ack -----------------------------------------

sub cmd_send {
    my ($self, @args) = @_;

    my ($kind, $thread);
    my @words;
    while (@args) {
        my $a = shift @args;
        if ($a eq '--kind') { $kind = shift @args; next; }
        if ($a eq '--thread') { $thread = shift @args; next; }
        push @words, $a;
    }

    my $peer_id = shift @words;
    my $text = join(' ', @words);

    unless (defined $peer_id && length $peer_id && defined $text && length $text) {
        $self->display_error_message("Usage: /bus send <peer> <text> [--kind <kind>] [--thread <id>]");
        return;
    }
    $peer_id = normalize_id($peer_id);

    my $bus = $self->_bus_config;
    unless ($bus->peer($peer_id)) {
        $self->display_error_message("Unknown peer '$peer_id' - add it with /bus peer add $peer_id <url>");
        return;
    }

    my $message = new_message(
        from  => $bus->identity,
        to    => $peer_id,
        text  => $text,
        kind  => $kind,
        ($thread ? (thread => $thread) : ()),
    );

    my $result = $self->_send_now($message);

    if ($result->{ok}) {
        $self->display_success_message("-> $peer_id: delivered (id $message->{id})");
    } else {
        $self->display_warning_message("-> $peer_id: pending - $result->{error} (will retry)");
    }
    return;
}

sub cmd_inbox {
    my ($self, $n) = @_;
    $n = 20 unless defined $n && $n =~ /^\d+$/;

    my $store = $self->_store;
    # recent() is newest-first: keep the newest $n rows, not the oldest.
    my @in = grep { ($_->{direction} || '') eq 'in' } @{ $store->recent(500) };
    @in = @in[0 .. $n - 1] if @in > $n;

    unless (@in) {
        $self->display_system_message("No inbound messages.");
        return;
    }

    $self->display_command_header('BUS INBOX');
    for my $m (@in) {
        my $state = defined $m->{delivered_at} ? 'delivered' : 'pending';
        my $text = $m->{text};
        $text = substr($text, 0, 100) . '...' if length($text) > 100;
        $text =~ s/\s+/ /g;
        $self->writeline(
            $self->colorize(sprintf('  %-22s %-9s %-8s %s', $m->{id}, $m->{from}, $m->{kind}, $state), 'DIM')
            . ' ' . $text,
            markdown => 0);
    }
    $self->display_tip("read one with /bus read <id>, reply with /bus ack <id>");
    return;
}

sub cmd_read {
    my ($self, $id) = @_;
    unless (defined $id && length $id) {
        $self->display_error_message("Usage: /bus read <id>");
        return;
    }
    my $store = $self->_store;
    my $m = $store->get($id);
    unless ($m) {
        $self->display_error_message("No message with id $id");
        return;
    }
    $self->display_command_header("MESSAGE $id");
    $self->display_key_value('from', $m->{from}, 10);
    $self->display_key_value('to',   $m->{to},   10);
    $self->display_key_value('kind', $m->{kind}, 10);
    $self->display_key_value('thread', $m->{thread} // '(none)', 10);
    $self->writeline($m->{text}, markdown => 0);
    return;
}

sub cmd_ack {
    my ($self, $id) = @_;
    unless (defined $id && length $id) {
        $self->display_error_message("Usage: /bus ack <id>");
        return;
    }
    my $store = $self->_store;
    my $m = $store->get($id);
    unless ($m) {
        $self->display_error_message("No message with id $id");
        return;
    }
    my $bus = $self->_bus_config;
    my $ack = new_message(
        from        => $bus->identity,
        to          => $m->{from},
        text        => 'ack',
        kind        => 'ack',
        in_reply_to => $m->{id},
        thread      => $m->{thread} || $m->{id},
    );
    my $result = $self->_send_now($ack);
    if ($result->{ok}) {
        $self->display_success_message("ack sent to $m->{from} (id $ack->{id})");
    } else {
        $self->display_warning_message("ack pending - $result->{error} (will retry)");
    }
    return;
}

sub cmd_history {
    my ($self, $peer_id, $n) = @_;
    $n = 20 unless defined $n && $n =~ /^\d+$/;
    $peer_id = normalize_id($peer_id) if defined $peer_id && length $peer_id;

    my $store = $self->_store;
    # recent() is newest-first: keep the newest $n rows.
    my @rows = @{ $store->recent(500) };
    if (defined $peer_id && length $peer_id) {
        @rows = grep { ($_->{from} eq $peer_id || $_->{to} eq $peer_id) } @rows;
    }
    @rows = @rows[0 .. $n - 1] if @rows > $n;

    unless (@rows) {
        $self->display_system_message("No traffic.");
        return;
    }

    $self->display_command_header('BUS HISTORY');
    for my $m (@rows) {
        my $arrow = ($m->{direction} || '') eq 'out' ? '->' : '<-';
        my $state = defined $m->{delivered_at} ? '' : ' [pending]';
        my $text = $m->{text};
        $text = substr($text, 0, 90) . '...' if length($text) > 90;
        $text =~ s/\s+/ /g;
        $self->writeline(
            $self->colorize(sprintf('  %s %-10s %-8s ', $arrow, ($arrow eq '->' ? $m->{to} : $m->{from}), $m->{kind}), 'DIM')
            . $text . $self->colorize($state, 'WARNING'),
            markdown => 0);
    }
    return;
}

sub cmd_log {
    my ($self, $n) = @_;
    $n = 20 unless defined $n && $n =~ /^\d+$/;

    my $store = $self->_store;
    my @out = grep { ($_->{direction} || '') eq 'out' } @{ $store->recent(500) };
    my @pending = grep { !defined $_->{delivered_at} } @out;
    my @failed  = grep { ($_->{attempts} || 0) > 0 } @out;

    $self->display_command_header('BUS LOG');
    $self->display_key_value('outbound', scalar(@out) . ' total, ' . scalar(@pending) . ' pending', 12);

    my @show = @failed ? @failed : @pending;
    @show = @show[-$n .. -1] if @show > $n;

    if (!@show) {
        $self->display_system_message("No delivery failures.");
        return;
    }
    for my $m (reverse @show) {
        $self->writeline(
            $self->colorize(sprintf('  %-22s -> %-10s attempts %d', $m->{id}, $m->{to}, ($m->{attempts} || 0)), 'DIM')
            . '  ' . ($m->{last_error} || ''),
            markdown => 0);
    }
    return;
}

# -- identity / token ---------------------------------------------------

sub cmd_identity {
    my ($self, @args) = @_;
    my $config = $self->_config;

    if (@args && $args[0] eq '--set') {
        my $id = normalize_id($args[1]);
        unless (length $id) {
            $self->display_error_message("Usage: /bus identity --set <id>");
            return;
        }
        $config->set('bus_identity', $id);
        eval { $config->save };
        $self->_reload_bus_config;
        $self->display_success_message("Bus identity set to '$id' (restart the session to use it).");
        return;
    }

    if (@args && $args[0] eq '--rotate') {
        $config->set('bus_identity', '');
        eval { $config->save };
        $self->_reload_bus_config;
        $self->display_success_message("Fixed identity cleared - each session generates clio-<short>.");
        return;
    }

    my $bus = $self->_bus_config;
    $self->display_command_header('BUS IDENTITY');
    $self->display_key_value('identity', $bus->identity, 14);
    $self->display_key_value('source', (($config->get('bus_identity') || '') ? 'fixed (bus_identity)' : 'per-session'), 14);
    return;
}

sub cmd_token {
    my ($self, $action) = @_;
    $action = lc($action // '');

    my $bus = $self->_bus_config;

    if ($action eq '--show') {
        my $token = $bus->token;
        if (!length $token) {
            $self->display_error_message("No token set. Run /bus token --generate");
            return;
        }
        $self->display_system_message("Token value (do not paste into the transcript):");
        $self->writeline("  $token", markdown => 0);
        return;
    }

    if ($action eq '--generate') {
        my $token = $self->_generate_token;
        $self->_write_token_file($bus->token_file, $token);
        $self->_reload_bus_config;
        $self->display_success_message("Generated token in ${\ $bus->token_file } (0600).");
        $self->display_system_message("Copy that value into the peer's environment as ${\ $bus->token_env }.");
        return;
    }

    $self->display_command_header('BUS TOKEN');
    my $src = $bus->token_source;
    $self->display_key_value('source', $src || 'not set', 14);
    $self->display_key_value('env var', $bus->token_env, 14);
    $self->display_key_value('file', $bus->token_file, 14);
    $self->display_tip("/bus token --generate writes a new 0600 token; --show prints the value");
    return;
}

sub cmd_help {
    my ($self) = @_;

    $self->display_command_header('INTER-AGENT BUS');
    $self->display_section_header('COMMANDS');
    $self->display_command_row('/bus [status]', 'Show bus state: identity, listen, peers, traffic', 40);
    $self->display_command_row('/bus join <peer> [url]', 'Configure a peer and connect this session', 40);
    $self->display_command_row('/bus connect [--persist]', 'Connect this session; --persist opts the project in', 40);
    $self->display_command_row('/bus disconnect [--persist]', 'Disconnect this session (alias: leave)', 40);
    $self->display_command_row('/bus leave [--persist]', 'Stop the bus service for this session', 40);
    $self->display_command_row('/bus peers', 'List peers and their live state', 40);
    $self->display_command_row('/bus peer add <id> <url>', 'Add one peer', 40);
    $self->display_command_row('/bus peer rm <id>', 'Remove one peer', 40);
    $self->display_command_row('/bus peer test <id>', 'Liveness check against a peer', 40);
    $self->display_command_row('/bus send <peer> <text>', 'Send one message now', 40);
    $self->display_command_row('/bus inbox [n]', 'Recent inbound messages', 40);
    $self->display_command_row('/bus read <id>', 'Full text of one message', 40);
    $self->display_command_row('/bus ack <id>', 'Send an ack back, threaded', 40);
    $self->display_command_row('/bus history [peer] [n]', 'Recent traffic, both directions', 40);
    $self->display_command_row('/bus log [n]', 'Pending / failed outbound', 40);
    $self->display_command_row('/bus identity [--set|--rotate]', 'Show or change this session identity', 40);
    $self->display_command_row('/bus token [--show|--generate]', 'Token status; generate the token file', 40);
    $self->display_command_row('/bus help', 'Show this help', 40);
    $self->writeline("", markdown => 0);
    $self->display_system_message("Bus config lives in bus_enabled / bus_identity / bus_listen / bus_token_env / bus_peers.");
    $self->display_system_message("/bus join or /bus peer add edits bus_peers for you.");
    return;
}

1;
