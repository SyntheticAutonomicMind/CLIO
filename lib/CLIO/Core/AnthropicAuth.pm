# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::AnthropicAuth;

use strict;
use warnings;
use utf8;
use feature 'say';

use CLIO::Util::JSON qw(encode_json decode_json);
use CLIO::Core::Logger qw(log_debug log_warning);

=head1 NAME

CLIO::Core::AnthropicAuth - Credential and API-version resolution for Anthropic

=head1 SYNOPSIS

    use CLIO::Core::AnthropicAuth;

    my $auth = CLIO::Core::AnthropicAuth->new(api_base => $url);
    my $cred = $auth->resolve;
    # { header => 'x-api-key'|'Authorization', value => '...',
    #   source => 'env_auth_token'|'env_api_key'|'config'|'wif', oauth => 0|1 }

    my $version = $auth->api_version;   # '2026-10-21' or '2023-06-01'

=head1 DESCRIPTION

Centralizes how CLIO authenticates to the Claude API. Before this module,
the Anthropic provider sent exactly one credential form - C<x-api-key> with
a static API key - which meant three documented credential sources failed
outright: OAuth access tokens (C<sk-ant-oat...>), the C<ANTHROPIC_AUTH_TOKEN>
bearer convention used by every official SDK and by most gateways, and
Workload Identity Federation (WIF).

=head2 Credential precedence

   1. ANTHROPIC_AUTH_TOKEN environment variable   (explicit bearer)
   2. ANTHROPIC_API_KEY environment variable
   3. CLIO configuration (provider key for 'anthropic')
   4. Workload Identity Federation exchange        (when configured)

Anthropic API keys are documented as bearer tokens (C<x-api-key> is the
legacy form) and both work against the first-party API. To stay compatible
with Anthropic-compatible proxies such as Microsoft Foundry and Azure AI
gateways, which expect C<x-api-key>, a static key is still sent as
C<x-api-key> by default. Tokens beginning with C<sk-ant-oat> are OAuth
access tokens and are always sent as C<Authorization: Bearer>.

=head2 Custom provider aliases

An alias (for example an Azure AI Foundry deployment registered as
C<anthropic_azure>) is a different endpoint with its own credential. For an
alias, the alias's configured key wins over every environment variable. The
environment and WIF apply to an alias only when the alias targets a
first-party host, so a first-party credential is never sent to another
operator's endpoint.

=head2 Workload Identity Federation

When no static credential is present and the WIF environment is populated,
CLIO exchanges the workload's identity-provider JWT for a short-lived
Anthropic access token using the RFC 7523 C<jwt-bearer> grant:

    POST /v1/oauth/token
    {
      "grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
      "assertion": "<IdP JWT>",
      "federation_rule_id": "fdrl_...",
      "organization_id": "...",
      "service_account_id": "svac_...",
      "workspace_id": "wrkspc_..."        # optional
    }

Recognized variables (the names the official SDKs read):

  ANTHROPIC_IDENTITY_TOKEN_FILE     file containing the IdP JWT
  ANTHROPIC_FEDERATION_RULE_ID      fdrl_...
  ANTHROPIC_ORGANIZATION_ID         organization UUID
  ANTHROPIC_SERVICE_ACCOUNT_ID      svac_...
  ANTHROPIC_WORKSPACE_ID            wrkspc_... (optional)

The token is cached until two minutes before C<expires_in> elapses (a failed
refresh keeps serving the still-valid token). The
identity token file is re-read on every exchange, because projected
Kubernetes tokens rotate and because Anthropic rejects a replayed JWT that
carries a C<jti> claim.

=head2 API version selection

C<2026-10-21> removes C<temperature>, C<top_p> and C<top_k> from the Messages
API - any of them is a 400, even at its default value - and renames several
Admin API fields. Proxy services validate the header against what they
implement, and most still implement C<2023-06-01>. CLIO therefore sends:

  - C<2026-10-21> when talking to the first-party API (api.anthropic.com)
  - C<2023-06-01> when a custom base URL is configured (proxies, gateways)
  - whatever C<anthropic_version> is set to in CLIO configuration

=cut

# Versions CLIO knows how to speak.
use constant VERSION_CURRENT => '2026-10-21';
use constant VERSION_LEGACY  => '2023-06-01';

