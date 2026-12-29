# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::APISettings;

use strict;
use warnings;
use utf8;

=head1 NAME

CLIO::Core::APISettings - Canonical table of `/api set` settings

=head1 SYNOPSIS

    use CLIO::Core::APISettings;

    my @all  = CLIO::Core::APISettings::all();
    my $spec = CLIO::Core::APISettings::lookup('serpapi');
    my @names = CLIO::Core::APISettings::names();

=head1 DESCRIPTION

One table describes every setting `/api set` accepts. It drives three
things that used to drift apart:

  - the unknown-setting error and the no-argument usage lines
    (F<CLIO::UI::Commands::API::Config>)
  - the "SET" rows in F</api help> (F<CLIO::UI::Commands::API>)
  - Tab completion for C</api set> (F<CLIO::Core::TabCompletion>)

Adding a setting here does not implement it. The dispatcher in
C<handle_set> still owns behaviour, and the coverage test in
F<tests/unit/test_api_settings_table.pl> fails if a listed name has no
handler there, so the table cannot advertise something that does not
work.

Spec fields:

    name      - canonical spelling used by /api set
    usage     - value placeholder shown in usage lines
    desc      - one-line description for /api help
    group     - help grouping: model | auth | reasoning | sampling |
                capability | agent | search | routing
    values    - arrayref of allowed literals, when the set is closed
    session   - 1 when --session is honoured
    provider  - 1 when the setting only affects providers that send it
    min       - minimum accepted numeric value
    max       - maximum accepted numeric value
    integer   - 1 when only whole numbers are accepted
    aliases   - alternate spellings accepted by /api set

=cut

our @SPECS = (
    {
        name    => 'model',
        usage   => '<name>',
        desc    => 'Set AI model (provider/model or bare model)',
        group   => 'model',
        session => 1,
    },
    {
        name    => 'provider',
        usage   => '<name>',
        desc    => 'Set provider (run /api providers for ids)',
        group   => 'model',
        session => 1,
    },
    {
        name    => 'base',
        usage   => '<url>',
        desc    => 'Set API base URL',
        group   => 'model',
        session => 1,
    },
    {
        name    => 'key',
        usage   => '<key>',
        desc    => 'Set API key (stored per-provider)',
        group   => 'auth',
        # Keys are stored in one place per provider; a session-only key
        # would be a second credential store. _set_key says so and
        # ignores the flag.
        session => 0,
    },
    {
        name    => 'github_pat',
        usage   => '<token>',
        desc    => 'GitHub PAT for extended Copilot models',
        group   => 'auth',
    },
    {
        name    => 'thinking',
        usage   => 'on|off',
        desc    => 'Show model reasoning output',
        group   => 'reasoning',
        values  => [qw(on off)],
        session => 1,
    },
    {
        name    => 'thinking_effort',
        usage   => 'low|medium|high|xhigh|max',
        desc    => 'Reasoning depth (xhigh/max need Anthropic 4.6+ adaptive)',
        group   => 'reasoning',
        values  => [qw(low medium high xhigh max)],
        session => 1,
        provider => 1,
    },
    {
        name    => 'thinking_mode',
        usage   => 'auto|enabled|disabled',
        desc    => 'Thinking control mode (auto = adaptive for Anthropic)',
        group   => 'reasoning',
        values  => [qw(auto enabled disabled)],
        session => 1,
        provider => 1,
    },
    {
        name    => 'temperature',
        usage   => '<number>|reset',
        desc    => 'Override sampling temperature (0 to 2)',
        group   => 'sampling',
        session => 1,
        min     => 0,
        max     => 2,
    },
    {
        name    => 'top_p',
        usage   => '<number>|reset',
        desc    => 'Override top_p sampling (0 to 1)',
        group   => 'sampling',
        session => 1,
        min     => 0,
        max     => 1,
    },
    {
        name    => 'top_k',
        usage   => '<number>|reset',
        desc    => 'Override top_k sampling (integer, 0 = off)',
        group   => 'sampling',
        session => 1,
        min     => 0,
        integer => 1,
    },
    {
        name    => 'min_p',
        usage   => '<number>|reset',
        desc    => 'Override min_p sampling (0 to 1)',
        group   => 'sampling',
        session => 1,
        min     => 0,
        max     => 1,
    },
    {
        name    => 'presence_penalty',
        usage   => '<number>|reset',
        desc    => 'Override presence penalty (-2 to 2)',
        group   => 'sampling',
        session => 1,
        min     => -2,
        max     => 2,
    },
    {
        name    => 'repetition_penalty',
        usage   => '<number>|reset',
        desc    => 'Override repetition penalty (e.g. 1.1, 1.0 = off)',
        group   => 'sampling',
        session => 1,
        min     => 0,
    },
    {
        name    => 'context_window',
        usage   => '<tokens>|reset',
        desc    => 'Cap context window (128k, 128000, reset)',
        group   => 'capability',
        session => 1,
    },
    {
        name    => 'max_output',
        usage   => '<tokens>|reset',
        desc    => 'Cap max output tokens',
        group   => 'capability',
        session => 1,
    },
    {
        name    => 'max_prompt',
        usage   => '<tokens>|reset',
        desc    => 'Cap max prompt tokens',
        group   => 'capability',
        session => 1,
    },
    {
        name    => 'tools',
        usage   => 'on|off|auto',
        desc    => 'Force tool calling (auto = model default)',
        group   => 'capability',
        values  => [qw(on off auto)],
        session => 1,
    },
    {
        name    => 'vision',
        usage   => 'on|off|auto',
        desc    => 'Force vision support',
        group   => 'capability',
        values  => [qw(on off auto)],
        session => 1,
    },
    {
        name    => 'reasoning',
        usage   => 'on|off|auto',
        desc    => 'Force reasoning support',
        group   => 'capability',
        values  => [qw(on off auto)],
        session => 1,
    },
    {
        name    => 'max_iterations',
        usage   => '<count>',
        desc    => 'Agent iteration limit (0 = unlimited)',
        group   => 'agent',
        session => 1,
    },
    {
        name    => 'serpapi_key',
        usage   => '<key>',
        desc    => 'SerpAPI key used by web_search',
        group   => 'search',
        aliases => ['serpapi'],
    },
    {
        name    => 'search_engine',
        usage   => 'google|bing|duckduckgo',
        desc    => 'Search engine used by SerpAPI',
        group   => 'search',
        values  => [qw(google bing duckduckgo)],
    },
    {
        name    => 'search_provider',
        usage   => 'auto|serpapi|brave|duckduckgo_direct',
        desc    => 'Search backend for web_search',
        group   => 'search',
        values  => [qw(auto serpapi brave duckduckgo_direct)],
    },
);

