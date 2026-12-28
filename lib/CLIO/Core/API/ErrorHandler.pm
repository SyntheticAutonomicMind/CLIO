# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::API::ErrorHandler;

use strict;
use warnings;
use utf8;
use CLIO::UI::Terminal qw(ui_char);
use CLIO::Core::Logger qw(log_debug log_warning should_log);
use CLIO::Memory::TokenEstimator qw(estimate_tokens compute_prompt_budget);
use CLIO::Core::API::MessageValidator qw(remove_existing_thread_summaries);
use CLIO::Core::API::RetryPolicy qw(
    budget delay describe is_rate_limited
    DEFAULT_MAX_DELAY DEFAULT_RATE_LIMIT_MAX_DELAY DEFAULT_JITTER
);
use CLIO::Util::RateLimit qw(get_rate_limit_type_name);
use CLIO::Core::Diagnostics qw(dump_diagnostic display_rate_limit_info get_tool_specific_guidance);
use CLIO::Core::Defaults qw(DEFAULT_CONTEXT_WINDOW);
use Time::HiRes qw(sleep);

=encoding UTF-8

=head1 NAME

CLIO::Core::API::ErrorHandler - API error classification and recovery

=head1 DESCRIPTION

Handles API error responses from the AI provider. Classifies errors as
retryable, fatal, or recoverable, and orchestrates the appropriate
recovery strategy (retry with backoff, context trimming, message repair).

Extracted from WorkflowOrchestrator to reduce module size and improve
testability.

=head1 SYNOPSIS

    use CLIO::Core::API::ErrorHandler;

    my $result = CLIO::Core::API::ErrorHandler::handle_api_error(
        $wo,              # WorkflowOrchestrator instance
        $api_response,    # Error response from APIManager
        $ctx,             # Context hashref (messages, retry_count, etc.)
    );

    # Returns: HASHREF (fatal error), 'retry', or 'continue'

=cut

#============================================================================
# Public API
#============================================================================

=head2 handle_api_error($wo, $api_response, $ctx)

Main error handler. Classifies the API error and orchestrates recovery.

Parameters:
    $wo           - WorkflowOrchestrator instance (for state/callbacks)
    $api_response - API error response hashref
    $ctx          - Context hashref with:
        messages            - Arrayref of conversation messages
        retry_count         - Scalar ref to retry counter
        session_error_count - Scalar ref to session error counter
        iteration           - Current iteration number
        tool_calls_made     - Arrayref of tool calls made
        session             - Session object
        on_system_message   - Callback for system messages
        max_retries         - Max retries for API errors
        max_server_retries  - Max retries for server errors
        max_session_errors  - Max session-level errors
        max_rate_limit_retries - Max rate limit retries

Returns:
    HASHREF  - Fatal error (propagate to caller)
    'retry'  - Retryable error (caller should retry)
    'continue' - Recoverable error (caller should continue loop)

=cut

# Map error_type to (human-readable label, approximate HTTP status code).
# The HTTP status is a best-effort inference from error_type when the raw
# status code isn't present in $api_response (see _routing_error_label).
my %ROUTING_ERROR_LABELS = (
    'rate_limit'              => ['Rate Limit',               429],
    'concurrency_limit'       => ['Rate Limit',               429],
    'server_error'            => ['Server Error',             500],
    'connection_error'        => ['Connection Error',          599],
    'timeout'                 => ['Timeout',                  504],
    'overloaded'              => ['Overloaded',               503],
    'truncated'               => ['Stream Truncated',         502],
    'provider_unavailable'    => ['Provider Unavailable',     503],
    'token_limit_exceeded'    => ['Token Limit',              400],
    'bad_request'             => ['Bad Request',              400],
    'malformed_tool_json'     => ['Malformed Tool JSON',      400],
    'unsupported_param'       => ['Unsupported Parameter',     400],
    'message_structure_error' => ['Message Structure Error', 500],
    'auth_failed'             => ['Auth Failed',               401],
    'auth_recovered'          => ['Auth Recovery',             401],
    'billing_error'           => ['Billing Error',             402],
    'account_disabled'        => ['Account Disabled',          403],
    'model_not_found'         => ['Model Not Found',           404],
    'region_unavailable'      => ['Region Unavailable',        403],
    'user_interrupt'          => ['User Interrupt',            undef],
    'request_timeout'         => ['Request Deadline',           504],
    'quota_exceeded'          => ['Quota Exceeded',             429],
    'auth_error'              => ['Auth Error',                 401],
    'content_filter'          => ['Content Filtered',           400],
    'param_conflict'          => ['Parameter Conflict',         400],
    'credential_egress_blocked' => ['Credential In Request Body', 400],
);

=head2 _routing_error_label($api_response)

Build a human-readable error label for the model-routing system message.

