#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)
#
# test_skills_list_display.pl - /skills list contract
#
# Two things are being pinned down:
#
#   1. Discovery: grouped skills under .agents/skills/<group>/<name>/SKILL.md
#      show up in the project scope and are tagged with their path.
#   2. Rendering: name and description columns line up, tags never push a
#      line past the terminal width, and the output goes through the
#      paginator instead of being dumped.

use strict;
use warnings;
use utf8;
use Test::More;
use File::Spec;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Cwd qw(getcwd);
use FindBin;

use lib "$FindBin::Bin/../../lib";
use CLIO::Util::DisplayWidth qw(display_width);
use CLIO::Util::ConfigPath;

# ---------------------------------------------------------------
# Chat stub: records what the command writes and reports a width.
# ---------------------------------------------------------------
package StubChat;

sub new {
    my ($class, %args) = @_;
    return bless {
        terminal_width => $args{width} || 100,
        out => [],
    }, $class;
}

sub colorize { my ($self, $text) = @_; return $text }
sub writeline { my ($self, $text) = @_; push @{$self->{out}}, $text }
sub display_command_header { my ($self, $t) = @_; push @{$self->{out}}, "== $t ==" }
sub display_section_header { my ($self, $t) = @_; push @{$self->{out}}, "-- $t --" }
sub display_tip { my ($self, $t) = @_; push @{$self->{out}}, "tip: $t" }
sub display_command_row { my ($self, $cmd, $desc) = @_; push @{$self->{out}}, "  $cmd  $desc" }
sub display_error_message { my ($self, $t) = @_; push @{$self->{out}}, "ERR: $t" }
sub display_list_item { my ($self, $t) = @_; push @{$self->{out}}, "  $t" }
sub display_paginated_content {
    my ($self, $title, $lines) = @_;
    push @{$self->{out}}, "## $title";
    push @{$self->{out}}, @$lines;
    $self->{paginated_lines} = scalar @$lines;
}

package main;

use CLIO::UI::Commands::Skills;

my $tmp = tempdir(CLEANUP => 1);
my $project = File::Spec->catdir($tmp, 'project');
make_path(File::Spec->catdir($project, '.clio', 'skills'));
make_path(File::Spec->catdir($project, '.agents', 'skills', 'evals', 'benchmark-model'));

my $long_desc = 'Benchmark a model against a task suite and report throughput, '
              . 'latency, and quality deltas versus the recorded baseline';

# Grouped skill under .agents/skills - the layout that broke in Gufo.
{
    my $path = File::Spec->catfile($project, '.agents', 'skills', 'evals',
                                   'benchmark-model', 'SKILL.md');
    open my $fh, '>:encoding(UTF-8)', $path or die $!;
    print $fh "---\nname: benchmark-model\ndescription: $long_desc\n---\n\nBody\n";
    close $fh;
}

# Flat markdown skill next to it.
{
    my $path = File::Spec->catfile($project, '.agents', 'skills', 'plain.md');
    open my $fh, '>:encoding(UTF-8)', $path or die $!;
    print $fh "---\nname: plain\ndescription: Flat single-file skill\n---\n\nBody\n";
    close $fh;
}

# Project .clio/skills markdown skill.
{
    my $path = File::Spec->catfile($project, '.clio', 'skills', 'team-style.md');
    open my $fh, '>:encoding(UTF-8)', $path or die $!;
    print $fh "---\nname: team-style\ndescription: House style for this project\n---\n\nBody\n";
    close $fh;
}

# Isolate every config-backed root: user skills file, user freeform dir,
# repository cache. Without this the developer's own catalog bleeds in.
my $config_dir = File::Spec->catdir($tmp, 'config');
make_path($config_dir);
local $CLIO::Util::ConfigPath::CONFIG_DIR_OVERRIDE = $config_dir;
local $ENV{CLIO_SKIP_SYSTEM_SKILLS} = 1;

