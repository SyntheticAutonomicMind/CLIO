#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: deterministic, local failures must be terminal.
#
# ErrorHandler::handle_api_error only special-cases a whitelist of
# error_types. Everything else falls through to a generic "non-retryable"
# tail that appends a "try a different approach" message and returns
# 'continue'. For an error whose cause is baked into the request (a
# credential in the body, filtered content, exhausted quota) the next
# iteration rebuilds the identical request and fails identically, so the
# loop runs until the session error budget is gone.
#
# This covers:
#   1. credential_egress_blocked returns fatal on the first attempt
#   2. content_filter and quota_exceeded do the same
#   3. the block does not consume the session error budget or mutate messages
#   4. the duplicate-error breaker actually reaches max_consecutive_errors
#      (it previously assigned to lexicals and never wrote back to $wo)
#   5. quota_exceeded skips model routing

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use CLIO::Core::API::ErrorHandler;

# Minimal orchestrator stand-in. Only the fields ErrorHandler reads.
{
    package StubWO;
    sub new {
        my $class = shift;
        return bless {
            api_manager            => undef,
            last_error             => '',
            consecutive_errors     => 0,
            max_consecutive_errors => 3,
            debug                  => 0,
            @_,
        }, $class;
    }
    sub _check_for_user_interrupt { return 0 }
    sub _handle_interrupt         { return }
}

{
    package StubSession;
    sub new        { bless { _error_count => 0 }, shift }
    sub can        { return 0 }
    sub state      { return $_[0] }
    sub save       { return 1 }
}

sub call_handler {
    my (%args) = @_;

    my $wo               = $args{wo} || StubWO->new();
    my $session          = $args{session} || StubSession->new();
    my $retry_count      = $args{retry_count} // 0;
    my $session_errors   = $args{session_errors} // 0;
    my @messages         = $args{messages} ? @{ $args{messages} } : ();

    my $ctx = {
        messages               => \@messages,
        retry_count            => \$retry_count,
        session_error_count    => \$session_errors,
        iteration              => 1,
        tool_calls_made        => [],
        session                => $session,
        on_system_message      => sub {},
        max_retries            => 3,
        max_server_retries     => 0,
        max_session_errors     => 50,
        max_rate_limit_retries => 0,
    };

    my $result = CLIO::Core::API::ErrorHandler::handle_api_error(
        $wo, $args{api_response}, $ctx
    );

    return {
        result         => $result,
        wo             => $wo,
        session        => $session,
        retry_count    => $retry_count,
        session_errors => $session_errors,
        messages       => \@messages,
    };
}

# ---------------------------------------------------------------------------
# 1. Credential egress block is terminal.
# ---------------------------------------------------------------------------
subtest 'credential_egress_blocked is fatal on the first attempt' => sub {
    my $out = call_handler(
        api_response => {
            success           => 0,
            error             => 'Refusing to send chat request: its body contains a configured key (minimax, openai)',
            retryable         => 0,
            error_type        => 'credential_egress_blocked',
            credential_labels => ['minimax', 'openai'],
        },
        messages => [
            { role => 'user', content => 'continue' },
            { role => 'assistant', content => 'working' },
        ],
    );

    isa_ok($out->{result}, 'HASH', 'returns a fatal result, not a retry/continue string');
    ok(!$out->{result}{success}, 'result is a failure');
    like($out->{result}{error}, qr/Refusing to send/,
        'the actionable guard message is preserved');
    is_deeply($out->{result}{credential_labels}, ['minimax', 'openai'],
        'matched labels are carried for the UI');
    is($out->{result}{error_type}, 'credential_egress_blocked',
        'error_type is carried through');

    is($out->{session_errors}, 0,
        'the session error budget is not charged');
    is(scalar @{ $out->{messages} }, 2,
        'no SYSTEM ERROR message is appended to the conversation');
};

subtest 'a repeated credential block stays fatal every time' => sub {
    my $wo = StubWO->new();
    for my $attempt (1 .. 5) {
        my $out = call_handler(
            wo => $wo,
            api_response => {
                success    => 0,
                error      => 'Refusing to send chat request: its body contains a configured key (minimax)',
                retryable  => 0,
                error_type => 'credential_egress_blocked',
            },
        );
        isa_ok($out->{result}, 'HASH', "attempt $attempt is fatal");
    }
    is($wo->{consecutive_errors}, 0,
        'the terminal branch does not touch the consecutive-error counter');
};

