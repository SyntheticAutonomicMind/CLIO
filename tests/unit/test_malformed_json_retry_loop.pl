#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: a malformed tool-call JSON error must terminate.
#
# The 400 "invalid JSON in tool call" path used to loop until ESC:
#
#   - It popped the last message only when that message was the assistant
#     turn. By the time the provider rejects the request, the tail is the
#     tool_result for the rejected call, so the malformed assistant turn was
#     never removed and was resent verbatim - same request, same 400.
#   - It reset the retry counter to 0 on the second failure, so attempts
#     alternated 1, 2, 1, 2 and the UI printed "attempt 1/3" indefinitely.
#   - It dropped the provider's error text, so the message named no tool and
#     explained nothing.
#
# This covers the removal helper, the counter, and the terminal error.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use CLIO::Core::API::ErrorHandler;

# The retry path sleeps (1s floor) between attempts. Not under test here.
{
    no warnings 'redefine';
    *CLIO::Core::API::ErrorHandler::_interruptible_sleep = sub { };
}

{
    package StubWO;
    sub new {
        my $class = shift;
        return bless {
            api_manager            => undef,
            last_error             => '',
            consecutive_errors     => 0,
            max_consecutive_errors => 100,
            debug                  => 0,
            tool_registry          => StubRegistry->new(),
            @_,
        }, $class;
    }
    sub _check_for_user_interrupt { return 0 }
    sub _handle_interrupt         { return }
}

{
    package StubRegistry;
    sub new { bless {}, shift }
    # The narrow schema the model was shown for the callable.
    sub get_definition {
        my ($self, $name) = @_;
        return undef unless defined $name && $name eq 'file_operations';
        return {
            name        => $name,
            parameters  => {
                type       => 'object',
                properties => { path => { type => 'string' } },
                required   => ['path'],
            },
        };
    }
}

{
    package StubSession;
    sub new   { bless { _error_count => 0 }, shift }
    sub can   { return 0 }
    sub state { return $_[0] }
    sub save  { return 1 }
}

sub call_handler {
    my (%args) = @_;

    my $wo             = $args{wo} || StubWO->new();
    my $session        = $args{session} || StubSession->new();
    my $retry_count    = $args{retry_count} // 0;
    my $session_errors = $args{session_errors} // 0;
    my @messages       = $args{messages} ? @{ $args{messages} } : ();
    my @shown;

    my $ctx = {
        messages               => \@messages,
        retry_count            => \$retry_count,
        session_error_count    => \$session_errors,
        iteration              => 1,
        tool_calls_made        => [],
        session                => $session,
        on_system_message      => sub { push @shown, $_[0] },
        max_retries            => $args{max_retries} // 3,
        max_server_retries     => 0,
        max_session_errors     => 50,
        max_rate_limit_retries => 0,
    };

    my $result = CLIO::Core::API::ErrorHandler::handle_api_error(
        $wo, $args{api_response}, $ctx
    );

    return {
        result      => $result,
        retry_count => $retry_count,
        messages    => \@messages,
        shown       => \@shown,
    };
}

sub malformed_response {
    return {
        success     => 0,
        error       => 'Invalid JSON format in tool call arguments for file_operations',
        retryable   => 1,
        error_type  => 'malformed_tool_json',
        retry_after => 0,
        failed_tool => 'file_operations',
    };
}

# The history shape the provider rejects: assistant turn with bad arguments,
# then the tool_result for that call, then guidance from an earlier cycle.
sub malformed_messages {
    return (
        { role => 'system', content => 'system prompt' },
        { role => 'user',   content => 'read the file' },
        {
            role       => 'assistant',
            content    => '',
            tool_calls => [{
                id       => 'call_1',
                type     => 'function',
                function => { name => 'file_operations', arguments => '{"operation":' },
            }],
        },
        { role => 'tool', tool_call_id => 'call_1', content => 'invalid JSON arguments' },
        { role => 'system', content => 'guidance from an earlier cycle' },
    );
}

