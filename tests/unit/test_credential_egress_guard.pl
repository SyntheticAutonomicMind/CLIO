#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: the egress guard refuses to send a request body containing a
# configured credential.
#
# A credential belongs in a header. If one turns up in a body it got there
# by accident - pasted from a config dump, echoed back by a tool result that
# is now conversation history, interpolated into a message. The guard is
# detection only: by the time the body is serialized, rewriting it would
# transmit something other than what the caller assembled.
#
# Exercises APIManager::_credential_egress_guard directly rather than over
# the network. The method's whole contract is body in, decision out.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use CLIO::Core::APIManager;
use CLIO::Util::JSON qw(decode_json);

# Config stub. The constructor requires a valid api_base; the guard itself
# only reads block_credential_egress plus credential_values().
package StubConfig;
sub new {
    my ($class, %a) = @_;
    return bless {
        keys  => $a{keys}  // {},
        block => $a{block},
    }, $class;
}
sub credential_values { return %{ $_[0]{keys} } }
sub get {
    my ($self, $key) = @_;
    return 'https://api.example.invalid/v1' if $key eq 'api_base';
    return 'test-model'                     if $key eq 'model';
    return $self->{block}                   if $key eq 'block_credential_egress';
    return undef;
}

package main;

my $KEY      = 'sk-or-v1-' . ('a' x 64);
my $OTHER    = 'nvapi-'   . ('b' x 60);
my $PLACEHLD = '1234';

sub manager {
    my (%a) = @_;
    return CLIO::Core::APIManager->new(
        config  => StubConfig->new(%a),
        api_key => undef,
        # Constructor validates this; the guard never reads it.
        api_base => 'https://api.example.invalid/v1',
    );
}

# ---------------------------------------------------------------------------
subtest 'blocks a body containing a configured key' => sub {
    my $m = manager(keys => { openrouter => $KEY });
    my $body = qq({"model":"m","messages":[{"content":"key is $KEY"}]});

    my $err = $m->_credential_egress_guard($body, 'chat request');
    ok($err, 'guard returns an error');
    like($err, qr/openrouter/, 'names which credential matched');
    like($err, qr/Nothing was sent/, 'states plainly that nothing went out');
    like($err, qr/block_credential_egress/, 'points at the opt-out');
};

subtest 'clean body passes' => sub {
    my $m = manager(keys => { openrouter => $KEY, nvidia => $OTHER });
    my $body = qq({"model":"gpt-4","messages":[{"content":"hello there"}]});

    ok(!$m->_credential_egress_guard($body, 'chat request'),
        'no error for a body with no credentials');
};

subtest 'the key in the header is not itself a reason to block' => sub {
    # The guard only ever sees the serialized body. Authentication lives in
    # headers, which are not passed here, so normal authenticated requests
    # must pass.
    my $m = manager(keys => { openrouter => $KEY });
    my $body = qq({"model":"openrouter/minimax/minimax-m3","messages":[]});
    ok(!$m->_credential_egress_guard($body, 'chat request'),
        'routine request body is not blocked');
};

# ---------------------------------------------------------------------------
# Opt-out behavior.
# ---------------------------------------------------------------------------
subtest 'block_credential_egress = 0 logs and allows' => sub {
    my $m = manager(keys => { openrouter => $KEY }, block => 0);
    my $body = qq({"content":"$KEY"});
    ok(!$m->_credential_egress_guard($body, 'chat request'),
        'opt-out lets the request through');
};

subtest 'block_credential_egress = 1 blocks' => sub {
    my $m = manager(keys => { openrouter => $KEY }, block => 1);
    ok($m->_credential_egress_guard(qq({"c":"$KEY"}), 'chat request'),
        'explicit opt-in blocks');
};

subtest 'unset defaults to blocking' => sub {
    my $m = manager(keys => { openrouter => $KEY }, block => undef);
    ok($m->_credential_egress_guard(qq({"c":"$KEY"}), 'chat request'),
        'a config with no value set still blocks');
};

# ---------------------------------------------------------------------------
# Degraded inputs must not take the request path down.
# ---------------------------------------------------------------------------
subtest 'no config passes through' => sub {
    # The constructor requires a Config object, so drop it afterwards to
    # reach the guard's own defensive branch.
    my $m = manager(keys => { openrouter => $KEY });
    $m->{config} = undef;
    ok(!$m->_credential_egress_guard(qq({"c":"$KEY"}), 'chat request'),
        'missing config does not block');
};