Tries to include the HTTP status code when available:
  1. Extract from error_obj->{code} (if it's a 3-digit number)
  2. Extract from the error message text (e.g. "HTTP 429", "429 ...")
  3. Fall back to the status mapped from error_type

Returns a label like "Rate Limit (429)" or "error (429)" or "error".

=cut

sub _routing_error_label {
    my ($api_response) = @_;

    my $error_type = $api_response->{error_type} || '';
    my $error      = $api_response->{error} || '';

    # Try to extract an HTTP status code from the provider's error object.
    # Some providers embed the numeric status in error_obj.code (e.g. OpenAI,
    # llama.cpp).  Only accept 3-digit numbers that look like HTTP statuses.
    my $extracted_status;
    if (my $obj = $api_response->{error_obj}) {
        if (ref($obj) eq 'HASH') {
            my $code = $obj->{code} // $obj->{status_code};
            if (defined($code) && $code =~ /^(\d{3})$/) {
                $extracted_status = int($1);
            }
        }
    }

    # Also try to extract from the error message string (e.g. "HTTP 429",
    # "429 Too Many Requests", "Request failed: 599 ...").
    if (!$extracted_status && $error =~ /\b(\d{3})\b/) {
        $extracted_status = int($1);
    }

    # Look up the error type in our mapping for a friendly label
    my $entry = $ROUTING_ERROR_LABELS{$error_type};
    if ($entry) {
        my ($label, $status) = @$entry;
        my $code = $extracted_status // $status;
        return $code ? "$label ($code)" : $label;
    }

    # Unknown error type - still try to surface the extracted status
    if ($extracted_status) {
        return "error ($extracted_status)";
    }
    return "error";
}

=head2 _routing_should_skip($api_response)

Decide whether the model router should skip routing for this error
entirely and let the normal (non-routing) error path take over.

Some error types are non-actionable from a routing perspective: cycling
to a different model on a `model_not_found` will hit model_not_found on
the new model too, and `billing_error` / `auth_failed` are account-level
conditions that no model in the route can satisfy. Routing through those
just wastes attempts before falling through to the same fatal result.

Returns: 1 if routing should be skipped, 0 otherwise.

=cut

sub _routing_should_skip {
    my ($api_response) = @_;

    my $error_type = $api_response->{error_type} || '';
    my $rl_code    = $api_response->{rate_limit_code} || '';

    # Account/identity/availability issues that no other model in the
    # route can fix. Note: provider_unavailable is NOT in this list -
    # when a model is unavailable on one provider, a different provider
    # in the route may still serve it, so routing SHOULD cycle.
    return 1 if $error_type eq 'model_not_found';
    return 1 if $error_type eq 'billing_error';
    return 1 if $error_type eq 'auth_failed';
    return 1 if $error_type eq 'account_disabled';
    return 1 if $error_type eq 'region_unavailable';
    return 1 if $error_type eq 'user_interrupt';

    # Quota exhaustion is account/plan level, like billing. Every candidate
    # in the route bills the same account, so cycling only burns
    # route_max_attempts before surfacing the same condition.
    return 1 if $error_type eq 'quota_exceeded';

    # Context-window overflow is a local-to-this-request size problem, not a
    # model/provider health problem. Cycling through the other route models
    # does not help when they share comparable context windows -- every model
    # returns the same token-limit error, burning the entire routing budget
    # before any recovery happens. Skip routing so the error falls through to
    # the reactive trim path (trim_for_token_limit), which actually shrinks the
    # conversation (budget-based trim -> 25% tail -> minimal) and retries on the
    # current model. The trim preserves the active task and injects a YaRN
    # compression summary, so context is recovered rather than dropped.
    # If trimming cannot help (conversation fits in no model's window), the trim
    # bails with a clear "try a larger model" message instead of a silent
    # 30-attempt exhaustion loop.
    return 1 if $error_type eq 'token_limit_exceeded';

    # A request blocked for carrying a configured credential in its body will
    # be blocked identically on every candidate - the body does not change
    # when the model does, and the credential is in the conversation, not in
    # the endpoint. Cycling the route just re-blocks up to route_max_attempts
    # times and buries the actual instruction under routing noise.
    return 1 if $error_type eq 'credential_egress_blocked';

    # Local disk failures (request payload could not be written to the temp
    # dir, curl could not write its scratch files) describe this machine's
    # filesystem, not any model. Cycling the route cannot free the disk.
    return 1 if $error_type eq 'local_io_error';

    # Weekly/monthly usage caps - per-account, not per-model, and
    # the wait would be hours/days, not seconds.
    return 1 if $rl_code =~ /user_weekly_rate_limited|user_monthly_rate_limited/i;
    return 1 if $rl_code =~ /copilot_session_limit/i;

    return 0;
}

=head2 _record_routing_decision($session, $record)

Record a routing decision in the session's decision log.

The record is an arrayref of hashrefs, capped at 50 entries (oldest
evicted first). Each record contains: timestamp, decision, error_type,
error_label, error, role, from_model, to_model, attempts, max_attempts,
candidates, and optionally phase/wait_seconds.

This is used by C</api route explain> and C</api route history> to
show the actual routing decisions that were made.

=cut

sub _record_routing_decision {
    my ($session, $record) = @_;

    return unless $session && ref($session);
    return unless $record && ref($record) eq 'HASH';

    # Session may be a CLIO::Session::Manager object or a plain hashref.
    # Use blessed() to safely check for methods.
    require Scalar::Util;
    if (Scalar::Util::blessed($session) && $session->can('state')) {
        my $state = $session->state();
        if ($state) {
            $state->{routing_decisions} //= [];
            push @{$state->{routing_decisions}}, $record;
            # Cap at 50 entries (oldest evicted)
            if (scalar(@{$state->{routing_decisions}}) > 50) {
                splice(@{$state->{routing_decisions}}, 0, 1);
            }
            $session->save() if $session->can('save');
        }
    } else {
        # Plain hashref (e.g. in tests)
        $session->{routing_decisions} //= [];
        push @{$session->{routing_decisions}}, $record;
        if (scalar(@{$session->{routing_decisions}}) > 50) {
            splice(@{$session->{routing_decisions}}, 0, 1);
        }
    }
}

=head2 get_routing_history()

Return the list of recorded routing decisions from the session.

Returns: Arrayref of decision records (most recent last), or empty list.

=cut

sub get_routing_history {
    my ($wo) = @_;

    my $session = $wo->{session};
    return () unless $session && ref($session);

    require Scalar::Util;
    if (Scalar::Util::blessed($session) && $session->can('state')) {
        my $state = $session->state();
        return () unless $state;
        return @{ $state->{routing_decisions} || [] };
    }

    # Plain hashref
    return @{ $session->{routing_decisions} || [] };
}

#============================================================================
# Retry presentation
#
# These helpers turn the classification ResponseHandler produced into the
# three things the user sees: how long the wait is, what to call the error,
# and what detail is worth showing. The wait itself comes from RetryPolicy.
#============================================================================

# Human labels per error class. The label leads the system message, so it
# must name the thing that failed without repeating the detail.
my %RETRY_LABEL = (
    connection_error        => 'Connection error',
    server_error            => 'Server error',
    timeout                 => 'Upstream timeout',
    overloaded              => 'Upstream overload',
    truncated               => 'Stream truncated',
    request_timeout         => 'Request deadline',
    rate_limit              => 'Rate limit',
    concurrency_limit       => 'Rate limit',
    malformed_tool_json     => 'Malformed tool JSON',
    token_limit_exceeded    => 'Token limit exceeded',
    message_structure_error => 'Message structure error',
    auth_recovered          => 'Auth recovery',
    unsupported_param       => 'Unsupported parameter',
    bad_request             => 'Bad request',
);

# What each transport failure means in one phrase. "Connection error" alone
# sends the user looking in the wrong place: a refused connection is a
# wrong port, a DNS failure is a wrong hostname, a reset is a provider that
# hung up mid-flight. The subtype is the only place that distinction exists.
my %CONNECT_DETAIL = (
    dns_failure        => 'hostname did not resolve',
    connect_timeout    => 'no connection within the connect timeout',
    connection_refused => 'connection refused',
    timed_out          => 'request timed out',
    connection_reset   => 'connection reset by the provider',
    tls_handshake      => 'TLS handshake failed',
    partial_transfer   => 'transfer ended early',
    empty_reply        => 'provider closed the connection without replying',
    send_error         => 'request could not be sent',
    http2_stream       => 'HTTP/2 stream error',
    redirect_limit     => 'redirect limit reached',
    # Local disk failures (see ResponseHandler::is_local_write_subtype).
    # These are classified as local_io_error and never reach the retry
    # path; the entries exist so that a subtype that slips through still
    # names its cause instead of printing a bare "Connection error".
    local_write_failed => 'request payload could not be written to disk',
    write_error        => 'curl could not write to disk',
    read_error         => 'curl could not read the request payload file',
);

=head2 _retry_config_number($wo, $key, $default)

Read a numeric retry setting from configuration, falling back to a default
when the key is absent or not a number. A bad value in the config file must
not be able to produce a zero-second backoff or a NaN sleep.

=cut

sub _retry_config_number {
    my ($wo, $key, $default) = @_;

    return $default unless $wo && $wo->{config} && $wo->{config}->can('get');
    my $value = $wo->{config}->get($key);
    return $default unless defined $value && $value =~ /^\d+(?:\.\d+)?$/;
    return $value + 0;
}

=head2 _retry_config_getter($wo, $getter, $key, $default)

Read a retry setting through the Config getter when one exists, so
validation and defaults live in one place. Falls back to the raw key and
then to C<$default> for plain-hash configs used in tests.

=cut

sub _retry_config_getter {
    my ($wo, $getter, $key, $default) = @_;

    my $cfg = $wo && $wo->{config};
    return $default unless $cfg;
    return $cfg->$getter() if $cfg->can($getter);
    return _retry_config_number($wo, $key, $default);
}

=head2 _retry_max_delay($wo, $error_type)

Return the ceiling on a single wait, in seconds.

Rate limits get a longer ceiling than transient errors. A provider that
answers "come back in 15 minutes" is telling the truth, and retrying it
after five minutes just earns another 429.

=cut

sub _retry_max_delay {
    my ($wo, $error_type) = @_;

    return _retry_config_getter($wo, 'get_retry_rate_limit_max_delay',
        'retry_rate_limit_max_delay', DEFAULT_RATE_LIMIT_MAX_DELAY)
        if is_rate_limited($error_type);
    return _retry_config_getter($wo, 'get_retry_max_delay',
        'retry_max_delay', DEFAULT_MAX_DELAY);
}

=head2 _retry_jitter($wo)

Return the fractional jitter applied to computed waits. Clamped to 0..0.5:
more than that and the curve stops being a curve.

=cut

sub _retry_jitter {
    my ($wo) = @_;

    my $jitter = _retry_config_getter($wo, 'get_retry_jitter',
        'retry_jitter', DEFAULT_JITTER);
    return 0 if $jitter < 0;
    return 0.5 if $jitter > 0.5;
    return $jitter;
}

=head2 _retry_label($error_type, $api_response)

Return the human label for an error class. Rate limits carry the provider's
own name for the bucket ("Hourly rate limit", "Model rate limit"), because
the label is the only place the user learns which quota they hit.

=cut

sub _retry_label {
    my ($error_type, $api_response) = @_;

    if (is_rate_limited($error_type)) {
        return get_rate_limit_type_name($api_response->{rate_limit_code});
    }

    return $RETRY_LABEL{$error_type // ''} // 'Error';
}

=head2 _retry_detail($error_type, $api_response)

Return the parenthetical detail for a retry message, or undef when there is
nothing worth adding. Every value here is something the user can act on or
report; an error class that has none returns undef rather than restating the
label.

=cut

sub _retry_detail {
    my ($error_type, $api_response) = @_;

    if ($error_type eq 'connection_error') {
        return $CONNECT_DETAIL{ $api_response->{connection_subtype} // '' };
    }

    if ($error_type eq 'server_error' || $error_type eq 'overloaded') {
        my $status = $api_response->{http_status};
        return defined $status ? "HTTP $status" : undef;
    }

    if ($error_type eq 'truncated') {
        my $got = $api_response->{tokens_received};
        return (defined $got && $got > 0) ? "response ended after $got tokens" : undef;
    }

    return undef;
}

=head2 _interruptible_sleep($wo, $session, $seconds, $messages, $label)

Sleep for up to C<$seconds>, checking for a user interrupt on every
1-second chunk. If the user presses ESC during the wait, calls the
workflow's interrupt handler and returns early so the rest of the
recovery loop can act on the interrupt.

Arguments:
  $wo       - WorkflowOrchestrator instance (undef = no interrupt check)
  $session  - Session object (passed to interrupt handler; undef = skip)
  $seconds  - Total seconds to sleep (0 or negative = no-op)
  $messages - Arrayref of messages (passed to interrupt handler)
  $label    - Short string for log lines ("model switch", "retry", etc.)

Returns: nothing.

=cut

=head2 _live_retry_status($wo)

Returns 1 when the active UI can render a retry countdown line, so the
caller knows to hand the message to C<_interruptible_sleep> instead of
printing it as a one-shot system message.

=head2 _interruptible_sleep($wo, $session, $seconds, $messages, $label, $status_text)

Sleep in one-second slices so ESC can cut the wait short.

When $status_text is provided and the UI supports it, the wait is drawn as
a single line that counts down in place. Without it the wait is silent:
the caller has already printed a message stating the duration.

=cut

sub _live_retry_status {
    my ($wo) = @_;
    my $ui = $wo && $wo->{ui};
    return 0 unless $ui && $ui->can('display_retry_status');
    return 0 if $ui->{non_interactive};
    return 0 unless -t STDOUT;
    return 0 if $ui->{host_proto} && $ui->{host_proto}->active();
    return 1;
}

sub _interruptible_sleep {
    my ($wo, $session, $seconds, $messages, $label, $status_text) = @_;

    return unless $seconds && $seconds > 0;

    log_debug('ErrorHandler', "Waiting ${seconds}s before $label...");

    my $ui = ($status_text && _live_retry_status($wo)) ? $wo->{ui} : undef;

    # Paint the full duration before the first slice. Without this the line
    # appears one second late, which is exactly the second a user spends
    # wondering whether CLIO is stuck.
    $ui->display_retry_status($status_text, $seconds) if $ui;

    my $remaining = $seconds;
    while ($remaining > 0) {
        my $chunk = ($remaining > 1) ? 1 : $remaining;
        sleep($chunk);
        $remaining -= $chunk;

        # The closing draw below handles the last frame; drawing 0 here too
        # would print the finished line twice.
        $ui->display_retry_status($status_text, $remaining) if $ui && $remaining > 0;

        if ($wo && $wo->can('_check_for_user_interrupt') && $wo->_check_for_user_interrupt($session)) {
            log_debug('ErrorHandler', "$label wait interrupted by user");
            $wo->_handle_interrupt($session, $messages) if $wo->can('_handle_interrupt');
            last;
        }
    }
    log_debug('ErrorHandler', "$label delay complete");

    # Close the line out: it stays in the transcript without the countdown
    # suffix, and the busy spinner resumes.
    $ui->display_retry_status($status_text, 0) if $ui;
}

sub handle_api_error {
    my ($wo, $api_response, $ctx) = @_;

    # ErrorHandler calls into WorkflowOrchestrator for some operations
    # (_compress_dropped_for_recovery, _checkpoint_session_progress). WO
    # normally loads first (it `use`s this module), but a direct require
    # of ErrorHandler would leave WO un-loaded and those calls would fail
    # with "Undefined subroutine". Lazy-load here to break the circular
    # dependency at compile time and guarantee WO is available when needed.
    require CLIO::Core::WorkflowOrchestrator;

    my $messages            = $ctx->{messages};
    my $retry_count_ref     = $ctx->{retry_count};
    my $session_error_ref   = $ctx->{session_error_count};
    my $iteration           = $ctx->{iteration};
    my $tool_calls_made     = $ctx->{tool_calls_made};
    my $session             = $ctx->{session};
    my $on_system_message   = $ctx->{on_system_message};
    my $max_retries         = $ctx->{max_retries};
    my $max_server_retries  = $ctx->{max_server_retries};
    my $max_session_errors  = $ctx->{max_session_errors};

    my $max_rate_limit_retries = $ctx->{max_rate_limit_retries} // 0;

    my $error = $api_response->{error} || "Unknown API error";

    # Debug: log full API response for troubleshooting (only when debug logging is enabled,
    # since encode_json is expensive)
    if (should_log('debug')) {
        my $api_response_json = eval { require CLIO::Util::JSON; CLIO::Util::JSON::encode_json($api_response) } // 'undef';
        log_debug('ErrorHandler', "API response for retry check: $api_response_json (retryable=" . ($api_response->{retryable} // 'undef') . ")");
    }

    # ── Model Routing ────────────────────────────────────────────────
    # When multiple models are configured (via --model, /api set model
    # with space-separated entries, or a named route), switch to the next
    # model on API errors and ride out short provider outages by looping
    # back to the first candidate when the last one fails. The
    # _prepare_endpoint_config method resolves the provider/api_base/
    # api_key from the model's prefix on each request, so updating the
    # config model is sufficient for cross-provider routing.
    #
    # Behavior is controlled by three config keys:
    #   route_max_attempts  - total attempts before giving up (default 15)
    #   route_retry_delay   - seconds to wait between cycles (default 1.0)
    #   route_verbose       - show rerouting system messages (default 1)
    #
    # Non-actionable error types (model_not_found, billing_error,
    # auth_failed, account_disabled, region_unavailable, user_interrupt,
    # weekly/monthly rate caps) are passed through to the normal error
    # path so we don't burn attempts on errors no other model in the
    # route can satisfy.
    # provider_unavailable IS routable: when a model is unavailable on
    # one provider, a different provider in the route may still serve it.
    if ($wo->{api_manager} && $wo->{api_manager}->can('model_routing_active')) {
        my $num_candidates = $wo->{api_manager}->model_routing_active();
        if ($num_candidates > 1) {
            # Determine the active work role (for role-aware routes).
            # This is transient state set by APIManager->prepare_routing_for_turn().
            my $active_role = undef;
            if ($wo->{api_manager} && $wo->{api_manager}->can('get_current_role')) {
                $active_role = $wo->{api_manager}->get_current_role();
            }

            my $error_label = _routing_error_label($api_response);

            # Config is needed both for the skip record and the routing loop.
            my $cfg = $wo->{api_manager}->{config};
            my $max_total = $cfg && $cfg->can('get_route_max_attempts') ? $cfg->get_route_max_attempts() : 15;
            my $delay     = $cfg && $cfg->can('get_route_retry_delay')  ? $cfg->get_route_retry_delay()  : 1.0;
            my $verbose   = !$cfg || !$cfg->can('get_route_verbose')    ? 1                            : $cfg->get_route_verbose();

            # Pass through non-actionable error types without burning routing attempts.
            if (_routing_should_skip($api_response)) {
                log_debug('ErrorHandler', "Model routing skipped: error_type=" . ($api_response->{error_type} || 'unknown') . " is not actionable across models");
                _record_routing_decision($session, {
                    timestamp     => time(),
                    decision      => 'skipped',
                    error_type    => $api_response->{error_type} || 'unknown',
                    error_label   => $error_label,
                    error         => $error,
                    role          => $active_role,
                    attempts      => ($session && $session->{routing_attempts} ? $session->{routing_attempts} : 0),
                    max_attempts  => $max_total,
                    candidates    => $num_candidates,
                });
                # Fall through to the normal error handling below.
            }
            else {
                my $routing_attempts = $session && $session->{routing_attempts} ? $session->{routing_attempts} : 0;
                $routing_attempts++;
                $session->{routing_attempts} = $routing_attempts if $session;

                if ($routing_attempts >= $max_total) {
                    # All routing attempts exhausted. Surface a summary that
                    # tells the user how many models were tried and what
                    # finally broke, so a misconfigured route is easy to
                    # diagnose without reading the session log.
                    if ($session) {
                        delete $session->{routing_attempts};
                    }
                    my $active_model = $wo->{api_manager}->get_current_model() // 'unknown';
                    my $role_ctx = $active_role ? " (role: $active_role)" : '';
                    log_debug('ErrorHandler', "Model routing exhausted: $num_candidates models, $routing_attempts total attempts, last model=$active_model$role_ctx, last error: $error");
                    _record_routing_decision($session, {
                        timestamp     => time(),
                        decision      => 'exhausted',
                        error_type    => $api_response->{error_type} || 'unknown',
                        error_label   => $error_label,
                        error         => $error,
                        role          => $active_role,
                        from_model    => undef,
                        to_model      => $active_model,
                        attempts      => $routing_attempts,
                        max_attempts  => $max_total,
                        candidates    => $num_candidates,
                    });
                    return {
                        success         => 0,
                        error           => "Model routing exhausted: tried $num_candidates model" . ($num_candidates == 1 ? '' : 's')
                                          . " over $routing_attempts attempts (last: $active_model)" . ($active_role ? " (role: $active_role)" : '')
                                          . ". Last error: $error",
                        iterations      => $iteration,
                        tool_calls_made => $tool_calls_made,
                    };
                }

                # Record per-provider rate limit from this error before cycling,
                # so we remember the cooldown window when the cycle wraps back.
                my $wait_for_rl = $cfg && $cfg->can('get_route_wait_for_rate_limits')
                    ? $cfg->get_route_wait_for_rate_limits() : 1;
                my $waited_for_rate_limit = 0;
                if ($wait_for_rl && $wo->{api_manager} && $wo->{api_manager}->can('provider_for_model')) {
                    if (($api_response->{error_type} // '') eq 'rate_limit'
                        && ($api_response->{retry_after} // 0) > 0) {
                        my $cur_model = $wo->{api_manager}->get_current_model();
                        my $cur_provider = $wo->{api_manager}->provider_for_model($cur_model);
                        if ($cur_provider) {
                            $session->{provider_rate_limits} //= {};
                            $session->{provider_rate_limits}{$cur_provider} =
                                time() + $api_response->{retry_after};
                            log_debug('ErrorHandler',
                                "Recorded rate limit: $cur_provider rate-limited for "
                                . $api_response->{retry_after} . "s");
                        }
                    }
                }

                # ── Phase 2: all-providers rate-limited optimization ──
                # When EVERY OTHER candidate's provider is still rate-limited
                # (the current provider just got a 429, so it's rate-limited
                # by definition), cycling one-at-a-time would wait for each
                # provider's cooldown in series. Instead, find the other
                # provider that expires soonest, wait only for that much,
                # and jump the routing index directly to its candidate.
                #
                # We exclude the current provider from the "all rate-limited"
                # check because it was just recorded with a fresh cooldown —
                # the real question is whether the OTHER providers are also
                # still cooling down. If at least one other is free, regular
                # cycling + Phase 1 wait handles it correctly.
                if ($wait_for_rl
                    && ($api_response->{error_type} // '') eq 'rate_limit'
                    && $session->{provider_rate_limits}
                    && $wo->{api_manager}->can('provider_for_model')
                    && $cfg->can('get_model_candidates')
                    && $cfg->can('set_model_routing_index')) {
                    my $candidates_list = $cfg->get_model_candidates();
                    my @candidate_providers = map {
                        $wo->{api_manager}->provider_for_model($_)
                    } @$candidates_list;

                    # Determine the current provider (just got 429'd, so
                    # it's rate-limited by definition). Exclude it from
                    # the "other providers" analysis.
                    my $cur_model_for_p2 = $wo->{api_manager}->get_current_model();
                    my $cur_provider_for_p2 = $wo->{api_manager}->provider_for_model($cur_model_for_p2);

                    # Collect rate-limited candidates (excluding current provider)
                    # with their expiry times
                    my @rl_candidates;  # { idx, provider, expiry }
                    my $all_others_rl = 1;
                    for my $i (0 .. $#$candidates_list) {
                        my $p = $candidate_providers[$i];
                        next unless $p;
                        next if defined $cur_provider_for_p2 && $p eq $cur_provider_for_p2;
                        my $expiry = $session->{provider_rate_limits}{$p};
                        if (!defined $expiry || $expiry <= time()) {
                            $all_others_rl = 0;
                        } else {
                            push @rl_candidates, {
                                idx     => $i,
                                provider => $p,
                                expiry  => $expiry,
                            };
                        }
                    }

                    # Only fire Phase 2 if all OTHER providers are also
                    # rate-limited (and at least one is in the RL list).
                    if ($all_others_rl && @rl_candidates) {
                        my $soonest = (sort { $a->{expiry} <=> $b->{expiry} } @rl_candidates)[0];
                        my $rl_wait = $soonest->{expiry} - time();
                        if ($rl_wait > 0) {
                            delete $session->{provider_rate_limits}{$soonest->{provider}};
                            my $n = scalar(@$candidates_list);
                            my $role_ctx = $active_role ? " (role: $active_role)" : '';

                            # One voice per wait: either the countdown line
                            # carries the news, or a system block does.
                            my $wait_status = _live_retry_status($wo)
                                ? "All $n routing targets are rate-limited. Waiting for $soonest->{provider}..."
                                : undef;
                            if (!$wait_status && $verbose && $on_system_message) {
                                my $summary = _format_provider_cooldowns($session->{provider_rate_limits});
                                $on_system_message->("All $n routing targets are rate-limited$role_ctx. Waiting "
                                    . int($rl_wait) . "s for $soonest->{provider} to recover...$summary");
                            }
                            _interruptible_sleep($wo, $session, $rl_wait, $messages, "all-providers rate limit", $wait_status);

                            # Jump routing index to the soonest-expiring candidate
                            my $target_model = $candidates_list->[$soonest->{idx}];
                            $cfg->set_model_routing_index($soonest->{idx});
                            $cfg->set('model', $target_model, 0);
                            $wo->{api_manager}->{model} = $target_model;
                            $wo->{api_manager}->{_model_capabilities_cache} = undef;

                            _record_routing_decision($session, {
                                timestamp     => time(),
                                decision      => 'cycle',
                                error_type    => $api_response->{error_type} || 'unknown',
                                error_label   => $error_label,
                                error         => $error,
                                role          => $active_role,
                                from_model    => $wo->{api_manager}->get_current_model(),
                                to_model      => $target_model,
                                attempts      => $routing_attempts,
                                max_attempts  => $max_total,
                                candidates    => $num_candidates,
                                phase         => 2,
                                wait_seconds  => int($rl_wait),
                            });
                            $$retry_count_ref = 0;
                            $wo->{consecutive_errors} = 0 if $wo;
                            log_debug('ErrorHandler', "All providers rate-limited: jumped to $target_model ($soonest->{provider}), waited ${rl_wait}s");
                            return 'retry';
                        }
                    }
                }

                # Fall through to normal cycling (Phase 1 handles per-provider
                # wait on the target).
                my ($new_model, $old_model) = $wo->{api_manager}->cycle_model();
                if ($new_model) {
                    if ($verbose && $on_system_message) {
                        my $role_ctx = $active_role ? " (role: $active_role)" : '';
                        $on_system_message->("API " . _routing_error_label($api_response) . "$role_ctx, rerouting to $new_model");
                    }
                    # Reset retry count so the new model gets a fresh retry budget
                    $$retry_count_ref = 0;
                    $wo->{consecutive_errors} = 0 if $wo;

                    _record_routing_decision($session, {
                        timestamp     => time(),
                        decision      => 'cycle',
                        error_type    => $api_response->{error_type} || 'unknown',
                        error_label   => $error_label,
                        error         => $error,
                        role          => $active_role,
                        from_model    => $old_model,
                        to_model      => $new_model,
                        attempts      => $routing_attempts,
                        max_attempts  => $max_total,
                        candidates    => $num_candidates,
                        phase         => 1,
                    });
                    log_debug('ErrorHandler', "Model routing: switched from '$old_model' to '$new_model' (attempt $routing_attempts/$max_total total)");

                    # Check if the target provider is still rate-limited from a
                    # previous 429 in this routing storm. If so, wait for its
                    # cooldown to expire before sending the request — hammering
                    # a provider that's already told us to slow down is
                    # API-unfriendly and can escalate the rate limit.
                    if ($wait_for_rl && $session->{provider_rate_limits}
                        && $wo->{api_manager}->can('provider_for_model')) {
                        my $new_provider = $wo->{api_manager}->provider_for_model($new_model);
                        if ($new_provider
                            && defined $session->{provider_rate_limits}{$new_provider}
                            && $session->{provider_rate_limits}{$new_provider} > time()) {
                            my $rl_wait = $session->{provider_rate_limits}{$new_provider} - time();
                            delete $session->{provider_rate_limits}{$new_provider};
                            my $wait_status = _live_retry_status($wo)
                                ? "Waiting for $new_provider rate limit to expire..."
                                : undef;
                            if (!$wait_status && $verbose && $on_system_message) {
                                $on_system_message->("Waiting " . int($rl_wait) . "s for $new_provider rate limit to expire before retrying...");
                            }
                            _interruptible_sleep($wo, $session, $rl_wait, $messages, "$new_provider rate limit", $wait_status);
                            $waited_for_rate_limit = 1;
                            log_debug('ErrorHandler',
                                "Waited ${rl_wait}s for $new_provider rate limit, cleared entry");
                        }
                    }

                    # Pause before sending the next request. Skip this if we
                    # already waited for a rate limit — the rate-limit wait is
                    # a longer, more meaningful delay than route_retry_delay.
                    if (!$waited_for_rate_limit) {
                        _interruptible_sleep($wo, $session, $delay, $messages, 'model switch');
                    }
                }
                return 'retry';
            }
        }
    }

    # Retryable errors.
    if ($api_response->{retryable}) {
        $$retry_count_ref++;

        # Determine retry limit based on error type.
        #
        # The class boundaries live in RetryPolicy so that the budget, the
        # backoff curve, and the message describing them cannot disagree.
        # Transient classes get an unbounded budget when the configured
        # maximum is 0, which is the default: a provider outage clears when
        # it clears, and killing the session because the twelfth attempt
        # failed guarantees the user loses their work.
        my $error_type_for_limit = $api_response->{error_type} || '';
        my $retry_budget = budget(
            error_type     => $error_type_for_limit,
            max_generic    => $max_retries,
            max_server     => $max_server_retries,
            max_rate_limit => $max_rate_limit_retries,
        );
        my $retry_limit          = $retry_budget->{limit};
        my $allow_infinite_retry = $retry_budget->{infinite};
        # Which knob produced this budget, so the give-up message names the
        # setting the user can actually change.
        my $budget_knob = is_rate_limited($error_type_for_limit) ? 'retry_max_rate_limit_attempts'
                        : ($error_type_for_limit =~ /^(?:server_error|connection_error|timeout|overloaded|truncated)$/)
                            ? 'retry_max_server_attempts'
                            : 'retry_max_attempts';

        # Bail out on persistent bad_request after its budget is exhausted.
        # An unrecognized 400 is more likely a backend/model/payload issue
        # than a context size issue; surface the provider's actual error
        # rather than synthesizing a misleading "Token limit exceeded".
        if ($error_type_for_limit eq 'bad_request' && $$retry_count_ref >= $retry_limit) {
            log_debug('ErrorHandler', "Persistent 400 Bad Request after $$retry_count_ref retries - giving up without context trim.");

            dump_diagnostic(
                trigger      => 'persistent_400',
                messages     => $messages,
                api_manager  => $wo->{api_manager},
                iteration    => $iteration,
                retry_count  => $$retry_count_ref,
                error        => $error,
                api_response => $api_response,
                append       => 1,
                extra        => { retries => $$retry_count_ref },
            );

            # Use the provider's actual error message, plus actionable guidance.
            # Don't synthesize a "Token limit exceeded" message - that's misleading for
            # unrecognized 400s which are usually content/payload/model issues.
            my $user_error = $api_response->{error} || $error;
            $user_error .= "\n\nThe API provider rejected the request with HTTP 400 and no specific classification "
                          . "matched our known patterns. This usually means one of:\n"
                          . "  - The model doesn't support some parameter we sent (reasoning mode, tool format, etc.)\n"
                          . "  - The conversation context has content the model rejects (formatting, encoding)\n"
                          . "  - The provider's backend changed behavior and our error classifier needs an update\n"
                          . "Try a different model, or check /tmp/clio_api_400.log for the full provider response. "
                          . "Run /api model <provider>/<model> to switch.";

            return {
                success         => 0,
                error           => $user_error,
                iterations      => $iteration,
                tool_calls_made => $tool_calls_made,
            };
        }
        # Skip retry limit check for rate limits when infinite retry is enabled
        if (!$allow_infinite_retry && $$retry_count_ref > $retry_limit) {
            log_debug('ErrorHandler', "Maximum retries ($retry_limit) exceeded for this iteration");
            if ($error_type_for_limit eq 'request_timeout') {
                my $cause = $api_response->{user_message}
                         // 'The model was still streaming when the request time limit expired.';
                return {
                    success         => 0,
                    error           => "$cause Retrying is capped for this error because a response "
                                     . "that outruns the limit will outrun it every time. Raise the "
                                     . "request timeout for this provider, or request less output "
                                     . "(lower max_tokens), so the response fits inside the limit.",
                    iterations      => $iteration,
                    tool_calls_made => $tool_calls_made,
                };
            }
            return {
                success         => 0,
                # Do not phrase this as "Retrying..." - the retry promise in
                # the provider message belongs to the retry that just ended,
                # and the budget is what stopped it. Say which budget, so the
                # knob to raise is obvious.
                error           => "$error\n\nGave up after $retry_limit retries "
                                 . "($budget_knob = $retry_limit). "
                                 . "Raise it with /config set $budget_knob <n> if this failure is worth retrying further.",
                iterations      => $iteration,
                tool_calls_made => $tool_calls_made,
            };
        }

        my $user_message = $api_response->{user_message};  # Detailed message from ResponseHandler
        my $type         = $api_response->{error_type} || '';

        # Weekly/monthly rate caps don't reset quickly - don't retry, just
        # inform the user. Checked before the wait is computed because there
        # is no wait worth scheduling.
        if ($type eq 'rate_limit' || $type eq 'concurrency_limit') {
            my $rl_code = $api_response->{rate_limit_code} // '';
            if (!$api_response->{retryable} || $rl_code =~ /user_weekly_rate_limited|user_monthly_rate_limited/i) {
                my $caps_wait = $api_response->{retry_after} // 2;
                my $reset_msg = $user_message // "Sorry, you've exceeded your weekly/monthly rate limit. Please review your usage.";
                log_debug('ErrorHandler', "Non-retryable rate cap ($rl_code) - surfacing to user");
                display_rate_limit_info($rl_code, $caps_wait);
                return {
                    success         => 0,
                    error           => $reset_msg,
                    iterations      => $iteration,
                    tool_calls_made => $tool_calls_made,
                    rate_limit_wait => $caps_wait,
                };
            }
        }

        # ── Wait and label, computed before anything is displayed ──
        # These were previously built at two different points in the function:
        # the message was rendered from the raw retry_after while the backoff
        # curve was applied further down, so a persistent 5xx announced the
        # same delay on every attempt regardless of the real sleep length.
        my $retry_delay = delay(
            error_type  => $type,
            attempt     => $$retry_count_ref,
            retry_after => $api_response->{retry_after},
            max_delay   => _retry_max_delay($wo, $type),
            jitter      => _retry_jitter($wo),
        );
        my $error_type = _retry_label($type, $api_response);
        my $detail     = _retry_detail($type, $api_response);

        # Format retry count display (show ∞ for infinite retries)
        my $retry_display = $allow_infinite_retry ? ui_char('infinity') : $retry_limit;
        my $system_msg;
        my $silent = 0;

        # ── Per-error-type handling ──
        # Compute is_local_inference once for all error-type branches that
        # push recovery system messages (malformed_tool_json) or inject
        # thread_summary (token_limit_exceeded). Local inference providers
        # use Jinja chat templates that reject mid-conversation system
        # messages (e.g. Qwen3's "System message must be at the beginning").
        my $is_local_inference = 0;
        # Loaded unconditionally: the base-URL fallback below calls into it
        # whether or not the manager can name a provider, and a direct
        # require of ErrorHandler (tests, tools) never loads it otherwise.
        require CLIO::Providers;
        if ($wo->{api_manager} && $wo->{api_manager}->can('get_current_provider')) {
            my $provider = $wo->{api_manager}->get_current_provider() || '';
            if ($provider) {
                $is_local_inference = CLIO::Providers::is_local_inference($provider);
            }
        }
        if (!$is_local_inference && $wo->{api_base}) {
            my $detected = CLIO::Providers::provider_from_url($wo->{api_base});
            if ($detected && CLIO::Providers::is_local_inference($detected)) {
                $is_local_inference = 1;
            }
        }
        if ($type eq 'unsupported_param') {
            $silent = 1;
            $retry_delay = 0;
            log_debug('ErrorHandler', "Retrying without unsupported parameter");
        }
        elsif ($type eq 'bad_request') {
            # The caller already stripped the offending parameter; the retry
            # is immediate and there is nothing useful to tell the user.
            $silent = 1;
            $retry_delay = 0;
            log_debug('ErrorHandler', "API 400 Bad Request - retrying silently (attempt $$retry_count_ref)");
        }
        elsif ($type eq 'malformed_tool_json') {
            # A tool call whose arguments are not valid JSON is deterministic:
            # the same assistant turn earns the same rejection. Two things have
            # to hold for a retry to mean anything - the bad turn must actually
            # leave the history, and the attempt budget must be able to run out.
            # Neither did. The pop only fired when the assistant message
            # happened to be last, and by the time the provider rejects the
            # request the tail is the tool_result for that call; and the second
            # attempt reset the counter to 0, so the states alternated 1, 2, 1,
            # 2 and the UI printed "attempt 1/3" until the user pressed ESC.
            my $failed_tool_name = $api_response->{failed_tool} || 'unknown';

            # The provider's own words. They were dropped entirely, so the user
            # was told "invalid JSON parameters" with no tool name and no
            # evidence of what the provider actually objected to.
            my $provider_detail = $api_response->{error} || $error || '';
            $provider_detail =~ s/\s+/ /g;
            $provider_detail =~ s/^\s+|\s+$//g;
            $provider_detail = substr($provider_detail, 0, 300) . '...'
                if length($provider_detail) > 300;

            my $removed = _drop_malformed_tool_turn($messages);
            log_debug('ErrorHandler', $removed
                ? "Removed the malformed assistant turn and $removed trailing message(s) for tool: $failed_tool_name"
                : "No assistant turn to remove for malformed JSON (tool: $failed_tool_name)");

            # Malformed JSON is not a transient condition, so an unbounded
            # retry budget must not become an unbounded loop. Cap this branch
            # at the generic budget, or three attempts when that budget is
            # infinite.
            my $malformed_limit = $retry_budget->{infinite} ? 3 : $retry_budget->{limit};
            $malformed_limit = 3
                unless defined $malformed_limit && $malformed_limit > 0;

            if ($$retry_count_ref >= $malformed_limit) {
                return {
                    success         => 0,
                    error           => "The provider rejected a tool call with invalid JSON "
                                     . "($failed_tool_name) and $$retry_count_ref "
                                     . "attempt(s) did not correct it.\n\n"
                                     . "Provider said: $provider_detail\n\n"
                                     . "The malformed turn and its tool results were removed "
                                     . "from the conversation. Retrying the same request "
                                     . "cannot fix this - try another model, or restate the "
                                     . "request so the call is simpler.",
                    iterations      => $iteration,
                    tool_calls_made => $tool_calls_made,
                };
            }

            my $guidance;
            if ($$retry_count_ref == 1) {
                my $tool_schema = '';

                if ($failed_tool_name ne 'unknown' && $wo->{tool_registry}) {
                    # get_definition returns the narrow schema the model was
                    # shown for this callable. get_tool returns the tool
                    # object, which has no 'function' key - asking it for the
                    # schema silently produced no schema at all.
                    my $tool_def = $wo->{tool_registry}->get_definition($failed_tool_name);
                    my $params = $tool_def ? $tool_def->{parameters} : undef;
                    if ($params) {
                        require JSON::PP;
                        $tool_schema = "\n\nCorrect schema for $failed_tool_name:\n" .
                                       JSON::PP->new->pretty->encode($params);
                    }
                }

                my $tool_guidance = get_tool_specific_guidance($failed_tool_name);

                $guidance =
                    "Your previous tool call had invalid JSON parameters.\n\n" .
                    "Common issues:\n" .
                    "- Missing parameter values (e.g., \"offset\":, instead of \"offset\":0)\n" .
                    "- Unescaped quotes in strings\n" .
                    "- Trailing commas\n" .
                    "- Missing required parameters\n\n" .
                    "ALL parameters must have valid values - no empty/missing values permitted.\n" .
                    "$tool_schema\n\n" .
                    "${tool_guidance}" .
                    "Please retry the operation with correct JSON, or try a different approach if the tool call isn't critical.";
            }
            else {
                $guidance =
                    "TOOL CALL FAILED: The previous tool call still had invalid JSON after correction attempt. " .
                    "That turn has been removed from history. You can:\n" .
                    "1. Try a different approach to accomplish the same goal\n" .
                    "2. Continue with other work\n" .
                    "3. Ask the user for clarification if needed\n\n" .
                    "Your conversation context is preserved - continue your work.";
            }

            _push_recovery_message($messages, $guidance, $is_local_inference);

            $error_type = "malformed tool JSON";
            $system_msg = "AI generated invalid JSON parameters"
                        . ($failed_tool_name ne 'unknown' ? " for $failed_tool_name" : '')
                        . " - removed the bad message and retrying"
                        . " (attempt $$retry_count_ref/$malformed_limit)."
                        . ($provider_detail ? " Provider said: $provider_detail" : '');
            log_debug('ErrorHandler', "Malformed tool JSON ($failed_tool_name) - guidance added, attempt $$retry_count_ref/$malformed_limit");
        }
        elsif ($type eq 'token_limit_exceeded') {
            my $trim_result = trim_for_token_limit($wo, %$ctx);

            # Bail out if trim decided further retries are pointless
            return $trim_result->{response} if $trim_result->{bail};

            $silent = 1;
        }
        elsif ($type eq 'auth_recovered') {
            $silent = 1;
            $retry_delay = 0;
            log_debug('ErrorHandler', "Auth token refreshed, retrying request silently");
        }
        elsif ($type eq 'connection_error' && !defined $api_response->{connection_subtype}) {
            # No connectivity probe here. The probe made a full second request
            # (or two, with 10s ceilings and sleeps between) before the retry
            # it was supposed to inform - longer than most backoff waits, and
            # against an endpoint that had just failed. It also answered a
            # question the retry answers for free: if the network is still
            # down, the next attempt fails in milliseconds and says why.
            log_debug('ErrorHandler', 'Unclassified connection error - retrying without a connectivity probe');
        }
        elsif ($type eq 'message_structure_error') {
            $system_msg = "Message structure error detected. Rebuilding from session history... (attempt $$retry_count_ref/$max_retries)";

            if ($session && $session->can('get_conversation_history')) {
                my $fresh_history    = $session->get_conversation_history() || [];
                my $system_msg_saved = $messages->[0]{role} eq 'system' ? $messages->[0] : undef;

                # Scan backwards for the last USER message instead of
                # assuming messages[-1] is a user message. After a reactive
                # trim (or any path that can leave a trailing system summary),
                # messages[-1] may be a system message. Relying on the
                # assumption loses the current user request.
                my $current_user_msg = undef;
                for my $i (reverse 0 .. $#$messages) {
                    if (ref($messages->[$i]) eq 'HASH'
                        && ($messages->[$i]{role} // '') eq 'user') {
                        $current_user_msg = $messages->[$i];
                        last;
                    }
                }

                @$messages = ();
                push @$messages, $system_msg_saved if $system_msg_saved;
                push @$messages, @$fresh_history;
                push @$messages, $current_user_msg
                    if $current_user_msg &&
                       (!@$fresh_history || $fresh_history->[-1]{content} ne $current_user_msg->{content});

                log_debug('ErrorHandler', "Rebuilt messages from session history (" . scalar(@$messages) . " messages)");
            }

            $retry_delay = 0;
        }

        # ── Message ──
        # Built here, after every branch has had its say, so the number the
        # user reads is the number of seconds actually slept.
        #
        # Two renderers, one text: either the wait is drawn as a live line
        # that counts down (interactive terminal), or the message is printed
        # once as a system block (piped output, sub-agents, host protocol).
        # The live line omits the seconds from the text because it paints
        # them itself, one per second - the same number twice on one line
        # is worse than either alone.
        my $live_status = _live_retry_status($wo) ? 1 : 0;
        my $wait_text;

        if (!$silent && !defined $system_msg) {
            $system_msg = describe(
                label    => $error_type,
                attempt  => $$retry_count_ref,
                budget   => $retry_budget,
                delay    => $retry_delay,
                detail   => $detail,
                infinity => ui_char('infinity'),
                omit_delay => $live_status,
            );
        }

        # An unbounded retry loop must not look like it is working. Once we
        # are past the point where a transient outage would have cleared,
        # say something different instead of repeating the same line. The
        # live line already shows a growing attempt count and a countdown,
        # so the reminder stays on the one-shot path where it adds signal.
        if (!$live_status && $allow_infinite_retry && !$silent
            && $$retry_count_ref >= 10 && $$retry_count_ref % 10 == 0) {
            $system_msg = "Still retrying after $$retry_count_ref attempts"
                        . " ($error_type). Press ESC to stop waiting and return to the prompt.";
            log_debug('ErrorHandler', "Long outage: $$retry_count_ref attempts at ${retry_delay}s intervals");
        }

        if ($live_status && !$silent && defined $system_msg && $retry_delay > 0) {
            $wait_text = $system_msg;
        }
        elsif ($system_msg && $on_system_message) {
            eval { $on_system_message->($system_msg); };
            log_debug('ErrorHandler', "UI callback error: $@") if $@;
        } elsif (defined $system_msg) {
            log_debug('ErrorHandler', "Retryable $error_type detected, retrying in ${retry_delay}s on next iteration (attempt $$retry_count_ref/$retry_display)");
        }

        # Wait before retrying (interruptible). Uses the shared helper so the
        # interrupt behavior and chunking stay consistent with the model
        # routing sleep added below.
        _interruptible_sleep($wo, $session, $retry_delay, $messages, 'retry', $wait_text);

        return 'retry';
    }

    # ── Non-retryable rate limit handling (weekly/monthly limits and Copilot session limits) ─────
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'rate_limit' && !$api_response->{retryable}) {
        my $rl_code = $api_response->{rate_limit_code} // '';
        if ($rl_code =~ /user_weekly_rate_limited|user_monthly_rate_limited|copilot_session_limit/i) {
            log_debug('ErrorHandler', "Non-retryable rate limit detected ($rl_code) - returning error without retry");
            return {
                success         => 0,
                error           => $api_response->{error},
                iterations      => $iteration,
                tool_calls_made => $tool_calls_made,
                rate_limit_wait => 0,
            };
        }
    }

    # ── Non-retryable auth failures (403 subscription errors) ──────────────────────────────────
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'auth_failed') {
        log_debug('ErrorHandler', "Permanent auth failure detected - returning error immediately");
        return {
            success         => 0,
            error           => $api_response->{error},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Provider backend unavailability (NVIDIA NIM "DEGRADED function cannot be invoked", etc.).
    # The model itself is unavailable on the provider's infrastructure. Returning immediately
    # avoids the misleading "Token limit exceeded" fallback that the retry/escalate path would
    # produce for a problem that retrying or trimming context cannot fix.
    #
    # This handler is only reached when model routing is NOT active (single-model
    # config). When routing IS active, provider_unavailable errors are intercepted
    # by the routing block above and trigger failover to the next provider in the
    # route.
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'provider_unavailable') {
        # Demoted from log_warning -> log_debug. The themed error display path
        # surfaces the user-facing message; this log was duplicating it on
        # the user's terminal before the styled line.
        log_debug('ErrorHandler', "Provider backend unavailable - returning error immediately without retry/trim");
        return {
            success         => 0,
            error           => $api_response->{error},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Billing error - non-retryable. No amount of waiting fixes an empty balance.
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'billing_error') {
        # Demoted from log_warning -> log_debug. The themed error display path
        # surfaces the user-facing message.
        log_debug('ErrorHandler', "Billing error (out of credits) - returning error immediately");
        return {
            success         => 0,
            error           => $api_response->{error},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Model not found - non-retryable. The model literally doesn't exist for this provider/account.
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'model_not_found') {
        # Demoted from log_warning -> log_debug. The themed error display path
        # surfaces the user-facing message.
        log_debug('ErrorHandler', "Model not found - returning error immediately");
        return {
            success         => 0,
            error           => $api_response->{error},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Region unavailable - non-retryable. The model isn't accessible from the user's region.
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'region_unavailable') {
        # Demoted from log_warning -> log_debug. The themed error display path
        # surfaces the user-facing message.
        log_debug('ErrorHandler', "Region unavailable - returning error immediately");
        return {
            success         => 0,
            error           => $api_response->{error},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Account disabled - non-retryable. User must contact support/admin to restore access.
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'account_disabled') {
        # Demoted from log_warning -> log_debug. The themed error display path
        # surfaces the user-facing message.
        log_debug('ErrorHandler', "Account disabled - returning error immediately");
        return {
            success         => 0,
            error           => $api_response->{error},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Credential egress block - non-retryable and terminal.
    # The guard refuses a body that carries a configured key. The offending
    # value is in the conversation, so every rebuild produces the same body
    # and the same block. Treating this as an ordinary non-retryable error
    # would append a "try a different approach" message and loop, burning
    # the session error budget without ever changing the input. Return
    # immediately, do not increment _error_count, and carry the structure
    # the UI needs to offer a real remediation.
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'credential_egress_blocked') {
        log_debug('ErrorHandler', "Credential egress block - returning error immediately without retry");
        return {
            success         => 0,
            error           => $api_response->{error},
            error_type      => 'credential_egress_blocked',
            credential_labels => $api_response->{credential_labels},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Content filter - non-retryable. The provider flagged the content
    # itself, so resending the same conversation cannot succeed. The
    # ResponseHandler already rewrote the error into user-facing guidance.
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'content_filter') {
        log_debug('ErrorHandler', "Content filter - returning error immediately");
        return {
            success         => 0,
            error           => $api_response->{error},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Quota exhausted - non-retryable. Account/plan level, so no amount of
    # retrying or model cycling restores it.
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'quota_exceeded') {
        log_debug('ErrorHandler', "Quota exceeded - returning error immediately");
        return {
            success         => 0,
            error           => $api_response->{error},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Local disk failure (temporary directory full, etc.) - non-retryable.
    # Retrying cannot free the disk, and each attempt stages another temp
    # payload file behind. Report the message and hand control back so the
    # user can free space and continue; do not return through the generic
    # non-retryable path, which would inject a "SYSTEM ERROR" user message
    # into the history for a condition the conversation has nothing to do with.
    if (defined($api_response->{error_type}) && $api_response->{error_type} eq 'local_io_error') {
        log_debug('ErrorHandler', "Local I/O error - returning error immediately without retry");
        return {
            success         => 0,
            error           => $api_response->{error},
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }
    # ── Non-retryable errors ──────────────────────────────────────────
    $$retry_count_ref = 0;

    $$session_error_ref++;
    $session->{_error_count} = $$session_error_ref if $session;
    if ($$session_error_ref > $max_session_errors) {
        log_debug('ErrorHandler', "Session error budget exhausted ($$session_error_ref errors). Stopping to prevent cascading failures.");
        return {
            success         => 0,
            error           => "Session error limit reached ($max_session_errors errors). Please start a new request or session. Last error: $error",
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Track consecutive identical errors.
    # Guard $wo access because callers under unit tests pass undef for $wo
    # (the lazy-require contract is exercised in isolation); this keeps the
    # debug-and-stats path warning-free under `perl -W`.
    my $last_error           = $wo ? ($wo->{last_error}           // '') : '';
    my $consecutive_errors   = $wo ? ($wo->{consecutive_errors}   // 0)  : 0;
    my $max_consecutive      = $wo ? ($wo->{max_consecutive_errors} // 3) : 3;
    if ($error eq $last_error) {
        $consecutive_errors++;
        log_debug('ErrorHandler', "Consecutive error count: $consecutive_errors/$max_consecutive");
    } else {
        $consecutive_errors = 1;
        $last_error = $error;
    }

    # Persist the accounting on the orchestrator. These were previously
    # assigned only to lexicals, so the next call reloaded 0 and '' from $wo
    # and the max_consecutive_errors limit could never be reached. That let
    # any deterministic non-retryable error run until the session error
    # budget was exhausted instead of stopping after three identical tries.
    if ($wo) {
        $wo->{last_error}         = $last_error;
        $wo->{consecutive_errors} = $consecutive_errors;
    }

    if ($consecutive_errors >= $max_consecutive) {
        log_debug('ErrorHandler', "Same error occurred $consecutive_errors times in a row. Breaking loop.");
        log_debug('ErrorHandler', "Persistent error: $error");
        log_debug('ErrorHandler', "This likely indicates a bug in the request construction or API incompatibility.");
        log_debug('ErrorHandler', "Check /tmp/clio_json_errors.log for details.");

        if ($wo) {
            $wo->{consecutive_errors} = 0;
            $wo->{last_error} = '';
        }
        return {
            success         => 0,
            error           => $error,
            content         => '',
            iterations      => $iteration,
            tool_calls_made => $tool_calls_made,
        };
    }

    # Remove bad assistant message
    if (@$messages && $messages->[-1]{role} eq 'assistant') {
        my $removed_msg = pop @$messages;
        log_debug('ErrorHandler', "Removed bad assistant message due to API error: $error");

        if ($wo->{debug}) {
            my $content_preview = substr($removed_msg->{content} // '', 0, 100);
            log_debug('ErrorHandler', "Removed message content: $content_preview...");
            if ($removed_msg->{tool_calls}) {
                log_debug('ErrorHandler', "Removed message had " . scalar(@{$removed_msg->{tool_calls}}) . " tool_calls");
            }
        }
    }

    # Check if error is token/context limit related
    my $is_token_limit_error = (
        $error =~ /context.length.exceeded/i ||
        $error =~ /maximum.context.length/i ||
        $error =~ /token.limit.exceeded/i ||
        $error =~ /too.many.tokens/i ||
        $error =~ /exceeds?\s+(?:the\s+)?(?:maximum|max)\s+(?:number\s+of\s+)?tokens/i ||
        $error =~ /input.*too\s+(?:long|large)/i ||
        $error =~ /reduce.*(?:prompt|input|context)/i
    );

    if (!$is_token_limit_error) {
        push @$messages, {
            role    => 'user',
            content => "SYSTEM ERROR: Your previous response triggered an API error and was removed.\n\n" .
                       "Error details: $error\n\n" .
                       "Please try a different approach. Avoid repeating the same action that caused this error.",
        };
        log_debug('ErrorHandler', "Added error message to conversation, continuing workflow");
    } else {
        # Smart group-based trim for non-retryable token limit errors
        log_debug('ErrorHandler', "Token limit error detected. Using smart context trimming...");

        my $sys_msg    = undef;
        my @non_system = ();
        for my $msg (@$messages) {
            if ($msg->{role} && $msg->{role} eq 'system') {
                $sys_msg = $msg;
            } else {
                push @non_system, $msg;
            }
        }

        # Group messages into logical units
        my @groups        = ();
        my $current_group = [];

        for my $msg (@non_system) {
            if ($msg->{role} eq 'user') {
                push @groups, $current_group if @$current_group > 0;
                $current_group = [$msg];
            } elsif ($msg->{role} eq 'assistant') {
                if (@$current_group > 0 && $current_group->[-1]{role} eq 'user') {
                    push @$current_group, $msg;
                } else {
                    push @groups, $current_group if @$current_group > 0;
                    $current_group = [$msg];
                }
            } elsif ($msg->{role} eq 'tool') {
                push @$current_group, $msg;
            } else {
                push @$current_group, $msg;
            }
        }
        push @groups, $current_group if @$current_group > 0;

        # Keep last 3 complete groups
        my $keep_count = 3;
        $keep_count = scalar(@groups) if $keep_count > scalar(@groups);

        my @kept_groups = @groups[-$keep_count..-1] if $keep_count > 0;

        @$messages = ();
        push @$messages, $sys_msg if $sys_msg;
        for my $group (@kept_groups) {
            push @$messages, @$group;
        }

        my $removed_groups = scalar(@groups) - $keep_count;
        log_debug('ErrorHandler', "Smart trim: kept $keep_count of " . scalar(@groups) . " message groups (removed $removed_groups)");
    }

    return 'continue';
}

#============================================================================
# Internal: Context Trimming
#============================================================================

=head2 trim_for_token_limit($wo, %args)

Reactive context trim for token_limit_exceeded errors.
Trims messages in place using a 3-tier strategy based on retry_count.

Parameters:
    $wo   - WorkflowOrchestrator instance
    %args - Same context as handle_api_error

Returns:
    { retried => 1 } on success (no system message — trimming is silent)
    { bail => 1, response => {...} } when further retries are pointless

=cut

=head2 _inject_summary_before_last_user($non_system, $summary)

Inject a summary into the non-system message array. For cloud providers,
injects a system message BEFORE the last user message. For local-inference
providers (llama.cpp, LM Studio), folds the summary content INTO the
last user message — these providers use Jinja chat templates (e.g. Qwen3)
that reject mid-conversation role=system messages with "System message
must be at the beginning" errors.

This is the canonical placement: the model's final message must be the
current user request so the provider treats it as the active turn.
A trailing system message after USER breaks message alternation and
tool_calling for OpenAI-compatible APIs and causes the model to lose
the current turn — the reactive-trim stumble.

If no user message exists in the array, the summary is appended at
the end (best-effort fallback, only for cloud providers).

Arguments:
  $non_system         - ArrayRef of messages (modified in place)
  $summary            - Hashref to inject (has role and content keys)
  $is_local_inference - Boolean; when true, fold into last user message

Returns: nothing

=cut

sub _inject_summary_before_last_user {
    my ($non_system, $summary) = @_;
    return unless $non_system && @$non_system && $summary;

    # Find the last USER message for placement.
    my $inject_idx = scalar(@$non_system);
    for (my $i = $#$non_system; $i >= 0; $i--) {
        if (ref($non_system->[$i]) eq 'HASH'
            && ($non_system->[$i]{role} // '') eq 'user') {
            $inject_idx = $i;
            last;
        }
    }

    # Fold the thread_summary into the last user message for ALL
    # providers. Previously, cloud providers received this as a
    # separate system message inserted between the recent turn messages
    # and the user message, which broke OpenRouter's prefix cache
    # (the summary content changes on every compression cycle).
    # Folding into the user message places it at the END of the
    # message array, preserving the cache-stable prefix.
    #
    # Local-inference providers also use this path: Jinja chat
    # templates (e.g. Qwen3) require system messages only at position 0;
    # a mid-conversation role=system triggers "System message must be
    # at the beginning" errors.
    if ($inject_idx < scalar(@$non_system)
        && ref($non_system->[$inject_idx]) eq 'HASH'
        && ($non_system->[$inject_idx]{role} // '') eq 'user') {
        my $content = $non_system->[$inject_idx]{content} // '';
        if (ref($content) eq 'ARRAY') {
            unshift @$content, {
                type => 'text',
                text => $summary->{content} . "\n\n",
            };
        } else {
            $non_system->[$inject_idx]{content} =
                $summary->{content} . "\n\n" . $content;
        }
    } else {
        # No user message found; fall back to system message
        splice(@$non_system, $inject_idx, 0, $summary);
    }
}

=head2 _drop_malformed_tool_turn($messages)

Remove the most recent assistant turn, plus every message after it (its tool
results), plus any guidance this branch pushed on an earlier attempt.

Popping the last message is not equivalent. By the time the provider rejects
the request, the tail is the C<tool_result> for the rejected call, so the
assistant message carrying the malformed arguments was never removed and was
resent verbatim - which reproduces the identical 400 on every retry.

The system prompt at C<$messages-E<gt>[0]> is never touched, and guidance
that is not recognised as belonging to this branch is left alone.

For local-inference providers the guidance is folded into the last user
message rather than pushed as a system message, so there is nothing here to
strip. Those copies are bounded by the caller's attempt cap (three).

Returns: the number of messages removed (0 when no assistant turn exists).

=cut

my @MALFORMED_GUIDANCE_MARKERS = (
    'Your previous tool call had invalid JSON parameters',
    'TOOL CALL FAILED: The previous tool call still had invalid JSON',
);

sub _drop_malformed_tool_turn {
    my ($messages) = @_;
    return 0 unless $messages && @$messages;

    my $index;
    for (my $i = $#$messages; $i >= 1; $i--) {
        my $msg = $messages->[$i];
        next unless ref($msg) eq 'HASH';
        next unless ($msg->{role} // '') eq 'assistant';
        $index = $i;
        last;
    }

    return 0 unless defined $index;

    # Guidance from the previous attempt sits immediately before the new turn.
    # Drop it with the turn, or every retry stacks another copy of the same
    # instructions into the context.
    my $start = $index;
    while ($start > 1) {
        my $prev = $messages->[$start - 1];
        last unless ref($prev) eq 'HASH';
        last unless ($prev->{role} // '') eq 'system';
        my $content = $prev->{content} // '';
        last unless grep { index($content, $_) == 0 } @MALFORMED_GUIDANCE_MARKERS;
        $start--;
    }

    my $removed = @$messages - $start;
    splice @$messages, $start;
    return $removed;
}

=head2 _push_recovery_message($messages, $content, $is_local_inference)

Push a recovery/guidance message onto the messages array. For cloud
providers, pushes a role=system message (canonical placement). For
local-inference providers (llama.cpp, LM Studio), folds the
content into the last user message to avoid Jinja chat-template
rejections of mid-conversation system messages.

Arguments:
  $messages           - ArrayRef of messages (modified in place)
  $content            - String content for the recovery message
  $is_local_inference - Boolean; when true, fold into last user message

Returns: nothing

=cut

sub _push_recovery_message {
    my ($messages, $content, $is_local_inference) = @_;
    return unless $messages && @$messages && defined $content;

    if ($is_local_inference) {
        # For local inference, fold into the last user message instead
        # of creating a mid-conversation system message (which Jinja
        # chat templates like Qwen3 would reject with "System message
        # must be at the beginning" errors).
        for (my $i = $#$messages; $i >= 0; $i--) {
            my $msg = $messages->[$i];
            if (ref($msg) eq 'HASH' && ($msg->{role} // '') eq 'user') {
                my $existing = $msg->{content} // '';
                if (ref($existing) eq 'ARRAY') {
                    unshift @$existing, {
                        type => 'text',
                        text => $content . "\n\n",
                    };
                } else {
                    $msg->{content} = $content . "\n\n" . $existing;
                }
                return;
            }
        }
        # No user message found; fall back to system message
        push @$messages, { role => 'system', content => $content };
    } else {
        # Cloud providers: push as system message
        push @$messages, { role => 'system', content => $content };
    }
}

sub trim_for_token_limit {
    my ($wo, %args) = @_;

    # See comment in handle_api_error: WO functions are called below.
    # Require lazily to break the circular import and guarantee WO is loaded.
    require CLIO::Core::WorkflowOrchestrator;

    my $messages        = $args{messages};
    my $retry_count     = $args{retry_count};
    my $session         = $args{session};
    my $tool_calls_made = $args{tool_calls_made};
    my $raw_user_input  = $args{raw_user_input} // '';

    # retry_count is passed by caller as a scalar reference
    # (retry_count => \$retry_count) so handle_api_error can increment the
    # caller's counter. Dereference it here; fall back to the raw value
    # for callers/tests that pass a plain integer. Without this, the ref
    # numifies to its address (a large integer) on every numeric comparison,
    # so the $retry_count == 1 / == 2 tier checks below were always false and
    # the $retry_count > 2 bail was always true -- the 3-tier trim strategy
    # never ran and the reactive trim bailed immediately on the first retry.
    if (ref($retry_count) eq 'SCALAR') {
        $retry_count = $$retry_count;
    }
    $retry_count //= 0;
    my $iteration       = $args{iteration};
    my $max_retries     = $args{max_retries};
    my $max_server_retries = $args{max_server_retries};
    my $error           = $args{error};

    # Extract the actual provider-imposed input token limit from the error
    # message, when available. Some provider gateways (e.g. Vercel routing
    # to Poolside, or OpenRouter's :free variants) report a larger
    # context_length in their model listing than the hard input limit
    # enforced on the actual request. If the model's reported context window
    # exceeds the actual limit, the proactive/predictive budget is too large
    # and the reactive trim would keep too many messages, causing the retry
    # to hit the same 400. By capping the retry budget to the actual limit
    # (when the error message provides it), we ensure the trimmed context
    # fits the provider's real constraint.
    my $provider_max_input;
    if ($error && $error =~ /exceeds?\s+(?:the\s+)?maximum(?:.*input)?\s*(?:length|limit).*(?:of\s+|is\s+)(\d+)\s*(?:tokens?|input tokens?)/i) {
        $provider_max_input = int($1);
    }
    # Fallback: try "exceeds the context window of N" style messages
    if (!$provider_max_input && $error && $error =~ /(?:maximum|context).*(?:window|allowed|limit).*[^\d](\d{4,})\s*tokens?/i) {
        $provider_max_input = int($1);
    }
    if ($provider_max_input) {
        log_debug('ErrorHandler', "Extracted provider max input limit from error: $provider_max_input tokens");

        # Keep the limit. The listing describes the model; the route
        # enforces something smaller, and tokenizers differ. Recording it
        # caps the prompt budget for this model so the next request plans
        # against the real limit instead of failing the same way. The
        # retry tiers below already use it for this attempt.
        if ($wo->{api_manager} && $wo->{api_manager}->can('note_provider_input_limit')) {
            eval { $wo->{api_manager}->note_provider_input_limit(undef, $provider_max_input) };
            log_debug('ErrorHandler', "Could not record provider input limit: $@") if $@;
        }
    }

    # Determine if the current provider is local inference (llama.cpp,
    # LM Studio). Local inference providers use Jinja chat templates that
    # reject mid-conversation role=system messages (e.g. Qwen3's
    # "System message must be at the beginning"). When true, thread_summary
    # is folded into user messages instead of emitted as system messages.
    my $is_local_inference = 0;
    if ($wo->{api_manager} && $wo->{api_manager}->can('get_current_provider')) {
        my $provider = $wo->{api_manager}->get_current_provider() || '';
        if ($provider) {
            require CLIO::Providers;
            $is_local_inference = CLIO::Providers::is_local_inference($provider);
        }
    }

    dump_diagnostic(
        trigger     => 'trim',
        phase       => 'reactive_before',
        messages    => $messages,
        api_manager => $wo->{api_manager},
        iteration   => $iteration,
        retry_count => $retry_count,
        extra       => {
            max_retries        => $max_retries,
            max_server_retries => $max_server_retries,
            error_message      => $error || '',
        },
    ) if $ENV{CLIO_TRIM_DIAG};

    # Call WorkflowOrchestrator's checkpoint function. The method call is on
    # the orchestrator: invoked as a bare function the first argument lands in
    # $self and every parameter shifts by one, so the snapshot is built from
    # the wrong values (or fails outright).
    $wo->_checkpoint_session_progress($session, $tool_calls_made, $iteration, $messages)
        if $session && $wo->can('_checkpoint_session_progress');

    # Separate system prompt and find most recent user message
    my $system_prompt = undef;
    my @non_system    = ();
    my $last_user_msg = undef;
    my $last_user_idx = -1;

    for my $msg (@$messages) {
        if ($msg->{role} eq 'system' && !$system_prompt) {
            $system_prompt = $msg;
        } else {
            push @non_system, $msg;
            if ($msg->{role} && $msg->{role} eq 'user') {
                $last_user_msg = $msg;
                $last_user_idx = $#non_system;
            }
        }
    }

    my $original_count = scalar(@non_system);

    # Extract context window for YaRN compression (used across all
    # retry tiers to scale the summary budget).
    my $_retry_caps = $wo->{api_manager}
        ? ($wo->{api_manager}->get_model_capabilities() || {}) : {};
    my $_ctx_window = $_retry_caps->{max_context_window_tokens}
                   || $_retry_caps->{context_window}
                   || $_retry_caps->{max_prompt_tokens}
                   || 0;

    # Build tool_call_id -> message index maps
    my %tool_call_indices   = ();
    my %tool_result_indices = ();

    for (my $i = 0; $i < @non_system; $i++) {
        my $msg = $non_system[$i];
        if ($msg->{role} && $msg->{role} eq 'assistant' &&
            $msg->{tool_calls} && ref($msg->{tool_calls}) eq 'ARRAY') {
            for my $tc (@{$msg->{tool_calls}}) {
                $tool_call_indices{$tc->{id}} = $i if $tc->{id};
            }
        }
        elsif ($msg->{role} && $msg->{role} eq 'tool' && $msg->{tool_call_id}) {
            $tool_result_indices{$msg->{tool_call_id}} = $i;
        }
    }

    if ($retry_count == 1) {
        # First retry: keep recent messages that fit in the model's
        # prompt budget (context - output - estimation buffer).
        # The model's actual output cap is used, not a fixed percentage.
        require CLIO::Memory::TokenEstimator;
        my $keep_budget = CLIO::Memory::TokenEstimator::compute_prompt_budget($_retry_caps);
        # Floor the retry budget at 1000 tokens (the same floor as
        # compute_prompt_budget and validate_and_truncate) so tiny
        # context models still keep a usable window. The old hardcoded
        # 40000 floor ignored the model's context window entirely — on
        # a 32K model it kept 40K tokens, exceeding the window and
        # guaranteeing a second token-limit error.
        $keep_budget = 1000 if $keep_budget < 1000;

        # Cap the keep budget to the provider's actual input limit when
        # the error message revealed it. Without this cap, the budget is
        # derived from the model's reported context_window, which may be
        # larger than the provider's hard input limit (e.g. a gateway may
        # report 1M context_length for a variant that actually enforces
        # 262K). The uncapped budget keeps too many messages and the retry
        # hits the same 400, burning all retry cycles without ever trimming
        # enough to fit.
        if ($provider_max_input && $keep_budget > $provider_max_input) {
            $keep_budget = $provider_max_input;
            log_debug('ErrorHandler', "Capping keep_budget to provider limit: $provider_max_input tokens");
        }

        my $kept_tokens = 0;
        my $start_idx   = $original_count;
        for (my $i = $original_count - 1; $i >= 0; $i--) {
            my $msg_tokens = estimate_tokens($non_system[$i]{content} || '') + 10;
            if ($kept_tokens + $msg_tokens <= $keep_budget) {
                $kept_tokens += $msg_tokens;
                $start_idx = $i;
            } else {
                last;
            }
        }
        my $min_start = $original_count - 10;
        $start_idx = $min_start if $start_idx > $min_start && $min_start >= 0;
        $start_idx = 0 if $start_idx < 0;

        my @dropped_messages;
        @dropped_messages = @non_system[0..($start_idx - 1)] if $start_idx > 0;

        my @must_include = ();
        push @must_include, $last_user_idx
            if $last_user_idx >= 0 && $last_user_idx < $start_idx;

        for (my $i = $start_idx; $i < $original_count; $i++) {
            my $msg = $non_system[$i];
            if ($msg->{role} && $msg->{role} eq 'tool' && $msg->{tool_call_id}) {
                my $tc_id = $msg->{tool_call_id};
                if (exists $tool_call_indices{$tc_id}) {
                    my $tc_idx = $tool_call_indices{$tc_id};
                    push @must_include, $tc_idx if $tc_idx < $start_idx;
                }
            }
        }

        if (@must_include) {
            @must_include = sort { $a <=> $b } @must_include;
            my @preserved = ();
            my %seen      = ();
            for my $idx (@must_include) {
                next if $seen{$idx}++;
                push @preserved, $non_system[$idx];
            }
            # Use $original_count - 1 (NOT -1): Perl's range operator does
            # NOT support countdown ranges, so @non_system[$start_idx..-1]
            # yields an EMPTY list when $start_idx >= 0. This was the root
            # cause of the reactive-trim stumble: all kept non-system
            # messages (including the current user message) were silently
            # dropped, leaving only the compressed thread_summary.
            push @preserved, @non_system[$start_idx..($original_count - 1)];
            @non_system = @preserved;
        } else {
            @non_system = @non_system[$start_idx..($original_count - 1)];
        }

        if (@dropped_messages) {
            my $compressed = CLIO::Core::WorkflowOrchestrator::_compress_dropped_for_recovery(
                \@dropped_messages, $last_user_msg, $session, $messages, $wo->{prompt_builder}, $_ctx_window, $raw_user_input,
                ($wo->{_current_projection} ? $wo->{_current_projection}{active_todos} : undef) || [],
                ($wo->{_current_projection} ? $wo->{_current_projection}{unresolved} : undef)  || [],
                ($wo->{_current_projection} ? $wo->{_current_projection}{relevant_memory} : undef) || [],
            );
            if ($compressed) {
                # Canonical single-artifact invariant: remove old
                # thread_summaries before injecting the new one.
                @non_system = @{ remove_existing_thread_summaries(\@non_system) };
                _inject_summary_before_last_user(\@non_system, $compressed);
                log_debug('ErrorHandler', "Injected compression summary before last user for " . scalar(@dropped_messages) . " dropped messages");
            }
        }
    }
    elsif ($retry_count == 2) {
        # Second retry: keep last 25% + most recent user message
        my $keep_count = int($original_count / 4);
        $keep_count = 5 if $keep_count < 5 && $original_count >= 5;

        my $drop_count = $original_count - $keep_count;
        my @dropped_messages;
        @dropped_messages = @non_system[0..($drop_count - 1)] if $drop_count > 0;

        my @kept;
        @kept = @non_system[-$keep_count..-1] if $keep_count > 0;

        if ($last_user_msg && !grep { $_ == $last_user_msg } @kept) {
            unshift @kept, $last_user_msg;
        }
        @non_system = @kept;

        if (@dropped_messages) {
            my $compressed = CLIO::Core::WorkflowOrchestrator::_compress_dropped_for_recovery(
                \@dropped_messages, $last_user_msg, $session, $messages, $wo->{prompt_builder}, $_ctx_window, $raw_user_input,
                ($wo->{_current_projection} ? $wo->{_current_projection}{active_todos} : undef) || [],
                ($wo->{_current_projection} ? $wo->{_current_projection}{unresolved} : undef)  || [],
                ($wo->{_current_projection} ? $wo->{_current_projection}{relevant_memory} : undef) || [],
            );
            if ($compressed) {
                @non_system = @{ remove_existing_thread_summaries(\@non_system) };
                _inject_summary_before_last_user(\@non_system, $compressed);
                log_debug('ErrorHandler', "Injected compression summary before last user for " . scalar(@dropped_messages) . " dropped messages (retry 2)");
            }
        }
    }
    else {
        # Third retry: minimal context - last user message + last 2 messages
        my @dropped_messages = @non_system;

        my @kept = ();
        push @kept, $last_user_msg if $last_user_msg;

        my @last_two = @non_system[-2..-1];
        for my $msg (@last_two) {
            next if $last_user_msg && defined $msg && $msg == $last_user_msg;
            push @kept, $msg;
        }
        @non_system = @kept;

        if (@dropped_messages > 2) {
            my $compressed = CLIO::Core::WorkflowOrchestrator::_compress_dropped_for_recovery(
                \@dropped_messages, $last_user_msg, $session, $messages, $wo->{prompt_builder}, $_ctx_window, $raw_user_input,
                ($wo->{_current_projection} ? $wo->{_current_projection}{active_todos} : undef) || [],
                ($wo->{_current_projection} ? $wo->{_current_projection}{unresolved} : undef)  || [],
                ($wo->{_current_projection} ? $wo->{_current_projection}{relevant_memory} : undef) || [],
            );
            if ($compressed) {
                @non_system = @{ remove_existing_thread_summaries(\@non_system) };
                _inject_summary_before_last_user(\@non_system, $compressed);
                log_debug('ErrorHandler', "Injected compression summary before last user for " . scalar(@dropped_messages) . " dropped messages (retry 3 - minimal)");
            }
        }
    }

    my $trimmed_count = $original_count - scalar(@non_system);

    # Rebuild messages array in place
    @$messages = ();
    push @$messages, $system_prompt if $system_prompt;
    push @$messages, @non_system;

    dump_diagnostic(
        trigger     => 'trim',
        phase       => 'reactive_after',
        messages    => $messages,
        api_manager => $wo->{api_manager},
        iteration   => $iteration,
        retry_count => $retry_count,
        extra       => {
            original_count      => $original_count,
            trimmed_count       => $trimmed_count,
            kept_count          => scalar(@non_system),
            last_user_preserved => ($last_user_msg ? 'YES' : 'NO'),
        },
    ) if $ENV{CLIO_TRIM_DIAG};

    log_debug('ErrorHandler', "Trimmed $trimmed_count messages due to token limit (kept " . scalar(@non_system) . " messages, last_user=" . ($last_user_msg ? 'YES' : 'NO') . ")");

    # Nothing trimmed means context isn't the problem
    if ($trimmed_count == 0) {
        # Demoted from log_warning -> log_debug. The themed error display
        # below surfaces the user-facing message.
        log_debug('ErrorHandler', "Context trim removed 0 messages - problem is not context size. Escalating to non-retryable.");

        dump_diagnostic(
            trigger      => 'persistent_400',
            phase        => 'trim_zero',
            messages     => $messages,
            api_manager  => $wo->{api_manager},
            iteration    => $iteration,
            retry_count  => $retry_count,
            error        => $error,
            append       => 1,
            extra        => {
                escalations    => $wo->{_bad_request_escalations} || 0,
                original_count => $original_count,
                trimmed_count  => 0,
            },
        );

        return {
            bail     => 1,
            response => {
                success         => 0,
                error           => "API error persists after context trim (0 messages removed, $retry_count retries). Diagnostic dump written to /tmp/clio_diag_persistent_400.log. Try a different model, or wait a few minutes and retry.",
                iterations      => $iteration,
                tool_calls_made => $tool_calls_made,
            },
        };
    }

    # Minimal context and still failing
    if ($retry_count > 2 && scalar(@non_system) <= 3) {
        log_debug('ErrorHandler', "Token limit persists even with minimal context - giving up");
        return {
            bail     => 1,
            response => {
                success         => 0,
                error           => "Token limit exceeded even with minimal conversation history. The request may be too large for this model. Try using a model with a larger context window.",
                tool_calls_made => $tool_calls_made,
            },
        };
    }

    return { retried => 1 };
}

# Build a concise per-provider cooldown summary for system messages.
# Returns a string like " (openrouter: 10s, vercel: 15s)" or "" if no
# rate-limited providers. This gives the user visibility into the cooldown
# state of all providers in the route without cluttering single-provider
# messages.
sub _format_provider_cooldowns {
    my ($rl_map) = @_;
    return '' unless $rl_map && ref($rl_map) eq 'HASH' && keys %$rl_map;

    my $now = time();
    my @parts;
    for my $provider (sort keys %$rl_map) {
        my $expiry = $rl_map->{$provider};
        if (defined $expiry && $expiry > $now) {
            my $remaining = int($expiry - $now) + 1;
            push @parts, "$provider: ${remaining}s";
        }
    }
    return '' unless @parts;
    return ' (' . join(', ', @parts) . ')';
}

1;