# First-party hosts. A request to any of these can use the current version;
# anything else is a proxy and defaults to the legacy version.
my %FIRST_PARTY_HOSTS = map { $_ => 1 } qw(api.anthropic.com);

# Refresh WIF tokens this many seconds before they expire.
use constant WIF_ADVISORY_MARGIN => 120;

=head2 new(%opts)

Arguments:
  config   - Optional CLIO::Core::Config instance (created lazily otherwise)
  api_base - Effective Messages API URL (used for version selection)
  api_key  - Optional pre-resolved key (APIManager passes the provider's
             configured key here); used after the environment variables
  provider_name - Provider name for per-provider config lookups
  env      - Optional hashref overriding %ENV (tests only)

Returns: CLIO::Core::AnthropicAuth instance

=cut

sub new {
    my ($class, %opts) = @_;

    my $self = bless {
        config        => $opts{config},
        api_base      => $opts{api_base},
        api_key       => $opts{api_key},
        provider_name => $opts{provider_name} // 'anthropic',
        env           => $opts{env},
    }, $class;

    return $self;
}

sub _env {
    my ($self, $name) = @_;
    return $self->{env}{$name} if $self->{env} && exists $self->{env}{$name};
    return $ENV{$name};
}

sub _config {
    my ($self) = @_;

    return $self->{config} if $self->{config};
    return undef unless eval { require CLIO::Core::Config; 1 };
    my $config = eval { CLIO::Core::Config->new() };
    $self->{config} = $config if $config;
    return $self->{config};
}

sub _config_get {
    my ($self, $key) = @_;
    my $config = $self->_config;
    return undef unless $config;
    return eval { $config->get($key) };
}

# Provider-scoped key/base lookups. Config exposes get_provider_key and
# get_provider_base; callers may also inject a config stub, so fall back to
# get('provider_key') / get('api_base') when the methods are absent.
sub _provider_key {
    my ($self, $provider) = @_;
    $provider //= 'anthropic';
    my $config = $self->_config;
    return undef unless $config;
    if ($config->can('get_provider_key')) {
        return eval { $config->get_provider_key($provider) };
    }
    return eval { $config->get('provider_key') };
}

sub _provider_base {
    my ($self, $provider) = @_;
    $provider //= 'anthropic';
    my $config = $self->_config;
    return undef unless $config;
    if ($config->can('get_provider_base')) {
        return eval { $config->get_provider_base($provider) };
    }
    return eval { $config->get('api_base') };
}

=head2 resolve($provider_name)

Resolve the credential CLIO should send on the next request.

Arguments:
  $provider_name - Optional provider name for config lookups (default:
                   'anthropic'). Custom providers aliased to the Anthropic
                   base type pass their own name so the per-provider key
                   wins over the anthropic default.

Returns: hashref with keys header, value, source, oauth

=cut