subtest 'no configured credentials passes through' => sub {
    my $m = manager(keys => {});
    ok(!$m->_credential_egress_guard(qq({"c":"anything"}), 'chat request'),
        'nothing configured means nothing to find');
};

subtest 'empty and undef bodies pass' => sub {
    my $m = manager(keys => { openrouter => $KEY });
    ok(!$m->_credential_egress_guard(undef, 'chat request'), 'undef body passes');
    ok(!$m->_credential_egress_guard('', 'chat request'), 'empty body passes');
};

subtest 'a credential_values that dies does not block' => sub {
    # Config is a seam other code may not implement; the guard must fail
    # open on its own error rather than break every request.
    package DyingConfig;
    sub new { return bless {}, $_[0] }
    sub credential_values { die "config unreadable\n" }
    sub get {
        my ($self, $key) = @_;
        return 'https://api.example.invalid/v1' if $key eq 'api_base';
        return 'test-model'                     if $key eq 'model';
        return 1;
    }
    package main;

    my $m = CLIO::Core::APIManager->new(
        config => DyingConfig->new, api_key => undef,
        api_base => 'https://api.example.invalid/v1',
    );
    ok(!$m->_credential_egress_guard(qq({"c":"$KEY"}), 'chat request'),
        'a failing config lookup does not block the request');
};

# ---------------------------------------------------------------------------
# Short placeholder values must not trigger on ordinary traffic.
# ---------------------------------------------------------------------------
subtest 'short placeholder value does not block a normal request' => sub {
    my $m = manager(keys => { flip => $PLACEHLD });
    my $body = qq({"model":"m","port":1234,"messages":[{"content":"see 1234"}]});
    ok(!$m->_credential_egress_guard($body, 'chat request'),
        'a four-character local placeholder does not block normal payloads');
};

# ---------------------------------------------------------------------------
# Multiple credentials.
# ---------------------------------------------------------------------------
subtest 'reports every matching label' => sub {
    my $m = manager(keys => { openrouter => $KEY, nvidia => $OTHER });
    my $err = $m->_credential_egress_guard(
        qq({"a":"$KEY","b":"$OTHER"}), 'chat request');
    ok($err, 'blocked');
    like($err, qr/openrouter/, 'first label named');
    like($err, qr/nvidia/, 'second label named');
};

# ---------------------------------------------------------------------------
# The error must be classified so it is not retried or re-routed.
#
# A blocked request carries the credential in the conversation, not in the
# endpoint, so resending it - to the same model or to the next candidate in a
# route - reproduces the block exactly. Without error_type set, the routing
# layer treats an unrecognized error as actionable and burns the whole
# route_max_attempts budget before surfacing anything.
# ---------------------------------------------------------------------------
subtest 'block error is non-retryable and skips model routing' => sub {
    require CLIO::Core::API::ErrorHandler;
    no strict 'refs';
    my $skip = \&CLIO::Core::API::ErrorHandler::_routing_should_skip;

    ok($skip->({ error_type => 'credential_egress_blocked', error => 'x' }),
        'routing is skipped for a credential block');

    # Contrast: a rate limit IS actionable across models, so it must not skip.
    ok(!$skip->({ error_type => 'rate_limit', error => 'x' }),
        'rate limits still route - the skip list was not widened by accident');
};

