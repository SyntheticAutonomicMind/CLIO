#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: literal substitution of configured credential values.
#
# The pattern-based redactor can only catch key formats someone has already
# described. Verified on this tree: the generic sk- pattern excludes '-' from
# its character class, so it stops at the first hyphen and sk-or-v1-, sk-cp-,
# sk-api-, sk-orca-, vck_ and nvapi- all pass straight through at every level
# including strict. A configured value is known exactly, so matching it
# exactly cannot miss regardless of format.
#
# The hard part is not catching keys, it is not eating ordinary text. Local
# providers routinely hold values like "1234", which is also a plausible port
# number, so short values are skipped unless the caller opts in.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use CLIO::Security::SecretRedactor qw(
    redact_known_secrets find_known_secrets MIN_SECRET_LENGTH
);

my $KEY_A = 'sk-or-v1-' . ('a' x 64);        # OpenRouter shape
my $KEY_B = 'nvapi-'  . ('b' x 60);          # NVIDIA shape
my $SHORT = '1234';                          # local placeholder

# ---------------------------------------------------------------------------
subtest 'substitutes exact occurrences' => sub {
    my ($out, $hits) = redact_known_secrets(
        qq({"key":"$KEY_A"}),
        secrets => { openrouter => $KEY_A },
    );
    is($hits, 1, 'one substitution counted');
    unlike($out, qr/\Q$KEY_A\E/, 'the value is gone');
    like($out, qr/\[REDACTED:openrouter\]/, 'replaced with a labelled token');
};

subtest 'every label gets its own token' => sub {
    my ($out, $hits) = redact_known_secrets(
        "a=$KEY_A b=$KEY_B",
        secrets => { openrouter => $KEY_A, nvidia => $KEY_B },
    );
    is($hits, 2, 'two substitutions');
    like($out, qr/\[REDACTED:openrouter\]/, 'first labelled');
    like($out, qr/\[REDACTED:nvidia\]/, 'second labelled');
};

subtest 'counts every occurrence' => sub {
    my ($out, $hits) = redact_known_secrets(
        "$KEY_A and $KEY_A and $KEY_A",
        secrets => { o => $KEY_A },
    );
    is($hits, 3, 'all three counted');
    unlike($out, qr/\Q$KEY_A\E/, 'none survive');
};

# ---------------------------------------------------------------------------
# The false-positive guard. This is the reason the function has a floor.
# ---------------------------------------------------------------------------
subtest 'values shorter than the floor are skipped' => sub {
    my $text = 'connect 127.0.0.1:1234 and read 5678 bytes';
    my ($out, $hits) = redact_known_secrets(
        $text,
        secrets => { flip => $SHORT, nimo => '5678' },
    );
    is($hits, 0, 'no substitutions for short values');
    is($out, $text, 'text unchanged - ports and byte counts survive');
};

subtest 'the floor can be lowered deliberately' => sub {
    my ($out) = redact_known_secrets(
        'port 1234',
        secrets    => { flip => $SHORT },
        min_length => 4,
    );
    like($out, qr/REDACTED:flip/, 'caller opted in, value substituted');
};

subtest 'floor matches the api-key pattern lower bound' => sub {
    is(MIN_SECRET_LENGTH, 20,
        'floor is 20, same lower bound the api_key patterns use');
};

subtest 'empty and whitespace values are skipped' => sub {
    my $text = 'nothing to see';
    for my $v (undef, '', '   ', "\t\n") {
        my ($out, $hits) = redact_known_secrets($text, secrets => { x => $v });
        is($hits, 0, 'no substitution for ' . (defined $v ? "'$v'" : 'undef'));
        is($out, $text, 'text untouched');
    }
};

