package CLIO::Core::API::ResponseHandler;

# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

use strict;
use warnings;
use utf8;

use CLIO::Core::Logger qw(should_log log_debug log_warning);
use CLIO::Util::JSON qw(decode_json encode_json safe_decode_json safe_encode_json);
use CLIO::Util::RateLimit qw(format_reset_message parse_anthropic_reset_timestamp);
use Scalar::Util qw(blessed);

=head1 NAME

CLIO::Core::API::ResponseHandler - API response processing and rate limiting

=head1 DESCRIPTION

Handles API response processing including error classification, rate limit
header parsing, GitHub Copilot quota tracking, broker slot management, and
stateful marker storage for session continuation.

Extracted from APIManager to reduce module size and improve separation of
concerns. Uses OO style since it maintains shared state with the parent
APIManager instance.

=head1 SYNOPSIS

    use CLIO::Core::API::ResponseHandler;

    my $handler = CLIO::Core::API::ResponseHandler->new(
        session       => $session,
        broker_client => $broker_client,
        debug         => 1,
    );

    # Process error responses
    my $result = $handler->handle_error_response($resp, $json, $is_streaming);

    # Process rate limit headers
    $handler->process_rate_limit_headers($headers);

    # Process quota headers
    $handler->process_quota_headers($headers, $response_id);

    # Release broker slot
    $handler->release_broker_slot($resp, $status);

    # Stateful marker management
    $handler->store_stateful_marker($marker, $model, $iteration);
    my $marker = $handler->get_stateful_marker_for_model($model);

=cut

=head2 _get_current_provider

Get the current provider from session state.

Returns: Provider string (e.g. 'github_copilot', 'zai_coding') or 'unknown'

=cut

sub _get_current_provider {
    my ($self) = @_;
    if ($self->{session}) {
        if ($self->{session}->can('state') && $self->{session}->state() && $self->{session}->state()->{selected_provider}) {
            return $self->{session}->state()->{selected_provider};
        }
        return $self->{session}{selected_provider} if $self->{session}{selected_provider};
    }
    return 'unknown';
}

=head2 _get_current_model

Get the current model from session state.

Returns: Model string (e.g. 'gpt-4.1', 'deepseek-v4-pro') or 'unknown'

=cut

sub _get_current_model {
    my ($self) = @_;
    if ($self->{session}) {
        if ($self->{session}->can('state') && $self->{session}->state()) {
            my $state = $self->{session}->state();
            return $state->{selected_model} if $state->{selected_model};
        }
        return $self->{session}{selected_model} if $self->{session}{selected_model};
    }
    return 'unknown';
}

=head2 is_local_write_subtype($subtype)

True when a 599 connection_subtype describes a local disk failure rather
than a transport failure.

