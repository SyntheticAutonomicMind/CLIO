#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Tests for the auto-allow path list and for absolute-path normalization.
#
# Two related things are covered here.
#
# 1. auto_allow_paths: writes into scratch directories (by default /tmp) need
#    no approval. Models reach for /tmp constantly - scratch scripts, temp
#    output, throwaway clones - and prompting for each one turned routine work
#    into an approval queue.
#
# 2. The normalization this feature depends on. _normalize_components used to
#    drop the leading separator of an absolute path: splitdir('/etc') returns an
#    empty root marker plus 'etc', the grep that removes empty components drops
#    the marker, and catdir() only puts the separator back when given two or
#    more components. So '/etc' came back as 'etc', and the caller's realpath()
#    resolved it against the current directory. The consequences were a skipped
#    prompt ('/etc' judged from inside a session that happened to have ./etc was
#    reported as inside the session) and, for any absolute path, a lexical
#    result whose symlinks had never been followed - which is how a symlink
#    inside the session directory pointing out of it stayed auto-approved.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::RealBin/../../lib";

use Test::More;
use File::Temp qw(tempdir);
use Cwd qw(realpath getcwd);
use CLIO::Security::PathAuthorizer;

my $workdir = tempdir(CLEANUP => 1);

# A directory guaranteed to sit outside /tmp on both macOS and Linux, used as
# the target of the symlink-escape tests.
my $outside_of_tmp = '/etc';

sub pa_with {
    my (%opts) = @_;
    return CLIO::Security::PathAuthorizer->new(%opts);
}

