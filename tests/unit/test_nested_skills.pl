#!/usr/bin/env perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

# Nested and directory-layout skill discovery.
#
# Regression guard for the failure that sent an agent digging through the
# filesystem: a skill living at .agents/skills/benchmark-model/SKILL.md was
# invisible to skill_load, so the model fell back to `ls` and `sed`.

use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use File::Path qw(make_path);

BEGIN {
    use FindBin qw($RealBin);
    use lib "$RealBin/../../lib";
}

use CLIO::Core::SkillManager;
use CLIO::Core::PromptBuilder;

sub write_file_at {
    my ($path, $content) = @_;
    my (undef, $dir) = File::Spec->splitpath($path);
    make_path($dir) unless -d $dir;
    open my $fh, '>:encoding(UTF-8)', $path or die "Cannot write $path: $!";
    print $fh $content;
    close $fh;
}

sub skill_md {
    my (%args) = @_;
    my $name = $args{name} // '';
    my $desc = $args{description} // 'Test skill';
    my $body = $args{body} // 'Do the thing.';
    my $fm = "---\n";
    $fm .= "name: $name\n" if length $name;
    $fm .= "description: $desc\n";
    $fm .= "---\n\n";
    return $fm . $body . "\n";
}

# Isolated SkillManager: no system skills, no repositories, no user JSON.
sub isolated_manager {
    my (%args) = @_;
    my $tmp = $args{tmp};
    local $ENV{CLIO_SKIP_SYSTEM_SKILLS} = 1;
    return CLIO::Core::SkillManager->new(
        debug                => 0,
        user_skills_file     => File::Spec->catfile($tmp, 'user-skills.json'),
        project_skills_file  => File::Spec->catfile($tmp, 'project', '.clio', 'skills.json'),
        freeform_user_dir    => File::Spec->catfile($tmp, 'user-skills'),
        freeform_project_dir => File::Spec->catfile($tmp, 'project', '.clio', 'skills'),
        agents_skills_dir    => File::Spec->catfile($tmp, 'project', '.agents', 'skills'),
        skip_system_skills   => 1,
    );
}

# ── Gufo case: a skill directory directly under .agents/skills ───────────
{
    my $tmp = tempdir(CLEANUP => 1);
    my $root = File::Spec->catdir($tmp, 'project', '.agents', 'skills');
    write_file_at(
        File::Spec->catfile($root, 'benchmark-model', 'SKILL.md'),
        skill_md(name => 'benchmark-model', description => 'Benchmark a model end to end'),
    );

    my $sm = isolated_manager(tmp => $tmp);

    ok($sm->get_skill('benchmark-model'), 'flat .agents/skills/<name>/SKILL.md is discovered');
    is($sm->get_skill('benchmark-model')->{scope}, 'project',
        '.agents/skills skills load at project scope');

    # A directory named after the skill is its home, not its group. The
    # group is the path above it, so a top-level skill has none.
    is($sm->get_skill('benchmark-model')->{group}, '',
        'top-level skill directory reports no group');
    is($sm->get_skill('benchmark-model')->{description},
        'Benchmark a model end to end', 'frontmatter description is parsed');
}

# ── Nested group layout ──────────────────────────────────────────────────
{
    my $tmp = tempdir(CLEANUP => 1);
    my $root = File::Spec->catdir($tmp, 'project', '.agents', 'skills');
    my $dir  = File::Spec->catdir($root, 'evals', 'benchmark-model');
    write_file_at(
        File::Spec->catfile($dir, 'SKILL.md'),
        skill_md(name => 'benchmark-model', description => 'Benchmark in evals group'),
    );
    write_file_at(File::Spec->catfile($dir, 'references', 'harness.md'), "# Harness\n");
    write_file_at(File::Spec->catfile($dir, 'run.sh'), "#!/bin/sh\necho hi\n");

    my $sm = isolated_manager(tmp => $tmp);
    my $skill = $sm->get_skill('benchmark-model');

    ok($skill, 'nested evals/benchmark-model/SKILL.md is discovered by leaf name');
    is($skill->{group}, 'evals', 'nested skill reports its group');
    is($skill->{alias}, 'evals/benchmark-model', 'nested skill carries its path alias');
    is($skill->{dir}, $dir, 'nested skill reports its directory');

    my @resources = @{$skill->{resources} || []};
    ok(scalar(grep { m{references/harness\.md\z} } @resources),
        'resources list sibling files');
    ok(scalar(grep { m{run\.sh\z} } @resources),
        'resources list sibling scripts');
    ok(!grep({ m{SKILL\.md\z} } @resources),
        'the skill file itself is not a resource');

    # Every reference form the model has actually emitted.
    for my $form ('benchmark-model', 'evals/benchmark-model', 'load:benchmark-model',
                  File::Spec->catfile($dir, 'SKILL.md'), $dir) {
        ok($sm->get_skill($form), "resolves '$form'");
    }

    ok($sm->get_skill('benchmark-model/'), 'trailing slash is tolerated');

    my $by_scope = $sm->list_skills()->{by_scope};
    ok(scalar(grep { $_ eq 'benchmark-model' } @{$by_scope->{project} || []}),
        'nested skill appears in the project scope listing');
}