These subtypes mean the request payload (or curl's own scratch file) could
not be written to - or read from - the temporary directory: ENOSPC, EDQUOT,
EACCES. The request never reached the network, and an unbounded retry
budget turns a full disk into a loop that can never succeed. Classifying
them separately lets ErrorHandler stop and tell the user what to free.

Arguments:
- $subtype: connection_subtype string from the HTTP response (may be undef)

Returns: 1 if the subtype is a local disk failure, 0 otherwise.

=cut

my %LOCAL_WRITE_SUBTYPE = map { $_ => 1 } qw(
    local_write_failed
    write_error
    read_error
);

sub is_local_write_subtype {
    my ($subtype) = @_;
    return 0 unless defined $subtype;
    return $LOCAL_WRITE_SUBTYPE{$subtype} ? 1 : 0;
}

sub new {
    my ($class, %opts) = @_;
    return bless {
        session                   => $opts{session},
        broker_client             => $opts{broker_client},
        debug                     => $opts{debug} // 0,
        # Rate limiting state
        rate_limit_until          => undef,
        _rate_limit_info          => undef,
        _rate_limit_reset_in      => undef,
        _dynamic_min_delay        => 1.0,
        # Broker state
        _current_broker_request_id => undef,
        # Error tracking
        last_failed_tool          => undef,
    }, $class;
}

=head2 set_session

Update the session reference (called when session changes).

=cut

sub set_session {
    my ($self, $session) = @_;
    $self->{session} = $session;
}

=head2 set_apimanager

Update the APIManager reference. Required for throttle learning triggers
on specific error patterns (e.g. OpenAI "Slow Down" 503).

=cut

sub set_apimanager {
    my ($self, $apimanager) = @_;
    $self->{_apimanager} = $apimanager;
}

=head2 set_broker_request_id

Set the current broker request ID for slot tracking.

=cut

sub set_broker_request_id {
    my ($self, $id) = @_;
    $self->{_current_broker_request_id} = $id;
}

=head2 set_last_request_model

Set the current request's resolved model identifier. Used by
release_broker_slot so the broker can refresh its per-model
Anthropic ITPM/OTPM/RPM snapshot from the response headers.

=cut

sub set_last_request_model {
    my ($self, $model) = @_;
    $self->{_last_request_model} = $model;
}

=head2 _get_rate_limit_user_message

Generate a user-friendly message for rate limit errors based on error codes.

Based on GitHub Copilot's error code hierarchy:
- agent_mode_limit_exceeded: Agent mode specific rate limit
- model_overloaded: Upstream model provider overloaded
- upstream_provider_rate_limit: Upstream provider rate limit
- user_global_rate_limited: Global user rate limit
- user_model_rate_limited: Per-model rate limit
- integration_rate_limited: Integration-wide rate limit

Arguments:
- $info: Hashref with optional 'code' and 'retry_after' fields

Returns: User-friendly message string

=cut

sub _get_rate_limit_user_message {
    my ($info) = @_;
    return undef unless $info && $info->{code};

    my $code           = $info->{code};
    my $retry_after    = $info->{retry_after} // 0;
    my $reset_timestamp = $info->{reset_timestamp};

    # Agent mode rate limit exceeded
    if ($code =~ /agent_mode_limit_exceeded/i) {
        return "Sorry, you have exceeded the agent mode rate limit. Please switch to ask mode and try again.";
    }

    # Upstream model/provider overloaded
    if ($code =~ /model_overloaded/i || $code =~ /upstream_provider_rate_limit/i) {
        return "Sorry, the upstream model provider is currently experiencing high demand. Please try again.";
    }

    if ($code =~ /user_global_rate_limited/i) {
        return "You've hit your global rate limit. Please upgrade your plan or wait before making more requests.";
    }

    # Per-model rate limit
    if ($code =~ /user_model_rate_limited/i) {
        return "You've hit the rate limit for this model. Please try again.";
    }

    # Integration-wide rate limit
    if ($code =~ /integration_rate_limited/i) {
        return "Sorry, GitHub Copilot is currently experiencing high demand. Please try again in a few moments.";
    }

    # Weekly rate limit - don't suggest retry time (it's weekly, not seconds)
    if ($code =~ /user_weekly_rate_limited/i) {
        return "Sorry, you've exceeded your weekly rate limit. Please review your usage.";
    }

    # Monthly rate limit - don't suggest retry time (it's monthly, not seconds)
    if ($code =~ /user_monthly_rate_limited/i) {
        return "Sorry, you've exceeded your monthly rate limit. Please review your usage.";
    }

    # Generic rate limit (no specific code match)
    return undef;
}

=head2 _get_quota_exceeded_user_message

Generate a user-friendly message for quota exceeded errors based on error codes.

Based on GitHub Copilot's quota error code hierarchy:
- free_quota_exceeded: Free tier quota exhausted
- quota_exceeded: AI Credits exhausted
- overage_limit_reached: Overage limit reached

Arguments:
- $info: Hashref with optional 'code' field
- $copilot_plan: User's Copilot plan (free, individual, individual_pro)

Returns: User-friendly message string

=cut

sub _get_quota_exceeded_user_message {
    my ($info, $copilot_plan) = @_;

    $copilot_plan //= '';
    my $code = $info && $info->{code} ? $info->{code} : '';

    # Free tier quota exceeded
    if ($code eq 'free_quota_exceeded') {
        return "You've reached your monthly chat messages quota. Upgrade to Copilot Pro (30-day free trial) or wait for your quota to reset.";
    }

    # General quota exceeded
    if ($code eq 'quota_exceeded') {
        if ($copilot_plan eq 'free') {
            return "You've reached your monthly chat messages quota. Upgrade to Copilot Pro for higher limits.";
        }
        if ($copilot_plan eq 'individual' || $copilot_plan eq 'individual_pro') {
            return "You've exhausted your AI Credits. Please enable additional paid usage or switch to Auto mode.";
        }
        return "You've exhausted your AI Credits. To continue working, switch to Auto mode.";
    }

    if ($code eq 'overage_limit_reached') {
        return "You cannot accrue additional AI Credits at this time. Please contact GitHub Support if you need assistance.";
    }

    # Z.AI insufficient balance (code 1113)
    if ($code eq '1113') {
        return "Your Z.AI account has insufficient balance or no active resource package. Please recharge your account to continue.";
    }

    # Generic quota exceeded
    return "You've reached your API quota limit. Please check your plan details.";
}

=head2 handle_error_response

Classify and handle API error responses.

Determines if errors are retryable (rate limits, server errors, auth recovery)
or fatal (auth failures, unknown errors). Returns structured result with
retry guidance.

Arguments:
- $resp: HTTP::Response object
- $json: Original request JSON (for debugging)
- $is_streaming: Boolean, true if this was a streaming request

Returns:
- Hashref with: success, error, retryable, retry_after, error_type

=cut

sub handle_error_response {
    my ($self, @args) = @_;
    return $self->_handle_error_response_impl(@args);
}

=head2 _parse_retry_after_value (Internal)

Arguments: $value - a Retry-After header value (integer seconds or HTTP-date)
Returns: seconds to wait, or undef when the value cannot be understood

A provider may answer with either form. Treating an HTTP-date as a number
turns "Wed, 21 Oct 2026 07:28:00 GMT" into a wait measured in decades, so
both forms are parsed explicitly and anything unrecognized is dropped in
favor of the caller's default.

=cut

sub _parse_retry_after_value {
    my ($value) = @_;
    return undef unless defined $value && length $value;

    return int($value) if $value =~ /^\s*(\d+(?:\.\d+)?)\s*$/;

    # HTTP-date. HTTP::Date ships with HTTP::Tiny, so it is safe to use when
    # present; without it, an unparseable date is better ignored than guessed.
    my $epoch = eval {
        require HTTP::Date;
        HTTP::Date::str2time($value);
    };
    return undef unless defined $epoch;

    my $wait = int($epoch - time());
    return $wait > 0 ? $wait : 0;
}

=head2 _retry_after_hint (Internal)

Arguments: $resp, $passed_headers
Returns: seconds from a Retry-After header, or undef

Checks the headers the caller passed in (streaming responses capture them
separately) and then the response object itself.

=cut

sub _retry_after_hint {
    my ($resp, $passed_headers) = @_;

    my $raw;
    if (ref($passed_headers) eq 'HASH') {
        $raw = $passed_headers->{'retry-after'};
    } elsif (ref($passed_headers) && $passed_headers->can('header')) {
        $raw = $passed_headers->header('Retry-After');
    }

    if (!defined $raw && ref($resp) && $resp->can('header')) {
        $raw = eval { $resp->header('Retry-After') };
    }
    if (!defined $raw && ref($resp) eq 'HASH' && ref($resp->{headers}) eq 'HASH') {
        $raw = $resp->{headers}{'retry-after'};
    }

    return _parse_retry_after_value($raw);
}

=head2 _is_provider_unavailable (Internal)

Arguments: $status, $error, $content, $resp, $error_obj
Returns: true when the provider says this model cannot be invoked at all

This classification is permanent, so it must not fire on prose that a
shared gateway emits during an outage. "Service unavailable" and a bare
"model unavailable" on a 503 are what nginx and provider front doors say
when they cannot reach any backend; those clear on their own and belong in
the retry path. Only claim permanence when the provider names the model as
degraded or decommissioned, or when a 400/404 states the model itself is
unavailable.

=cut

sub _is_provider_unavailable {
    my ($status, $error, $content, $resp, $error_obj) = @_;

    my $text = defined $error ? $error : '';
    $text .= ' ' . ($content->{detail} // '') if ref($content) eq 'HASH';
    $text .= ' ' . ($resp->{content} // '') if ref($resp) eq 'HASH';

    return 1 if $text =~ /DEGRADED function cannot be invoked|backend unavailable|model_decommissioned/i;
    return 1 if ref($error_obj) eq 'HASH'
             && ($error_obj->{code} // '') =~ /model_not_available|model_decommissioned/i;

    if ($status == 400 || $status == 404) {
        return 1 if $text =~ /model (?:is )?(?:currently )?unavailable|model_not_available/i;
    }

    return 0;
}

sub _handle_error_response_impl {

    my ($self, $resp, $json, $is_streaming, %opts) = @_;

    my $attempt_token_recovery = $opts{attempt_token_recovery};
    my $passed_headers = $opts{headers};

    # Parse the error response (decoded body, extracted error object, normalized status)
    my $parsed = $self->_parse_error_response($resp, $is_streaming);
    my $status = $parsed->{status};
    my $error = $parsed->{error};
    my $content = $parsed->{content};
    my $error_obj = $parsed->{error_obj};
    my $detected_rate_limit_code = $parsed->{detected_rate_limit_code};

    my $retryable = 0;
    my $retry_after = undef;
    my $is_retryable_error = 0;
    my $error_type = undef;

    # Handle rate limiting (429)
    if ($status == 429) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 60;
        $error_type = 'rate_limit';

        # Extract retry_after from multiple sources, in order of reliability
        my $retry_source = 'default';
        my $retry_after_header;
        my $reset_timestamp = '';  # Initialize to avoid uninitialized warnings in log messages

        # Extract reset/retry info from headers first (before main extraction loop)
        if ($passed_headers) {
            # Use headers passed directly (from streaming responses)
            # $passed_headers may be a plain hash or a HTTP::Headers object
            if (ref($passed_headers) eq 'HASH') {
                $retry_after_header = $passed_headers->{'retry-after'} || $passed_headers->{'x-ratelimit-user-retry-after'};
                $reset_timestamp = $passed_headers->{'x-ratelimit-reset'};
            } elsif ($passed_headers->can('header')) {
                $retry_after_header = $passed_headers->header('Retry-After') // $passed_headers->header('X-RateLimit-User-Retry-After');
                $reset_timestamp = $passed_headers->header('X-RateLimit-Reset');
            }
        }
        
        # Debug: log all rate limit headers for weekly/monthly limit diagnosis
        if ($detected_rate_limit_code && $detected_rate_limit_code =~ /user_weekly_rate_limited|user_monthly_rate_limited/i) {
            my $header_debug = 'Rate limit headers debug: ';
            if (ref($passed_headers) eq 'HASH') {
                $header_debug .= "hash{retry-after}=$passed_headers->{'retry-after'}, ";
                $header_debug .= "hash{x-ratelimit-user-retry-after}=$passed_headers->{'x-ratelimit-user-retry-after'}, ";
                $header_debug .= "hash{x-ratelimit-reset}=$passed_headers->{'x-ratelimit-reset'}";
            } elsif (ref($passed_headers) && $passed_headers->can('header')) {
                $header_debug .= "object{" . ref($passed_headers) . "}";
                $header_debug .= " Retry-After=" . (defined($passed_headers->header('Retry-After')) ? "'" . $passed_headers->header('Retry-After') . "'" : 'undef');
                $header_debug .= " X-RateLimit-User-Retry-After=" . (defined($passed_headers->header('X-RateLimit-User-Retry-After')) ? "'" . $passed_headers->header('X-RateLimit-User-Retry-After') . "'" : 'undef');
                $header_debug .= " X-RateLimit-Reset=" . (defined($passed_headers->header('X-RateLimit-Reset')) ? "'" . $passed_headers->header('X-RateLimit-Reset') . "'" : 'undef');
            } else {
                $header_debug .= "passed_headers is " . (defined($passed_headers) ? "'$passed_headers' (" . ref($passed_headers) . ")" : 'undef');
            }
            log_debug('ResponseHandler', $header_debug);
        }

        if ($error =~ /(?:retry\s+in|please\s+wait)\s+([\d.]+)\s*s(?:econds?)?/i) {
            $retry_after = int($1) + 1;
            $retry_source = 'error_message';
        } elsif (defined $retry_after_header && length $retry_after_header) {
            # Parse rather than trust: Retry-After may be an HTTP-date, and
            # assigning the raw string turns that into a multi-decade wait.
            my $parsed_wait = _parse_retry_after_value($retry_after_header);
            if (defined $parsed_wait) {
                $retry_after = $parsed_wait;
                $retry_source = 'header';
            }
        }
        # Also check for retryAfter in the error body (GitHub Copilot may return this)
        elsif (ref($error_obj) eq 'HASH' && $error_obj->{retryAfter}) {
            $retry_after = $error_obj->{retryAfter};
            $retry_source = 'body_retryAfter';
        }
        # Check for reset timestamp (GitHub may return epoch seconds)
        elsif (ref($error_obj) eq 'HASH' && $error_obj->{retryAfterTimestamp}) {
            $retry_after = int($error_obj->{retryAfterTimestamp} - time());
            $retry_after = 1 if $retry_after < 1;
            $retry_source = 'body_timestamp';
        }
        
        # Fallback: ensure retry_after has a value if not set by any branch
        $retry_after //= 60;
        
        # Ensure reset_timestamp is defined for logging
        $reset_timestamp //= '';
        $retry_source //= 'unknown';

        log_debug('ResponseHandler', "Rate limit detected (code=$detected_rate_limit_code), retry_after=$retry_after (source=$retry_source), reset_timestamp=$reset_timestamp");
        # Log raw error body for debugging rate limit timing info
        if ($content && ref($content) eq 'HASH') {
            log_debug('ResponseHandler', "Rate limit error body: " . encode_json($content));
        }

        # Try to get user-friendly message based on error code
        my $rate_limit_info = {
            retry_after     => $retry_after,
            code           => $detected_rate_limit_code,
            reset_timestamp => $reset_timestamp,
        };
        my $user_message = _get_rate_limit_user_message($rate_limit_info);

        # Also check for Copilot-style quota messages ("You've used X% of your session rate limit")
        # These come in error_obj.message or error_obj.reason and should be preserved as system_message
        if (!$user_message && $error_obj && ref($error_obj) eq 'HASH') {
            my $quota_msg = $error_obj->{message} // $error_obj->{reason} // '';
            # Match both "you've used" and "you have used" patterns
            if ($quota_msg =~ /you(?:'ve| have) used \d+%? of your? (session )?rate limit/i ||
                $quota_msg =~ /percent_remaining/i) {
                $user_message = $quota_msg;
                log_debug('ResponseHandler', "Captured Copilot quota message: $quota_msg");
            }
        }

        # Weekly/monthly limits don't reset quickly - don't use misleading retry_after header
        # The header might say "retry in 1 second" but the actual limit takes days to reset
        log_debug('ResponseHandler', "Rate limit check: detected_code=$detected_rate_limit_code, retry_after=$retry_after, reset_ts=$reset_timestamp");
        log_debug('ResponseHandler', "Rate limit error_obj: " . encode_json($error_obj)) if $error_obj;
        if ($detected_rate_limit_code && $detected_rate_limit_code =~ /user_weekly_rate_limited|user_monthly_rate_limited/i) {
            # For weekly/monthly limits, we need the actual reset time from x-ratelimit-user-retry-after
            # The short retry-after header (e.g., "4") is misleading for weekly limits
            my $actual_retry_after;
            my $long_retry_header;
            
            # Try to get the long-duration retry header specifically
            if (ref($passed_headers) eq 'HASH') {
                $long_retry_header = $passed_headers->{'x-ratelimit-user-retry-after'};
            } elsif ($passed_headers && $passed_headers->can('header')) {
                $long_retry_header = $passed_headers->header('X-RateLimit-User-Retry-After');
            }
            
            if ($long_retry_header && $long_retry_header =~ /^\d+$/) {
                # x-ratelimit-user-retry-after is already in seconds
                $actual_retry_after = int($long_retry_header);
                log_debug('ResponseHandler', "Using x-ratelimit-user-retry-after: ${actual_retry_after}s");
            } elsif ($reset_timestamp && $reset_timestamp =~ /^\d+$/ && $reset_timestamp > time()) {
                $actual_retry_after = int($reset_timestamp - time());
            } elsif (defined $self->{_rate_limit_reset_in} && $self->{_rate_limit_reset_in} > 0) {
                # Use cached reset time from previous successful responses
                $actual_retry_after = $self->{_rate_limit_reset_in};
                log_debug('ResponseHandler', "Using cached rate limit reset time: ${actual_retry_after}s");
            } else {
                # API didn't provide accurate reset time - don't show misleading value
                log_debug('ResponseHandler', "No reset time available: long_retry_header=" . 
                    (defined $long_retry_header ? $long_retry_header : 'undef') . 
                    ", retry_after_header=" . (defined $retry_after_header ? $retry_after_header : 'undef') .
                    ", reset_timestamp=$reset_timestamp, _rate_limit_reset_in=" . 
                    (defined $self->{_rate_limit_reset_in} ? $self->{_rate_limit_reset_in} : 'undef'));
                $actual_retry_after = undef;
            }
            $retry_after = 0;  # Don't suggest a retry time - it's not accurate
            $is_retryable_error = 0;  # Don't retry weekly/monthly limits
            $retryable = 0;
            
            # Build error message with expiration time if available
            my $expiration_str = '';
            if (defined($actual_retry_after) && $actual_retry_after > 0) {
                my $days = int($actual_retry_after / 86400);
                my $hours = int(($actual_retry_after % 86400) / 3600);
                if ($days > 0) {
                    $expiration_str = sprintf(" This limit expires in ~%d hours (%d days).", $actual_retry_after / 3600, $days);
                } elsif ($hours > 0) {
                    $expiration_str = sprintf(" This limit expires in ~%d hours.", $hours);
                } else {
                    $expiration_str = sprintf(" This limit expires in ~%d minutes.", int($actual_retry_after / 60));
                }
            }
            
            # Check if alternative providers are available for provider switch suggestion
            my $provider_switch = '';
            eval {
                require CLIO::Providers;
                my @providers = CLIO::Providers::list_providers();
                if (@providers > 1) {
                    $provider_switch = " Please switch to another provider to continue this session.";
                }
            };
            
            $error = "Sorry, you've exceeded your weekly rate limit.${provider_switch}${expiration_str}";
            # Pass via error_obj for WorkflowOrchestrator to extract
            $error_obj->{_preserved_retry_after} = $actual_retry_after if defined($actual_retry_after);
            
            # Don't set rate_limit_until for weekly/monthly limits - the short retry_after
            # is misleading and the /usage display would show wrong info
            $self->{rate_limit_until} = 0;
            
            # Store rate limit per-provider for /usage display
            my $rl_provider = $self->_get_current_provider();
            if ($self->{session} && $self->{session}->can('state')) {
                my $state = $self->{session}->state();
                $state->{rate_limits} //= {};
                $state->{rate_limits}{$rl_provider} //= {};
                $state->{rate_limits}{$rl_provider}{rate_limit_until} = 0;
                $state->{rate_limits}{$rl_provider}{rate_limit_code} = $detected_rate_limit_code;
            } elsif ($self->{session}) {
                $self->{session}{rate_limit_until} = 0;
                $self->{session}{rate_limit_code} = $detected_rate_limit_code;
            }
            
            log_debug('ResponseHandler', "Weekly/monthly rate limit detected: $detected_rate_limit_code" . 
                (defined($actual_retry_after) ? sprintf(", expires in %d seconds (~%.1f hours)", $actual_retry_after, $actual_retry_after / 3600) : " (reset time unknown)"));
            
            # Build result directly for weekly/monthly limits (skip else/elsif chains)
            my $weekly_result = { success => 0, error => $error, _error => $error };
            $weekly_result->{retryable} = 0;
            $weekly_result->{error_type} = 'rate_limit';
            $weekly_result->{rate_limit_code} = $detected_rate_limit_code if $detected_rate_limit_code;
            $weekly_result->{error_obj} = $error_obj if $error_obj;
            
            log_debug('ResponseHandler', "Final error being returned: $error");
            return $weekly_result;
        }
        # Handle Z.AI usage limit (codes 1308 and 1310) - non-retryable, resets at specific time
        # Error message format: "Usage limit reached for 5 hour. Your limit will reset at 2026-04-17 07:03:43"
        # Code 1310: "Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-04-24 02:02:21"
        elsif ($detected_rate_limit_code =~ /^\d+$/ && ($detected_rate_limit_code == 1308 || $detected_rate_limit_code == 1310)) {
            my $actual_retry_after;
            my $reset_str;
            
            # Parse reset time from error message: "Your limit will reset at YYYY-MM-DD HH:MM:SS"
            # Z.AI returns datetime in CST (Beijing Time, UTC+8)
            if ($error =~ /reset at (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})/) {
                $reset_str = $1;
                eval {
                    require Time::Piece;
                    # Parse as CST (UTC+8) explicitly by appending timezone marker
                    my $reset_time = Time::Piece->strptime($reset_str . " +0800", "%Y-%m-%d %H:%M:%S %z");
                    $actual_retry_after = int($reset_time->epoch - time());
                    log_debug('ResponseHandler', "Parsed Z.AI reset time: $reset_str (CST) -> ${actual_retry_after}s until reset");
                };
                if ($@ || !defined($actual_retry_after)) {
                    log_debug('ResponseHandler', "Failed to parse Z.AI reset time '$reset_str': $@");
                    $actual_retry_after = undef;
                }
            } else {
                log_debug('ResponseHandler', "No reset time found in Z.AI error message");
            }
            
            $retry_after = 0;
            $is_retryable_error = 0;
            $retryable = 0;
            
            # Build error message with human-readable reset time and local time
            my $expiration_str = '';
            if (defined($actual_retry_after) && $actual_retry_after > 0) {
                my $days = int($actual_retry_after / 86400);
                my $hours = int(($actual_retry_after % 86400) / 3600);
                my $mins = int(($actual_retry_after % 3600) / 60);
                
                my $delta_str;
                if ($days > 0) {
                    $delta_str = sprintf("%dd %dh", $days, $hours);
                } elsif ($hours > 0) {
                    $delta_str = sprintf("%dh %dm", $hours, $mins);
                } else {
                    $delta_str = sprintf("%dm", $mins);
                }
                
                # Also show local time of reset for clarity
                require Time::Piece;
                my $reset_epoch = Time::Piece->strptime($reset_str . " +0800", "%Y-%m-%d %H:%M:%S %z")->epoch;
                my $reset_local = Time::Piece->new($reset_epoch)->strftime("%H:%M %Z");
                $expiration_str = sprintf(" This limit expires in %s (reset at %s local).", $delta_str, $reset_local);
            }
            
            # Check if alternative providers are available
            my $provider_switch = '';
            eval {
                require CLIO::Providers;
                my @providers = CLIO::Providers::list_providers();
                if (@providers > 1) {
                    $provider_switch = " Please switch to another provider to continue this session.";
                }
            };
            
            $error = "Sorry, you've exceeded your Z.AI usage limit.${provider_switch}${expiration_str}";
            
            # Store reset info in session for /usage display
            $error_obj->{_preserved_retry_after} = $actual_retry_after if defined($actual_retry_after);
            $self->{rate_limit_until} = 0;
            
            if ($self->{session} && $self->{session}->can('state')) {
                my $state = $self->{session}->state();
                my $rl_provider = $self->_get_current_provider();
                $state->{rate_limits} //= {};
                $state->{rate_limits}{$rl_provider} //= {};
                $state->{rate_limits}{$rl_provider}{rate_limit_until} = 0;
                $state->{rate_limits}{$rl_provider}{rate_limit_code} = 'zai_usage_limit';
                # Store human-readable reset time for /usage display
                if ($reset_str) {
                    $state->{zai_reset_time} = $reset_str . " CST";
                }
                if (defined $actual_retry_after) {
                    $state->{zai_reset_in} = $actual_retry_after;
                }
            } elsif ($self->{session}) {
                $self->{session}{rate_limit_until} = 0;
                $self->{session}{rate_limit_code} = 'zai_usage_limit';
                if ($reset_str) {
                    $self->{session}{zai_reset_time} = $reset_str . " CST";
                }
                if (defined $actual_retry_after) {
                    $self->{session}{zai_reset_in} = $actual_retry_after;
                }
            }
            
            log_debug('ResponseHandler', "Z.AI usage limit detected (code=$detected_rate_limit_code)" . 
                (defined($actual_retry_after) ? sprintf(", expires in %d seconds (~%.1f hours)", $actual_retry_after, $actual_retry_after / 3600) : " (reset time unknown)"));
            
            my $zai_result = { success => 0, error => $error, _error => $error };
            $zai_result->{retryable} = 0;
            $zai_result->{error_type} = 'rate_limit';
            $zai_result->{rate_limit_code} = 'zai_usage_limit';
            $zai_result->{error_obj} = $error_obj if $error_obj;
            
            log_debug('ResponseHandler', "Final error being returned: $error");
            return $zai_result;
        }
        # Handle Z.AI concurrency/frequency limits (codes 1302, 1303, 1305)
        # 1302 = High concurrency, 1303 = High frequency -> short retry (3-5s)
        # 1305 = General rate limit -> medium retry (30s)
        # These are retryable with shorter backoff than the default 60s
        elsif ($detected_rate_limit_code =~ /^\d+$/ &&
               ($detected_rate_limit_code == 1302 ||
                $detected_rate_limit_code == 1303 ||
                $detected_rate_limit_code == 1305)) {
            my $zai_rl_type;
            if ($detected_rate_limit_code == 1302) {
                $zai_rl_type = 'concurrency';
                $retry_after = 3;
            } elsif ($detected_rate_limit_code == 1303) {
                $zai_rl_type = 'frequency';
                $retry_after = 5;
            } else {
                $zai_rl_type = 'rate_limit';
                $retry_after = 30;
            }

            $is_retryable_error = 1;
            $retryable = 1;
            $error = sprintf("Z.AI %s limit (code %s)", $zai_rl_type, $detected_rate_limit_code);
            log_debug('ResponseHandler', "Z.AI $zai_rl_type limit (code=$detected_rate_limit_code), retry_after=${retry_after}s");
        } elsif ($user_message) {
            $error = $user_message;
        } else {
            $error = "API rate limit exceeded";
        }

        # Handle Copilot-style quota messages ("You've used X% of your session rate limit")
        # These are non-retryable - the user needs to wait for reset, can't fix with retry
        if ($user_message && $user_message =~ /you(?:'ve| have) used \d+%? of your? (session )?rate limit/i) {
            $is_retryable_error = 0;
            $retryable = 0;
            $retry_after = 0;
            $error_type = 'rate_limit';
            $error = $user_message;  # Return the message directly, no "Retrying in X seconds"
            log_debug('ResponseHandler', "Copilot session rate limit detected (non-retryable): $user_message");

            my $copilot_result = { success => 0, error => $error, _error => $error };
            $copilot_result->{retryable} = 0;
            $copilot_result->{retry_after} = 0;
            $copilot_result->{error_type} = 'rate_limit';
            $copilot_result->{rate_limit_code} = 'copilot_session_limit';
            $copilot_result->{system_message} = $user_message;
            $copilot_result->{error_obj} = $error_obj if $error_obj;
            log_debug('ResponseHandler', "Final error being returned: $error");
            return $copilot_result;
        }
    }
    # Handle quota exceeded errors (non-retryable - user must take action)
    # Detected via semantic codes in error body, not HTTP status
    elsif (ref($error_obj) eq 'HASH' && $error_obj->{code} &&
           ($error_obj->{code} eq 'quota_exceeded' ||
            $error_obj->{code} eq 'free_quota_exceeded' ||
            $error_obj->{code} eq 'overage_limit_reached' ||
            $error_obj->{code} eq '1113')) {
        $is_retryable_error = 0;
        $retryable = 0;
        $error_type = 'quota_exceeded';

        # Get user-friendly message based on error code
        my $copilot_plan = $self->{session}{copilot_plan} if $self->{session};
        my $user_message = _get_quota_exceeded_user_message($error_obj, $copilot_plan);
        $error = $user_message;
        log_debug('ResponseHandler', "Quota exceeded (code=$error_obj->{code}): $user_message");
    }
    # Handle authentication failures (401, 403)
    # RFC 9110: 401 = "I don't know you" (invalid credentials), 403 = "I know you but you're not allowed"
    # We treat these differently:
    #   - 401: Token is invalid, recovery makes sense
    #   - 403: Check if it's a permanent failure (subscription required, model unavailable) before recovering
    # Handle region unavailability BEFORE auth (non-retryable).
    # The model exists but isn't available in the user's geographic region or data residency.
    elsif (($status == 400 || $status == 403) && (
        $error =~ /\bregion(?:unavailable|not[_ -]?(?:available|supported))?\b/i
        || $error =~ /\bnot\s+available\s+in\s+(?:your\s+)?(?:region|country|location)\b/i
        || $error =~ /\bdata\s+residency\b/i
        || (ref($error_obj) eq 'HASH' && (($error_obj->{code} // '') =~ /region[_]?(?:unavailable|not[_]?available)|geo[_]?restriction/i))
    )) {
        $is_retryable_error = 0;
        $retryable = 0;
        $error_type = 'region_unavailable';
        $error = "The model is not available in your region or data-residency setting. "
               . "Switch to a model deployed in a region you can access.\n\n"
               . "Provider detail: $error";
        # Demoted from log_warning -> log_debug. Themed error display is the
        # user-facing surface.
        log_debug('ResponseHandler', "Region unavailable (non-retryable): $error");
    }

    # Handle account-level deactivation BEFORE auth (non-retryable - user must contact support or admin).
    elsif (($status == 400 || $status == 403) && (
        $error =~ /\b(?:account|organization|workspace)\s+(?:deactivated|suspended|disabled|locked|terminated|blocked|banned)\b/i
        || $error =~ /\borganization\s+(?:is\s+)?inactive\b/i
        || $error =~ /\borganization\s+has\s+been\s+deactivated\b/i
        || (ref($error_obj) eq 'HASH' && (($error_obj->{code} // '') =~ /account[_]?(?:deactivated|suspended|disabled)|org[_]?(?:deactivated|inactive)/i))
    )) {
        $is_retryable_error = 0;
        $retryable = 0;
        $error_type = 'account_disabled';
        $error = "Your account or organization has been deactivated/suspended by the provider. "
               . "Contact the provider's support or your account admin to restore access.\n\n"
               . "Provider detail: $error";
        # Demoted from log_warning -> log_debug. Themed error display is the
        # user-facing surface.
        log_debug('ResponseHandler', "Account disabled (non-retryable): $error");
    }

    elsif ($status == 401 || $status == 403) {
        # For 403, check if the error message indicates a permanent failure that token recovery won't fix
        my $is_permanent_auth_failure = 0;
        my $original_error_msg = $error;  # Preserve original error for permanent failures

        if ($status == 403) {
            # Check for subscription/upgrade/payment required errors
            # These are permanent - retrying won't help
            # Handle both hash errors ({message => "...", code => "..."}) and plain string errors
            my $err_msg = '';
            if (ref($error_obj) eq 'HASH') {
                $err_msg = $error_obj->{message} // '';
            } elsif (!ref($error_obj)) {
                # Plain string error - use the error string directly
                $err_msg = "$error_obj";
            }

            if ($err_msg =~ /subscription|upgrade|paid|requires? (a |the )?(subscription|model|plan)/i) {
                $is_permanent_auth_failure = 1;
                log_debug('ResponseHandler', "403 permanent auth failure detected (subscription/upgrade required): $err_msg");
            }
        }

        if ($is_permanent_auth_failure) {
            # Permanent failure - don't attempt recovery, just report the original error
            $is_retryable_error = 0;
            $retryable = 0;
            $error_type = 'auth_failed';
            # Preserve the actual provider error message
            $error = $original_error_msg;
            log_debug('ResponseHandler', "Returning permanent 403 error without recovery attempt");
        }
        else {
            # Potentially transient auth failure (401, or 403 without subscription keywords)
            log_debug('ResponseHandler', "Authentication error ($status), attempting token recovery");

            my $recovered = 0;
            if ($attempt_token_recovery) {
                $recovered = $attempt_token_recovery->();
            }

            if ($recovered) {
                $is_retryable_error = 1;
                $retryable = 1;
                $retry_after = 1;
                $error_type = 'auth_recovered';
                $error = "Authentication token was refreshed mid-request";
            } else {
                $error = "Authentication failed (HTTP $status). Your token may have expired or been revoked. "
                       . "Please run /api logout then /api login to re-authenticate.";
                $error_type = 'auth_failed';
            }
        }
    }
    # Handle provider backend unavailability (NVIDIA NIM "DEGRADED function cannot be invoked", etc.).
    # Non-retryable: the model itself cannot be invoked on the provider's infrastructure, so retrying
    # or trimming context cannot help. Surface the real error to the user with actionable guidance.
    # Checked BEFORE the generic 5xx handler so 503s with availability semantics aren't retried.
    # Also scans the raw response body because NVIDIA's format puts the DEGRADED text at the
    # top-level `detail` field rather than in `error.message`, so $error alone won't catch it.
    elsif (($status == 400 || $status == 404 || $status == 503)
        && _is_provider_unavailable($status, $error, $content, $resp, $error_obj)) {
        $is_retryable_error = 0;
        $retryable = 0;
        $error_type = 'provider_unavailable';
        my $detail = $error;
        if (ref($content) eq 'HASH' && $content->{detail}) {
            $detail = $content->{detail};
        } elsif ($resp->{content} && $resp->{content} =~ /"detail"\s*:\s*"([^"]+)"/) {
            $detail = $1;
        }
        $error = "The AI provider reports this model is currently unavailable on their infrastructure. "
               . "Try a different model, or wait and retry later.\n\n"
               . "Provider detail: $detail";
        # Demoted from log_warning -> log_debug. Themed error display is the
        # user-facing surface.
        log_debug('ResponseHandler', "Provider unavailable (non-retryable): $detail");
    }

    # Handle upstream timeouts distinctly from generic server_error.
    # Timeouts (504 Gateway Timeout, 408 Request Timeout, or 5xx with "timeout" in body)
    # benefit from longer backoff than transient 5xx - retrying in 2s won't help if the
    # upstream is still processing. Give them 30s+ before retry so the upstream has time
    # to clear its backlog.
    elsif ($status == 408 || $status == 504 ||
           ($status >= 500 && $status < 600 &&
            $error =~ /\b(?:request\s+timeout|upstream\s+timeout|deadline\s+exceeded|read\s+timeout|gateway\s+timeout)\b/i)) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 30;
        $error_type = 'timeout';
        $error = "The AI provider timed out responding to the request. "
               . "This is usually transient (the upstream was busy). Retrying after a longer wait.\n\n"
               . "Provider detail: $error";
        log_debug('ResponseHandler', "Timeout (retryable with long backoff): $error");
    }

    # Handle upstream/internal overload distinctly from generic 5xx server_error.
    # "engine_overloaded", "internal_error", "upstream_error" etc. are usually transient
    # - the upstream provider's model is overloaded right now. Exponential backoff helps
    # because these often clear within 30-60s.
    elsif ($status >= 500 && $status < 600 && (
        $error =~ /\b(?:engine[_ -]?overloaded|model[_ -]?overloaded|server[_ -]?overloaded|service[_ -]?overloaded)\b/i
        || $error =~ /\bupstream[_ -]?(?:error|provider[_ -]?error|provider[_ -]?issue)\b/i
        || (ref($error_obj) eq 'HASH' && (($error_obj->{code} // '') =~ /engine[_]?overloaded|model[_]?overloaded|server[_]?overloaded|internal[_]?error/i))
    )) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 10;
        $error_type = 'overloaded';
        $error = "The AI provider reports their upstream is overloaded. "
               . "This is usually transient - retrying after a short wait should resolve it.\n\n"
               . "Provider detail: $error";
        log_debug('ResponseHandler', "Overloaded (retryable with backoff): $error");
    }
    # Handle OpenAI's "Slow Down" 503 distinctly from generic overload.
    # Per OpenAI docs (https://platform.openai.com/docs/guides/error-codes/api-errors):
    # "Reduce your request rate to its original level, keep it stable for at
    #  least 15 minutes, and then gradually increase it."
    # This is harder to recover from than generic engine_overloaded - the
    # throttle learns the actual ceiling and waits 15+ minutes before
    # letting us back in. Longer retry + aggressive throttle learning.
    elsif ($status == 503 && $error =~ /\bslow[\s_]?down\b/i) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 60;
        $error_type = 'overloaded';
        $error = "OpenAI is throttling this account with a 'Slow Down' response (HTTP 503). "
               . "Per OpenAI's docs, you must reduce request rate to its original level and keep it "
               . "stable for at least 15 minutes before gradually increasing again. "
               . "The throttle has been updated to reflect this limit.\n\n"
               . "Provider detail: $error";
        log_debug('ResponseHandler', "OpenAI Slow Down detected - aggressive throttle learning triggered: $error");

        # Aggressive throttle learning - tell APIManager to learn this
        # model's limit immediately. APIManager exposes this through
        # report_rate_limit_for_model which counts recent requests to
        # determine the learned ceiling.
        if ($self->{_apimanager} && $self->{_apimanager}->can('report_rate_limit_for_model')) {
            $self->{_apimanager}->report_rate_limit_for_model($self->_get_current_model());
        }
    }

    # Handle transient server errors (5xx except 599 which is handled as connection_error)
    elsif ($status >= 500 && $status < 599) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 2;
        $error_type = 'server_error';
        # A provider that tells us when to come back knows better than our
        # default does. Take the hint only when it is longer - "Retry-After:
        # 0" on an overloaded pool must not undercut the backoff curve.
        my $hint = _retry_after_hint($resp, $passed_headers);
        if (defined $hint && $hint > $retry_after) {
            $retry_after = $hint;
            log_debug('ResponseHandler', "Honoring Retry-After: ${hint}s on HTTP $status");
        }
        # The retry narration is RetryPolicy's job now: it knows the attempt
        # number and the wait it is about to sleep. What belongs here is the
        # failure itself. Keeping "Retrying..." in $error meant that when the
        # budget ran out the final message read "Maximum retries exceeded:
        # Server temporarily unavailable (503). Retrying..." - promising a
        # retry in the same breath as giving up.
        $error = "Server temporarily unavailable (HTTP $status)";
    }
    # Handle connection errors (599 = curl/HTTP::Tiny internal failure)
    elsif ($status == 599 || $status < 100) {
        my $reason  = eval { $resp->message } // 'unknown';
        my $subtype = ref($resp) ? eval { $resp->{connection_subtype} } : undef;
        if (is_local_write_subtype($subtype)) {
            # A local disk failure, not a transport failure: the request
            # payload could not be written to its temp file (ENOSPC, EDQUOT,
            # EACCES) or curl could not write/read its own scratch files.
            # The request never left this machine, so retrying cannot help -
            # the retry budget for connection_error is unbounded, which turned
            # a full /tmp into "Connection error. Retrying... (attempt N/∞)"
            # forever, each attempt creating more temp files.
            $is_retryable_error = 0;
            $retryable = 0;
            $error_type = 'local_io_error';
            $error = "Local disk error: $reason. The request was not sent. "
                   . "Free space in the temporary directory ("
                   . (length($ENV{TMPDIR} // '') ? $ENV{TMPDIR} : '/tmp')
                   . ") and try again.";
        }
        else {
            $is_retryable_error = 1;
            $retryable = 1;
            $retry_after = 3;
            $error_type = 'connection_error';
            # Same split as the 5xx branch above: state the failure, leave the
            # retry promise to the code that actually schedules the retry.
            $error = "Connection error: $reason";
        }
    }
    # Handle token limit exceeded (400). Covers multiple provider formats:
    # - Anthropic: model_max_prompt_tokens_exceeded
    # - OpenAI/Ollama/etc: context_length_exceeded, prompt token count exceeds
    # - OpenRouter/OpenAI-style: "maximum context length is N tokens"
    # - Generic: "reduce the length of either one" (OpenRouter variant)
    # - llama.cpp: exceed_context_size_error, "request (N tokens) exceeds the
    #   available context size (M tokens)"
    elsif ($status == 400 && ($error =~ /model_max_prompt_tokens_exceeded|context_length_exceeded|prompt token count.*exceeds/i
                               || $error =~ /maximum.context.length/i
                               || $error =~ /reduce.*(?:prompt|input|context|length)/i
        || $error =~ /exceed.*(?:context|input)\s*size/i
                               || $error =~ /exceeds?.*maximum.*(?:input|context|prompt)\s*(?:length|tokens?)/i
                               || (ref($error_obj) eq 'HASH' && ($error_obj->{type} // '') eq 'exceed_context_size_error'))) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 0;
        $error_type = 'token_limit_exceeded';
        $error = "Token limit exceeded: The conversation history is too long for the model's context window. "
               . "Will attempt to trim conversation history and retry.";
        log_debug('ResponseHandler', "Token limit exceeded (context overflow) - will retry after trimming");
    }
    # Handle malformed tool call JSON (400)
    elsif ($status == 400 && ($error =~ /invalid.*json.*tool.*call|tool.*call.*invalid.*json/i ||
                               $error =~ /request body is not valid json|invalid.*json|json.*parse|malformed.*json/i)) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 1;
        $error_type = 'malformed_tool_json';

        if ($json) {
            if (open my $fh, '>>', '/tmp/clio_json_errors.log') {
                print $fh "\n" . "=" x 80 . "\n";
                print $fh "[" . scalar(localtime) . "] API Rejected JSON\n";
                print $fh "HTTP Status: $status\n";
                print $fh "Error: $error\n";
                print $fh "Payload (first 5000 chars):\n";
                print $fh substr($json, 0, 5000) . "\n";
                if (length($json) > 5000) {
                    print $fh "... (truncated, total length: " . length($json) . " bytes)\n";
                }
                close $fh;
            }
            log_debug('ResponseHandler', "API rejected JSON payload - logged to /tmp/clio_json_errors.log");
        }

        # Try to extract failed tool name
        my $failed_tool = undef;
        my $response_body = $resp->decoded_content;
        if ($response_body =~ /"name":\s*"([^"]+)"/ || $response_body =~ /tool[_\s]name['":\s]+([a-zA-Z_]+)/) {
            $failed_tool = $1;
            log_debug('ResponseHandler', "Extracted failed tool name: $failed_tool");
        }

        $error = "AI generated malformed tool call JSON";
        log_debug('ResponseHandler', "Detected malformed tool JSON error - will retry");
        $self->{last_failed_tool} = $failed_tool;
    }
    # Handle previous_response_id not supported (400)
    # Some models report Responses API support but don't accept previous_response_id
    elsif ($status == 400 && $error =~ /previous_response_id.*not supported/i) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 0;
        $error_type = 'unsupported_param';

        # Clear the stateful marker so it won't be sent again
        $self->clear_stateful_markers();
        # Flag that this model doesn't support previous_response_id
        $self->{_no_previous_response_id} = 1;

        $error = "Model does not support previous_response_id";
        log_debug('ResponseHandler', "Cleared stateful markers - model rejects previous_response_id");
    }

    # Handle reasoning/thinking not supported (400)
    # Some models reject the reasoning parameter (e.g. Claude via Copilot Responses API)
    elsif ($status == 400 && $error =~ /(?:thinking|reasoning)\s+is\s+not\s+supported/i) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 0;
        $error_type = 'unsupported_param';

        # Flag that this model doesn't support reasoning parameters
        $self->{_no_reasoning} = 1;

        $error = "Model does not support reasoning/thinking";
        log_debug('ResponseHandler', "Flagged model as not supporting reasoning - will strip from future requests");
    }

    # Handle Anthropic thinking-mode mismatch (self-describing error)
    # The Anthropic API returns the correct mode directly in the error:
    #
    #   "thinking.type.enabled" is not supported for this model.
    #   Use "thinking.type.adaptive" and "output_config.effort" to
    #   control thinking behavior.
    #
    # This is more useful than the generic "not supported" branch above
    # because the API tells us the EXACT correct mode to use. We extract
    # it and stash it on the handler so the caller's retry loop can
    # rebuild the request with the right mode AND persist the correction
    # to the capability cache (via MCM.set_reasoning_mode) so every
    # subsequent request for this model gets it right the first time.
    #
    # Naming-convention agnostic: works for any current or
    # future Anthropic model because we never look at the model name.
    elsif ($status == 400 && $error =~ /thinking\.type\.(\w+).*?Use\s+["']?\s*thinking\.type\.(\w+)/is) {
        my ($rejected, $correct) = ($1, $2);
        $correct = lc($correct);
        # Only accept known modes - defensive against API changes
        if ($correct =~ /^(?:adaptive|enabled)$/) {
            $is_retryable_error = 1;
            $retryable = 1;
            $retry_after = 0;
            $error_type = 'unsupported_param';

            # Stash the correct mode so APIManager can retry with it
            # and persist the learning to MCM cache.
            $self->{_correct_reasoning_mode} = $correct;

            # Keep the mode the provider told us to use: it is the whole
            # reason this retry can succeed, and it is what the user sees if
            # the retry then fails for a different reason.
            $error = "Anthropic rejected thinking.type=$rejected (this model expects thinking.type=$correct)";
            log_debug('ResponseHandler', "Anthropic self-describing mode mismatch: rejected=$rejected correct=$correct - will retry and persist to MCM cache");
        }
        else {
            # Pattern matched but mode is unknown - fall through to generic 400 handling
            log_debug('ResponseHandler', "Anthropic mode-mismatch error matched pattern but extracted mode '$correct' is not adaptive/enabled - falling through");
        }
    }

    # Handle temperature incompatible with thinking (Anthropic 400)
    # When extended thinking is enabled, Anthropic requires temperature=1 and
    # forbids top_k. This should be handled in Anthropic.pm's build_request,
    # but catch it here as a safety net so we retry with corrected params.
    elsif ($status == 400 && $error =~ /temperature.*only.*be set to 1.*thinking/i) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 0;
        $error_type = 'unsupported_param';

        $error = "Temperature must be 1 when thinking is enabled";
        log_debug('ResponseHandler', "Anthropic requires temperature=1 with thinking - will correct on retry");
    }

    # Handle max_tokens must be greater than thinking.budget_tokens (Anthropic 400)
    # When extended thinking is enabled, Anthropic requires max_tokens > budget_tokens.
    # The Anthropic provider should handle this in build_request, but catch it here
    # as a safety net so we can retry with thinking disabled.
    elsif ($status == 400 && $error =~ /max_tokens.*(?:must be greater|greater than).*budget_tokens/i) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 0;
        $error_type = 'param_conflict';

        # Flag that thinking params caused a conflict - retry without thinking
        $self->{_no_reasoning} = 1;

        $error = "max_tokens must be greater than thinking budget_tokens";
        log_debug('ResponseHandler', "Anthropic max_tokens/budget_tokens conflict - disabling thinking for retry");
    }

    # Handle content filter errors (non-retryable)
    # Content was flagged by the safety system - user needs to modify their request
    elsif (($status == 400 || $status == 403) &&
           ($error =~ /content.?filter|content.?policy|safety|harmful|inappropriate/i ||
            (ref($error_obj) eq 'HASH' && $error_obj->{code} && $error_obj->{code} =~ /content.?filter|content.?policy/i))) {
        $is_retryable_error = 0;
        $retryable = 0;
        $error_type = 'content_filter';
        $error = "Your request was flagged by the content safety system. "
               . "Please modify your request to comply with the API's usage policies.";
        log_debug('ResponseHandler', "Content filter triggered: $error");
    }

    # Handle 402 Payment Required before the generic billing block.
    # OpenRouter returns 402 with structured metadata that lets us tell
    # recoverable (in-flight budget exhausted - retry after the budget
    # recovers when in-flight requests settle) from hard (real credit
    # exhaustion - no amount of waiting helps). Without this branch the
    # billing regexes miss OpenRouter's "requires more credits" message
    # and the 402 falls through to the unclassified generic error path
    # (burning session errors until max_session_errors is hit).
    elsif ($status == 402) {
        my $metadata = ref($error_obj) eq 'HASH' ? ($error_obj->{metadata} // {}) : {};
        my $reason  = $metadata->{reason} // '';
        my $remedy  = $metadata->{remedy_hint} // '';
        my $limit_source = $metadata->{limit_source} // '';

        # Parse Retry-After from headers (real headers, not the curl stub)
        # since OpenRouter sends it alongside the structured reason.
        my $ra_header;
        if (ref($passed_headers) eq 'HASH') {
            $ra_header = $passed_headers->{'retry-after'};
        } elsif ($passed_headers && $passed_headers->can('header')) {
            $ra_header = $passed_headers->header('Retry-After');
        }
        my $ra_value;
        if (defined $ra_header && $ra_header =~ /^([\d.]+)$/) {
            $ra_value = int($1);
        }

        # Recoverable case: in-flight budget exhausted + a parseable
        # Retry-After. OpenRouter's own remedy_hint says "Retry after
        # your in-flight requests settle" - this clears as the broker
        # completes in-flight turns.
        if ($reason eq 'in_flight_budget_exhausted' && defined $ra_value) {
            $is_retryable_error = 1;
            $retryable = 1;
            $retry_after = $ra_value;
            $error_type = 'rate_limit';
            $error = "OpenRouter in-flight budget exhausted. "
                   . "Your account is allowed N concurrent in-flight requests; "
                   . "wait for one to settle and try again "
                   . "(Retry-After: ${ra_value}s).";
            log_debug('ResponseHandler', "OpenRouter in-flight budget 402 (retryable in ${ra_value}s, source=$limit_source)");
        }
        # Hard credit exhaustion: no usable Retry-After or real credit limit hit.
        # This includes OpenRouter's openrouter_credits source AND any other 402
        # without metadata (e.g. providers that just return a string).
        else {
            $is_retryable_error = 0;
            $retryable = 0;
            $error_type = 'billing_error';

            # Structured breakdown: classify the failure mode for the user.
            my $detail;
            if ($reason eq 'openrouter_credits' || $limit_source eq 'openrouter_credits') {
                # Extract "you requested up to N tokens, but can only afford M" hint.
                my ($requested, $afforded);
                if ($error =~ /requested up to (\d+)\s*tokens.*?can only afford (\d+)/i) {
                    $requested = $1; $afforded = $2;
                }
                if (defined $requested && defined $afforded) {
                    $detail = "Your remaining balance can cover $afforded prompt tokens, "
                            . "but this request needs $requested. "
                            . "Lower max_tokens or shorten the conversation, then add credits at "
                            . "https://openrouter.ai/settings/credits.";
                } else {
                    $detail = "Your OpenRouter account has run out of credits. "
                            . "Add credits at https://openrouter.ai/settings/credits or switch to "
                            . "Auto mode to use a different provider.";
                }
            } elsif ($reason eq 'in_flight_budget_exhausted') {
                # No Retry-After header - we genuinely don't know when to retry.
                $detail = "OpenRouter in-flight budget exhausted but no Retry-After was provided. "
                        . "Wait a few seconds for in-flight requests to settle, then retry. "
                        . "Adding credits raises the in-flight budget ceiling.";
            } else {
                $detail = "Add credits or upgrade your plan before retrying.";
            }
            $error = "Your API account has run out of credits or hit a billing limit. $detail";
            # Demoted from log_warning -> log_debug. The themed error
            # display path surfaces this to the user; the raw log line
            # was duplicating the message and clobbering the styled output.
            log_debug('ResponseHandler', "Billing error (non-retryable, reason=$reason, source=$limit_source): $error");
        }
    }

    # Handle billing/credit/quota errors distinct from rate limits (non-retryable).
    # Distinct from rate_limit because no amount of waiting fixes an empty balance.
    # Covers OpenAI/Anthropic "insufficient credit", Z.AI 1113-style, generic "payment required",
    # HTTP 402 Payment Required, and provider-specific codes.
    elsif (($status == 400 || $status == 402) && (
        $error =~ /insufficient\s+(?:credit|credits|balance|quota|funds)/i
        || $error =~ /credit\s+balance\s+(?:is\s+)?(?:too\s+)?(?:low|insufficient|exceeded)/i
        || $error =~ /payment\s+required/i
        || $error =~ /billing[_\s](?:issue|problem|error|limit)/i
        || $error =~ /pay[-\s]?as[-\s]?you[-\s]?go/i
        || $error =~ /add\s+(?:credits?|funds?|balance)/i
        || (ref($error_obj) eq 'HASH' && (($error_obj->{code} // '') =~ /insufficient[_]?(?:credit|quota|balance)|payment[_]?required|billing[_]?error/i))
        || (ref($error_obj) eq 'HASH' && (($error_obj->{type} // '') =~ /insufficient[_]?(?:credit|quota|balance)|payment[_]?required/i))
    )) {
        $is_retryable_error = 0;
        $retryable = 0;
        $error_type = 'billing_error';
        $error = "Your API account has run out of credits or hit a billing limit. "
               . "Add credits or upgrade your plan before retrying.";
        # Demoted from log_warning -> log_debug. The themed error
        # display path surfaces this to the user.
        log_debug('ResponseHandler', "Billing error (non-retryable): $error");
    }

    # Handle model-not-found errors (non-retryable - the model doesn't exist for this provider/account).
    # Distinct from provider_unavailable (model exists but is currently degraded) and region_unavailable
    # (model exists but not in your region). Retrying won't help - the model must be changed.
    elsif (($status == 400 || $status == 404) && (
        $error =~ /\b(?:model[_\s-]not[-\s]?found|no\s+such\s+model|unknown\s+model|model\s+does\s+not\s+exist)\b/i
        || $error =~ /\b(?:invalid[_\s-]?model|unsupported[_\s-]?model|model[_\s-]?(?:does\s+not|doesn't)\s+support)\b/i
        || (ref($error_obj) eq 'HASH' && (($error_obj->{code} // '') =~ /model[_]?not[_]?found|unknown[_]?model|no[_]?such[_]?model/i))
        || (ref($error_obj) eq 'HASH' && (($error_obj->{type} // '') =~ /invalid[_]?request[_]?error/i) && (($error_obj->{code} // '') =~ /model/i))
    )) {
        $is_retryable_error = 0;
        $retryable = 0;
        $error_type = 'model_not_found';
        $error = "The specified model is not available from this provider (or for this account/API key). "
               . "The model name may be wrong, deprecated, or not enabled on your plan.\n\n"
               . "Try a different model with: /api model <provider>/<model>\n\n"
               . "Provider detail: $error";
        # Demoted from log_warning -> log_debug. Themed error display is the
        # user-facing surface.
        log_debug('ResponseHandler', "Model not found (non-retryable): $error");
    }

    # Handle generic 400 (transient backend error, content encoding issue, etc.)
    # These arrive with no recognizable error string - treat as retryable with short backoff.
    # The raw response body is logged to /tmp/clio_api_400.log for diagnosis.
    elsif ($status == 400) {
        $is_retryable_error = 1;
        $retryable = 1;
        $retry_after = 2;
        $error_type = 'bad_request';

        # Capture response body for diagnosis (body may be in raw_response_body or decoded_content)
        my $body = eval { $resp->decoded_content } // '';
        if (!$body || $body !~ /\S/) {
            # Try injected raw body (APIManager sets $resp->{content} as fallback for streaming)
            $body = $resp->{content} // '';
        }
        if ($body && $body =~ /\S/) {
            log_debug('ResponseHandler', "API 400 response body: " . substr($body, 0, 500));
            if (open my $fh, '>>', '/tmp/clio_api_400.log') {
                print $fh "\n" . "=" x 80 . "\n";
                print $fh "[" . scalar(localtime) . "] API 400 Bad Request\n";
                print $fh "Error: $error\n";
                print $fh "Response body:\n$body\n";
                close $fh;
            }
        } else {
            log_debug('ResponseHandler', "API 400 Bad Request (empty response body)");
        }


        # Preserve the provider's error message so the user actually sees what went wrong.
        # When $error_obj exists, _parse_error_response already extracted the provider's
        # message into $error - don't overwrite it. When there's no error_obj, $error is
        # the generic "Request failed: 400 Bad Request" - keep that as a baseline but flag
        # it as unclassified so the user knows to check the diagnostic log.
        my $provider_msg = $error;
        if (length($provider_msg) > 500) {
            $provider_msg = substr($provider_msg, 0, 497) . '...';
        }
        if ($error_obj) {
            # Provider gave us a message - use it as-is, trimmed. The diagnostic log
            # still captures the body above; mention its path so the user knows where
            # to look if the error keeps recurring.
            $error = $provider_msg
                   . "\n\n(If this repeats, full body logged to /tmp/clio_api_400.log for diagnosis.)";
        } else {
            # No structured error info - tell the user where to look
            $error = "API rejected the request (HTTP 400). No structured error message was provided by the provider. "
                   . "Full response body has been logged to /tmp/clio_api_400.log for diagnosis. "
                   . "Retrying in case the failure was transient.";
        }
    }

    # Log error details
    if ($is_retryable_error) {
        log_debug('ResponseHandler', "Retryable error ($status): $error");
    } else {
        log_debug('ResponseHandler', "$error");
        if ($is_streaming) {
            my $body = eval { $resp->decoded_content } // '';
            log_debug('ResponseHandler', "Response body: $body");
            log_debug('ResponseHandler', "Request was: " . substr($json // '', 0, 500) . "...");
        } elsif ($self->{debug}) {
            log_debug('ResponseHandler', $error);
        }
    }

    # Build result via helper
    my $result = $self->_build_error_result(
        is_streaming             => $is_streaming,
        error                    => $error,
        retryable                => $retryable,
        retry_after              => $retry_after,
        error_type               => $error_type,
        detected_rate_limit_code => $detected_rate_limit_code,
        error_obj                => $error_obj,
        connection_subtype       => (ref($resp) ? eval { $resp->{connection_subtype} } : undef),
        http_status              => $status,
    );
    return $result;


=head2 _parse_error_response

Parse an API error response into a normalized state hash.

Reads $resp->code, $resp->decoded_content, and (for streaming responses)
$resp->{content}. Returns the inferred status, user-facing error string,
decoded content, extracted error object, and provider-specific rate limit
code (e.g. user_weekly_rate_limited, zai_usage_limit).

This consolidates the response-body-shape variations across providers
(OpenAI / OpenRouter / Anthropic / Google / GitHub) into a single entry
point so the dispatcher can work with uniform state.

Arguments:
- $resp: HTTP::Response object
- $is_streaming: boolean, true for streaming requests

Returns:
- Hashref with: status, error, content, error_obj, detected_rate_limit_code

=cut

sub _parse_error_response {
    my ($self, $resp, $is_streaming) = @_;

    my $status = $resp->code;
    my $error_prefix = $is_streaming ? "Streaming request failed" : "Request failed";
    my $error = "$error_prefix: " . $resp->status_line;

    # Try to extract detailed error from response body
    # Providers return errors in different formats:
    #   OpenAI/OpenRouter: {"error": {"message": "...", "code": 400}}
    #   Google native:     [{"error": {"message": "...", "code": 429, "status": "RESOURCE_EXHAUSTED"}}]
    my $content = safe_decode_json($resp->decoded_content);
    # For streaming errors, decoded_content may be empty because the body was
    # captured in raw_response_body and injected as $resp->{content} by APIManager.
    if (!$content && $resp->{content}) {
        $content = safe_decode_json($resp->{content});
    }
    my $error_obj;
    if ($content) {
        if (ref($content) eq 'HASH' && $content->{error}) {
            $error_obj = $content->{error};
        } elsif (ref($content) eq 'ARRAY' && @$content && ref($content->[0]) eq 'HASH' && $content->[0]{error}) {
            $error_obj = $content->[0]{error};
        }
    }
    if ($error_obj) {
        # Handle both string errors ("Internal Server Error") and hash errors ({message => "...", code => ...})
        if (ref($error_obj) eq 'HASH') {
            $error = $error_obj->{message} // $error;
            # Extract detailed error from OpenRouter metadata.raw for better user messages
            if ($error_obj->{metadata} && ref($error_obj->{metadata}) eq 'HASH' && $error_obj->{metadata}{raw}) {
                my $raw = safe_decode_json($error_obj->{metadata}{raw});
                if ($raw) {
                    my $inner_error;
                    if (ref($raw) eq 'ARRAY' && @$raw && ref($raw->[0]) eq 'HASH' && $raw->[0]{error}) {
                        $inner_error = $raw->[0]{error};
                    } elsif (ref($raw) eq 'HASH' && $raw->{error}) {
                        $inner_error = $raw->{error};
                    }
                    if ($inner_error && ref($inner_error) eq 'HASH' && $inner_error->{message}) {
                        $error = $inner_error->{message};
                        log_debug('ResponseHandler', "Extracted inner error from provider metadata: $error");
                    }
                }
            }
            # Use embedded error code when HTTP status is uninformative (200 or 599)
            if (($status == 200 || $status >= 500) && $error_obj->{code} && $error_obj->{code} =~ /^\d+$/) {
                $status = int($error_obj->{code});
                log_debug('ResponseHandler', "Using embedded error code $status from response body");
            }
            # Detect rate limit from semantic string codes (e.g. GitHub's user_model_rate_limited)
            if ($status == 200 && $error_obj->{code} && $error_obj->{code} =~ /rate.lim/i) {
                $status = 429;
                log_debug('ResponseHandler', "Detected rate limit via code '$error_obj->{code}', treating as 429");
            }
        } else {
            # $error_obj is a plain string error from the provider
            $error = $error_obj;
        }
    }
    # FALLBACK: If we still have no structured error and the response has raw content,
    # capture it as a string. This handles providers that return plain text errors
    # (like GitHub Copilot's "unauthorized: unauthorized: AuthenticateToken authentication failed")
    # instead of JSON.
    else {
        my $raw_body = $resp->{content} // eval { $resp->decoded_content } // '';
        if ($raw_body && $raw_body =~ /\S/) {
            $error = $raw_body;
            # Expose the plain text through $error_obj too so downstream dispatch
            # handlers (e.g. the 403 subscription check, 401 handlers) can pattern
            # match against the body. The auth handler specifically handles
            # !ref($error_obj) strings via "$error_obj" stringification.
            $error_obj = $raw_body;
            log_debug('ResponseHandler', "Captured plain-text error body: $raw_body");
        }
    }

    my $detected_rate_limit_code = (ref($error_obj) eq 'HASH' && $error_obj->{code}) ? $error_obj->{code} : '';

    return {
        status                    => $status,
        error                     => $error,
        content                   => $content,
        error_obj                 => $error_obj,
        detected_rate_limit_code  => $detected_rate_limit_code,
    };
}
}

=head2 _build_error_result

Construct the result hash for a classified API error response.

Tries to keep the result shape stable across retryable, non-retryable,
and streaming paths. Mutates $self->{last_failed_tool} (consumes the slot).

Arguments:
- is_streaming: boolean
- error: user-facing error string
- retryable: boolean
- retry_after: seconds to wait before retry, if known
- error_type: classification string (rate_limit, quota_exceeded, etc.)
- detected_rate_limit_code: provider-specific code if present
- error_obj: full error object from response body

Returns:
- Hashref suitable for the AI consumer

=cut

sub _build_error_result {
    my ($self, %state) = @_;

    my $is_streaming             = $state{is_streaming};
    my $error                    = $state{error};
    my $retryable                = $state{retryable};
    my $retry_after              = $state{retry_after};
    my $error_type               = $state{error_type};
    my $detected_rate_limit_code = $state{detected_rate_limit_code};
    my $error_obj                = $state{error_obj};
    my $connection_subtype       = $state{connection_subtype};
    my $http_status              = $state{http_status};

    my $result;
    if ($is_streaming) {
        $result = { success => 0, error => $error };
    } else {
        $result = { success => 0, error => $error, _error => $error };
    }

    if ($retryable) {
        $result->{retryable} = 1;
        $result->{retry_after} = $retry_after if $retry_after;
        $result->{error_type} = $error_type if $error_type;
        # The status code is the one fact about a 5xx that is worth showing:
        # "HTTP 502" tells an operator more than "server error" ever will.
        $result->{http_status} = $http_status
            if defined $http_status && $http_status >= 100;
        # Pass rate_limit_code for specific rate limit type messaging (e.g., user_weekly_rate_limited)
        $result->{rate_limit_code} = $detected_rate_limit_code if $detected_rate_limit_code;
        # Pass error_obj for richer error messaging (e.g. GitHub rate limit codes)
        $result->{error_obj} = $error_obj if $error_obj;
        # Pass the transport's diagnosis through so the retry message can say
        # "DNS resolution failed" instead of the useless "Connection error".
        $result->{connection_subtype} = $connection_subtype if defined $connection_subtype;
        if ($self->{last_failed_tool}) {
            $result->{failed_tool} = $self->{last_failed_tool};
            delete $self->{last_failed_tool};
        }
    } elsif ($error_type) {
        # Include error_type even for non-retryable errors (for classification)
        $result->{error_type} = $error_type;
        $result->{retryable} = 0;  # Explicitly mark as non-retryable
        log_debug('ResponseHandler', "Non-retryable error: retryable=0, error_type=$error_type");
    }

    # Always pass rate_limit_code if detected (for routing decisions)
    $result->{rate_limit_code} = $detected_rate_limit_code if $detected_rate_limit_code;

    # Debug: log the final error we're returning
    log_debug('ResponseHandler', "Final error being returned: $error");

    return $result;
}

=head2 process_rate_limit_headers

Parse rate limit headers from API response and apply adaptive throttling.

Supports:
- Standard X-RateLimit-* headers (OpenAI, Anthropic)
- GitHub Copilot quota snapshot headers
- Retry-After headers (from 429 responses)

Arguments:
- $headers: HTTP::Headers object

Returns:
- Hashref with rate_limit_info and dynamic_min_delay, or undef if no rate limit headers

=cut

sub process_rate_limit_headers {
    my ($self, $headers) = @_;

    return unless $headers;

    my %rate_limit = ();
    my $copilot_quota_header = undef;

    my $scan_cb = sub {
        my ($name, $value) = @_;
        my $lc_name = lc($name);

        if ($lc_name eq 'x-ratelimit-limit-requests') {
            $rate_limit{limit_requests} = $value;
        }
        elsif ($lc_name eq 'x-ratelimit-remaining-requests') {
            $rate_limit{remaining_requests} = $value;
        }
        elsif ($lc_name eq 'x-ratelimit-reset-requests') {
            $rate_limit{reset_requests} = $value;
        }
        elsif ($lc_name eq 'x-ratelimit-limit-tokens') {
            $rate_limit{limit_tokens} = $value;
        }
        elsif ($lc_name eq 'x-ratelimit-remaining-tokens') {
            $rate_limit{remaining_tokens} = $value;
        }
        elsif ($lc_name eq 'x-ratelimit-reset-tokens') {
            $rate_limit{reset_tokens} = $value;
        }
        # Anthropic native rate-limit headers. Distinct prefix
        # (`anthropic-ratelimit-*`) from the generic x-ratelimit-* used by
        # OpenAI and proxies. Four buckets per Anthropic API:
        #   requests         - requests per minute (RPM)
        #   tokens           - combined input + output per minute
        #   input-tokens     - input tokens per minute (ITPM)
        #   output-tokens    - output tokens per minute (OTPM)
        # Plus priority-* variants for Priority Tier customers. `*-reset`
        # values are RFC 3339 timestamps (handled below) rather than
        # seconds-until-reset like the x-ratelimit-* family.
        elsif ($lc_name eq 'anthropic-ratelimit-requests-limit') {
            $rate_limit{anthropic_requests_limit} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-requests-remaining') {
            $rate_limit{anthropic_requests_remaining} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-requests-reset') {
            $rate_limit{anthropic_requests_reset} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-tokens-limit') {
            $rate_limit{anthropic_tokens_limit} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-tokens-remaining') {
            $rate_limit{anthropic_tokens_remaining} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-tokens-reset') {
            $rate_limit{anthropic_tokens_reset} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-input-tokens-limit') {
            $rate_limit{anthropic_input_tokens_limit} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-input-tokens-remaining') {
            $rate_limit{anthropic_input_tokens_remaining} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-input-tokens-reset') {
            $rate_limit{anthropic_input_tokens_reset} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-output-tokens-limit') {
            $rate_limit{anthropic_output_tokens_limit} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-output-tokens-remaining') {
            $rate_limit{anthropic_output_tokens_remaining} = $value;
        }
        elsif ($lc_name eq 'anthropic-ratelimit-output-tokens-reset') {
            $rate_limit{anthropic_output_tokens_reset} = $value;
        }
        elsif ($lc_name eq 'retry-after') {
            $rate_limit{retry_after} = $value;
        }
        elsif ($lc_name eq 'x-quota-snapshot-premium_interactions' ||
               $lc_name eq 'x-quota-snapshot-premium_models') {
            $copilot_quota_header = $value;
        }
        elsif ($lc_name eq 'x-github-total-quota-used') {
            $rate_limit{quota_used} = $value;
            $rate_limit{quota_timestamp} = time();
        }
    };

    if (ref($headers) eq 'HASH') {
        $scan_cb->($_, $headers->{$_}) for keys %$headers;
    } else {
        $headers->scan($scan_cb);
    }

    # Parse GitHub Copilot quota header if no standard headers
    if ($copilot_quota_header && !$rate_limit{limit_requests}) {
        for my $pair (split /&/, $copilot_quota_header) {
            my ($key, $value) = split /=/, $pair, 2;
            next unless defined $value;
            $value =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/eg;

            if ($key eq 'ent') {
                $rate_limit{limit_requests} = $value unless $value == -1;
            }
            elsif ($key eq 'rem') {
                if (defined $rate_limit{limit_requests} && $rate_limit{limit_requests} > 0) {
                    $rate_limit{remaining_requests} = int($rate_limit{limit_requests} * $value / 100);
                }
                $rate_limit{_copilot_percent_remaining} = $value;
            }
            elsif ($key eq 'rst') {
                # Store quota reset SEPARATELY - don't conflate with rate limit reset
                $rate_limit{quota_reset} = $value;
            }
        }
    }

    return unless keys %rate_limit;

    # Store quota_used in session for UI display (mirrors Broker.pm behavior)
    if (defined $rate_limit{quota_used} && $self->{session}) {
        my $rl_provider = $self->_get_current_provider();
        if ($self->{session}->can('state')) {
            my $state = $self->{session}->state();
            $state->{rate_limits} //= {};
            $state->{rate_limits}{$rl_provider} //= {};
            $state->{rate_limits}{$rl_provider}{rate_limit_quota_used} = $rate_limit{quota_used};
            $state->{rate_limits}{$rl_provider}{rate_limit_quota_timestamp} = $rate_limit{quota_timestamp};
        } else {
            $self->{session}{rate_limit_quota_used} = $rate_limit{quota_used};
            $self->{session}{rate_limit_quota_timestamp} = $rate_limit{quota_timestamp};
        }
        log_debug('ResponseHandler', "Quota used: $rate_limit{quota_used}%");
    }

    if (should_log('DEBUG')) {
        log_debug('ResponseHandler', "Rate limit headers received:");
        for my $key (sort keys %rate_limit) {
            log_debug('ResponseHandler', "$key: $rate_limit{$key}");
        }
    }

    # Calculate dynamic delay based on remaining quota
    my $percent_remaining;
    if (defined $rate_limit{_copilot_percent_remaining}) {
        $percent_remaining = $rate_limit{_copilot_percent_remaining};
    }
    elsif (defined $rate_limit{limit_requests} && defined $rate_limit{remaining_requests}) {
        my $limit = $rate_limit{limit_requests};
        my $remaining = $rate_limit{remaining_requests};
        if ($limit > 0) {
            $percent_remaining = ($remaining / $limit) * 100;
        }
    }
    # Also consider x-github-total-quota-used header (percentage already used)
    elsif (defined $rate_limit{quota_used}) {
       $percent_remaining = 100 - $rate_limit{quota_used};
   }

    # Token quota throttling (Azure APIM proxies rate-limit by uncached input tokens)
    if (defined $rate_limit{limit_tokens} && defined $rate_limit{remaining_tokens}) {
        my $limit = $rate_limit{limit_tokens};
        my $remaining = $rate_limit{remaining_tokens};
        if ($limit > 0) {
            my $token_pct = ($remaining / $limit) * 100;
            if (!defined $percent_remaining || $token_pct < $percent_remaining) {
                $percent_remaining = $token_pct;
                log_debug('ResponseHandler', sprintf("Token quota: %.1f%% remaining (%d/%d)", $token_pct, $remaining, $limit));
            }
        }
    }

    # Anthropic ITPM/OTPM/RPM headers. When the API returns these (always
    # does for native Anthropic traffic, often also for proxies) we treat
    # the input-tokens bucket as the operative constraint - large
    # conversations with cached prefix disabled blow ITPM the most, and
    # ITPM is what produces the "UncachedInputTokens" / "Rate limit of
    # 250000 per 60s exceeded" errors users see. Output-tokens is the next
    # most-likely tight bucket and is folded in alongside. This feeds the
    # dynamic_min_delay pipeline so a low ITPM heads the throttle up before
    # the API returns 429.
    if (defined $rate_limit{anthropic_input_tokens_limit} && defined $rate_limit{anthropic_input_tokens_remaining}) {
        my $itpm_limit = $rate_limit{anthropic_input_tokens_limit};
        my $itpm_remaining = $rate_limit{anthropic_input_tokens_remaining};
        if ($itpm_limit > 0) {
            my $itpm_pct = ($itpm_remaining / $itpm_limit) * 100;
            if (!defined $percent_remaining || $itpm_pct < $percent_remaining) {
                $percent_remaining = $itpm_pct;
                log_debug('ResponseHandler', sprintf("Anthropic ITPM: %.1f%% remaining (%d/%d)", $itpm_pct, $itpm_remaining, $itpm_limit));
            }
        }
    }
    if (defined $rate_limit{anthropic_output_tokens_limit} && defined $rate_limit{anthropic_output_tokens_remaining}) {
        my $otpm_limit = $rate_limit{anthropic_output_tokens_limit};
        my $otpm_remaining = $rate_limit{anthropic_output_tokens_remaining};
        if ($otpm_limit > 0) {
            my $otpm_pct = ($otpm_remaining / $otpm_limit) * 100;
            if (!defined $percent_remaining || $otpm_pct < $percent_remaining) {
                $percent_remaining = $otpm_pct;
                log_debug('ResponseHandler', sprintf("Anthropic OTPM: %.1f%% remaining (%d/%d)", $otpm_pct, $otpm_remaining, $otpm_limit));
            }
        }
    }
    if (defined $rate_limit{anthropic_requests_limit} && defined $rate_limit{anthropic_requests_remaining}) {
        my $rpm_limit = $rate_limit{anthropic_requests_limit};
        my $rpm_remaining = $rate_limit{anthropic_requests_remaining};
        if ($rpm_limit > 0) {
            my $rpm_pct = ($rpm_remaining / $rpm_limit) * 100;
            if (!defined $percent_remaining || $rpm_pct < $percent_remaining) {
                $percent_remaining = $rpm_pct;
                log_debug('ResponseHandler', sprintf("Anthropic RPM: %.1f%% remaining (%d/%d)", $rpm_pct, $rpm_remaining, $rpm_limit));
            }
        }
    }

    my $dynamic_min_delay = $self->{_dynamic_min_delay} // 1.0;

    if (defined $percent_remaining) {
        my $new_delay;
        if ($percent_remaining > 50) {
            $new_delay = 1.0;
        } elsif ($percent_remaining > 20) {
            $new_delay = 1.5;
        } elsif ($percent_remaining > 10) {
            $new_delay = 2.0;
        } else {
            $new_delay = 2.5;
        }

        my $old_delay = $dynamic_min_delay;
        $dynamic_min_delay = $new_delay;
        # Persist on the handler so APIManager's _dynamic_min_delay reader
        # sees the updated value on subsequent requests.
        $self->{_dynamic_min_delay} = $new_delay;

        if ($new_delay != $old_delay) {
            my $limit = $rate_limit{limit_requests} || 'N/A';
            my $remaining = $rate_limit{remaining_requests} || 'N/A';
            log_debug('ResponseHandler', sprintf(
                "Quota: %.1f%% remaining. Adjusting delay: %.1fs -> %.1fs",
                $percent_remaining, $old_delay, $new_delay
            ));
        }
    }

    # Calculate time until reset
    if ($rate_limit{reset_requests}) {
        my $reset_time = $rate_limit{reset_requests};
        my $now = time();
        if ($reset_time > $now) {
            $rate_limit{seconds_until_reset} = $reset_time - $now;
            # Persist cached reset time so weekly/monthly rate-limit handling
            # (which reads $self->{_rate_limit_reset_in}) can recover it on
            # the error response when the immediate headers don't carry a
            # usable reset timestamp.
            $self->{_rate_limit_reset_in} = $rate_limit{seconds_until_reset};
        }
    }

    # Anthropic `*-reset` headers carry RFC 3339 timestamps, not seconds.
    # Normalize them into seconds_until_reset and persist on the handler
    # so the weekly/monthly recovery code path can still find a reset
    # hint when the immediate 429 response only carries Retry-After.
    for my $bucket (qw(requests tokens input_tokens output_tokens)) {
        my $raw_key = "anthropic_${bucket}_reset";
        next unless defined $rate_limit{$raw_key};
        my $secs = parse_anthropic_reset_timestamp($rate_limit{$raw_key});
        next unless defined $secs;
        if (!defined $self->{_rate_limit_reset_in} || $secs < $self->{_rate_limit_reset_in}) {
            $self->{_rate_limit_reset_in} = $secs;
        }
        last;
    }

    # Return rate limit info and new delay (stateless - caller decides what to do with it)
    return {
        rate_limit_info => \%rate_limit,
        dynamic_min_delay => $dynamic_min_delay,
    };
}

=head2 process_quota_headers

Process GitHub Copilot quota tracking headers.

Extracts AI Credit usage, calculates deltas, and stores quota
information in the session for UI display and billing tracking.

Arguments:
- $headers: HTTP::Headers object
- $response_id: API response ID for logging

=cut

sub process_quota_headers {
    my ($self, $headers, $response_id) = @_;

    return unless $self->{session};

    my $premium_models;
   my $premium_interactions;
   my $chat_quota;

    my $quota_scan = sub {
        my ($name, $value) = @_;
        if ($name =~ /^x-quota-snapshot-premium_models$/i) {
            $premium_models = $value;
        }
        elsif ($name =~ /^x-quota-snapshot-premium_interactions$/i) {
            $premium_interactions = $value;
        }
        elsif ($name =~ /^x-quota-snapshot-chat$/i) {
            $chat_quota = $value;
        }
    };

    if (ref($headers) eq 'HASH') {
        $quota_scan->($_, $headers->{$_}) for keys %$headers;
    } else {
        $headers->scan($quota_scan);
    }

    my $quota_header = $premium_models || $premium_interactions || $chat_quota;
    my $quota_source;
    if ($premium_models) {
        $quota_source = 'x-quota-snapshot-premium_models';
    } elsif ($premium_interactions) {
        $quota_source = 'x-quota-snapshot-premium_interactions';
    } elsif ($chat_quota) {
        $quota_source = 'x-quota-snapshot-chat';
    }

    unless ($quota_header) {
        log_debug('ResponseHandler', "No quota header in response");
        return;
    }

    log_debug('ResponseHandler', "Using quota from: $quota_source");

    my %quota;
    for my $pair (split /&/, $quota_header) {
        my ($key, $value) = split /=/, $pair, 2;
        $quota{$key} = $value if defined $value;
    }

    my $entitlement = int($quota{ent} || 0);
    my $overage_used = $quota{ov} || 0.0;
    my $overage_permitted = ($quota{ovPerm} || '') eq 'true';
    my $percent_remaining = $quota{rem} || 0.0;
    my $reset_date = $quota{rst} || 'unknown';

    my $used = int($entitlement * (1.0 - $percent_remaining / 100.0));
    $used = 0 if $used < 0;
    my $available = $entitlement - $used;

    # Store quota info in session
    $self->{session}{quota} = {
        entitlement => $entitlement,
        used => $used,
        available => $available,
        percent_remaining => $percent_remaining,
        overage_used => $overage_used,
        overage_permitted => $overage_permitted,
        reset_date => $reset_date,
        last_updated => time(),
    };

    # Calculate delta
    my $delta = undef;
    my $state = $self->{session};

    if ($state && defined $state->{_last_premium_used}) {
        $delta = $used - $state->{_last_premium_used};
        log_debug('ResponseHandler', "Calculated delta: $delta");

        if ($delta > 0) {
            my $percent_used = 100.0 - $percent_remaining;
            my $charge_msg = sprintf("+%d AI Credit%s charged (%d/%s - %.1f%% used)",
                $delta,
                $delta > 1 ? "s" : "",
                $used,
                $entitlement == -1 ? "unlimited" : $entitlement,
                $percent_used);
            $state->{_premium_charge_message} = $charge_msg;
            log_debug('ResponseHandler', "$charge_msg");
        } elsif ($delta < 0) {
            log_debug('ResponseHandler', "Quota decreased by $delta (unexpected)");
        } else {
            log_debug('ResponseHandler', "+0 AI Credits (session continuity working)");
        }
    } else {
        log_debug('ResponseHandler', "Initial request - establishing baseline");
    }

    return unless $state;
    $state->{_last_premium_used} = $used;
    $state->{_last_quota_delta} = $delta;

    if (defined $delta && $delta > 0) {
        if (exists $state->{billing}{total_premium_requests}) {
            # Check if we need to reconcile the initial upfront charge
            if (delete $state->{billing}{_initial_premium_charged}) {
                # First non-zero delta: the upfront charge already covers this,
                # so skip this delta to avoid double-counting.
                # After this, all future deltas are tracked normally.
                log_debug('ResponseHandler', "Reconciled initial credit charge with first quota delta ($delta)");
            } else {
                # Normal operation: increment by actual charge from quota headers
                $state->{billing}{total_premium_requests} += $delta;
                log_debug('ResponseHandler', "+$delta AI Credit(s) charged from quota headers");
            }
        }
    }

    # Persist session
    if ($self->{session} && ref($self->{session}) && blessed($self->{session}) && $self->{session}->can('save')) {
        $self->{session}->save();
    }

    my $req_id_short = $response_id ? substr($response_id, 0, 8) : 'unknown';
    log_debug('ResponseHandler', "GitHub Copilot AI Credits [req:$req_id_short]:");
    log_debug('ResponseHandler', "- Entitlement: " . ($entitlement == -1 ? "Unlimited" : $entitlement));
    log_debug('ResponseHandler', "- Used: $used");
    log_debug('ResponseHandler', "- Remaining: " . sprintf("%.1f%%", $percent_remaining) . " ($available available)");
    log_debug('ResponseHandler', "- Overage: " . sprintf("%.1f", $overage_used) . " (permitted: " . ($overage_permitted ? 'yes' : 'no') . ")");
    log_debug('ResponseHandler', "- Reset Date: $reset_date");

    if ($available < 10 && $available > 0) {
        log_debug('ResponseHandler', "Only $available AI Credits remaining!");
    } elsif ($available <= 0 && !$overage_permitted) {
        log_debug('ResponseHandler', "AI Credits exhausted! Requests may fail.");
    }
}

=head2 release_broker_slot

Release the API slot back to the broker after request completes.

Arguments:
- $resp: HTTP::Response object (optional)
- $status: HTTP status code (optional, defaults to 200)

=cut

sub release_broker_slot {
    my ($self, $resp, $status) = @_;

    return unless $self->{broker_client};
    return unless $self->{_current_broker_request_id};

    $status ||= 200;

    my %headers;
    if ($resp && $resp->can('headers')) {
        my $h = $resp->headers;
        # Streaming responses built by the curl transport expose headers as a
        # plain hashref, not an HTTP::Headers object. Scanning is optional
        # metadata; the slot must be released either way.
        if ($h && ref($h) && $h->can('scan')) {
            $h->scan(sub {
                my ($name, $value) = @_;
                my $lc_name = lc($name);
                if ($lc_name =~ /ratelimit|retry-after|quota/) {
                    $headers{$lc_name} = $value;
                }
            });
        }
        elsif (ref($h) eq 'HASH') {
            for my $name (keys %$h) {
                my $lc_name = lc($name);
                $headers{$lc_name} = $h->{$name} if $lc_name =~ /ratelimit|retry-after|quota/;
            }
        }
    }

    my $request_id = $self->{_current_broker_request_id};
    my $model      = $self->{_last_request_model};
    # Derive the provider from the model so the broker can track
    # per-provider rate limit cooldowns for multi-provider routing.
    my $provider;
    if ($self->{_apimanager} && $model && $self->{_apimanager}->can('provider_for_model')) {
        $provider = $self->{_apimanager}->provider_for_model($model);
    }
    my $anthropic_rl_info;
    if ($resp && $resp->can('headers')) {
        my $rl = $self->process_rate_limit_headers($resp->headers);
        if (ref($rl) eq 'HASH' && ref($rl->{rate_limit_info}) eq 'HASH') {
            $anthropic_rl_info = $rl->{rate_limit_info};
        }
    }

    eval {
        local $SIG{PIPE} = 'IGNORE';
        $self->{broker_client}->release_api_slot(
            request_id                => $request_id,
            status                    => $status,
            headers                   => \%headers,
            model                     => $model,
            provider                  => $provider,
            ($anthropic_rl_info
                ? (anthropic_rate_limit_info => $anthropic_rl_info)
                : ()),
        );
        log_debug('ResponseHandler', "Released broker slot (request_id=$request_id, status=$status, model=" . ($model // '?') . ", provider=" . ($provider // 'none') . ")");
    };
    if ($@) {
        log_debug('ResponseHandler', "Failed to release broker slot: $@");
    }

    $self->{_current_broker_request_id} = undef;
}

=head2 store_stateful_marker

Store stateful_marker for session continuation and billing.

Stateful marker for session continuation, preventing duplicate credit charges.

Arguments:
- $marker: The stateful_marker string from API response
- $model: Model ID this marker is associated with
- $iteration: Tool-calling iteration number (only stores on iteration 1)

=cut

sub store_stateful_marker {
    my ($self, $marker, $model, $iteration) = @_;

    return unless $self->{session};
    return unless defined $marker && $marker ne '';

    $iteration ||= 1;
    if ($iteration > 1) {
        log_debug('ResponseHandler', "Skipping stateful_marker storage (iteration $iteration)");
        return;
    }

    $self->{session}{_stateful_markers} ||= [];

    unshift @{$self->{session}{_stateful_markers}}, {
        model => $model,
        marker => $marker,
        timestamp => time()
    };

    splice(@{$self->{session}{_stateful_markers}}, 10);

    log_debug('ResponseHandler', "Stored stateful_marker for model '$model': " . substr($marker, 0, 30) .
        "... (total markers: " . scalar(@{$self->{session}{_stateful_markers}}) . ")");

    if (ref($self->{session}) && blessed($self->{session}) && $self->{session}->can('save')) {
        $self->{session}->save();
        log_debug('ResponseHandler', "Session saved with stateful_marker");
    } else {
        log_debug('ResponseHandler', "Session object cannot save! stateful_marker will be lost!");
    }
}

=head2 get_stateful_marker_for_model

Retrieve the most recent stateful_marker for a given model.

Arguments:
- $model: The model ID to search for

Returns:
- Stateful marker string, or undef if none found

=cut

sub get_stateful_marker_for_model {
    my ($self, $model) = @_;

    unless ($self->{session}) {
        log_debug('ResponseHandler', "Cannot get stateful_marker - no session object!");
        return undef;
    }

    unless ($self->{session}{_stateful_markers} && @{$self->{session}{_stateful_markers}}) {
        log_debug('ResponseHandler', "No stateful_markers for model '$model' (will use response_id fallback)");
        return undef;
    }

    my $count = scalar(@{$self->{session}{_stateful_markers}});
    log_debug('ResponseHandler', "Searching for stateful_marker (model='$model', total markers=$count)");

    for my $marker_obj (@{$self->{session}{_stateful_markers}}) {
        if ($marker_obj->{model} eq $model) {
            log_debug('ResponseHandler', "Found stateful_marker for model '$model': " . substr($marker_obj->{marker}, 0, 30) . "...");
            return $marker_obj->{marker};
        }
    }

    log_debug('ResponseHandler', "No stateful_marker for model '$model' (searched $count markers)");

    if (should_log('DEBUG') && $count > 0) {
        my @models = map { $_->{model} } @{$self->{session}{_stateful_markers}};
        log_debug('ResponseHandler', "Available models in markers: " . join(', ', @models));
    }

    return undef;
}

=head2 clear_stateful_markers

Clear all stored stateful markers. Called when a model rejects
previous_response_id to prevent re-sending on retry.

=cut

sub clear_stateful_markers {
    my ($self) = @_;
    if ($self->{session} && $self->{session}{_stateful_markers}) {
        $self->{session}{_stateful_markers} = [];
        log_debug('ResponseHandler', "Cleared all stateful markers");
    }
    # Also clear session-level fallback
    if ($self->{session}) {
        delete $self->{session}{lastGitHubCopilotResponseId};
    }
}

1;

__END__

=head1 AUTHOR

Andrew Wyatt (Fewtarius)

=head1 LICENSE

GPL-3.0-only

=cut

1;
