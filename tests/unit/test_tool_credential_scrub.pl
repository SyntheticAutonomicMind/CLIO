#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: ToolExecutor substitutes configured credential values in tool output.
#
# Covers the gap left by pattern-based redaction. Verified on this tree, the
# generic sk- pattern in SecretRedactor excludes '-' from its character class
# so it terminates at the first hyphen: sk-or-v1-, sk-cp-, sk-api-, sk-orca-,
# vck_ and nvapi- all survive every level including strict. Substituting the
# exact configured value does not depend on knowing the format.
#
# The second thing under test is that a real opt-out still exists. Scrubbing
# is driven by two independent signals - the redaction level's own table, and
# block_credential_egress - and either one is enough. The pairing that
# bypasses both is api_permissive/off/pii with the egress guard explicitly
# disabled, which is the combination an operator chooses when the agent must
# work with keys and nothing is going to refuse the request.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use CLIO::Core::ToolExecutor;

# Config stub: credential_values() and get() are all the scrub reads.
package StubConfig;
sub new {
    my ($class, %a) = @_;
    return bless {
        keys  => $a{keys} // {},
        level => $a{level},
        # undef means "not set", which is distinct from an explicit 0.
        # The guard treats unset as armed, so the stub must preserve that.
        block => exists $a{block} ? $a{block} : undef,
    }, $class;
}
sub credential_values { return %{ $_[0]{keys} } }
sub get {
    my ($self, $key) = @_;
    return $self->{level}      if $key eq 'redact_level';
    return $self->{block}      if $key eq 'block_credential_egress';
    return undef;
}

package main;

my $OPENROUTER = 'sk-or-v1-' . ('a' x 64);
my $NVIDIA     = 'nvapi-'   . ('b' x 60);
my $MINIMAX    = 'sk-cp-'   . ('c' x 40);
my $PLACEHLD   = '1234';

# All three shapes at once, so a single executor covers every label.
my %ALL_KEYS = (openrouter => $OPENROUTER, nvidia => $NVIDIA, minimax => $MINIMAX);

sub executor_with {
    my (%keys) = @_;
    # Guard explicitly off unless a test asks otherwise, so the level tests
    # below are exercising the level and nothing else.
    my $has_block = exists $keys{block};
    my $block     = delete $keys{block};
    return CLIO::Core::ToolExecutor->new(
        config => StubConfig->new(
            keys  => { %keys },
            block => ($has_block ? $block : 0),
        ),
    );
}

# Guard left unset, which is how a default install looks.
sub executor_default_guard {
    my (%keys) = @_;
    return CLIO::Core::ToolExecutor->new(
        config => StubConfig->new(keys => { %keys }),
    );
}

# ---------------------------------------------------------------------------
subtest 'a key no pattern matches is still scrubbed' => sub {
    my $ex = executor_with(%ALL_KEYS);

    # Every one of these shapes was verified to survive redact() at strict.
    for my $label (sort keys %ALL_KEYS) {
        my $value = $ALL_KEYS{$label};
        my $out = $ex->_scrub_configured_credentials(
            qq({"key":"$value"}), 'standard');
        unlike($out, qr/\Q$value\E/, "$label value scrubbed");
        like($out, qr/\[REDACTED:$label\]/, "$label replaced with its label");
    }
};

subtest 'multiple credentials in one output' => sub {
    my $ex = executor_with(%ALL_KEYS);
    my $out = $ex->_scrub_configured_credentials(
        "primary=$OPENROUTER fallback=$NVIDIA", 'standard');
    unlike($out, qr/\Q$OPENROUTER\E/, 'first gone');
    unlike($out, qr/\Q$NVIDIA\E/, 'second gone');
    like($out, qr/REDACTED:openrouter.*REDACTED:nvidia/, 'both labelled');
};

# ---------------------------------------------------------------------------
# With the egress guard off, the level is the only authority. These are the
# regression guards for anyone tempted to hardcode level => 'strict'.
# ---------------------------------------------------------------------------
subtest 'api_permissive passes keys through when the guard is off' => sub {
    my $ex = executor_with(openrouter => $OPENROUTER);
    my $out = $ex->_scrub_configured_credentials(
        qq({"key":"$OPENROUTER"}), 'api_permissive');
    like($out, qr/\Q$OPENROUTER\E/,
        'api_permissive keeps the value - that is its documented purpose');
};

subtest 'pii level passes keys through when the guard is off' => sub {
    my $ex = executor_with(openrouter => $OPENROUTER);
    my $out = $ex->_scrub_configured_credentials(
        qq({"key":"$OPENROUTER"}), 'pii');
    like($out, qr/\Q$OPENROUTER\E/, 'pii never claimed to cover keys');
};

