#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: CLIO::Bus::Wire - the inter-agent bus envelope.
#
# Covers what the boundary guarantees: identity/id normalisation, the `kind`
# field with an absent/unknown default, thread defaults, validation
# rejections, invisible-character stripping, the size bound, and the rules
# that make a message self-addressed or misaddressed impossible on the wire.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use File::Basename qw(dirname);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Test::More;

use CLIO::Bus::Wire qw(from_wire to_wire new_message normalize_id clean_id kind_or_default);

# --- a bare message (no kind, no thread) parses as message ----------------

{
    my $m = from_wire({ id => 'abc123', from => 'peer-a', to => 'clio', text => 'hello', sent_at => 1000.5 },
        self_id => 'clio');
    is($m->{id}, 'abc123', 'id preserved');
    is($m->{from}, 'peer-a', 'from preserved');
    is($m->{to}, 'clio', 'to preserved');
    is($m->{text}, 'hello', 'text preserved');
    is($m->{kind}, 'message', 'absent kind defaults to message');
    is($m->{in_reply_to}, undef, 'absent in_reply_to stays undef');
    is($m->{thread}, undef, 'absent thread stays undef');
    is($m->{direction}, 'in', 'direction defaults to in');
    is($m->{attempts}, 0, 'attempts starts at 0');
}

# --- kind round-trips ----------------------------------------------------

{
    my $m = new_message(from => 'clio-a1b2', to => 'peer-b', text => 'hi', kind => 'guidance');
    my $w = to_wire($m);
    is($w->{kind}, 'guidance', 'kind travels on the wire');
    my $back = from_wire($w, self_id => 'peer-b');
    is($back->{kind}, 'guidance', 'kind round-trips');
    is($back->{from}, 'clio-a1b2', 'from round-trips');
    is($back->{to}, 'peer-b', 'to round-trips');
    is($back->{text}, 'hi', 'text round-trips');
}

{
    my $m = from_wire({ from => 'peer-a', to => 'clio', text => 'x', kind => 'holographic' });
    is($m->{kind}, 'message', 'unknown kind reads as message (liberal in)');
}

{
    is(kind_or_default('informational'), 'informational', 'known kind kept');
    is(kind_or_default(''), 'message', 'empty kind is message');
    is(kind_or_default(undef), 'message', 'undef kind is message');
}

# --- thread defaults -----------------------------------------------------

{
    my $m = new_message(from => 'clio', to => 'peer-b', text => 'ok', in_reply_to => 'msg-1');
    is($m->{thread}, 'msg-1', 'thread defaults to in_reply_to');

    my $m2 = new_message(from => 'clio', to => 'peer-b', text => 'ok',
        in_reply_to => 'msg-1', thread => 'thread-x');
    is($m2->{thread}, 'thread-x', 'explicit thread wins');
}

# --- identity and id normalisation ---------------------------------------

{
    is(normalize_id('CLIO!@#'), 'clio', 'identity is lowercased and stripped');
    is(normalize_id('  MyPeer_1  '), 'mypeer_1', 'identity trims whitespace');
    is(length(normalize_id('x' x 200)), 48, 'identity capped at 48 chars');

    is(clean_id('AbC-123_xyz'), 'AbC-123_xyz', 'id keeps case');
    is(length(clean_id('x' x 200)), 64, 'id capped at 64 chars');
}

{
    my $m = new_message(from => 'CLIO!', to => 'PEER-B', text => 'hello');
    is($m->{from}, 'clio', 'from identity is normalized');
    is($m->{to}, 'peer-b', 'to identity is normalized');
    like($m->{id}, qr/^[A-Fa-f0-9]{32}$/, 'generated id is a dashless uuid hex');
    is($m->{direction}, 'out', 'new_message defaults to out');
}

# --- validation ----------------------------------------------------------

{
    my @bad_cases = (
        [ { from => 'peer-a', to => 'clio' },                'text is required' ],
        [ { from => 'peer-a', to => 'clio', text => '   ' }, 'text is required' ],
        [ { from => 'peer-a', text => 'hi' },                'from and to are required' ],
        [ { to => 'clio', text => 'hi' },                    'from and to are required' ],
    );
    for my $case (@bad_cases) {
        my ($payload, $expected) = @$case;
        eval { from_wire($payload) };
        like($@, qr/\Q$expected\E/, "rejects: $expected");
    }
}

{
    eval { from_wire({ from => 'clio', to => 'peer-b', text => 'hi' }, self_id => 'clio') };
    like($@, qr/own inbox/, 'a message from this instance is refused');

    eval { from_wire({ from => 'peer-a', to => 'peer-b', text => 'hi' }, self_id => 'clio') };
    like($@, qr/addressed to/, 'a message addressed elsewhere is refused');
}

# --- broadcast is an outbound token, not a wire address -----------------

{
    my $b = new_message(from => 'clio', to => '*', text => 'hello everyone');
    is($b->{to}, '*', 'new_message keeps the outbound broadcast token');

    eval { from_wire({ from => 'peer-a', to => '*', text => 'hi' }, self_id => 'clio') };
    like($@, qr/from and to are required|addressed to/, 'a wire payload addressed to * is refused');

    my $copy = new_message(from => 'clio', to => 'peer-a', text => 'hello everyone', id => $b->{id});
    is(to_wire($copy)->{to}, 'peer-a', 'a per-peer fan-out copy carries the peer id');
}

# --- invisible characters are stripped before text reaches a model -------

{
    my $m = from_wire({ from => 'peer-a', to => 'clio', text => "hi\x{200B}there\x{202E}!" });
    unlike($m->{text}, qr/\x{200B}|\x{202E}/, 'invisible characters are stripped');
    is($m->{text}, 'hithere!', 'visible text survives the filter');
}

# --- oversized body is refused -------------------------------------------

{
    my $big = 'x' x ($CLIO::Bus::Wire::MAX_TEXT_BYTES + 1);
    eval { from_wire({ from => 'peer-a', to => 'clio', text => $big }) };
    like($@, qr/too long/, 'oversized text is refused');
}

# --- sent_at parsing -----------------------------------------------------

{
    my $m = from_wire({ from => 'peer-a', to => 'clio', text => 'x', sent_at => '1234.5' });
    is($m->{sent_at}, 1234.5, 'numeric string sent_at is parsed');

    my $m2 = from_wire({ from => 'peer-a', to => 'clio', text => 'x', sent_at => 'not-a-number' });
    cmp_ok($m2->{sent_at}, '>', 1e9, 'malformed sent_at falls back to now');
}

done_testing();