# ---------------------------------------------------------------------------
# 2. Sibling deterministic failures are terminal too.
# ---------------------------------------------------------------------------
subtest 'content_filter is fatal rather than a retry loop' => sub {
    my $out = call_handler(
        api_response => {
            success    => 0,
            error      => 'Your request was flagged by the content safety system.',
            retryable  => 0,
            error_type => 'content_filter',
        },
    );

    isa_ok($out->{result}, 'HASH', 'returns fatal');
    is($out->{session_errors}, 0, 'does not charge the session error budget');
};

subtest 'quota_exceeded is fatal rather than a retry loop' => sub {
    my $out = call_handler(
        api_response => {
            success    => 0,
            error      => 'Your plan quota is exhausted.',
            retryable  => 0,
            error_type => 'quota_exceeded',
        },
    );

    isa_ok($out->{result}, 'HASH', 'returns fatal');
    is($out->{session_errors}, 0, 'does not charge the session error budget');
};

subtest 'quota_exceeded skips model routing' => sub {
    no strict 'refs';
    my $skip = \&CLIO::Core::API::ErrorHandler::_routing_should_skip;

    ok($skip->({ error_type => 'quota_exceeded', error => 'x' }),
        'account-level quota is not actionable across models');

    # content_filter stays routable: provider policies differ, so another
    # model may accept content this one refuses.
    ok(!$skip->({ error_type => 'content_filter', error => 'x' }),
        'content_filter still routes (policies differ per provider)');
};

# ---------------------------------------------------------------------------
# 3. The duplicate-error breaker.
#
# The old code did `$last_error = $error` and `$consecutive_errors = 1`
# against lexicals and never wrote them back, so every call reloaded 0 and
# '' from $wo and the limit could never fire.
# ---------------------------------------------------------------------------
subtest 'identical errors stop at max_consecutive_errors' => sub {
    my $wo = StubWO->new(max_consecutive_errors => 3);

    my %api_response = (
        success    => 0,
        error      => 'a deterministic local failure',
        retryable  => 0,
        error_type => 'unclassified_local_failure',
    );

    my $first = call_handler(wo => $wo, api_response => \%api_response);
    is($first->{result}, 'continue', 'first attempt continues');
    is($wo->{consecutive_errors}, 1, 'counter persisted after first attempt');
    is($wo->{last_error}, $api_response{error}, 'last_error persisted after first attempt');

    my $second = call_handler(wo => $wo, api_response => \%api_response);
    is($second->{result}, 'continue', 'second attempt continues');
    is($wo->{consecutive_errors}, 2, 'counter persisted after second attempt');

    my $third = call_handler(wo => $wo, api_response => \%api_response);
    isa_ok($third->{result}, 'HASH', 'third identical attempt breaks the loop');
    like($third->{result}{error}, qr/deterministic local failure/,
        'the original error is surfaced');
    is($wo->{consecutive_errors}, 0, 'counter is reset after breaking the loop');
};

subtest 'a different error resets the counter' => sub {
    my $wo = StubWO->new(max_consecutive_errors => 3);

    call_handler(wo => $wo, api_response => {
        success => 0, error => 'first failure', retryable => 0,
        error_type => 'unclassified_local_failure',
    });
    is($wo->{consecutive_errors}, 1, 'first failure counted');

    my $out = call_handler(wo => $wo, api_response => {
        success => 0, error => 'second failure', retryable => 0,
        error_type => 'unclassified_local_failure',
    });

    is($out->{result}, 'continue', 'different error continues');
    is($wo->{consecutive_errors}, 1, 'counter restarts at one for a new error');
};

# ---------------------------------------------------------------------------
# 4. Native provider credential errors use the type the auth branch expects.
# ---------------------------------------------------------------------------
subtest 'native credential errors use auth_failed, not authentication' => sub {
    open my $fh, '<', "$FindBin::Bin/../../lib/CLIO/Core/APIManager.pm"
        or die "cannot read APIManager: $!";
    my $src = do { local $/; <$fh> };
    close $fh;

    unlike($src, qr/error_type\s*=>\s*'authentication'/,
        "APIManager no longer emits the unmatched 'authentication' type");

    my $out = call_handler(
        api_response => {
            success    => 0,
            error      => 'No Anthropic API key configured',
            retryable  => 0,
            error_type => 'auth_failed',
        },
    );

    isa_ok($out->{result}, 'HASH', 'auth_failed is fatal immediately');
};

done_testing();
