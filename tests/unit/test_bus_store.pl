#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# Test: CLIO::Bus::Store - durable inbox/outbox for the inter-agent bus.
#
# Covers: idempotent add by id, pending ordering (sent_at with first-seen
# tiebreak), recent newest-first, mark_delivered / mark_attempt, and the
# restart contract - a new Store on the same file sees every field.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);

my $repo_root = abs_path(dirname(dirname(dirname($0))));
$repo_root = abs_path('.') unless -d "$repo_root/lib";
unshift @INC, "$repo_root/lib";

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Test::More;

use CLIO::Bus::Store;
use CLIO::Bus::Wire qw(new_message);

my $dir = tempdir(CLEANUP => 1);
my $db  = "$dir/bus.jsonl";

my ($a, $b, $in);

{
    my $store = CLIO::Bus::Store->new(path => $db);

    $a  = new_message(from => 'clio', to => 'peer-b', text => 'first',  sent_at => 1000, direction => 'out');
    $b  = new_message(from => 'clio', to => 'peer-b', text => 'second', sent_at => 1001, direction => 'out');
    $in = new_message(from => 'peer-b', to => 'clio', text => 'reply', sent_at => 1002, direction => 'in');

    is($store->add($a), 1, 'new message inserted');
    is($store->add($a), 0, 'duplicate id is a no-op');
    is($store->count, 1, 'duplicate did not add a row');
    $store->add($b);
    $store->add($in);

    my $pending = $store->pending('out');
    is(scalar(@$pending), 2, 'two outbound pending');
    is($pending->[0]{id}, $a->{id}, 'pending is oldest first');
    is($pending->[1]{id}, $b->{id}, 'pending second is the newer one');

    is($store->mark_delivered($a->{id}, 1500), 1, 'mark_delivered succeeds');
    $pending = $store->pending('out');
    is(scalar(@$pending), 1, 'delivered message is no longer pending');
    is($pending->[0]{id}, $b->{id}, 'the undelivered one remains');

    $store->mark_attempt($b->{id}, 'connection refused');
    my $after = $store->get($b->{id});
    is($after->{attempts}, 1, 'attempt counted');
    is($after->{last_error}, 'connection refused', 'last_error recorded');
    ok(!defined $after->{delivered_at}, 'failed message still pending');

    is(scalar(@{ $store->recent }), 3, 'recent shows every message');
    is($store->recent->[0]{id}, $in->{id}, 'recent is newest first');
}

{
    # reload from disk: state survives a restart
    my $store = CLIO::Bus::Store->new(path => $db);
    is($store->count, 3, 'all rows reloaded from disk');

    my ($found) = grep { $_->{text} eq 'second' } @{ $store->recent };
    ok($found, 'second message found after reload');
    is($found->{attempts}, 1, 'attempt count survived reload');
    is($found->{last_error}, 'connection refused', 'last_error survived reload');

    my ($first) = grep { $_->{text} eq 'first' } @{ $store->recent };
    ok(defined $first->{delivered_at}, 'delivered_at survived reload');
    is($first->{delivered_at}, 1500, 'delivered_at value survived reload');

    my $p = $store->pending('in');
    is(scalar(@$p), 1, 'the inbound message is still pending after reload');
    is($p->[0]{text}, 'reply', 'inbound message is the reply');
}

{
    # mark_attempt bounds the error text
    my $store = CLIO::Bus::Store->new(path => $db);
    $store->mark_attempt($b->{id}, 'E' x 5000);
    my $after = $store->get($b->{id});
    is(length($after->{last_error}), 500, 'last_error is bounded to 500 chars');
    is($after->{attempts}, 2, 'second attempt counted');
}

{
    # a missing file is an empty store, not an error
    my $store = CLIO::Bus::Store->new(path => "$dir/fresh/nested/store.jsonl");
    is($store->count, 0, 'missing file is an empty store');

    my $m = new_message(from => 'clio', to => 'peer-b', text => 'first write');
    is($store->add($m), 1, 'add creates the directory and the file');
    ok(-e "$dir/fresh/nested/store.jsonl", 'the store file now exists');
}

done_testing();