# ── Nested-only directory is not itself a skill ──────────────────────────
{
    my $tmp = tempdir(CLEANUP => 1);
    my $root = File::Spec->catdir($tmp, 'project', '.agents', 'skills');
    write_file_at(
        File::Spec->catfile($root, 'evals', 'one', 'SKILL.md'),
        skill_md(name => 'one'),
    );
    write_file_at(
        File::Spec->catfile($root, 'evals', 'two', 'SKILL.md'),
        skill_md(name => 'two'),
    );

    my $sm = isolated_manager(tmp => $tmp);
    ok($sm->get_skill('one') && $sm->get_skill('two'), 'siblings in a group both load');
    ok(!$sm->get_skill('evals'), 'the group directory is not registered as a skill');
}

# ── Aliases do not shadow canonical names, tiers still win ───────────────
{
    my $tmp = tempdir(CLEANUP => 1);
    my $agents = File::Spec->catdir($tmp, 'project', '.agents', 'skills');
    my $project = File::Spec->catdir($tmp, 'project', '.clio', 'skills');

    # Same alias path in both roots: .clio/skills must win, because it is
    # loaded later at the same tier.
    write_file_at(
        File::Spec->catfile($agents, 'evals', 'shared', 'SKILL.md'),
        skill_md(name => 'shared', description => 'from agents dir'),
    );
    write_file_at(
        File::Spec->catfile($project, 'evals', 'shared', 'SKILL.md'),
        skill_md(name => 'shared', description => 'from clio dir'),
    );

    my $sm = isolated_manager(tmp => $tmp);
    is($sm->get_skill('shared')->{description}, 'from clio dir',
        '.clio/skills wins over .agents/skills for the same skill');
    ok($sm->get_skill('evals/shared'), 'alias still resolves after the override');
}

# ── Failed loads suggest the right name ──────────────────────────────────
{
    my $tmp = tempdir(CLEANUP => 1);
    my $root = File::Spec->catdir($tmp, 'project', '.agents', 'skills');
    write_file_at(
        File::Spec->catfile($root, 'evals', 'benchmark-model', 'SKILL.md'),
        skill_md(name => 'benchmark-model'),
    );

    my $sm = isolated_manager(tmp => $tmp);
    my $suggestions = $sm->suggest_skill_names('benchmark_modle');
    ok(scalar(grep { $_ eq 'benchmark-model' } @$suggestions),
        'near-miss name suggests benchmark-model');

    my $path_suggestions = $sm->suggest_skill_names('evals/benchmark_model');
    ok(scalar(grep { $_ eq 'benchmark-model' } @$path_suggestions),
        'path-shaped near-miss still suggests the skill');

    is_deeply($sm->suggest_skill_names('zzzzzzzzzz'), [],
        'nothing in common yields no suggestions');
}

# ── Catalog exposes the path for nested skills ───────────────────────────
{
    my $tmp = tempdir(CLEANUP => 1);
    my $root = File::Spec->catdir($tmp, 'project', '.agents', 'skills');
    write_file_at(
        File::Spec->catfile($root, 'evals', 'benchmark-model', 'SKILL.md'),
        skill_md(name => 'benchmark-model', description => 'Benchmark in evals group'),
    );
    write_file_at(
        File::Spec->catfile($root, 'evals', 'benchmark-model', 'references', 'harness.md'),
        "# Harness\n",
    );

    my $sm = isolated_manager(tmp => $tmp);
    my $catalog = $sm->list_skill_catalog();
    my ($entry) = grep { $_->{name} eq 'benchmark-model' } @$catalog;

    ok($entry, 'catalog contains the nested skill');
    is($entry->{alias}, 'evals/benchmark-model', 'catalog entry carries the alias');
    ok(scalar @{$entry->{resources} || []}, 'catalog entry carries resources');
}

# ── add_skill routes to the file the user owns ───────────────────────────
{
    my $tmp = tempdir(CLEANUP => 1);
    my $root = File::Spec->catdir($tmp, 'project', '.agents', 'skills');
    write_file_at(
        File::Spec->catfile($root, 'evals', 'benchmark-model', 'SKILL.md'),
        skill_md(name => 'benchmark-model', description => 'Benchmark in evals group'),
    );

    my $sm = isolated_manager(tmp => $tmp);
    my $blocked = $sm->add_skill('benchmark-model', 'replacement text', scope => 'project');
    ok(!$blocked->{success}, 'add_skill refuses to shadow a directory skill');
    like($blocked->{error}, qr{edit that file directly},
        'the error points at the file instead of a silent overwrite');

    # A markdown skill that add_skill itself wrote is a normal edit.
    my $created = $sm->add_skill('house-style', 'first text', scope => 'project');
    ok($created->{success}, 'add_skill creates a project markdown skill');
    my $edited = $sm->add_skill('house-style', 'second text', scope => 'project');
    ok($edited->{success}, 'add_skill rewrites the file it wrote');
    is($edited->{prompt}{source}, $created->{prompt}{source},
        'the rewrite lands in the same file');
}

done_testing();
