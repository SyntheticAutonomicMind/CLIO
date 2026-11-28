#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Test: /api providers listing shows both the provider id and the display
# name, and keeps the columns aligned.
#
# The listing used to print only the registry id, because the line computed
# a $display value and then never used it. That is invisible until a provider
# is rebranded: after UberLLM became MartLLM the list still said `uberllm`,
# so someone looking for the brand they signed up for could not find it. The
# id has to stay too - it is what /api set provider takes.
#
# Padding goes through CLIO::Util::DisplayWidth::pad_to rather than
# sprintf("%-Ns"), so a display name containing a Wide codepoint occupies
# the right number of terminal columns and the auth column does not shift.

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../lib";

use Test::More;
use CLIO::UI::Commands::API::Config;
use CLIO::Util::DisplayWidth qw(display_width);

binmode(STDOUT, ':encoding(UTF-8)');

# ---------------------------------------------------------------------------
# Fakes: capture writeline output, keep colorize a no-op so widths are real.
# ---------------------------------------------------------------------------
package FakeConfig;
sub new {
    my ($class, %a) = @_;
    return bless { provider => $a{provider} // '', aliases => $a{aliases} // [] }, $class;
}
sub get { my ($s, $k) = @_; return $s->{provider} if $k eq 'provider'; return undef; }
sub get_provider_key { return 'stub-key'; }
sub list_custom_providers { return @{ $_[0]{aliases} }; }

package FakeChat;
sub new { return bless { lines => [] }, $_[0] }
sub writeline {
    my ($self, $text, %opts) = @_;
    push @{ $self->{lines} }, (defined $text ? $text : '');
    return 1;
}
sub colorize              { my ($s, $t, $c) = @_; return defined $t ? $t : ''; }
sub display_command_header{ my ($s, $t) = @_; push @{ $s->{lines} }, "HDR:$t"; }
sub display_system_message{ my ($s, $t) = @_; push @{ $s->{lines} }, "SYS:$t"; }
sub display_error_message { my ($s, $t) = @_; push @{ $s->{lines} }, "ERR:$t"; }
sub display_section_header{ my ($s, $t) = @_; push @{ $s->{lines} }, "SEC:$t"; }
sub display_key_value     { my ($s, $k, $v) = @_; push @{ $s->{lines} }, "$k=$v"; }

package main;

sub render {
    my (%a) = @_;
    my $chat = FakeChat->new();
    my $cmd = CLIO::UI::Commands::API::Config->new(
        chat   => $chat,
        config => FakeConfig->new(%a),
        debug  => 0,
    );
    $cmd->display_providers();
    return map { s/\e\[[0-9;]*m//gr } @{ $chat->{lines} };
}

# ---------------------------------------------------------------------------
# 1. Both the id and the display name appear for a rebranded provider.
# ---------------------------------------------------------------------------
subtest 'id and display name both render' => sub {
    my @out = render();
    my ($uber) = grep {/\buberllm\b/} @out;
    ok($uber, 'a row for the uberllm id exists');
    like($uber, qr/\bMartLLM\b/, 'the same row shows the MartLLM display name');

    my ($copilot) = grep {/\bgithub_copilot\b/} @out;
    like($copilot, qr/GitHub Copilot/, 'github_copilot row shows its display name');
};

# ---------------------------------------------------------------------------
# 2. A name identical to its id is not printed twice.
# ---------------------------------------------------------------------------
subtest 'id equal to display name is not duplicated' => sub {
    my @out = render();
    my ($cheap) = grep {/\bcheapaimodel\b/} @out;
    ok($cheap, 'cheapaimodel row exists');

    # Count occurrences of the bare token on that one row.
    my $n = () = $cheap =~ /\bcheapaimodel\b/g;
    is($n, 1, 'cheapaimodel appears once, not once per column');
};

# ---------------------------------------------------------------------------
# 3. The auth column starts at the same display width on every row.
# ---------------------------------------------------------------------------
subtest 'auth column is aligned across every row' => sub {
    my @out = render();
    my %cols;
    my $rows = 0;
    for my $line (@out) {
        for my $marker ('API Key', 'OAuth', 'None') {
            my $i = index($line, $marker);
            next if $i < 0;
            $cols{ display_width(substr($line, 0, $i)) }++;
            $rows++;
            last;
        }
    }
    cmp_ok($rows, '>=', 20, 'enough rows inspected to make alignment meaningful');
    is(scalar(keys %cols), 1, 'every row places the auth column at one width ('
        . join(',', sort keys %cols) . ')');
};

# ---------------------------------------------------------------------------
# 4. A Wide-character display name keeps the column aligned.
#    This is what pad_to buys over sprintf("%-Ns").
# ---------------------------------------------------------------------------
subtest 'wide-character display name does not shift the column' => sub {
    require CLIO::Providers;

    # %PROVIDERS is lexical to that module, so it cannot be poked from here.
    # Localize the two accessors display_providers() calls instead, and add a
    # provider whose name is three CJK characters: 3 characters, 6 columns.
    my $extra = {
        name          => "\x{65e5}\x{672c}\x{8a9e}",
        api_base      => 'https://wide.invalid/v1/chat/completions',
        requires_auth => 'apikey',
    };

    no warnings 'redefine';
    my $real_list     = \&CLIO::Providers::list_providers;
    my $real_get      = \&CLIO::Providers::get_provider;
    local *CLIO::Providers::list_providers = sub { return ($real_list->(), 'wide_test') };
    local *CLIO::Providers::get_provider   = sub {
        my ($n) = @_;
        return $extra if defined $n && $n eq 'wide_test';
        return $real_get->($n);
    };

    cmp_ok(display_width("\x{65e5}\x{672c}\x{8a9e}"), '==', 6,
        'precondition: the injected name really is 6 columns wide');

    my @out = render();
    my ($wide)  = grep {/\bwide_test\b/} @out;
    ok($wide, 'wide_test row exists');
    my ($ascii) = grep {/^\s+\S*\s*openai\s/} @out;
    ok($ascii, 'an ASCII-named row exists to compare against');

    my $col = sub {
        my ($line, $marker) = @_;
        return -1 unless defined $line;
        my $i = index($line, $marker);
        return $i < 0 ? -1 : display_width(substr($line, 0, $i));
    };
    is($col->($wide, 'API Key'), $col->($ascii, 'API Key'),
        'auth column lands at the same display width for a CJK name as for ASCII');
};

# ---------------------------------------------------------------------------
# 5. Custom aliases share the id column width.
# ---------------------------------------------------------------------------
subtest 'custom aliases align with built-ins' => sub {
    my @out = render(aliases => [
        { name => 'nimo', base_provider => 'openai', has_key => 1 },
    ]);
    my ($alias) = grep {/\bnimo\b/} @out;
    ok($alias, 'custom alias row renders');
    like($alias, qr/alias for openai/, 'alias row names its base provider');

    my ($built) = grep {/\bstandardcompute\b/} @out;
    ok($built, 'a built-in row exists to compare against');

    my $ac = do { my $i = index($alias, 'alias for'); $i >= 0 ? display_width(substr($alias, 0, $i)) : -1 };
    my $bc = do { my $i = index($built, 'API Key');  $i >= 0 ? display_width(substr($built, 0, $i))  : -1 };
    is($ac, $bc, 'alias text starts at the same column the auth text does');
};

done_testing();