sub resolve {
    my ($self, $provider_name) = @_;
    $provider_name //= $self->{provider_name} // 'anthropic';

    my $style = lc($self->_config_get('anthropic_auth_style') // 'auto');
    my $is_base = ($provider_name // 'anthropic') eq 'anthropic';

    # ANTHROPIC_* environment credentials and WIF belong to the first-party
    # API. A custom alias pointing at a third-party host (Azure AI Foundry,
    # a corporate gateway) must not inherit them: sending the user's Claude
    # credential to another operator is a leak, and the host rejects it
    # anyway. An alias targeting api.anthropic.com still gets them.
    my $allow_env = $is_base || $self->is_first_party;

    # A custom alias (e.g. an Azure AI Foundry deployment) is a different
    # endpoint with its own credential, so its configured key wins over
    # environment variables. Otherwise a globally exported
    # ANTHROPIC_AUTH_TOKEN or ANTHROPIC_API_KEY would be sent to the
    # proxy and rejected.
    my $provider_key;
    if (!$is_base) {
        if (defined $self->{api_key} && length $self->{api_key}) {
            $provider_key = $self->{api_key};
        }
        else {
            $provider_key = $self->_provider_key($provider_name);
        }
        return $self->_build($style, $provider_key, 'provider')
            if defined $provider_key && length $provider_key;
    }

    # 1. Explicit bearer convention used by SDKs and gateways.
    if ($allow_env) {
        my $auth_token = $self->_env('ANTHROPIC_AUTH_TOKEN');
        if (defined $auth_token && length $auth_token) {
            return $self->_build($style, $auth_token, 'env_auth_token');
        }
    }

    # 2/3. Static key.
    #
    # For the built-in anthropic provider the environment wins, which is
    # the documented ANTHROPIC_API_KEY convention.
    my $api_key;
    my $source;
    if ($allow_env) {
        $api_key = $self->_env('ANTHROPIC_API_KEY');
        $source  = 'env_api_key';
    }
    if (!defined $api_key || !length $api_key) {
        if (defined $self->{api_key} && length $self->{api_key}) {
            $api_key = $self->{api_key};
            $source  = 'provider';
        }
        else {
            $api_key = $self->_provider_key($provider_name);
            $source  = 'config';
        }
    }
    if (defined $api_key && length $api_key) {
        return $self->_build($style, $api_key, $source);
    }

    # 4. Workload Identity Federation.
    if ($allow_env && $self->wif_configured) {
        my $token = $self->wif_access_token;
        return {
            header => 'Authorization',
            value  => "Bearer $token",
            source => 'wif',
            oauth  => 1,
        };
    }

    # Nothing to send. Returning undef lets the caller surface an actionable
    # error instead of sending an unauthenticated request that 401s.
    return undef;
}

sub _build {
    my ($self, $style, $value, $source) = @_;

    my $is_oauth = ($value =~ /^sk-ant-oat/ ? 1 : 0);

    if ($style eq 'bearer') {
        return {
            header => 'Authorization',
            value  => "Bearer $value",
            source => $source,
            oauth  => $is_oauth,
        };
    }
    if ($style eq 'x-api-key') {
        return {
            header => 'x-api-key',
            value  => $value,
            source => $source,
            oauth  => $is_oauth,
        };
    }

    # auto: OAuth tokens only work as bearer; everything else keeps the
    # legacy x-api-key form so proxies that reject Authorization still work.
    if ($is_oauth) {
        return {
            header => 'Authorization',
            value  => "Bearer $value",
            source => $source,
            oauth  => 1,
        };
    }

    return {
        header => 'x-api-key',
        value  => $value,
        source => $source,
        oauth  => 0,
    };
}

=head2 auth_header

Convenience wrapper returning (header_name, header_value). Returns an
empty list when no credential is available.

=cut

sub auth_header {
    my ($self, $provider_name) = @_;
    my $cred = $self->resolve($provider_name);
    return () unless $cred;
    return ($cred->{header}, $cred->{value});
}

=head2 api_version

Return the `anthropic-version` value for the current endpoint.

=cut

sub api_version {
    my ($self) = @_;

    my $configured = $self->_config_get('anthropic_version');
    if (defined $configured && $configured =~ /^\d{4}-\d{2}-\d{2}$/) {
        return $configured;
    }

    return VERSION_CURRENT if $self->is_first_party;

    return VERSION_LEGACY;
}

=head2 is_first_party

True when the effective API base points at api.anthropic.com. A custom base
URL (ANTHROPIC_BASE_URL, provider api_base, proxy) is not first-party, and
gets the legacy protocol version unless the user overrides
C<anthropic_version>.

=cut

sub is_first_party {
    my ($self) = @_;

    my $base = $self->{api_base}
        // $self->_provider_base($self->{provider_name} // 'anthropic');

    # ANTHROPIC_BASE_URL redirects the built-in provider only. A custom
    # alias keeps its configured endpoint (see CLIO::Providers::Anthropic),
    # so the version and credential decisions must ignore the override too.
    if (($self->{provider_name} // 'anthropic') eq 'anthropic') {
        my $env_base = $self->_env('ANTHROPIC_BASE_URL');
        $base = $env_base if defined $env_base && length $env_base;
    }

    return 0 unless defined $base && length $base;
    my ($host) = $base =~ m{^[a-z]+://([^/:]+)}i;
    return 1 if $host && $FIRST_PARTY_HOSTS{ lc $host };
    return 0;
}

=head2 version_supports_sampling_params($version)

C<2026-10-21> rejects temperature/top_p/top_k outright.

=cut

sub version_supports_sampling_params {
    my ($self, $version) = @_;
    $version //= $self->api_version;
    return $version lt VERSION_CURRENT ? 1 : 0;
}

=head2 wif_configured

True when enough WIF state is present to attempt an exchange. Per the WIF
reference, the direct federation path activates when the federation rule
ID, the organization ID, and one of an identity token file or a literal
identity token are set. The service account ID is optional - the rule
determines which account the minted token acts as.

=cut

sub wif_configured {
    my ($self) = @_;

    return 0 unless defined $self->_wif_identity_token_source;
    for my $pair ([federation_rule_id => 'ANTHROPIC_FEDERATION_RULE_ID'],
                  [organization_id    => 'ANTHROPIC_ORGANIZATION_ID']) {
        my $v = $self->_wif_setting($pair->[0], $pair->[1]);
        return 0 unless defined $v && length $v;
    }
    return 1;
}

# The identity token can come from a file (projected Kubernetes token,
# rotated on disk) or from a literal environment variable. The file wins
# when both are set: it is the form that rotates, so preferring it keeps a
# stale exported JWT from pinning the exchange.
sub _wif_identity_token_source {
    my ($self) = @_;

    my $file = $self->_wif_setting('identity_token_file', 'ANTHROPIC_IDENTITY_TOKEN_FILE');
    return ('file', $file) if defined $file && length $file;

    my $literal = $self->_wif_setting('identity_token', 'ANTHROPIC_IDENTITY_TOKEN');
    return ('inline', $literal) if defined $literal && length $literal;

    return;
}

sub _wif_setting {
    my ($self, $config_key, $env_key) = @_;

    my $env_value = $self->_env($env_key);
    return $env_value if defined $env_value && length $env_value;

    my $config_value = $self->_config_get("anthropic_$config_key");
    return $config_value if defined $config_value && length $config_value;

    return undef;
}

=head2 wif_access_token

Return a valid WIF access token, exchanging the identity token first when
none is cached or the cached one is about to expire.

Dies with a descriptive message when the exchange fails - an unauthenticated
request would only produce an opaque 401 later.

=cut

sub wif_access_token {
    my ($self) = @_;

    my $now = time;
    my ($cached, $expires_at) = @{$self}{qw(_wif_token _wif_expires_at)};

    if ($cached && $expires_at && $now < $expires_at - WIF_ADVISORY_MARGIN) {
        return $cached;
    }

    my $token = eval { $self->_exchange_wif_token };
    return $token if defined $token;
    my $err = $@;

    # Advisory-refresh semantics: a failed exchange near expiry must not
    # fail a request that the still-valid cached token can serve. The
    # exchange is retried on the next call and the request only fails once
    # the cached token has actually expired.
    if ($cached && $expires_at && $now < $expires_at) {
        my $left = $expires_at - $now;
        my $why = $err;
        $why =~ s/\s+$//;
        log_debug('AnthropicAuth',
            "WIF refresh failed with ${left}s left on the cached token, using it: $why");
        return $cached;
    }

    die $err;
}

=head2 clear_wif_token

Drop the cached WIF token. Used by tests and after a 401 to force a fresh
exchange.

=cut

sub clear_wif_token {
    my ($self) = @_;
    delete $self->{_wif_token};
    delete $self->{_wif_expires_at};
    return 1;
}

sub _exchange_wif_token {
    my ($self) = @_;

    my ($source, $value) = $self->_wif_identity_token_source;
    my $assertion;
    if (defined $source && $source eq 'file') {
        open my $fh, '<:encoding(UTF-8)', $value
            or die "Anthropic WIF: cannot read identity token file '$value': $!\n";
        $assertion = do { local $/; <$fh> };
        close $fh;
        $assertion =~ s/^\s+|\s+$//g;
        die "Anthropic WIF: identity token file '$value' is empty\n"
            unless length $assertion;
    }
    elsif (defined $source && $source eq 'inline') {
        $assertion = $value;
        $assertion =~ s/^\s+|\s+$//g;
    }
    else {
        die "Anthropic WIF: neither ANTHROPIC_IDENTITY_TOKEN_FILE nor "
          . "ANTHROPIC_IDENTITY_TOKEN is set\n";
    }

    my $body = {
        grant_type         => 'urn:ietf:params:oauth:grant-type:jwt-bearer',
        assertion          => $assertion,
        federation_rule_id => $self->_wif_setting('federation_rule_id', 'ANTHROPIC_FEDERATION_RULE_ID'),
        organization_id    => $self->_wif_setting('organization_id', 'ANTHROPIC_ORGANIZATION_ID'),
    };
    # Optional: the rule determines which service account the token acts
    # as, so sending it is a consistency check rather than a selector.
    my $service_account = $self->_wif_setting('service_account_id', 'ANTHROPIC_SERVICE_ACCOUNT_ID');
    $body->{service_account_id} = $service_account
        if defined $service_account && length $service_account;
    my $workspace = $self->_wif_setting('workspace_id', 'ANTHROPIC_WORKSPACE_ID');
    $body->{workspace_id} = $workspace if defined $workspace && length $workspace;

    my $url = $self->_wif_token_url;
    log_debug('AnthropicAuth', "Exchanging workload identity token at $url");

    require CLIO::Compat::HTTP;
    my $http = CLIO::Compat::HTTP->new();
    my $resp = $http->post($url, headers => {
        'content-type' => 'application/json',
        'accept'       => 'application/json',
    }, content => encode_json($body));

    unless ($resp->{success}) {
        my $detail = $self->_wif_error_detail($resp->{content});
        die "Anthropic WIF: token exchange failed (HTTP $resp->{status}): $detail\n";
    }

    my $data = eval { decode_json($resp->{content}) };
    die "Anthropic WIF: token exchange returned malformed JSON: $@\n" if $@;

    my $token = $data->{access_token};
    die "Anthropic WIF: token exchange response has no access_token\n"
        unless defined $token && length $token;

    my $expires_in = $data->{expires_in} // 3600;
    $self->{_wif_token} = $token;
    $self->{_wif_expires_at} = time + $expires_in;

    log_debug('AnthropicAuth', "WIF token acquired (expires_in=${expires_in}s)");
    return $token;
}

# The token endpoint returns the standard API error shape. Lift the
# message out so the user sees "federation_rule_id is not a well-formed
# fdrl_ tagged ID" instead of a wall of JSON.
sub _wif_error_detail {
    my ($self, $content) = @_;

    my $detail = defined $content ? $content : '';
    $detail =~ s/^\s+|\s+$//g;

    my $data = eval { decode_json($detail) };
    if (!$@ && $data && ref($data) eq 'HASH' && ref($data->{error}) eq 'HASH') {
        my $message = $data->{error}{message};
        my $type    = $data->{error}{type};
        if (defined $message && length $message) {
            return $type && length $type ? "$message ($type)" : $message;
        }
    }

    return length $detail ? substr($detail, 0, 500) : 'no response body';
}

# The OAuth token endpoint lives next to the API. ANTHROPIC_BASE_URL can
# point at a proxy for /v1/messages, but WIF is a first-party feature, so the
# exchange always goes to the real OAuth endpoint unless explicitly
# overridden (tests, private gateways that proxy the exchange too).
sub _wif_token_url {
    my ($self) = @_;

    my $override = $self->_config_get('anthropic_oauth_token_url');
    return $override if defined $override && length $override;

    my $base = $self->_env('ANTHROPIC_WIF_ENDPOINT');
    return $base if defined $base && length $base;

    return 'https://api.anthropic.com/v1/oauth/token';
}

=head2 describe

Human-readable summary of the resolved credential, safe for logs and for
the /api status display. Never returns the secret itself.

=cut

sub describe {
    my ($self, $provider_name) = @_;

    my $cred = eval { $self->resolve($provider_name) };
    if ($@) {
        my $err = $@;
        $err =~ s/\s+$//;
        return "unavailable: $err";
    }
    return 'no credential' unless $cred;

    my $kind = $cred->{oauth} ? 'oauth-bearer' : ($cred->{header} eq 'Authorization' ? 'bearer' : 'api-key');
    return sprintf('%s (%s, %s)', $kind, $cred->{source}, $self->api_version);
}

1;