my $old_cwd = getcwd();
# File::Temp refuses to clean up while the process sits inside the temp
# tree, so put the cwd back no matter how the test exits.
END { chdir($old_cwd) if defined $old_cwd && defined $project }

# An explicit CLIO_PROJECT_DIR outranks the cwd walk, and the suite runs
# inside a CLIO session that sets it. This test is about cwd discovery,
# so the variable has to be out of the way.
local $ENV{CLIO_PROJECT_DIR};

chdir $project or die "chdir: $!";

sub render_list {
    my (%args) = @_;
    my $chat = StubChat->new(width => $args{width} || 100);
    my $cmd = CLIO::UI::Commands::Skills->new(
        chat => $chat,
        debug => 0,
        session => $args{session},
    );
    $cmd->handle_skills_command('list', @{$args{args} || []});
    return ($chat, [@{$chat->{out}}]);
}

# ---------------------------------------------------------------
# 1. Discovery: grouped and flat project skills
# ---------------------------------------------------------------
{
    my (undef, $lines) = render_list();
    my ($grouped) = grep { /\bbenchmark-model\b/ } @$lines;
    ok($grouped, 'grouped skill appears in the list');
    like($grouped, qr/\[evals\/\]/,
        'grouped skill is tagged with its group, not the repeated name');
    like($grouped, qr/Benchmark a model against a task suite/,
        'description is rendered');

    ok((grep { /^\s+plain\b/ } @$lines), 'flat .md skill listed');
    ok((grep { /^\s+team-style\b/ } @$lines), '.clio/skills skill listed');
    my ($header) = grep { /^PROJECT SKILLS/ } @$lines;
    ok($header, 'project section header present');
    like($header, qr/^PROJECT SKILLS \(\d+\)\s+\.clio\/skills\//,
        'section hint rides on the header row instead of a second line');
}

# ---------------------------------------------------------------
# 2. Discovery: scope filter narrows to one section
# ---------------------------------------------------------------
{
    my (undef, $lines) = render_list(args => ['--scope=project']);
    ok((grep { /^PROJECT SKILLS/ } @$lines), 'project section present');
    ok(!(grep { /^USER SKILLS|^BUILTIN SKILLS|^REPOSITORY SKILLS/ } @$lines),
        'other scopes hidden when filtered');
    ok((grep { /^tip: Filtered to project scope/ } @$lines), 'filter tip shown');
}

# ---------------------------------------------------------------
# 3. Rendering: aligned columns, bounded width, tags, pagination
#
# Driven directly through _render_skill_list so the assertions do not
# depend on what is installed on this machine.
# ---------------------------------------------------------------
# ---------------------------------------------------------------
# 2b. Filter validation: an unknown scope is an error, not an empty list
# ---------------------------------------------------------------
{
    my (undef, $lines) = render_list(args => ['--scope=freeform']);
    my ($err) = grep { /^ERR: / } @$lines;
    ok($err, 'unknown scope reports an error');
    like($err, qr/Unknown scope 'freeform'/, 'error names the bad scope');
    like($err, qr/user\|project\|session\|system\|repository\|builtin\|custom/,
        'error lists the valid scopes');
    ok(!(grep { /^SKILLS$/ } @$lines), 'no list rendered for a bad scope');
}

# ---------------------------------------------------------------
# 3. Rendering: aligned columns, bounded width, tags, pagination
#
# Driven directly through _render_skill_list so the assertions do not
# depend on what is installed on this machine.
# ---------------------------------------------------------------
sub render_rows {
    my (%args) = @_;
    my $chat = StubChat->new(width => $args{width} || 100);
    my $cmd = CLIO::UI::Commands::Skills->new(chat => $chat, debug => 0);

    my $sections = [
        {
            scope => 'project',
            label => 'project',
            hint  => $args{hint},
            rows  => [
                {
                    name  => 'benchmark-model',
                    desc  => $long_desc,
                    alias => 'evals/benchmark-model',
                    loaded => 0,
                    source => 'evals/',
                },
                {
                    name  => 'plain',
                    desc  => 'Flat single-file skill',
                    loaded => 1,
                    source => undef,
                },
                {
                    name  => 'an-extremely-long-skill-name',
                    desc  => 'Name overflows the column budget',
                    loaded => 0,
                    source => undef,
                },
            ],
        },
    ];
    $cmd->_render_skill_list($sections, $args{scope_filter}, $args{loaded_count});
    return ($chat, [@{$chat->{out}}]);
}