# ---------------------------------------------------------------------------
# Ordering: one configured value nested inside another.
# ---------------------------------------------------------------------------
# A chain of values that are each a prefix of the next. Only longest-first
# substitution consumes the whole thing; any other order replaces an inner
# value first and leaves the remainder of the outer one visible next to the
# token. Two values are not enough to detect a wrong order reliably, because
# a reversed hash order can still come out longest-first by luck - hence
# three, with the assertion checking both that the longest label won and
# that no fragment of it survives.
subtest 'longest value is substituted first' => sub {
    # Q, W and K deliberately do not occur in "[REDACTED:longest]", so any
    # Q, W or K left in the output is residue from a value.
    my $v3 = 'Q' x 24;                 # shortest
    my $v2 = $v3 . 'W' x 24;           # contains v3
    my $v1 = $v2 . 'K' x 24;           # contains v2 and v3

    my ($out, $hits) = redact_known_secrets(
        "payload $v1 end",
        secrets => { shortest => $v3, middle => $v2, longest => $v1 },
    );

    is($hits, 1, 'exactly one substitution - the outer value absorbed the rest');
    like($out, qr/REDACTED:longest/, 'the longest label is the one reported');
    is($out, 'payload [REDACTED:longest] end',
        'no fragment of the longer value survives');
    unlike($out, qr/[QWK]/, 'no residue of any chained value remains');
};

# ---------------------------------------------------------------------------
# The value is data, not a pattern.
# ---------------------------------------------------------------------------
subtest 'metacharacters in a value are matched literally' => sub {
    my $tricky = 'a.*b+' . ('z' x 24);
    my ($out) = redact_known_secrets(
        "see $tricky here",
        secrets => { m => $tricky },
    );
    like($out, qr/REDACTED:m/, 'value containing regex metacharacters matched');

    # A value that would match a different string if compiled as a regex.
    my ($untouched, $hits) = redact_known_secrets(
        'axxb plus a.*b+z',
        secrets => { m => 'a.*b+' . ('z' x 24) },
    );
    is($hits, 0, 'does not match a string that only a compiled regex would');
};

# ---------------------------------------------------------------------------
# Input handling
# ---------------------------------------------------------------------------
subtest 'input edge cases' => sub {
    is(redact_known_secrets(undef, secrets => { a => $KEY_A }), undef,
        'undef text returns undef, not an empty string');
    is(redact_known_secrets('', secrets => { a => $KEY_A }), '',
        'empty text returns empty');
    is(redact_known_secrets('hello', secrets => {}), 'hello',
        'no secrets hash is a no-op');
    is(redact_known_secrets('hello'), 'hello',
        'missing secrets argument is a no-op');
};

subtest 'custom redaction token' => sub {
    my ($out) = redact_known_secrets(
        "k=$KEY_A",
        secrets        => { openrouter => $KEY_A },
        redaction_text => '***',
    );
    is($out, 'k=***', 'caller-supplied token used verbatim');
};

# ---------------------------------------------------------------------------
# find_known_secrets: report without rewriting.
# ---------------------------------------------------------------------------
subtest 'find reports labels without modifying text' => sub {
    my $body = qq({"messages":[{"content":"leaked $KEY_A here"}]});
    my @labels = find_known_secrets($body, secrets => {
        openrouter => $KEY_A,
        nvidia     => $KEY_B,
    });
    is_deeply([sort @labels], ['openrouter'], 'reports the matching label only');
    is((find_known_secrets($body, secrets => { openrouter => $KEY_A }))[0],
        'openrouter', 'detection works with a single label');
};

subtest 'find returns empty when nothing matches' => sub {
    my @labels = find_known_secrets(
        '{"model":"gpt-4","messages":[]}',
        secrets => { openrouter => $KEY_A, nvidia => $KEY_B },
    );
    is(scalar(@labels), 0, 'clean body reports nothing');
};

subtest 'find applies the same length floor' => sub {
    my @labels = find_known_secrets(
        'port 1234 is open',
        secrets => { flip => $SHORT },
    );
    is(scalar(@labels), 0, 'short value not reported');

    my @opted = find_known_secrets(
        'port 1234 is open',
        secrets    => { flip => $SHORT },
        min_length => 4,
    );
    is_deeply(\@opted, ['flip'], 'reported once the floor is lowered');
};

subtest 'find does not repeat a label' => sub {
    my @labels = find_known_secrets(
        "$KEY_A $KEY_A $KEY_A",
        secrets => { o => $KEY_A },
    );
    is(scalar(@labels), 1, 'three occurrences report one label');
};

subtest 'find edge cases' => sub {
    is_deeply([find_known_secrets(undef, secrets => { a => $KEY_A })], [],
        'undef text reports nothing');
    is_deeply([find_known_secrets('x', secrets => {})], [],
        'empty secrets report nothing');
    is_deeply([find_known_secrets('x', secrets => { a => undef })], [],
        'undef value reports nothing');
};

done_testing();