subtest 'off level passes keys through when the guard is off' => sub {
    my $ex = executor_with(openrouter => $OPENROUTER);
    my $out = $ex->_scrub_configured_credentials(
        qq({"key":"$OPENROUTER"}), 'off');
    like($out, qr/\Q$OPENROUTER\E/,
        'off plus an off guard is a complete opt-out');
};

# ---------------------------------------------------------------------------
# With the guard armed, a level that would retain the value is overridden.
# Retaining it cannot succeed: the egress guard refuses the request that
# would carry it. This is the case that produced an unbreakable retry loop.
# ---------------------------------------------------------------------------
subtest 'an armed guard beats a level that would retain the key' => sub {
    for my $level (qw(off api_permissive pii)) {
        my $ex = executor_with(openrouter => $OPENROUTER, block => 1);
        my $out = $ex->_scrub_configured_credentials(
            qq({"key":"$OPENROUTER"}), $level);
        unlike($out, qr/\Q$OPENROUTER\E/,
            "$level is overridden while the guard is armed");
        like($out, qr/\[REDACTED:openrouter\]/,
            "$level output is labelled rather than dropped");
    }
};

subtest 'an unset guard behaves as armed' => sub {
    my $ex = executor_default_guard(openrouter => $OPENROUTER);
    my $out = $ex->_scrub_configured_credentials(
        qq({"key":"$OPENROUTER"}), 'off');
    unlike($out, qr/\Q$OPENROUTER\E/,
        'a default install scrubs even with redact_level=off');
};

subtest 'guard off keeps short values and long values alike' => sub {
    my $ex = executor_with(openrouter => $OPENROUTER, block => 0);
    my $text = "k=$OPENROUTER";
    is($ex->_scrub_configured_credentials($text, 'off'), $text,
        'explicit guard 0 plus level off returns the input untouched');
};

subtest 'strict and standard both scrub' => sub {
    for my $level (qw(strict standard)) {
        my $ex = executor_with(openrouter => $OPENROUTER);
        my $out = $ex->_scrub_configured_credentials("k=$OPENROUTER", $level);
        unlike($out, qr/\Q$OPENROUTER\E/, "$level scrubs");
    }
};

# ---------------------------------------------------------------------------
# Short values must not eat ordinary output.
# ---------------------------------------------------------------------------
subtest 'a short placeholder does not corrupt output' => sub {
    my $ex = executor_with(flip => $PLACEHLD, llama_cpp => 'none');
    my $text = "listening on 127.0.0.1:1234, read 5678 bytes";
    is($ex->_scrub_configured_credentials($text, 'standard'), $text,
        'ports and counts survive a four-character configured value');
};

# ---------------------------------------------------------------------------
# No-op paths must return the input untouched.
# ---------------------------------------------------------------------------
subtest 'nothing configured returns output unchanged' => sub {
    my $ex = executor_with();
    is($ex->_scrub_configured_credentials("plain output", 'standard'),
        'plain output', 'no credentials, no change');
};

subtest 'no config object returns output unchanged' => sub {
    my $ex = CLIO::Core::ToolExecutor->new(config => undef);
    is($ex->_scrub_configured_credentials("plain output", 'standard'),
        'plain output', 'missing config is not fatal');
};

subtest 'undef and empty output pass through' => sub {
    my $ex = executor_with(openrouter => $OPENROUTER);
    is($ex->_scrub_configured_credentials(undef, 'standard'), undef,
        'undef stays undef');
    is($ex->_scrub_configured_credentials('', 'standard'), '',
        'empty stays empty');
};

subtest 'output with no credentials is untouched' => sub {
    my $ex = executor_with(%ALL_KEYS);
    my $text = "total 8\ndrwxr-xr-x  2 alice staff   64 Nov 28 11:00 .\n";
    is($ex->_scrub_configured_credentials($text, 'standard'), $text,
        'ordinary tool output is byte-identical');
};

subtest 'a config whose credential_values dies is survivable' => sub {
    package DyingConfig;
    sub new { return bless {}, $_[0] }
    sub credential_values { die "unreadable\n" }
    sub get { return undef }
    package main;

    my $ex = CLIO::Core::ToolExecutor->new(config => DyingConfig->new);
    is($ex->_scrub_configured_credentials("output", 'standard'), 'output',
        'a failing config lookup leaves output alone rather than crashing');
};

done_testing();
