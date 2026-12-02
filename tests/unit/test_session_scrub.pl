#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: /session scrub repairs a transcript that already captured a key.
#
# The egress guard refuses a request built from a transcript containing a
# configured credential. Before this command the only remedies were
# discarding the conversation or disarming the guard. Scrubbing the stored
# copies resolves the condition instead.
#
# The two things that must not go wrong:
#   1. the credential-bearing config containers are left alone - rewriting
#      them would destroy the configuration rather than clean the transcript
#   2. a session with nothing to scrub is reported as such rather than saved
#      or misreported

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use CLIO::UI::Commands::Session;

my $KEY   = 'sk-or-v1-' . ('a' x 64);
my $OTHER = 'nvapi-'   . ('b' x 60);
my $SHORT = '1234';

{
    package FakeConfig;
    sub new {
        my ($class, %keys) = @_;
        return bless { keys => { %keys } }, $class;
    }
    sub credential_values { return %{ $_[0]{keys} } }
    sub get               { return undef }
}

{
    package FakeChat;
    sub new {
        my ($class, %args) = @_;
        return bless {
            config   => $args{config},
            session  => $args{session},
            messages => [],
        }, $class;
    }
    sub _record { push @{ $_[0]{messages} }, [ $_[1], $_[2] ] }
    sub display_error_message   { $_[0]->_record('error',   $_[1]) }
    sub display_info_message    { $_[0]->_record('info',    $_[1]) }
    sub display_success_message { $_[0]->_record('success', $_[1]) }
    sub display_key_value       { $_[0]->_record('kv',      "$_[1]=$_[2]") }
    sub display_system_message  { $_[0]->_record('system',  $_[1]) }
    sub display_command_header  { $_[0]->_record('header',  $_[1]) }
    sub display_section_header  { $_[0]->_record('section', $_[1]) }
    sub display_command_row     { $_[0]->_record('row',     "$_[1] $_[2]") }
    sub writeline               { $_[0]->_record('line',    $_[1] // '') }
}

{
    package FakeSession;
    sub new {
        my ($class, %state) = @_;
        return bless {
            state     => { %state },
            save_calls => 0,
            save_ok    => 1,
        }, $class;
    }
    sub state      { return $_[0]{state} }
    sub session_id { return 'test-session' }
    sub save {
        my ($self) = @_;
        $self->{save_calls}++;
        return $self->{save_ok};
    }
}

sub make_command {
    my (%args) = @_;
    my $session = $args{session};
    my $chat = FakeChat->new(
        config  => $args{config},
        session => $session,
    );
    return CLIO::UI::Commands::Session->new(
        chat    => $chat,
        session => $session,
    );
}

sub messages_of {
    my ($cmd, $kind) = @_;
    return grep { $_->[0] eq $kind } @{ $cmd->{chat}{messages} };
}

# ---------------------------------------------------------------------------
subtest 'scrubs history and yarn, and saves' => sub {
    my $session = FakeSession->new(
        history => [
            { role => 'tool', content => "MINIMAX_API=$KEY" },
            { role => 'user', content => 'continue' },
        ],
        yarn => {
            'thread-1' => [
                { role => 'tool', content => { parts => [ "x $OTHER y" ] } },
            ],
        },
        api_config => {
            api_keys => { openrouter => $KEY },
        },
    );

    my $cmd = make_command(
        session => $session,
        config  => FakeConfig->new(openrouter => $KEY, nvidia => $OTHER),
    );

    $cmd->_scrub_session_credentials();

    my $state = $session->state();
    unlike($state->{history}[0]{content}, qr/\Q$KEY\E/,
        'key removed from the tool result');
    like($state->{history}[0]{content}, qr/\[REDACTED:openrouter\]/,
        'replaced with a labelled token');
    is($state->{history}[1]{content}, 'continue',
        'messages without a credential are untouched');
    unlike($state->{yarn}{'thread-1'}[0]{content}{parts}[0], qr/\Q$OTHER\E/,
        'key removed from a nested yarn scalar');
    is($state->{api_config}{api_keys}{openrouter}, $KEY,
        'the configured credential itself is preserved');
    is($session->{save_calls}, 1, 'the session is saved once');
    is(scalar messages_of($cmd, 'success'), 1, 'a success message is shown');
    is(scalar messages_of($cmd, 'error'), 0, 'no error is shown');
};

subtest 'a clean session is reported, not saved' => sub {
    my $session = FakeSession->new(
        history => [ { role => 'user', content => 'nothing sensitive here' } ],
    );

    my $cmd = make_command(
        session => $session,
        config  => FakeConfig->new(openrouter => $KEY),
    );

    $cmd->_scrub_session_credentials();

    is($session->{save_calls}, 0, 'nothing to do means no write');
    is(scalar messages_of($cmd, 'info'), 1, 'the user is told there was nothing');
    is(scalar messages_of($cmd, 'error'), 0, 'that is not an error');
};

subtest 'no credentials configured reports rather than saving' => sub {
    my $session = FakeSession->new(
        history => [ { role => 'tool', content => 'sk-or-v1-whatever' } ],
    );

    my $cmd = make_command(
        session => $session,
        config  => FakeConfig->new(),
    );

    $cmd->_scrub_session_credentials();

    is($session->{save_calls}, 0, 'nothing configured, nothing written');
    is(scalar messages_of($cmd, 'info'), 1, 'the user is told why');
};

subtest 'a short placeholder does not rewrite ordinary text' => sub {
    my $session = FakeSession->new(
        history => [ { role => 'tool', content => 'listening on 127.0.0.1:1234' } ],
    );

    my $cmd = make_command(
        session => $session,
        config  => FakeConfig->new(flip => $SHORT),
    );

    $cmd->_scrub_session_credentials();

    is($session->state->{history}[0]{content}, 'listening on 127.0.0.1:1234',
        'a four-character value is ignored');
    is($session->{save_calls}, 0, 'and the session is not rewritten');
};

subtest 'a failing save is surfaced' => sub {
    my $session = FakeSession->new(
        history => [ { role => 'tool', content => "k=$KEY" } ],
    );
    $session->{save_ok} = 0;

    my $cmd = make_command(
        session => $session,
        config  => FakeConfig->new(openrouter => $KEY),
    );

    $cmd->_scrub_session_credentials();

    unlike($session->state->{history}[0]{content}, qr/\Q$KEY\E/,
        'the in-memory scrub still happened');
    is(scalar messages_of($cmd, 'error'), 1, 'the failed write is reported');
    like((messages_of($cmd, 'error'))[0][1], qr/could not be saved/,
        'the message says the session was not saved');
};

subtest 'rerunning is a no-op' => sub {
    my $session = FakeSession->new(
        history => [ { role => 'tool', content => "k=$KEY" } ],
    );

    my $cmd = make_command(
        session => $session,
        config  => FakeConfig->new(openrouter => $KEY),
    );

    $cmd->_scrub_session_credentials();
    is($session->{save_calls}, 1, 'first run saves');

    $cmd->_scrub_session_credentials();
    is($session->{save_calls}, 1, 'second run finds nothing and does not save');
};

subtest '/session scrub dispatches to the scrubber' => sub {
    my $session = FakeSession->new(
        history => [ { role => 'tool', content => "k=$KEY" } ],
    );

    my $cmd = make_command(
        session => $session,
        config  => FakeConfig->new(openrouter => $KEY),
    );

    $cmd->handle_session_command('scrub');

    unlike($session->state->{history}[0]{content}, qr/\Q$KEY\E/,
        'the command reached the scrubber');
    is($session->{save_calls}, 1, 'and saved');
};

subtest 'help lists the command' => sub {
    my $session = FakeSession->new();
    my $cmd = make_command(
        session => $session,
        config  => FakeConfig->new(openrouter => $KEY),
    );

    $cmd->handle_session_command('help');

    my @all = map { $_->[1] // '' } @{ $cmd->{chat}{messages} };
    ok(scalar(grep { /\/session scrub/ } @all),
        'the help output mentions /session scrub');
    ok(scalar(grep { /Replace stored credentials/ } @all),
        'the help output describes what it does');
};

done_testing();