sub check {
    my ($pa, $path, %args) = @_;
    my $prompted = 0;
    my $result = $pa->authorize_or_prompt(
        path              => $path,
        working_directory => $args{working_directory} // $workdir,
        conversation_id   => $args{conversation_id} // ('conv-' . $$),
        operation         => $args{operation} // 'file_operations.write_file',
        config            => $args{config},
        prompt            => sub { $prompted++; return $args{answer} // 'deny' },
    );
    return ($result, $prompted);
}

# ── Absolute-path normalization ─────────────────────────────────────────────
#
# The regression: a one-component absolute path lost its leading separator and
# then resolved against cwd. These run with the real cwd as the session
# directory so a leaked relative path lands inside it and shows up.
{
    my $pa = pa_with(auto_allow_paths => '');
    my $cwd = getcwd();

    for my $path ('/etc', '/tmp', '/usr', '/var', '/opt') {
        my $resolved = $pa->resolvePath($path, $cwd);
        like($resolved, qr{^/}, "$path resolves to an absolute path");
        isnt($resolved, $cwd . substr($path, 1),
            "$path is not resolved relative to the session directory");
    }

    # Multi-component absolute paths were already correct; kept as a guard
    # against fixing one case by breaking the other. Asserted as a prefix
    # because the leaf may itself be a symlink that resolvePath follows.
    my $multi = $pa->resolvePath('/usr/share/dict/words', $cwd);
    like($multi, qr{^/usr/share/dict/}, 'multi-component absolute path keeps its position');
    unlike($multi, qr{^\Q$cwd\E}, 'and is not resolved inside the session directory');
}

# A symlink inside the session directory that points outside it must not be
# treated as inside. Before the fix, resolvePath returned the lexical path for
# anything that did not exist yet, so the containment test saw the session
# prefix and approved the write.
{
    CLIO::Security::PathAuthorizer::reset_path_grants();
    my $pa = pa_with(auto_allow_paths => '');

    my $link = "$workdir/etalink";
    symlink($outside_of_tmp, $link) or plan skip_all => "cannot symlink: $!";

    my ($result, $prompted) = check($pa, "$link/passwd", conversation_id => 'escape');
    is($prompted, 1, 'a symlink out of the session directory prompts');
    is($result->{status}, 'denied', 'and is not silently allowed');
}

# ── The default list allows /tmp without a prompt ───────────────────────────
{
    CLIO::Security::PathAuthorizer::reset_path_grants();
    my $pa = pa_with();    # no override: the built-in default applies

    my ($result, $prompted) = check($pa, '/tmp/scratch-script.pl');
    is($result->{status}, 'allowed', '/tmp is allowed by default');
    is($prompted, 0, 'no prompt for a write into /tmp');
    like($result->{reason}, qr{auto-allowed}, 'the reason names the auto-allow list');

    # A new file in a new subdirectory of /tmp: nothing on the tail exists yet.
    my ($deep, $deep_prompted) = check($pa, '/tmp/clio-scratch-dir/nested/out.txt');
    is($deep->{status}, 'allowed', 'a non-existent path deep inside /tmp is allowed');
    is($deep_prompted, 0, 'and does not prompt');
}

# ── /tmp does not mean "everything beginning with tmp" ──────────────────────
{
    CLIO::Security::PathAuthorizer::reset_path_grants();
    my $pa = pa_with();

    my ($result, $prompted) = check($pa, '/tmp-sibling/out.txt');
    is($prompted, 1, 'a directory named /tmp-something is not covered by /tmp');
    is($result->{status}, 'denied', 'and still requires approval');
}

# ── A symlink inside /tmp cannot smuggle a write out of it ──────────────────
#
# This is the security property the feature rests on: matching happens on
# resolved paths, so the allowlist cannot be widened by a link someone else
# planted in the world-writable directory.
{
    CLIO::Security::PathAuthorizer::reset_path_grants();
    my $pa = pa_with();

    my $link = '/tmp/clio-allow-escape-' . $$;
    if (symlink($outside_of_tmp, $link)) {
        my ($result, $prompted) = check($pa, "$link/passwd");
        is($prompted, 1, 'a symlink in /tmp pointing outside prompts');
        unlike(($result->{reason} // ''), qr{auto-allowed},
            'and the reason is not the auto-allow list');
        unlink $link;
    }
    else {
        plan skip_all => "cannot create symlink in /tmp: $!";
    }
}

# ── An empty setting disables the feature ───────────────────────────────────
{
    CLIO::Security::PathAuthorizer::reset_path_grants();
    my $pa = pa_with(auto_allow_paths => '');

    my ($result, $prompted) = check($pa, '/tmp/anything.txt');
    is($prompted, 1, 'an empty auto_allow_paths means /tmp prompts again');
    is($result->{status}, 'denied', 'and is refused when the user says no');
}

# ── Multiple entries, and whitespace between them ───────────────────────────
{
    CLIO::Security::PathAuthorizer::reset_path_grants();
    my $pa = pa_with(auto_allow_paths => '/tmp, /var/tmp,/opt/clio');

    is(scalar($pa->auto_allow_directories), 3, 'three directories configured');

    for my $path ('/tmp/a.txt', '/var/tmp/b.txt', '/opt/clio/c.txt') {
        my ($result, $prompted) = check($pa, $path);
        is($prompted, 0, "no prompt for $path");
        is($result->{status}, 'allowed', "$path is allowed");
    }

    my ($elsewhere, $elsewhere_prompted) = check($pa, '/opt/other/d.txt');
    is($elsewhere_prompted, 1, 'a directory off the list still prompts');
}

# ── The configuration object is honoured when there is no override ──────────
{
    CLIO::Security::PathAuthorizer::reset_path_grants();

    {
        package TestConfig;
        sub new { my ($c, %a) = @_; return bless { %a }, $c }
        sub get { my ($s, $k) = @_; return $s->{$k} }
    }

    # No instance override: the config object decides.
    my $pa = pa_with();
    my ($off, $off_prompted) = check($pa, '/tmp/x.txt',
        config => TestConfig->new(auto_allow_paths => ''));
    is($off_prompted, 1, 'config can turn the list off');

    my ($on, $on_prompted) = check($pa, '/var/tmp/x.txt',
        config => TestConfig->new(auto_allow_paths => '/var/tmp'));
    is($on_prompted, 0, 'config can name a different directory');
    is($on->{status}, 'allowed', 'and that directory is allowed');

    # An unset key falls back to the default rather than to nothing.
    my ($unset, $unset_prompted) = check($pa, '/tmp/x.txt',
        config => TestConfig->new());
    is($unset_prompted, 0, 'an unset config key uses the default list');

    # The instance override is the more specific statement and wins.
    my $pinned = pa_with(auto_allow_paths => '');
    my ($pinned_result, $pinned_prompted) = check($pinned, '/tmp/x.txt',
        config => TestConfig->new(auto_allow_paths => '/tmp'));
    is($pinned_prompted, 1, 'the instance override beats the config object');
}

# ── An allowlisted write does not consume a saved grant ─────────────────────
#
# The allowlist is consulted before the grant store. If it were consulted after,
# a /tmp write would eat the one-time grant the user approved for a different
# path and the next real write would prompt again.
#
# The grant is recorded directly rather than answered through a prompt: a
# '(o)nce' answer stores nothing at all, so it cannot be the thing under test.
{
    CLIO::Security::PathAuthorizer::reset_path_grants();

    my $conversation = 'grant-holder';
    my $operation    = 'file_operations.write_file';
    # Grants are keyed on the resolved path, so record it resolved. On macOS
    # /var/tmp is /private/var/tmp.
    my $target       = realpath('/var/tmp') . '/grant-holder.txt';

    my $pa = pa_with(auto_allow_paths => '/tmp');
    $pa->grantAuthorization($conversation, $operation, 1, $target);

    # A write into /tmp on the same conversation: allowed by the list, and it
    # must reach no further than the list.
    my ($other, $other_prompted) = check($pa, '/tmp/unrelated.txt',
        conversation_id => $conversation, operation => $operation);
    is($other_prompted, 0, 'an allowlisted write needs no prompt');

    my ($again, $again_prompted) = check($pa, $target,
        conversation_id => $conversation, operation => $operation);
    is($again_prompted, 0, 'the earlier grant survived the allowlisted write');
    is($again->{status}, 'allowed', 'and still authorizes its own path');

    # A one-time grant is single-use: the second check of the same path is a
    # fresh decision. /var/tmp is not on this list, so it prompts.
    my ($third, $third_prompted) = check($pa, $target,
        conversation_id => $conversation, operation => $operation);
    is($third_prompted, 1, 'the one-time grant is consumed by that check');
}

# ── Inside the session directory still wins ─────────────────────────────────
{
    CLIO::Security::PathAuthorizer::reset_path_grants();
    my $pa = pa_with();

    my ($result, $prompted) = check($pa, "$workdir/inside.txt");
    is($prompted, 0, 'a path inside the session does not prompt');
    unlike(($result->{reason} // ''), qr{auto-allowed},
        'and is reported as the session directory, not the allow list');
}

CLIO::Security::PathAuthorizer::reset_path_grants();
done_testing();
