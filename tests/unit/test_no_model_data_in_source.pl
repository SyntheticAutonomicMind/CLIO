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
use Digest::SHA qw(sha256_hex);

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

# SHA-256 of each denied term, lowercased. Stored hashed so this file does not
# carry the terms themselves.
my @DENIED_SHA256 = qw(
    3348922e905fd78df57a52469b7bd6d29b7186c1fc75dd33b8f2aafa3ed78dc5
    4189155503b27fd564f426821298d02436330c26fda3769e4672de9a177ee3ca
    538c89ff59cdcfdf7e9fa084154cb243b59578c788e8cb76d734174bcc50d946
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

my %denied = map { $_ => 1 } @DENIED_SHA256;

for my $file (@scanned) {
    open my $fh, '<:encoding(UTF-8)', $file or next;
    my $line_no = 0;
    while (my $line = <$fh>) {
        $line_no++;
        while ($line =~ /([A-Za-z][A-Za-z0-9_]{2,})/g) {
            my $tok = lc $1;
            my $sha = sha256_hex($tok);
            next unless $denied{$sha};

            push @violations, {
                file => $file,
                line => $line_no,
                sha  => substr($sha, 0, 8),
                text => $line,
            };
            last;
        }
    }
    close $fh;
}

# ---------------------------------------------------------------------------

print "Scanned ", scalar(@scanned), " of ", scalar(@files), " files\n";
print "Denied terms: ", scalar(@DENIED_SHA256), "\n";

my $count = scalar @violations;
print "Denied terms found: $count\n";

if ($count) {
    for my $v (@violations) {
        my $path = $v->{file};
        $path =~ s{^\Q$ROOT\E/}{};
        my $text = $v->{text} // '';
        chomp $text;
        $text = substr($text, 0, 120) . '...' if length($text) > 120;
        print "  NOT OK - $path:$v->{line} [sha $v->{sha}]\n";
        print "           $text\n";
    }
    exit 1;
}

print "OK\n";
exit 0;