subtest 'removal helper drops the assistant turn and everything after it' => sub {
    my @messages = malformed_messages();

    my $removed = CLIO::Core::API::ErrorHandler::_drop_malformed_tool_turn(\@messages);

    is($removed, 3, 'assistant turn, tool_result and stale guidance removed');
    is(scalar @messages, 2, 'system prompt and user request survive');
    is($messages[0]{role}, 'system', 'system prompt kept');
    is($messages[1]{role}, 'user',   'user request kept');
    ok(!grep({ ($_->{role} // '') eq 'assistant' } @messages),
        'no assistant turn left to resend');
    ok(!grep({ ($_->{role} // '') eq 'tool' } @messages),
        'no orphaned tool_result left');
};

subtest 'removal helper never touches the system prompt' => sub {
    my @only_system = ({ role => 'system', content => 'prompt' });
    is(CLIO::Core::API::ErrorHandler::_drop_malformed_tool_turn(\@only_system), 0,
        'nothing to remove');
    is(scalar @only_system, 1, 'system prompt intact');

    my @system_and_assistant = (
        { role => 'system', content => 'prompt' },
        { role => 'assistant', content => 'text only' },
    );
    is(CLIO::Core::API::ErrorHandler::_drop_malformed_tool_turn(\@system_and_assistant), 1,
        'assistant turn removed');
    is(scalar @system_and_assistant, 1, 'only the system prompt remains');
};

subtest 'first attempt removes the bad turn and names what happened' => sub {
    my @messages = malformed_messages();

    my $out = call_handler(
        messages     => \@messages,
        retry_count  => 0,
        api_response => malformed_response(),
    );

    is($out->{result}, 'retry', 'retries');
    is($out->{retry_count}, 1, 'counter advanced to 1');
    ok(!grep({ ($_->{role} // '') eq 'assistant' } @{ $out->{messages} }),
        'malformed assistant turn is gone from the history');

    my $message = $out->{shown}[-1] // '';
    like($message, qr/file_operations/, 'message names the tool');
    like($message, qr/Invalid JSON format in tool call arguments/,
        'message quotes the provider error instead of inventing one');
    like($message, qr/attempt 1\/3/, 'message reports the attempt budget');
};

subtest 'second attempt advances the counter instead of resetting it' => sub {
    my @messages = malformed_messages();

    my $out = call_handler(
        messages     => \@messages,
        retry_count  => 1,
        api_response => malformed_response(),
    );

    is($out->{result}, 'retry', 'retries');
    is($out->{retry_count}, 2,
        'counter is 2 - resetting it to 0 is what made the loop infinite');
    ok(!grep({ ($_->{role} // '') eq 'assistant' } @{ $out->{messages} }),
        'bad turn removed on the second attempt too');
};

subtest 'budget exhausted returns a terminal error, not another retry' => sub {
    my @messages = malformed_messages();

    my $out = call_handler(
        messages     => \@messages,
        retry_count  => 2,
        api_response => malformed_response(),
    );

    is(ref($out->{result}), 'HASH', 'returns a result hash, ending the loop');
    ok(!$out->{result}{success}, 'failure reported');
    like($out->{result}{error}, qr/file_operations/, 'error names the tool');
    like($out->{result}{error}, qr/Invalid JSON format in tool call arguments/,
        'error carries the provider text');
    like($out->{result}{error}, qr/did not correct it/, 'error states what was tried');
};

subtest 'an infinite generic budget still caps malformed JSON at three' => sub {
    my @messages = malformed_messages();

    my $out = call_handler(
        messages     => \@messages,
        retry_count  => 2,
        max_retries  => 0,           # retry_max_attempts: 0 means infinite
        api_response => malformed_response(),
    );

    is(ref($out->{result}), 'HASH',
        'infinite generic retries do not make a deterministic JSON error retry forever');
    ok(!$out->{result}{success}, 'failure reported');
};

subtest 'guidance is not duplicated across attempts' => sub {
    # Thread the same history through both attempts, the way the
    # orchestrator does - each attempt mutates the array it was handed.
    my $first = call_handler(
        messages     => [ malformed_messages() ],
        retry_count  => 0,
        api_response => malformed_response(),
    );
    my @history = @{ $first->{messages} };

    my $after_first = grep({ ($_->{role} // '') eq 'system'
                             && ($_->{content} // '') =~ /invalid JSON parameters/ }
                           @history);
    is($after_first, 1, 'one guidance message after the first attempt');

    # Between attempts the model answers again, with the same malformed call.
    # That is the turn the second failure is about.
    push @history, {
        role       => 'assistant',
        content    => '',
        tool_calls => [{
            id       => 'call_2',
            type     => 'function',
            function => { name => 'file_operations', arguments => '{"operation":' },
        }],
    };
    push @history, { role => 'tool', tool_call_id => 'call_2', content => 'invalid JSON arguments' };

    my $second = call_handler(
        messages     => \@history,
        retry_count  => $first->{retry_count},
        api_response => malformed_response(),
    );
    @history = @{ $second->{messages} };

    my $after_second = grep({ ($_->{role} // '') eq 'system'
                              && ($_->{content} // '') =~ /invalid JSON parameters|TOOL CALL FAILED/ }
                            @history);
    is($after_second, 1,
        'the first guidance was removed with the turn, only the new note remains');
    like(($history[-1]{content} // ''), qr/TOOL CALL FAILED/,
        'second attempt carries the different-approach note');
    is($second->{retry_count}, 2, 'counter advanced across attempts');
};

done_testing();