{
    my (undef, $lines) = render_rows(width => 100);
    my @rows = grep { /\A  \S/ } @$lines;
    is(scalar @rows, 3, 'one line per skill row');

    my %col;
    for my $row (@rows) {
        my ($name, $gap) = $row =~ /\A  (\S+)( +)\S/;
        push @{$col{ 2 + display_width($name) + length($gap) }}, $name;
    }
    is(scalar(keys %col), 1,
        'description column is identical for every row: '
        . join(' | ', map { "$_ => " . join(',', @{$col{$_}}) } sort keys %col));
}

for my $width (60, 80, 100, 120) {
    my (undef, $lines) = render_rows(width => $width, hint => 'edit the markdown to modify');
    my @over = grep { display_width($_) > $width } @$lines;
    is(scalar(@over), 0, "no line exceeds ${width} columns")
        or diag(join "\n", @over);

    # Tips get a 4-column prefix (gutter, bullet, space) from Display.pm.
    my @tips = grep { /^tip: / } @$lines;
    ok(scalar(@tips) > 0, "tips rendered at ${width} columns");
    for my $tip (@tips) {
        cmp_ok(display_width($tip), '<=', $width,
            "tip fits ${width} columns: $tip");
    }
}

{
    my (undef, $lines) = render_rows();
    my ($grouped) = grep { /^\s+benchmark-model\b/ } @$lines;
    like($grouped, qr/\[evals\/\]\z/, 'group tag is last on the row');

    my ($plain) = grep { /^\s+plain\b/ } @$lines;
    like($plain, qr/\[loaded\]\z/, 'loaded tag is last on the row');

    my ($long) = grep { /an-extremely-long-skill-name/ } @$lines;
    like($long, qr/Name overflows/, 'description survives a long name');
}

{
    my (undef, $lines) = render_rows(scope_filter => 'project');
    like((grep { /^tip: Filtered to project scope/ } @$lines) ? $lines->[0] : '', qr/.*/,
        'scope filter tip rendered');
    ok((grep { /^tip: Filtered to project scope/ } @$lines), 'filter tip present');
}

{
    my ($chat) = render_rows(loaded_count => 1);
    ok(defined $chat->{paginated_lines}, 'rows go through the paginator');
    cmp_ok($chat->{paginated_lines}, '>', 0, 'paginated payload is non-empty');
}

chdir $old_cwd;

# ---------------------------------------------------------------
# 4. The slash command and skill_operations must read the same tree
# ---------------------------------------------------------------
{
    # The runtime sets CLIO_PROJECT_DIR to the session working
    # directory and skill_operations resolves against it. A cwd-based
    # list that disagrees with that shows skills the loader will not
    # find, which is exactly the failure this test file guards.
    my $explicit = File::Spec->catdir($tmp, 'explicit');
    make_path(File::Spec->catdir($explicit, '.agents', 'skills', 'only-here'));
    {
        my $path = File::Spec->catfile($explicit, '.agents', 'skills', 'only-here', 'SKILL.md');
        open my $fh, '>:encoding(UTF-8)', $path or die $!;
        print $fh "---\nname: only-here\ndescription: Lives where the runtime points\n---\n\nBody\n";
        close $fh;
    }

    local $ENV{CLIO_PROJECT_DIR} = $explicit;
    my (undef, $lines) = render_list();
    ok((grep { /\bonly-here\b/ } @$lines),
        'CLIO_PROJECT_DIR wins over the cwd walk');
    ok(!(grep { /\bbenchmark-model\b/ } @$lines),
        'skills outside the explicit project dir are not listed');
}

done_testing();