my %BY_NAME;
my %BY_ALIAS;
my @ORDER;

for my $spec (@SPECS) {
    $BY_NAME{$spec->{name}} = $spec;
    push @ORDER, $spec->{name};
    for my $alias (@{$spec->{aliases} || []}) {
        $BY_ALIAS{$alias} = $spec->{name};
    }
}

=head2 all

Returns: list of spec hashrefs, in display order.

=cut

sub all {
    return @SPECS;
}

=head2 aliases

Returns: list of hashrefs C<< { alias => <spelling>, name => <canonical> } >>
for every alias accepted by L<lookup>.

Used by tests to assert no alias shadows a canonical name.

=cut

sub aliases {
    return map { { alias => $_, name => $BY_ALIAS{$_} } } sort keys %BY_ALIAS;
}

=head2 names

Returns: list of canonical setting names, in display order.

=cut

sub names {
    return @ORDER;
}

=head2 lookup

Arguments: $name (string, any case; aliases accepted)
Returns: spec hashref, or undef when unknown

=cut

sub lookup {
    my ($name) = @_;
    return undef unless defined $name && length $name;
    $name = lc $name;
    my $canonical = $BY_NAME{$name} ? $name : $BY_ALIAS{$name};
    return undef unless defined $canonical;
    return $BY_NAME{$canonical};
}

=head2 canonical_name

Arguments: $name (string, any case; aliases accepted)
Returns: canonical spelling, or undef when unknown

=cut

sub canonical_name {
    my ($name) = @_;
    my $spec = lookup($name);
    return $spec ? $spec->{name} : undef;
}

=head2 usage_line

Arguments: $name (canonical or alias)
Returns: "/api set <name> <usage>" plus the value list, or undef

=cut

sub usage_line {
    my ($name) = @_;
    my $spec = lookup($name);
    return undef unless $spec;
    my $line = "/api set $spec->{name} $spec->{usage}";
    $line .= "\n  Valid values: " . join(', ', @{$spec->{values}})
        if $spec->{values};
    return $line;
}

=head2 of_group

Arguments: $group (string)
Returns: list of spec hashrefs in that group

=cut

sub of_group {
    my ($group) = @_;
    return grep { ($_->{group} // '') eq $group } @SPECS;
}

1;

__END__

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

Same as CLIO.

=cut
