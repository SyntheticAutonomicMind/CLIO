#!/usr/bin/env perl

# FileVault bounds: count, size, and age.
#
# Problem: MAX_VAULT_SIZE was declared and never referenced, so the vault only
# ever shrank when the turn count crossed MAX_TURNS. A handful of turns
# holding large files could grow the vault without limit, because twenty
# small turns and three large ones look identical to a count check.
# FileVault::cleanup existed with a documented default and no caller, and it
# returned nothing, so even a caller could not report what it reclaimed.
#
# This pins: the size limit is enforced, the count limit still is, the live
# turn survives both, cleanup removes turns past an age and returns the count.

use strict;
use warnings;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use Test::More;

require CLIO::Session::FileVault;

my $root = tempdir(CLEANUP => 1);

sub new_vault {
    my ($name) = @_;
    return CLIO::Session::FileVault->new(
        vault_dir => File::Spec->catdir($root, $name),
        work_tree => $root,
    );
}

# Write a turn directly: start_turn sets the manifest and id, then we add a
# file of a given size and backdate the directory.
sub add_turn {
    my ($vault, $size, %opts) = @_;
    my $id = $vault->start_turn($opts{input} // 'test input');
    my $dir = File::Spec->catdir($vault->{vault_dir}, $id);

    if ($size) {
        my $payload = File::Spec->catfile($dir, 'files', 'payload.bin');
        make_path(File::Spec->catdir($dir, 'files')) unless -d File::Spec->catdir($dir, 'files');
        open my $fh, '>:raw', $payload or die "write payload: $!";
        print $fh 'x' x $size;
        close $fh;
    }

    if (defined $opts{age_days}) {
        my $when = time() - int($opts{age_days} * 86400);
        utime $when, $when, $dir;
    }

    return $id;
}

# ----------------------------------------------------------- size limit ----

note 'the size limit is enforced, not just the turn count';

# MAX_VAULT_SIZE is 50MB. Three turns of 20MB exceed it while staying well
# under MAX_TURNS (20), so a count-only check would keep all three.
{
    my $vault = new_vault('size');
    my @ids;
    for my $i (1 .. 3) {
        push @ids, add_turn($vault, 20 * 1024 * 1024, age_days => 10 - $i);
    }

    # Starting a fourth turn runs pruning. The new turn must survive; the
    # oldest must not, or the vault is over the cap with nothing reclaimed.
    my $live = add_turn($vault, 1024);

    my $remaining = scalar @{ $vault->get_turn_history() };
    ok($remaining < 4, "vault shrank below four turns (got $remaining)");
    ok($vault->has_turn($live), 'the live turn survived');
    ok(!$vault->has_turn($ids[0]), 'the oldest turn was removed');
}

# ---------------------------------------------------------- count limit ----

note 'the turn count is still bounded';

{
    my $vault = new_vault('count');
    my $live;
    for my $i (1 .. 25) {
        $live = add_turn($vault, 0, age_days => 25 - $i);
    }

    my $remaining = scalar @{ $vault->get_turn_history() };
    ok($remaining <= 20, "turn count stays at or below the limit (got $remaining)");
    ok($vault->has_turn($live), 'the live turn survived');
}

# ------------------------------------------------------------ age limit ----

note 'cleanup removes turns past an age and reports how many';

{
    my $vault = new_vault('age');

    my $old1 = add_turn($vault, 0, age_days => 30);
    my $old2 = add_turn($vault, 0, age_days => 20);
    my $new1 = add_turn($vault, 0, age_days => 1);

    # The manifest timestamp is what cleanup reads, not the directory mtime,
    # so backdate it too.
    for my $pair ([$old1, 30], [$old2, 20], [$new1, 1]) {
        my ($id, $days) = @$pair;
        my $manifest = File::Spec->catfile($vault->{vault_dir}, $id, 'manifest.json');
        next unless -f $manifest;
        my $content = do { open my $fh, '<', $manifest or die; local $/; <$fh> };
        my $when = time() - int($days * 86400);
        $content =~ s/"timestamp"\s*:\s*\d+/"timestamp": $when/;
        open my $out, '>', $manifest or die "rewrite manifest: $!";
        print $out $content;
        close $out;
    }

    my $removed = $vault->cleanup(7);

    is($removed, 2, 'cleanup reports the two it removed');
    ok(!$vault->has_turn($old1), 'a 30-day-old turn is gone');
    ok(!$vault->has_turn($old2), 'a 20-day-old turn is gone');
    ok($vault->has_turn($new1), 'a one-day-old turn stays');

    is($vault->cleanup(7), 0, 'a second pass has nothing to do');
}

done_testing();