subtest 'every guard call site sets retryable and error_type' => sub {
    my $m = manager(keys => { openrouter => $KEY });

    # Read the call sites rather than only the helper: the shape that reaches
    # the error handler is built at each site, not inside the guard.
    open my $fh, '<', "$FindBin::Bin/../../lib/CLIO/Core/APIManager.pm"
        or die "cannot read APIManager: $!";
    my $src = do { local $/; <$fh> };
    close $fh;

    my @sites = $src =~ /_credential_egress_review\(/g;
    cmp_ok(scalar(@sites), '>=', 3,
        'guard is called from the chat, native and native-retry paths');

    # Each of the three returns must carry both fields.
    my $with_retryable = () = $src =~ /error_type\s*=>\s*'credential_egress_blocked'/g;
    is($with_retryable, 3,
        'all three call sites label the error for the routing layer');

    my $with_nonretry = () = $src =~ /retryable\s*=>\s*0/g;
    cmp_ok($with_nonretry, '>=', 3,
        'the block is marked non-retryable at each site');
};

# ---------------------------------------------------------------------------
# Consent path. The guard reports; the decider decides.
# ---------------------------------------------------------------------------
subtest 'no decider denies (safe default for headless callers)' => sub {
    my $m = manager(keys => { openrouter => $KEY });
    my $review = $m->_credential_egress_review(qq({"c":"$KEY"}), 'chat request');

    is($review->{action}, 'deny', 'denies without a decider');
    like($review->{error}, qr/openrouter/, 'error names the credential');
    is_deeply($review->{labels}, ['openrouter'], 'labels are returned');
};

subtest 'once scrubs the matched value and sends the rewritten body' => sub {
    my $m = manager(keys => { openrouter => $KEY, nvidia => $OTHER });

    my @asked;
    $m->set_credential_egress_decider(sub {
        my ($labels, $what) = @_;
        push @asked, [@$labels];
        return 'once';
    });

    my $body = qq({"model":"m","messages":[{"content":"key is $KEY and $OTHER"}]});
    my $review = $m->_credential_egress_review($body, 'chat request');

    is($review->{action}, 'scrub', 'returns a scrub action');
    is_deeply($asked[0], [qw(nvidia openrouter)], 'decider was asked with both labels');
    unlike($review->{body}, qr/\Q$KEY\E/, 'the key is gone from the scrubbed body');
    unlike($review->{body}, qr/\Q$OTHER\E/, 'the second key is gone too');
    like($review->{body}, qr/\[REDACTED:openrouter\]/, 'replacement token names the label');

    # The scrubbed body must still be valid JSON.
    my $decoded = eval { decode_json($review->{body}) };
    ok($decoded, 'scrubbed body is still valid JSON') or diag($@);
};

subtest 'deny keeps the original error and does not rewrite' => sub {
    my $m = manager(keys => { openrouter => $KEY });
    $m->set_credential_egress_decider(sub { return 'deny' });

    my $review = $m->_credential_egress_review(qq({"c":"$KEY"}), 'chat request');
    is($review->{action}, 'deny', 'denies');
    ok(!exists $review->{body}, 'no body is offered on deny');
    like($review->{error}, qr/Refusing to send/, 'reason is the refusal');
};

subtest 'a decider that dies fails closed' => sub {
    my $m = manager(keys => { openrouter => $KEY });
    $m->set_credential_egress_decider(sub { die "prompt failed\n" });

    my $review = $m->_credential_egress_review(qq({"c":"$KEY"}), 'chat request');
    is($review->{action}, 'deny', 'a broken prompt denies rather than sends');
};

subtest 'all remembers the scrub grant for the conversation' => sub {
    my $m = manager(keys => { openrouter => $KEY });

    my $asked = 0;
    $m->set_credential_egress_decider(sub { $asked++; return 'all' });

    my $first = $m->_credential_egress_review(qq({"c":"$KEY"}), 'chat request');
    is($first->{action}, 'scrub', 'first request is scrubbed');
    is($asked, 1, 'the user was asked once');

    my $second = $m->_credential_egress_review(qq({"c":"$KEY"}), 'chat request');
    is($second->{action}, 'scrub', 'second request is scrubbed');
    is($asked, 1, 'the conversation grant means no second prompt');
    unlike($second->{body}, qr/\Q$KEY\E/, 'the key is still removed');
};

subtest 'once does not remember the grant' => sub {
    my $m = manager(keys => { openrouter => $KEY });

    my $asked = 0;
    $m->set_credential_egress_decider(sub { $asked++; return 'once' });

    $m->_credential_egress_review(qq({"c":"$KEY"}), 'chat request');
    $m->_credential_egress_review(qq({"c":"$KEY"}), 'chat request');

    is($asked, 2, 'once is honored per request, not remembered');
};

subtest 'block_credential_egress=0 bypasses the prompt entirely' => sub {
    my $m = manager(keys => { openrouter => $KEY }, block => 0);

    my $asked = 0;
    $m->set_credential_egress_decider(sub { $asked++; return 'once' });

    my $review = $m->_credential_egress_review(qq({"c":"$KEY"}), 'chat request');
    is($review->{action}, 'send', 'opt-out sends the body unchanged');
    is($asked, 0, 'the user is not prompted when the guard is off');
};

done_testing();
