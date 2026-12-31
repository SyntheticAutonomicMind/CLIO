#!/usr/bin/env perl

# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

=head1 NAME

test_no_model_data_in_source.pl - No model identity in the tree outside configuration

=head1 DESCRIPTION

Fails when a denied term appears in any file under the repo root, except the
capability datastore and this file itself.

Deny-list only: a general model-name scan would match the provider defaults and
worked examples that legitimately live in lib/, docs/ and tests/. A match on a
model name that is not on the list is not detected here.

See CONTRIBUTING.md, Code Style.

=head1 USAGE

    perl -I./lib tests/unit/test_no_model_data_in_source.pl

Exit 0 when clean, 1 when a denied term is found (reports file:line).

=cut

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";

use File::Find;

my $ROOT = "$RealBin/../..";

my @SKIP_DIRS = (
    qr{/\.git\z},
    qr{/ai-assisted\z},
    qr{/scratch\z},
    qr{/runs\z},
    qr{/sessions\z},
    qr{/tb-results\z},
    qr{/terminal-bench\z},
);

my $SCAN_EXT = qr/\.(?:pm|pl|t|md|json|yml|yaml|txt|sh|py|po|pod)\z|^VERSION\z|^clio\z/;

my @ALLOWED_FILES = (
    qr{lib/CLIO/Core/model-data/heuristics\.json\z},
    qr{tests/unit/test_no_model_data_in_source\.pl\z},
);

my @DENIED = (
    'abliterated',
    'nemochonk',
    'inkling',
);

# ---------------------------------------------------------------------------

my @files;

find(
    {
        wanted => sub {
            my $path = $File::Find::name;
            return unless -f $path;

            for my $re (@SKIP_DIRS) { return if $path =~ $re; }
            return unless $path =~ $SCAN_EXT;

            push @files, $path;
        },
        no_chdir => 1,
    },
    $ROOT,
);

my @scanned = sort grep {
    my $path = $_;
    my $keep = 1;
    for my $re (@ALLOWED_FILES) { $keep = 0 if $path =~ $re; }
    $keep;
} @files;

my @violations;

for my $file (@scanned) {
    open my $fh, '<:encoding(UTF-8)', $file or next;
    my $line_no = 0;
    while (my $line = <$fh>) {
        $line_no++;
        for my $term (@DENIED) {
            if ($line =~ /\Q$term\E/i) {
                push @violations, {
                    file => $file,
                    line => $line_no,
                    term => $term,
                    text => $line,
                };
            }
        }
    }
    close $fh;
}

# ---------------------------------------------------------------------------

print "Scanned ", scalar(@scanned), " of ", scalar(@files), " files\n";
print "Denied terms: ", join(', ', @DENIED), "\n";

my $count = scalar @violations;
print "Denied terms found: $count\n";

if ($count) {
    for my $v (@violations) {
        my $path = $v->{file};
        $path =~ s{^\Q$ROOT\E/}{};
        my $text = $v->{text} // '';
        chomp $text;
        $text = substr($text, 0, 120) . '...' if length($text) > 120;
        print "  NOT OK - $path:$v->{line} [$v->{term}]\n";
        print "           $text\n";
    }
    exit 1;
}

print "OK\n";
exit 0;