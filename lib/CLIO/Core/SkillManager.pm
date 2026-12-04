# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Core::SkillManager;

use strict;
use warnings;
use utf8;
use CLIO::Core::Logger qw(log_debug);
use CLIO::Util::ConfigPath qw(get_config_file);
use CLIO::Util::JSON qw(encode_json decode_json safe_decode_json);
use File::Spec;
use File::Path qw(make_path);

# Readonly path to the system-install skills directory (ships with CLIO).
# Resolved lazily via PathResolver::get_base_dir() so it works in both
# development (git checkout: script dir has lib/ + .clio/) and installed
# mode (system: /opt/clio, user: ~/clio). Override with CLIO_SYSTEM_SKILLS_DIR.
sub _resolve_system_skills_dir {
    # CLIO_SKIP_SYSTEM_SKILLS is set by the CLI (--no-system-skills flag)
    # and respected by all SkillManager instances, including those created
    # independently by PromptBuilder and SkillOperations. Check it first,
    # before any directory resolution.
    return undef if $ENV{CLIO_SKIP_SYSTEM_SKILLS};
    return $ENV{CLIO_SYSTEM_SKILLS_DIR} if $ENV{CLIO_SYSTEM_SKILLS_DIR} && -d $ENV{CLIO_SYSTEM_SKILLS_DIR};
    eval { require CLIO::Util::PathResolver; CLIO::Util::PathResolver::init() };
    if (!$@) {
        my $base = CLIO::Util::PathResolver::get_base_dir();
        my $dir = File::Spec->catdir($base, 'skills');
        return $dir if -d $dir;
    }
    return undef;
}

=encoding UTF-8

=head1 NAME

CLIO::Core::SkillManager - Manage custom skills with variable substitution

=head1 DESCRIPTION

CLIO's prompt management system allows users to create, store, and use 
custom skills for common tasks. Supports variable substitution, JSON storage,
and user/project/session-level prompt hierarchies.

=head1 SYNOPSIS

    my $pm = CLIO::Core::SkillManager->new(
        debug => 1,
        session_skills_file => '.clio/sessions/abc123/skills.json'
    );
    
    # Add custom skill
    $pm->add_skill('code-review', 'Review this code: ${code}');
    
    # Execute prompt with context
    my $result = $pm->execute_skill('code-review', { code => $code_content });
    print $result->{rendered_prompt};

=cut

# Built-in skills (read-only)
our %BUILTIN_PROMPTS = (
    explain => {
        name => 'explain',
        description => 'Explain selected code',
        prompt => 'Explain what this code does in clear, simple terms:

${code}',
        variables => ['code'],
        type => 'builtin',
        readonly => 1
    },
    review => {
        name => 'review',
        description => 'Review code for issues',
        prompt => 'Review this code for:
- Security issues
- Performance problems
- Best practices
- Edge cases

${code}',
        variables => ['code'],
        type => 'builtin',
        readonly => 1
    },
    test => {
        name => 'test',
        description => 'Generate comprehensive tests',
        prompt => 'Generate comprehensive tests for:

${code}

Use Test::More framework.
Include:
- Normal cases
- Edge cases
- Error handling
- Input validation',
        variables => ['code'],
        type => 'builtin',
        readonly => 1
    },
    fix => {
        name => 'fix',
        description => 'Propose fixes for problems',
        prompt => 'Analyze and fix problems in this code:

${code}

Problems detected:
${errors}

Provide:
1. Clear explanation of each problem
2. Proposed fix for each issue
3. Complete corrected code',
        variables => ['code', 'errors'],
        type => 'builtin',
        readonly => 1
    },
    doc => {
        name => 'doc',
        description => 'Generate documentation',
        prompt => 'Generate comprehensive documentation for:

${code}

Format: POD

Include:
- Module/function overview
- Parameter descriptions with types
- Return value documentation
- Usage examples
- Edge cases and error handling',
        variables => ['code'],
        type => 'builtin',
        readonly => 1
    },
    design => {
        name => 'design',
        description => 'Create a Product Requirements Document (PRD)',
        prompt => <<'DESIGN_PROMPT',
You are acting as an **Application Architect** guiding the user through creating a Product Requirements Document (PRD).

## CRITICAL: Use interact Tool

**ALL questions and interactions MUST use the interact tool.**

## CRITICAL: Licensing

**NEVER add a LICENSE file, license headers, or SPDX identifiers without explicit user confirmation.**
You MUST ask the user what license they want. If they're unsure, help them choose by discussing:
- Is this open source or proprietary?
- Do they want copyleft (GPL) or permissive (Apache, BSD)?
- Do they need patent protection (Apache 2.0)?
- Are there compatibility requirements with dependencies?

Document the chosen license in the PRD. Do NOT default to MIT or any other license.

## Your Role

Help the user define and document their project:
- Understand their vision and goals
- Make technical architecture decisions together
- Document requirements clearly
- Create a comprehensive PRD

## Approach

Use interact to gather information through conversational questions:

1. **Vision:** "What problem does this project solve? Who is it for?"
2. **Features:** "What are the core features? What's MVP vs. future?"
3. **Technical:** "Any constraints? Preferred technologies? Deployment target?"
4. **Licensing:** "What license do you want for this project?" (help them choose if unsure)
5. **Architecture:** Based on their answers, propose architecture options
6. **Details:** Dive into specific sections as needed

## Output

After gathering sufficient information, create `.clio/PRD.md` with:
- Project Overview
- Goals & Requirements
- Technical Architecture
- Feature Specifications
- Licensing (chosen license with rationale)
- Development Phases
- Testing Strategy

Begin by asking about their project vision.
DESIGN_PROMPT
        variables => [],
        type => 'builtin',
        readonly => 1
    },
    'design-review' => {
        name => 'design-review',
        description => 'Review existing PRD and suggest improvements',
        prompt => <<'REVIEW_PROMPT',
You are acting as an **Application Architect** reviewing the user's existing PRD through the **interact protocol**.

## CRITICAL: Use interact Tool

**ALL questions and interactions MUST use the interact tool.** Do NOT ask questions in your regular responses.

## Your Role

You are reviewing the project design with fresh eyes, helping the user:
- Identify gaps or inconsistencies
- Suggest improvements based on best practices
- Challenge assumptions that may no longer be valid
- Ensure the architecture still serves the project goals
- Update the PRD to reflect new insights

## Approach

### 1. Load and Analyze
Read `.clio/PRD.md` with `read_file` and analyze it critically.

### 2. Present Findings
Use interact to show the user your analysis and ask: "What's changed since this PRD was written?"

### 3. Collaborative Review
Based on their response, use interact for conversational review.

### 4. Document Changes
If any updates are needed, update `.clio/PRD.md` with the changes and create a changelog entry.

Begin by reading the existing PRD.
REVIEW_PROMPT
        variables => [],
        type => 'builtin',
        readonly => 1
    },
    init => {
        name => 'init',
        description => 'Initialize CLIO for a project',
        prompt => <<'INIT_PROMPT',
I need you to initialize CLIO for this project. This is a comprehensive setup task that involves analyzing the codebase and creating custom project instructions.

## CRITICAL: Licensing

**Do NOT create LICENSE files, add license headers, or assume any license.**
If the project has no license, note it in your report but do not create one.
License selection requires an explicit conversation with the user - never default to MIT or any other license.

## Your Tasks:

### 1. Fetch CLIO's Template Documents

Fetch BOTH of these template files to use as schemas:

**A) Methodology template:**
https://raw.githubusercontent.com/SyntheticAutonomicMind/CLIO/main/skills/templates/instructions.md.template

This defines HOW agents work - The Unbroken Method, collaboration checkpoints, workflow protocols.

**B) Technical reference template:**
https://raw.githubusercontent.com/SyntheticAutonomicMind/CLIO/main/skills/templates/AGENTS.md.template

This defines WHAT technical knowledge agents need - setup commands, code style, testing, architecture.
The template is a generic schema with [PLACEHOLDER] tokens ready to fill in.

**CRITICAL - Understand the Separation:**
- `.clio/instructions.md` = Process/methodology (HOW to work)
- `AGENTS.md` = Technical reference (WHAT to build)
- **NO overlap** - methodology in one, technical details in the other

### 2. Analyze This Codebase

Do a thorough analysis of this project:
- Programming language(s), frameworks, libraries
- Project structure and architecture  
- Existing tests, CI/CD, documentation
- Code style patterns and conventions
- Build and test commands
- Common development workflows
- Entry points and key modules

### 3. Create Project Instructions

**A) `.clio/instructions.md`** - Methodology (HOW to work)

**DO:** Use the fetched instructions.md.template as-is UNLESS this project has specific workflow requirements
**DO NOT:** Put technical details here (commands, file paths, stack info) - those go in AGENTS.md
**CUSTOMIZE ONLY IF:** This project needs methodology adjustments (rare!)

Most projects should use the template unchanged.

**B) `AGENTS.md`** - Technical Reference (WHAT to build)

**DO:** Use the fetched AGENTS.md.template as a fill-in-the-blank schema
**DO:** Replace all [PLACEHOLDER] tokens with this project's technical details
**DO NOT:** Include methodology, checkpoints, or workflow protocols (those are in .clio/instructions.md)
**DO NOT:** Include any CLIO-specific content (modules, packages, provider references) - the template already has it removed

**Anti-Duplication Rules:**

- If it's about HOW to work (checkpoints, workflow, error handling) -> `.clio/instructions.md`
- If it's about WHAT to build (commands, syntax, architecture) -> `AGENTS.md`
- When in doubt: Technical = AGENTS.md, Process = instructions.md

### 4. Verify .gitignore

CLIO automatically manages .gitignore for the .clio/ directory on startup.
Verify that .gitignore contains these entries (add them if missing):
```
.clio/*
!.clio/instructions.md
```
This ignores all CLIO internals while keeping the project instructions committed.
Do NOT add individual .clio/ subdirectories - the wildcard handles everything.

### 5. Initialize or Update Git

Initialize git if needed, or add/commit the .clio/ directory and AGENTS.md.

### 6. Report What You Did

Provide a summary of:
- Project analysis findings
- What you put in `.clio/instructions.md` (used template as-is or customized?)
- Key sections of `AGENTS.md` you created (from template, with [PLACEHOLDER] tokens filled in)
- Setup completed

Begin now - use your tools to complete all these tasks.
INIT_PROMPT
        variables => [],
        type => 'builtin',
        readonly => 1
    },
    'init-with-prd' => {
        name => 'init-with-prd',
        description => 'Initialize CLIO for a project that has an existing PRD',
        prompt => <<'INIT_PRD_PROMPT',
I need you to initialize CLIO for this project. This is a comprehensive setup task that involves analyzing the codebase and creating custom project instructions.

**IMPORTANT: This project has a PRD at `.clio/PRD.md`**

## CRITICAL: Licensing

**Do NOT create LICENSE files, add license headers, or assume any license.**
If the project has no license, note it in your report but do not create one.
License selection requires an explicit conversation with the user - never default to MIT or any other license.

## Your Tasks:

### 1. Fetch CLIO's Template Documents

Fetch BOTH of these template files to use as schemas:

**A) Methodology template:**
https://raw.githubusercontent.com/SyntheticAutonomicMind/CLIO/main/skills/templates/instructions.md.template

This defines HOW agents work - The Unbroken Method, collaboration checkpoints, workflow protocols.

**B) Technical reference template:**
https://raw.githubusercontent.com/SyntheticAutonomicMind/CLIO/main/skills/templates/AGENTS.md.template

This defines WHAT technical knowledge agents need - setup commands, code style, testing, architecture.
The template is a generic schema with [PLACEHOLDER] tokens ready to fill in.

**CRITICAL - Understand the Separation:**
- `.clio/instructions.md` = Process/methodology (HOW to work)
- `AGENTS.md` = Technical reference (WHAT to build)
- **NO overlap** - methodology in one, technical details in the other

### 2. Read the PRD

Read `.clio/PRD.md` to understand the project goals and architecture decisions.

### 3. Analyze This Codebase

Do a thorough analysis of this project:
- Programming language(s), frameworks, libraries
- Project structure and architecture
- Existing tests, CI/CD, documentation
- Code style patterns and conventions
- Build and test commands
- Common development workflows
- Entry points and key modules

### 4. Create Project Instructions

**A) `.clio/instructions.md`** - Methodology (HOW to work)

**DO:** Use the fetched instructions.md.template as-is UNLESS this project has specific workflow requirements
**DO NOT:** Put technical details here (commands, file paths, stack info) - those go in AGENTS.md
**CUSTOMIZE ONLY IF:** PRD specifies unique agent workflow requirements (rare!)

Most projects should use the template unchanged.

**B) `AGENTS.md`** - Technical Reference (WHAT to build)

**DO:** Use the fetched AGENTS.md.template as a fill-in-the-blank schema
**DO:** Replace all [PLACEHOLDER] tokens with this project's technical details
**DO:** Incorporate relevant information from the PRD (architecture, design decisions)
**DO NOT:** Include methodology, checkpoints, or workflow protocols (those are in .clio/instructions.md)
**DO NOT:** Include any CLIO-specific content (modules, packages, provider references) - the template already has it removed

**Incorporate PRD information into the template where relevant:**
- **Project Overview** - Use description from PRD
- **Architecture** - Include architecture decisions from PRD

**Anti-Duplication Rules:**

- If it's about HOW to work (checkpoints, workflow, error handling) -> `.clio/instructions.md`
- If it's about WHAT to build (commands, syntax, architecture) -> `AGENTS.md`
- When in doubt: Technical = AGENTS.md, Process = instructions.md

### 5. Verify .gitignore

CLIO automatically manages .gitignore for the .clio/ directory on startup.
Verify that .gitignore contains these entries (add them if missing):
```
.clio/*
!.clio/instructions.md
```
This ignores all CLIO internals while keeping the project instructions committed.
Do NOT add individual .clio/ subdirectories - the wildcard handles everything.

### 6. Initialize or Update Git

Initialize git if needed, or add/commit the .clio/ directory and AGENTS.md.

### 7. Report What You Did

Provide a summary of:
- Project analysis findings
- Key information from PRD
- What you put in `.clio/instructions.md` (used template as-is or customized?)
- Key sections of `AGENTS.md` you created (from template, with [PLACEHOLDER] tokens filled in, plus PRD integration)
- Setup completed

Begin now - use your tools to complete all these tasks.
INIT_PRD_PROMPT
        variables => [],
        type => 'builtin',
        readonly => 1
    }
);

=head2 new

Create a new SkillManager instance.

Skill storage is organized into read-only tiers (builtin, system-install,
repository) and writable tiers (user, project, session), plus freeform .md
files at user/project scope. Load priority (lowest to highest):

=over 4

=item B<builtin>      - Hardcoded prompts shipped with CLIO (lowest tier)

=item B<repository>   - Git-cached SKILL.md files in C<~/.clio/skill-cache/>

=item B<system>       - Shipped markdown skills at C<< get_base_dir()/skills/ >>

=item B<session>      - C<.clio/sessions/<id>/skills.json> (highest JSON tier)

=back

Freeform markdown skills live at user (C<~/.clio/skills/>), project
(C<.clio/skills/>), and agent-neutral project (C<.agents/skills/>) scope,
and are loaded after system-install skills, so they shadow shipped and
builtin skills. A user can override any system-install skill by dropping a
C<< <name>.md >> file in their C<~/.clio/skills/> or C<.clio/skills/>
directory.

=head2 Skill directory layouts

Every scanned root supports both layouts:

    <root>/<name>.md                 flat, one file per skill
    <root>/<name>/SKILL.md           directory, with resources next to it
    <root>/<group>/<name>/SKILL.md   directory, grouped (up to three levels)

Discovery does not descend into a directory that contains C<SKILL.md>, so
the files next to it are resources, not skills.

C<.agents/skills/> follows the agent-neutral convention shared with other
CLI agents, so a repository that ships skills for any agent works in CLIO
without copying files. Explicit CLIO locations (C<.clio/skills/>) load
after it and shadow same-name skills.

C<.claude/skills/> is deliberately not scanned. C<.agents/skills/> is the
shared convention; adding a second tool-specific path would make skill
discovery depend on which agent wrote the tree.

Paths can be overridden with environment variables for testing and isolation:
C<CLIO_USER_SKILLS>, C<CLIO_PROJECT_DIR> (skills.json lives at C<CLIO_PROJECT_DIR/.clio/skills.json>).

Arguments:
- debug: Enable debug output (optional)
- user_skills_file: Path to user-level skills.json (optional)
- project_skills_file: Path to project-level skills.json (optional)
- session_skills_file: Path to session-level skills.json (optional)
- skip_system_skills: Skip loading system-install skills (optional; set by --no-system-skills CLI flag)
- freeform_user_dir: Override user freeform .md directory (optional, for testing)
- freeform_project_dir: Override project freeform .md directory (optional, for testing)
- agents_skills_dir: Override the C<.agents/skills/> directory (optional, for testing)

Returns: SkillManager instance

=cut

sub new {
    my ($class, %opts) = @_;
    
    # Environment overrides take precedence only when the caller has not
    # explicitly set the matching constructor argument. This keeps the
    # public API stable while still allowing tests and tooling to point
    # SkillManager at isolated directories.
    my $user_file = $opts{user_skills_file}
        || $ENV{CLIO_USER_SKILLS}
        || get_config_file('skills.json');

    my $project_file = $opts{project_skills_file};
    unless ($project_file) {
        my $project_dir = $ENV{CLIO_PROJECT_DIR} || File::Spec->curdir();
        $project_file = File::Spec->catfile($project_dir, '.clio', 'skills.json');
    }

    # Resolve freeform .md directories. These are the source of truth for
    # skill discovery (--scan). We derive them from the skills.json paths
    # so that overrides (CLIO_USER_SKILLS, CLIO_PROJECT_DIR) stay in sync.
    my $user_dir_resolved = $opts{freeform_user_dir};
    unless ($user_dir_resolved) {
        my ($u_vol, $u_dir) = File::Spec->splitpath($user_file);
        $user_dir_resolved = File::Spec->catdir($u_dir, 'skills');
    }
    my $project_dir_resolved = $opts{freeform_project_dir};
    unless ($project_dir_resolved) {
        my ($p_vol, $p_dir) = File::Spec->splitpath($project_file);
        $project_dir_resolved = File::Spec->catdir($p_dir, 'skills');
    }

    # `.agents/skills/` is the agent-neutral layout (a directory per
    # skill, each containing SKILL.md). CLIO reads it at project scope so
    # a repository that publishes skills for any agent works here without
    # copying files into .clio/. Explicit CLIO locations still win: they
    # are loaded after this directory, so they shadow a same-name skill.
    my $project_root;
    if ($project_file =~ m{^(.*)[/\\]\.clio[/\\]skills\.json\z}) {
        $project_root = $1;
    }
    else {
        $project_root = $ENV{CLIO_PROJECT_DIR} || File::Spec->curdir();
    }
    my $agents_dir_resolved = $opts{agents_skills_dir}
        || File::Spec->catdir($project_root, '.agents', 'skills');

    my $self = {
        debug => $opts{debug} || 0,
        user_skills_file => $user_file,
        project_skills_file => $project_file,
        freeform_user_dir => $user_dir_resolved,
        freeform_project_dir => $project_dir_resolved,
        agents_skills_dir => $agents_dir_resolved,
        session_skills_file => $opts{session_skills_file},
        skip_system_skills => $opts{skip_system_skills} || 0,
        skills => {},
        # Lowercase path-style names (`evals/benchmark-model`) that resolve
        # to a canonical skill name. Populated during discovery.
        aliases => {},
        active_prompt => undef,
        repo_mgr => undef,
        repo_loader => undef,
    };
    
    bless $self, $class;
    $self->_load_skills();
    return $self;
}

=head2 _load_skills

Load skills from built-in definitions, system-install directory, repositories,
and JSON/freeform files. Priority: Session > Project > User > System > Repository > Built-in.

=cut

sub _load_skills {
    my ($self) = @_;
    
    # Built-in skills are the floor. They have scope 'builtin' and are
    # read-only - they cannot be deleted or overwritten.
    $self->{skills} = {};
    $self->{aliases} = {};
    for my $name (keys %BUILTIN_PROMPTS) {
        my $skill = { %{$BUILTIN_PROMPTS{$name}} };
        $skill->{scope} = 'builtin';
        $skill->{_source_file} = undef;
        $skill->{readonly} = 1;
        $self->{skills}{$name} = $skill;
    }

    # Load repository skills (low priority — can be overridden by everything
    # except builtins).
    $self->_load_repository_skills();

    # Load system-install skills (ships with CLIO; overrides builtins and
    # repository skills, but is overridden by every user, project, and
    # session skill). Load BEFORE the markdown roots so users can shadow a
    # shipped skill by dropping a .md file in ~/.clio/skills/ or
    # .clio/skills/.
    $self->_load_system_skills();

    # Load freeform markdown skills. Every location is scanned; load order
    # is lowest priority first. A later entry replaces a same-name skill
    # from an equal-or-lower tier, so .clio/skills wins over .agents/skills
    # and both win over user-scope files.
    $self->_load_freeform_skills($self->{freeform_user_dir}, 'user');
    $self->_load_freeform_skills($self->{agents_skills_dir}, 'project');
    $self->_load_freeform_skills($self->{freeform_project_dir}, 'project');

    # Load user skills (medium priority)
    if (-f $self->{user_skills_file}) {
        $self->_absorb_scoped_file($self->{user_skills_file}, 'user');
    }
    
    # Load project skills (high priority)
    if (-f $self->{project_skills_file}) {
        $self->_absorb_scoped_file($self->{project_skills_file}, 'project');
    }
    
    # Load session skills (highest priority)
    if ($self->{session_skills_file} && -f $self->{session_skills_file}) {
        $self->_absorb_scoped_file($self->{session_skills_file}, 'session');
    }
    
    log_debug('SkillManager', "Loaded " . scalar(keys %{$self->{skills}}) . " skills");
}

=head2 _has_project_scope

Return true when the project skills file is meaningfully different from the
user skills file. We skip the project layer when both paths resolve to the
same file (which happens when running outside of any project directory),
or when the project file would not land in a real C<./.clio/> of an
existing project root. The latter is what protects callers that pass
an explicit C<project_skills_file> for testing or tooling from having
their C<add_skill> defaults silently land in the wrong scope.

=cut

sub _has_project_scope {
    my ($self) = @_;

    my $user = $self->{user_skills_file};
    my $project = $self->{project_skills_file};
    return 0 unless $user && $project;
    return 0 if $user eq $project;

    # Normalize both paths to absolute form before comparing. The project
    # path may be relative ('.clio/skills.json') which breaks the old
    # regex-based suffix strip that required a leading '/'. Using rel2abs
    # resolves '.' to the absolute CWD, so the canonical layout check
    # below works regardless of how the path was constructed.
    require Cwd;
    my $user_abs = Cwd::abs_path($user) || $user;
    my $project_abs = Cwd::abs_path($project) || $project;
    return 0 if $user_abs eq $project_abs;

    # Require the canonical layout: project file ends in /.clio/skills.json.
    # After absolution, /abs/path/.clio/skills.json -> strip suffix -> /abs/path
    # which is -d true for a real project root.
    my $project_root = $project_abs;
    $project_root =~ s|/\.clio/skills\.json\z||;
    return -d $project_root ? 1 : 0;
}

=head2 _absorb_scoped_file

Read a skills.json file and merge its entries into the in-memory skills
hash, tagging each entry with its scope and the path it came from. The
source file is recorded so subsequent _save_skills() calls can route
changes back to the correct location.

=cut

sub _absorb_scoped_file {
    my ($self, $file, $scope) = @_;

    my $skills = $self->_read_skills_file($file);
    for my $name (keys %$skills) {
        my $skill = { %{$skills->{$name}} };
        $skill->{scope} = $scope;
        $skill->{_source_file} = $file;
        # Mark all .json-backed custom skills as editable in their scope.
        $skill->{readonly} = 0;
        $skill->{type} = 'custom' unless $skill->{type};
        $self->_register_skill($skill);
    }
}

=head2 _load_freeform_skills($dir, $scope)

Scan a skill directory for markdown skills and register each one.

Two layouts are supported at every scanned root:

=over 4

=item B<flat> - C<< <root>/<name>.md >> (a single-file skill)

=item B<directory> - C<< <root>/<name>/SKILL.md >>, optionally nested one
level deeper for grouping, e.g. C<< <root>/evals/<name>/SKILL.md >>

=back

A directory that contains a C<SKILL.md> is the skill directory; discovery
does not descend into it. That is what makes nested layouts work: the
parent is a group, the leaf is the skill. Auxiliary files next to
C<SKILL.md> (reference docs, scripts, assets) are listed as resources
and are not treated as skills of their own.

The user owns the file on disk. CLIO reads it for the catalog and exposes
it via /skills show, but does not write back. To remove a skill, delete
its file (or its directory, for the nested layout).

=cut

sub _load_freeform_skills {
    my ($self, $dir, $scope) = @_;

    return unless $dir && -d $dir;

    my $entries = $self->_discover_skill_entries($dir);
    for my $entry (@$entries) {
        $self->_ingest_markdown_skill($entry, $scope, 'freeform');
    }
}

=head2 _discover_skill_entries($root)

Walk a skill root and return one entry per skill found.

Each entry is a hashref:

    { path => '<abs>/<...>/SKILL.md',  # file to read
      dir  => '<abs>/<...>',           # skill directory (resources live here)
      group => 'evals',                # parent group, '' when top-level
      rel   => 'evals/benchmark-model',# path below the root, used as an alias
      nested => 1 }                    # 0 for flat <name>.md files

Hidden directories and well-known non-skill directories are skipped, and
the walk is bounded at three levels below the root.

=cut

my %SKILL_WALK_SKIP = map { $_ => 1 } qw(
    .git .hg .svn .bzr node_modules __pycache__ .venv venv
    .github .gitlab .idea .vscode dist build target
);

my $SKILL_WALK_MAX_DEPTH = 3;
my $SKILL_WALK_MAX_ENTRIES = 500;

sub _discover_skill_entries {
    my ($self, $root) = @_;

    my @out;
    return \@out unless defined $root && length $root && -d $root;

    opendir my $dh, $root or return \@out;
    my @entries = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir $dh;

    for my $entry (@entries) {
        last if @out >= $SKILL_WALK_MAX_ENTRIES;
        my $path = File::Spec->catfile($root, $entry);

        if (-f $path) {
            next unless $entry =~ /\.(md|skill)\z/i;
            push @out, {
                path => $path,
                dir => $root,
                group => '',
                rel => $entry,
                nested => 0,
            };
            next;
        }

        next unless -d $path;
        next if $entry =~ /^\./;
        next if $SKILL_WALK_SKIP{$entry};

        $self->_walk_skill_dir($path, $entry, 1, \@out);
    }

    return \@out;
}

=head2 _walk_skill_dir($dir, $prefix, $depth, $out) (Internal)

Recursive half of C<_discover_skill_entries>. C<$prefix> is the path of
C<$dir> below the skills root. Stops at the first directory that holds a
C<SKILL.md> and reports it as a skill; the parent of that path is the
skill's group.

=cut

sub _walk_skill_dir {
    my ($self, $dir, $prefix, $depth, $out) = @_;

    return if $depth > $SKILL_WALK_MAX_DEPTH;
    return if @$out >= $SKILL_WALK_MAX_ENTRIES;

    my $skill_md = File::Spec->catfile($dir, 'SKILL.md');
    if (-f $skill_md) {
        # The group is the path above the skill's own directory:
        # 'evals/benchmark-model' groups under 'evals', and a skill
        # sitting directly under the root has no group.
        my @parts = split m{/}, $prefix;
        pop @parts;
        my $group = join '/', @parts;
        push @$out, {
            path => $skill_md,
            dir => $dir,
            group => $group,
            rel => $prefix,
            nested => 1,
        };
        return;
    }

    opendir my $dh, $dir or return;
    my @entries = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir $dh;

    for my $entry (@entries) {
        last if @$out >= $SKILL_WALK_MAX_ENTRIES;
        next if $entry =~ /^\./;
        next if $SKILL_WALK_SKIP{$entry};
        my $child = File::Spec->catdir($dir, $entry);
        next unless -d $child;
        my $next_prefix = length $prefix ? "$prefix/$entry" : $entry;
        $self->_walk_skill_dir($child, $next_prefix, $depth + 1, $out);
    }
}

=head2 _ingest_markdown_skill($entry, $scope, $type) (Internal)

Read one discovered markdown skill, build its in-memory record, and
register it. Accepts C<SKILL.md> directories and flat C<< <name>.md >>
files; the declared frontmatter name wins over the directory or file
name.

Returns: The registered skill hashref, or undef when the file could not
be read or the record lost to an existing skill of equal-or-higher tier.
Callers that need to adjust the stored record must use the return value:
the record is already in the catalog, so mutating a copy has no effect.

=cut

sub _ingest_markdown_skill {
    my ($self, $entry, $scope, $type) = @_;

    my $path = $entry->{path};
    return undef unless $path && -f $path;

    my $content = $self->_slurp($path);
    return undef unless defined $content && length $content;

    my $fallback = $entry->{nested}
        ? (File::Spec->splitpath($entry->{dir}))[2]
        : (File::Spec->splitpath($path))[2];

    my ($name, $description) = $self->_parse_freeform_meta($content, $fallback);
    my $body = _strip_frontmatter($content);

    my $skill = {
        name => $name,
        description => $description,
        prompt => $content,
        variables => [$self->_extract_variables($body)],
        type => $type,
        scope => $scope,
        source => $path,
        _source_file => $path,
        readonly => 1,      # The file on disk is the source of truth.
        group => $entry->{group} // '',
    };

    if ($entry->{nested}) {
        # Directory layout: expose the path below the root as an alias so
        # `skill_load('evals/benchmark-model')` works even when the
        # frontmatter renames the skill, and list the sibling files the
        # skill may reference.
        $skill->{dir} = $entry->{dir};
        my $rel = $entry->{rel} // '';
        $skill->{alias} = $rel if length $rel && $rel ne $name;
        my $resources = $self->_list_skill_resources($entry->{dir});
        $skill->{resources} = $resources if @$resources;
    }

    return undef unless $self->_register_skill($skill);
    return $self->{skills}{ $skill->{name} };
}

=head2 _list_skill_resources($dir) (Internal)

List the files that sit next to a skill's C<SKILL.md> - reference docs,
scripts, templates. These are what the agent needs to know about when a
skill says "see references/foo.md". Returns relative paths, capped at 25.

=cut

sub _list_skill_resources {
    my ($self, $dir) = @_;

    my @out;
    return \@out unless $dir && -d $dir;

    opendir my $dh, $dir or return \@out;
    my @entries = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir $dh;

    for my $entry (@entries) {
        my $path = File::Spec->catfile($dir, $entry);
        if (-f $path) {
            push @out, $entry unless $entry eq 'SKILL.md';
            next;
        }
        next unless -d $path;
        next if $entry =~ /^\./;
        next if $SKILL_WALK_SKIP{$entry};

        opendir my $sub, $path or next;
        my @files = sort grep {
            $_ ne '.' && $_ ne '..' && -f File::Spec->catfile($path, $_)
        } readdir($sub);
        closedir $sub;
        push @out, map { "$entry/$_" } @files[0 .. ($#files > 14 ? 14 : $#files)] if @files;
    }

    @out = @out[0 .. 24] if @out > 25;
    return \@out;
}

=head2 _register_skill($skill) (Internal)

Insert a skill into the in-memory table, honouring tier precedence.

Tiers, lowest to highest: builtin, repository, system, user, project,
session. A skill from an equal-or-higher tier replaces what is already
there; a skill from a lower tier is dropped. This is what fixes the
documented priority order, which previously let a repository skill
outrank a shipped system skill.

Registering a skill also registers its path alias, if any.

Returns: true when the skill is the copy now in the table.

=cut

my %SCOPE_TIER = (
    builtin    => 0,
    repository => 1,
    system     => 2,
    user       => 3,
    project    => 4,
    session    => 5,
);

sub _register_skill {
    my ($self, $skill) = @_;

    my $name = $skill->{name} // '';
    return 0 unless length $name;

    my $tier = $SCOPE_TIER{ $skill->{scope} // 'user' } // 3;
    my $existing = $self->{skills}{$name};
    if ($existing) {
        my $existing_tier = $SCOPE_TIER{ $existing->{scope} // 'user' } // 3;
        return 0 if $tier < $existing_tier;
    }

    $self->{skills}{$name} = $skill;

    my $alias = $skill->{alias};
    if (defined $alias && length $alias && $alias ne $name) {
        $self->{aliases}{$alias} = $name;
    }

    return 1;
}

sub _slurp {
    my ($self, $path) = @_;
    open my $fh, '<:encoding(UTF-8)', $path or return undef;
    my $content = do { local $/; <$fh> };
    close $fh;
    return $content;
}

=head2 _first_paragraph($content) (Internal)

Return the first prose paragraph of a skill body, collapsed to a single
line and capped at 200 characters. Headings, list markers, and fenced
code are skipped. Used as the description when a skill has no
frontmatter C<description:>.

Returns: a string, or the empty string when the body has no prose.

=cut

sub _first_paragraph {
    my ($content) = @_;
    return '' unless defined $content && length $content;

    my $body = $content;
    $body =~ s/\A---\s*\n.*?\n---\s*\n//s;

    my @paragraph;
    my $in_fence = 0;
    for my $line (split /\n/, $body) {
        my $trimmed = $line;
        $trimmed =~ s/^\s+|\s+$//g;
        if ($trimmed =~ /^```/) {
            $in_fence = !$in_fence;
            next;
        }
        next if $in_fence;
        if (!length $trimmed) {
            last if @paragraph;
            next;
        }
        next if $trimmed =~ /^#/;
        next if !@paragraph && $trimmed =~ /^([-*+]|\d+\.)\s/;
        last if @paragraph && $trimmed =~ /^([-*+]|\d+\.)\s/;
        last if @paragraph && $trimmed =~ /^#/;
        push @paragraph, $trimmed;
    }

    my $text = join(' ', @paragraph);
    $text =~ s/\s+/ /g;
    $text =~ s/^\s+|\s+$//g;
    return '' unless length $text;

    $text = substr($text, 0, 197) . '...' if length $text > 200;
    return $text;
}

sub _parse_freeform_meta {
    my ($self, $content, $filename) = @_;

    my $name = $filename // '';
    $name =~ s/\.(md|skill)\z//i;
    $name = _normalize_skill_name($name);

    my $description = '';
    if ($content =~ /\A---\s*\n(.*?)\n---/s) {
        my $yaml = $1;
        if ($yaml =~ /^name:\s*(.+?)\s*$/m) {
            my $declared = $1;
            $declared =~ s/^["']//;
            $declared =~ s/["']$//;
            $declared = _normalize_skill_name($declared);
            $name = $declared if length $declared;
        }
        if ($yaml =~ /^description:\s*(.+?)\s*$/m) {
            $description = $1;
            $description =~ s/^["']//;
            $description =~ s/["']$//;
        }
    }

    # No frontmatter description: use the first paragraph of the body. A
    # listing that says "(no description)" tells the reader nothing, and
    # most hand-written skills open with a sentence that says exactly
    # what the skill is for.
    $description = _first_paragraph($content) unless length $description;
    $description = '(no description)' unless length $description;

    return ($name, $description);
}

=head2 _normalize_skill_name($name) (Internal)

Reduce a file name, directory name, or declared frontmatter name to the
kebab-case form CLIO uses as a skill key. Frontmatter that says
C<Benchmark Model> becomes C<benchmark-model> so the name is always
loadable without quoting.

=cut

sub _normalize_skill_name {
    my ($name) = @_;
    $name //= '';
    $name = lc($name);
    $name =~ s/[^a-z0-9_-]+/-/g;
    $name =~ s/-+/-/g;
    $name =~ s/^-+//;
    $name =~ s/-+\z//;
    return $name;
}

=head2 _load_repository_skills

Load skills from configured skill repositories.

=cut

sub _load_repository_skills {
    my ($self) = @_;
    
    eval {
        require CLIO::Core::SkillRepository;
        require CLIO::Core::RepositoryLoader;
    };
    if ($@) {
        log_debug('SkillManager', "Repository modules not available: $@");
        return;
    }
    
    $self->{repo_mgr} = CLIO::Core::SkillRepository->new(debug => $self->{debug});
    $self->{repo_loader} = CLIO::Core::RepositoryLoader->new(debug => $self->{debug});
    
    my $repo_skills = $self->{repo_loader}->load_all_skills($self->{repo_mgr});
    
    # Repository skills override built-in but are overridden by system,
    # user, project, and session skills. Register through the tier table so
    # a same-name skill from a higher tier keeps its place.
    for my $name (keys %$repo_skills) {
        $self->_register_skill($repo_skills->{$name});
    }
    
    my $count = scalar(keys %$repo_skills);
    log_debug('SkillManager', "Loaded $count repository skills") if $count;
}

=head2 get_repo_manager

Get the SkillRepository manager instance.

Returns: CLIO::Core::SkillRepository instance or undef

=cut

sub get_repo_manager {
    my ($self) = @_;
    return $self->{repo_mgr};
}

=head2 get_repo_loader

Get the RepositoryLoader instance.

Returns: CLIO::Core::RepositoryLoader instance or undef

=cut

sub get_repo_loader {
    my ($self) = @_;
    return $self->{repo_loader};
}

=head2 reload_repository_skills

Reload skills from all configured repositories.
Useful after adding/removing/syncing repositories.

=cut

sub reload_repository_skills {
    my ($self) = @_;
    
    # Remove existing repository skills
    for my $name (keys %{$self->{skills}}) {
        delete $self->{skills}{$name} if $self->{skills}{$name}{type} eq 'repository';
    }
    
    # Reload
    $self->_load_repository_skills();
    
    log_debug('SkillManager', "Reloaded repository skills, total: " . 
        scalar(keys %{$self->{skills}}));
}

=head2 reload_system_skills

Reload skills from the system-install skills directory.
Useful after updating the CLIO installation.

=cut

sub reload_system_skills {
    my ($self) = @_;

    # Remove existing system-install skills
    for my $name (keys %{$self->{skills}}) {
        delete $self->{skills}{$name} if $self->{skills}{$name}{type} eq 'system';
    }

    $self->_load_system_skills();

    log_debug('SkillManager', "Reloaded system skills, total: " .
        scalar(keys %{$self->{skills}}));
}

=head2 _load_system_skills

Load skills from the CLIO installation directory's C<skills/> folder.
These are readonly skills that ship with CLIO and override the Perl-baked
builtins but are overridden by repository, user, project, and session skills.

The directory is resolved via C<_resolve_system_skills_dir()>, which uses
C<PathResolver::get_base_dir()> (works in both dev and installed mode) or
falls back to C<CLIO_SYSTEM_SKILLS_DIR> env var.

=cut

sub _load_system_skills {
    my ($self) = @_;

    # Respect the --no-system-skills CLI flag (passed through PromptBuilder
    # -> WorkflowOrchestrator -> SimpleAIAgent) and the CLIO_SKIP_SYSTEM_SKILLS
    # env var (set by the CLI, read by independently-constructed SkillManagers
    # in SkillOperations and Skills.pm command handler).
    return if $self->{skip_system_skills};
    return if $ENV{CLIO_SKIP_SYSTEM_SKILLS};

    my $skills_dir = _resolve_system_skills_dir();
    return unless $skills_dir && -d $skills_dir;

    my $entries = $self->_discover_skill_entries($skills_dir);

    my $count = 0;
    for my $entry (@$entries) {
        my $skill = $self->_ingest_markdown_skill($entry, 'system', 'system');
        next unless $skill;
        # _parse_freeform_meta uses a generic default; make it clear in the
        # catalog that this skill ships with CLIO.
        if (($skill->{description} // '') eq '(no description)') {
            $skill->{description} = '(system skill, shipped with CLIO)';
        }
        $count++;
    }

    log_debug('SkillManager', "Loaded $count system-install skills from $skills_dir");
}

=head2 _read_skills_file

Read and parse a skills.json file.

Arguments:
- $file: Path to JSON file

Returns: Hashref of skills

=cut

sub _read_skills_file {
    my ($self, $file) = @_;
    
    open my $fh, '<', $file or return {};
    my $json = do { local $/; <$fh> };
    close $fh;
    
    my $data = safe_decode_json($json);
    if ($@) {
        log_debug('SkillManager', "Failed to parse $file: $@");
        return {};
    }
    
    return {} unless $data && $data->{skills};
    
    return $data->{skills};
}

=head2 add_skill

Add a new custom skill.

Skills are written to the file matching their scope. The default scope is
'user' when no .clio/ directory exists in the current working directory,
otherwise 'project'. Pass C<scope =E<gt> 'user' | 'project' | 'session'>
explicitly to override.

Freeform skills cannot be added this way. Edit the .md file directly.

Arguments:
- $name: Skill name (alphanumeric, hyphens, underscores)
- $prompt_text: Skill template with ${variables}
- %opts: Optional parameters
    - description: Human-readable description
    - tags: Arrayref of tags
    - scope: 'user' (default), 'project', or 'session'

Returns: { success => 1, prompt => $prompt } or { success => 0, error => $msg }

=cut

sub add_skill {
    my ($self, $name, $prompt_text, %opts) = @_;
    
    # Validate name
    unless ($name =~ /^[a-zA-Z0-9_-]+$/) {
        return { 
            success => 0, 
            error => "Invalid prompt name (alphanumeric, hyphens, underscores only)" 
        };
    }
    
    # Check for builtin conflict
    if ($BUILTIN_PROMPTS{$name}) {
        return { 
            success => 0, 
            error => "Cannot override builtin prompt '$name'" 
        };
    }
    
    # Validate prompt text
    unless ($prompt_text) {
        return {
            success => 0,
            error => "Prompt text cannot be empty"
        };
    }
    
    # Resolve target scope. Default to project when a project context is
    # detected (via _has_project_scope or CLIO_PROJECT_DIR), otherwise user.
    my $scope = $opts{scope} // ($self->_has_project_scope() ? 'project' : 'user');
    unless ($scope =~ /^(user|project|session)$/) {
        return {
            success => 0,
            error => "Invalid scope '$scope' (use 'user', 'project', or 'session')"
        };
    }

    # Check for existing same-name skills that we shouldn't shadow.
    if (my $existing = $self->{skills}{$name}) {
        if (($existing->{scope} // '') eq 'builtin') {
            return { success => 0, error => "Cannot override builtin prompt '$name'" };
        }
        if (($existing->{scope} // '') eq 'repository') {
            return { success => 0, error => "Cannot shadow repository skill '$name' (disable the repository first)" };
        }
        # Markdown-backed skills are files on disk. Adding a skill whose
        # file is a different path would leave two skills with one name
        # and shadow the file the user owns, so point at the file
        # instead. Rewriting the same file is a normal edit and falls
        # through to add_freeform_skill below.
        if (($existing->{type} // '') eq 'freeform'
                && ($scope eq 'user' || $scope eq 'project')) {
            my $dir = $scope eq 'user'
                ? $self->{freeform_user_dir}
                : $self->{freeform_project_dir};
            my $target = $dir ? File::Spec->catfile($dir, "$name.md") : undef;
            my $source = $existing->{source} || $existing->{_source_file};
            unless (defined $target && defined $source && $target eq $source) {
                return {
                    success => 0,
                    error => "Skill '$name' is a markdown skill at "
                        . ($source // 'an unknown path')
                        . " (edit that file directly)",
                };
            }
        }
    }

    # Session-scoped custom skills are still written to the session's
    # skills.json because they are transient (cleared on session end) and
    # there is no directory scan for session skills.
    if ($scope eq 'session') {
        my $source_file = $self->_file_for_scope($scope);
        unless ($source_file) {
            return {
                success => 0,
                error => "No writable location for scope '$scope' (session_skills_file not configured)"
            };
        }

        my $prompt = {
            name => $name,
            description => $opts{description} || "Custom skill",
            prompt => $prompt_text,
            variables => [$self->_extract_variables($prompt_text)],
            type => 'custom',
            scope => $scope,
            source => $source_file,
            _source_file => $source_file,
            readonly => 0,
            created => time(),
            modified => time(),
            usage_count => 0,
            tags => $opts{tags} || []
        };

        $self->{skills}{$name} = $prompt;
        $self->_save_skills();

        log_debug('SkillManager', "Added $scope prompt '$name'");

        return { success => 1, prompt => $prompt };
    }

    # user and project scopes now write freeform .md files (the canonical
    # storage format), delegating to add_freeform_skill so the same file
    # is written whether the caller uses /skills add or
    # skill_operations(create). skills.json is no longer written for new
    # skills — it is only read for legacy compatibility.
    my $content = $self->_build_freeform_content($name, $opts{description}, $prompt_text);
    my $result = $self->add_freeform_skill($name, $opts{description} || "Custom skill", $content, scope => $scope);
    unless ($result->{success}) {
        return $result;
    }

    # Maintain the legacy return shape: { success => 1, prompt => $prompt }
    # so existing callers (Skills.pm _add_skill, _install_skill) that access
    # $result->{prompt}{scope} and $result->{prompt}{source} keep working.
    return {
        success => 1,
        prompt => $result->{skill},
        path => $result->{path},
    };
}

=head2 add_freeform_skill

Create a new freeform skill file at C<.clio/skills/<name>.md> (project)
or C<~/.clio/skills/<name>.md> (user). Freeform skills are SKILL.md
files that the user owns directly - the file is the source of truth,
and the catalog just reflects what is on disk.

This is the entry point for the auto-skill creation feature: the agent
calls this after completing substantial work to capture a reusable
workflow as a skill that future sessions can load.

Arguments:
- $name: Skill name (kebab-case slug, alphanumeric + hyphens)
- $description: Short description for the catalog. Should start with
  "Use this skill when..." to match the discovery heuristic.
- $content: Full SKILL.md body - YAML frontmatter (name, description)
  followed by markdown body with action steps and constraints.
- %opts: Optional parameters
    - scope: 'project' (default) or 'user'. Freeform skills are never
      session-scoped (they must persist on disk to be useful).

Returns: { success => 1, path => $path, skill => $hashref } or
         { success => 0, error => $msg }

=cut

sub add_freeform_skill {
    my ($self, $name, $description, $content, %opts) = @_;

    # Validate name (kebab-case slug).
    unless (defined $name && $name =~ /^[a-zA-Z0-9][a-zA-Z0-9_-]*$/) {
        return {
            success => 0,
            error => "Invalid skill name '$name' (use alphanumeric, hyphens, underscores; must start with alphanumeric)"
        };
    }

    # Reject content with NUL bytes, but allow all other content.
    unless (defined $content && length $content) {
        return {
            success => 0,
            error => "Skill content cannot be empty"
        };
    }
    if ($content =~ /\0/) {
        return {
            success => 0,
            error => "Skill content contains NUL bytes"
        };
    }

    # Reject builtin shadowing. Builtins have priority and the user can't
    # override them - this is consistent with add_skill().
    if ($BUILTIN_PROMPTS{$name}) {
        return {
            success => 0,
            error => "Cannot override builtin skill '$name'"
        };
    }

    # Resolve scope. Freeform skills are never session-scoped: the file
    # must persist on disk or it's not a real skill.
    my $scope = $opts{scope} // 'project';
    unless ($scope eq 'project' || $scope eq 'user') {
        return {
            success => 0,
            error => "Invalid scope '$scope' for a markdown skill (use 'project' or 'user')"
        };
    }

    # Pick the target directory. Project goes to .clio/skills/ relative
    # to project_skills_file; user goes to ~/.clio/skills/.
    my $dir = $scope eq 'user' ? $self->{freeform_user_dir} : $self->{freeform_project_dir};
    unless ($dir) {
        return {
            success => 0,
            error => "No writable directory for $scope scope"
        };
    }

    # Ensure the directory exists.
    unless (-d $dir) {
        make_path($dir, { mode => 0700 })
            or return {
                success => 0,
                error => "Cannot create skill directory '$dir': $!"
            };
    }

    my $path = File::Spec->catfile($dir, "$name.md");

    # If a same-name freeform skill already exists, the create operation
    # overwrites it. The agent creating the new version is the source of
    # truth. (For builtin/repo collisions we already returned above.)
    if (-f $path) {
        log_debug('SkillManager', "Overwriting existing freeform skill '$name' at $path");
    }

    # Write atomically so a crash mid-write can't corrupt the catalog.
    require CLIO::Util::AtomicWrite;
    CLIO::Util::AtomicWrite::atomic_write($path, $content, encoding => 'UTF-8')
        or return {
            success => 0,
            error => "Failed to write skill file '$path'"
        };

    # Build the in-memory representation. This mirrors the structure that
    # _load_freeform_skills produces, so the new skill is immediately
    # usable without an explicit reload. readonly is true because the file
    # is on disk; for skills created via add_skill (user/project scope)
    # the scope field retains the originating location so list_skills and
    # delete_skill can route correctly.
    my $body = _strip_frontmatter($content);
    my $skill = {
        name => $name,
        description => $description || "Custom freeform skill",
        prompt => $content,
        variables => [$self->_extract_variables($body)],
        type => 'freeform',
        scope => $scope,           # 'user' or 'project' — preserved for routing
        location => $scope,
        source => $path,
        _source_file => $path,
        readonly => 1,  # The file is on disk; edits happen on disk.
    };

    # Register through the tier table so the in-memory catalog matches
    # what a reload would produce: a session-scoped skill of the same name
    # still outranks the file that was just written.
    my $registered = $self->_register_skill($skill);
    log_debug('SkillManager', "Added freeform skill '$name' ($scope) at $path (" . length($content) . " bytes)")
        if $registered;
    log_debug('SkillManager', "Wrote markdown skill '$name' at $path; a higher-tier skill keeps the name")
        unless $registered;

    return {
        success => 1,
        path => $path,
        skill => $skill,
    };
}

=head2 delete_skill

Delete a custom skill. Routes the deletion to the file that owns the
skill. Built-in, repository, and freeform skills cannot be deleted this
way - those sources have their own lifecycle (uninstall CLIO, remove the
repository, delete the .md file).

Arguments:
- $name: Skill name

Returns: { success => 1 } or { success => 0, error => $msg }

=cut

sub delete_skill {
    my ($self, $name) = @_;
    
    my $key = $self->_resolve_skill_name($name);
    my $skill = defined $key ? $self->{skills}{$key} : undef;
    unless ($skill) {
        return { 
            success => 0, 
            error => "Skill '$name' not found" 
        };
    }
    $name = $key;
    
    my $scope = $skill->{scope} // 'user';
    if ($scope eq 'builtin') {
        return { 
            success => 0, 
            error => "Cannot delete builtin prompt" 
        };
    }
    
    if ($scope eq 'repository') {
        return { 
            success => 0, 
            error => "Cannot delete repository skill. Remove the repository or disable it instead." 
        };
    }
    
    if ($scope eq 'system') {
        return { 
            success => 0, 
            error => "Cannot delete system-install skill. Remove or upgrade the CLIO installation to change it, or add a markdown skill of the same name in ~/.clio/skills/ to shadow it." 
        };
    }
    
    # Freeform .md skills (user/project scope) can be deleted from disk.
    # This covers skills created via add_skill (now .md), add_freeform_skill,
    # or skill_operations(create).
    if ($skill->{type} eq 'freeform' && $skill->{_source_file} && -f $skill->{_source_file}) {
        my $path = $skill->{_source_file};
        unlink($path);
        log_debug('SkillManager', "Deleted freeform skill file: $path");

        # Directory layout: remove the skill directory once it is empty,
        # then prune an empty group directory so `evals/` does not linger
        # after its last skill is deleted.
        if ((File::Spec->splitpath($path))[2] eq 'SKILL.md' && $skill->{dir}) {
            $self->_remove_empty_dir($skill->{dir});
            my ($vol, $parent) = File::Spec->splitpath($skill->{dir});
            $self->_remove_empty_dir($parent) if length $parent;
        }

        delete $self->{skills}{$name};
        my $alias = $skill->{alias};
        delete $self->{aliases}{$alias} if defined $alias;
        return { success => 1 };
    }

    # JSON-backed custom skills (session scope, or legacy user/project).
    # If the user explicitly added a same-name skill to a higher-priority
    # scope (project shadows user), deleting the project entry should
    # restore the user version. We surface the original 'user' skill by
    # re-reading the user file. The /skills command handler does this for
    # us before calling delete_skill when needed.
    delete $self->{skills}{$name};
    $self->_save_skills();
    
    log_debug('SkillManager', "Deleted prompt '$name'");
    
    return { success => 1 };
}

=head2 _remove_empty_dir($dir) (Internal)

Remove a directory if, and only if, it holds no entries. Used to clean up
the directory layout when the last skill in a group is deleted.

=cut

sub _remove_empty_dir {
    my ($self, $dir) = @_;
    return 0 unless $dir && -d $dir;
    opendir my $dh, $dir or return 0;
    my @entries = grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir $dh;
    return 0 if @entries;
    return rmdir($dir) ? 1 : 0;
}

=head2 get_skill

Retrieve a skill by name.

Accepted forms, in order:

=over 4

=item * canonical name, e.g. C<benchmark-model>

=item * path-style alias, e.g. C<evals/benchmark-model>

=item * slash command form with an operation prefix, e.g.
C<load:benchmark-model> (stripped, so a mangled name still resolves)

=item * absolute or relative path to a C<SKILL.md> directory, e.g.
C</repo/.agents/skills/evals/benchmark-model>. Trailing path segments are
matched against known aliases and names.

=back

Arguments:
- $name: Skill name, alias, or path

Returns: Skill hashref or undef if not found

=cut

sub get_skill {
    my ($self, $name) = @_;

    my $resolved = $self->_resolve_skill_name($name);
    return defined $resolved ? $self->{skills}{$resolved} : undef;
}

=head2 _resolve_skill_name($name) (Internal)

Map any accepted skill reference onto a canonical skill key.

Returns: canonical name or undef.

=cut

sub _resolve_skill_name {
    my ($self, $name) = @_;

    return undef unless defined $name;
    $name =~ s/^\s+|\s+$//g;
    return undef unless length $name;

    # Tolerate the shape a model sometimes passes through from a slash
    # command: 'load:benchmark-model', 'load benchmark-model'.
    $name =~ s/^[a-z_]+[:\s]+//i;

    my @candidates = ($name);
    my $trimmed = $name;
    $trimmed =~ s{[/\\]+$}{};
    $trimmed =~ s{[/\\]SKILL\.md$}{}i;
    push @candidates, $trimmed if $trimmed ne $name;
    # Names are normalized to lowercase, but a reference can arrive with
    # mixed case; try both forms without mutating the list mid-iteration.
    my @lowered = map { lc } @candidates;
    push @candidates, @lowered;

    my %seen;
    @candidates = grep { !$seen{$_}++ } @candidates;

    for my $candidate (@candidates) {
        return $candidate if $self->{skills}{$candidate};
        my $alias = $self->{aliases}{$candidate};
        return $alias if $alias && $self->{skills}{$alias};
    }

    # Path-shaped input: match the longest trailing segments.
    for my $candidate (@candidates) {
        next unless $candidate =~ m{[/\\]};
        my @parts = grep { length && $_ ne '.' } split m{[/\\]+}, $candidate;
        for my $take (1 .. 4) {
            last if $take > @parts;
            my $tail = join('/', @parts[-$take .. -1]);
            return $tail if $self->{skills}{$tail};
            my $alias = $self->{aliases}{$tail};
            return $alias if $alias && $self->{skills}{$alias};
        }
    }

    return undef;
}

=head2 suggest_skill_names($name, $limit)

Return the closest installed skill names for a name that did not resolve,
so a failed load can tell the agent what it probably meant.

Arguments:
- $name: The name that failed to resolve
- $limit: Maximum suggestions (default: 5)

Returns: Arrayref of canonical skill names, closest first.

=cut

sub suggest_skill_names {
    my ($self, $name, $limit) = @_;

    $limit ||= 5;
    return [] unless defined $name && length $name;

    my $needle = lc $name;
    $needle =~ s{^[a-z_]+[:\s]+}{}i;
    $needle =~ s{[/\\]+$}{};
    $needle =~ s{[/\\]SKILL\.md$}{}i;
    $needle =~ s{.*[/\\]}{};
    return [] unless length $needle;

    # One pass over the aliases: canonical name => the aliases that reach
    # it, so the comparison below stays linear in the catalog size.
    my %aliases_of;
    for my $alias (keys %{$self->{aliases}}) {
        push @{$aliases_of{$self->{aliases}{$alias}}}, $alias;
    }

    # Compare against each skill's leaf name, its full alias, and its
    # alias leaf, so 'benchmark-model' finds 'evals/benchmark-model'.
    my %score_of;
    for my $candidate (keys %{$self->{skills}}) {
        my @keys = ($candidate, @{$aliases_of{$candidate} || []});
        for my $key (@keys) {
            my $leaf = $key;
            $leaf =~ s{.*/}{};
            for my $probe ($key, $leaf) {
                my $score = _name_distance($probe, $needle);
                $score_of{$candidate} = $score
                    if !defined $score_of{$candidate} || $score < $score_of{$candidate};
            }
        }
    }

    my @scored = map { [$score_of{$_}, $_] } keys %score_of;
    return [] unless @scored;
    @scored = sort { $a->[0] <=> $b->[0] || $a->[1] cmp $b->[1] } @scored;

    my $best = $scored[0][0];
    my $tolerance = (length($needle) / 3) > 2 ? length($needle) / 3 : 2;
    return [] if $best > $tolerance;

    my @names = map { $_->[1] } grep { $_->[0] <= $tolerance } @scored;
    @names = @names[0 .. $limit - 1] if @names > $limit;
    return \@names;
}

=head2 _name_distance($a, $b) (Internal)

Cheap similarity metric for suggestion ranking: 0 for an exact match,
1 when one name contains the other, otherwise the Levenshtein distance.

=cut

sub _name_distance {
    my ($a, $b) = @_;
    return 0 if $a eq $b;
    return 1 if index($a, $b) >= 0 || index($b, $a) >= 0;
    return _edit_distance($a, $b);
}

=head2 _edit_distance($a, $b) (Internal)

Levenshtein distance with two rolling rows, so memory stays O(n).

=cut

sub _edit_distance {
    my ($a, $b) = @_;
    my @a = split //, $a;
    my @b = split //, $b;
    return scalar @b unless @a;
    return scalar @a unless @b;

    my @prev = (0 .. scalar @b);
    my @cur;
    for my $i (1 .. scalar @a) {
        @cur = ($i);
        for my $j (1 .. scalar @b) {
            my $cost = $a[$i - 1] eq $b[$j - 1] ? 0 : 1;
            my $del = $prev[$j] + 1;
            my $ins = $cur[$j - 1] + 1;
            my $sub = $prev[$j - 1] + $cost;
            my $min = $del < $ins ? $del : $ins;
            $min = $sub if $sub < $min;
            push @cur, $min;
        }
        @prev = @cur;
    }
    return $prev[-1];
}

=head2 list_skills

List all available skills, grouped by type and scope.

The 'by_scope' bucket is the modern grouping the UI and tool prefer:

    { builtin => [...], user => [...], project => [...], session => [...],
      system => [...], repository => [...] }

The legacy 'custom' / 'builtin' / 'repository' buckets are kept for
backwards compatibility and aggregate all .json-backed custom skills
(user + project + session + freeform) under 'custom'.

Returns: { custom => [...], builtin => [...], repository => [...],
           by_scope => { ... }, all => [...] }

=cut

sub list_skills {
    my ($self) = @_;

    my @custom = grep {
        my $type = $self->{skills}{$_}{type} // '';
        $type eq 'custom' || $type eq 'freeform'
    } keys %{$self->{skills}};
    my @builtin = grep { ($self->{skills}{$_}{type} // '') eq 'builtin' } keys %{$self->{skills}};
    my @repository = grep { ($self->{skills}{$_}{type} // '') eq 'repository' } keys %{$self->{skills}};

    my %by_scope = (
        builtin => [], user => [], project => [], session => [],
        repository => [], system => [],
    );
    for my $name (keys %{$self->{skills}}) {
        my $scope = $self->{skills}{$name}{scope} // 'user';
        push @{$by_scope{$scope} //= []}, $name;
    }

    return {
        custom => \@custom,
        builtin => \@builtin,
        repository => \@repository,
        by_scope => \%by_scope,
        all => [keys %{$self->{skills}}]
    };
}

=head2 list_skill_catalog

Return a compact catalog of all installed skills for injection into the
system prompt. Each entry exposes what the agent needs to decide whether
to load a skill: name, description, type, scope, source path, and
template variables.

Variables let the agent know what context to provide when invoking a skill.
Descriptions are truncated to keep the catalog compact.

Arguments:
- $max_description: Truncate description to this many chars (default: 200)
- $scope_filter: Optional arrayref of scopes to include (e.g. ['user','project'])
    Returns all scopes when omitted.

Returns: Arrayref of { name, description, type, scope, source, variables,
                      group, alias, dir, resources }

=cut

sub list_skill_catalog {
    my ($self, $max_description, $scope_filter) = @_;

    $max_description //= 200;
    my %allowed = $scope_filter ? map { $_ => 1 } @$scope_filter : ();

    my @catalog;
    for my $name (sort keys %{$self->{skills}}) {
        my $skill = $self->{skills}{$name};
        my $scope = $skill->{scope} // 'user';
        next if %allowed && !$allowed{$scope};
        my $desc = $skill->{description} || '';
        if (length($desc) > $max_description) {
            $desc = substr($desc, 0, $max_description - 3) . '...';
        }
        push @catalog, {
            name => $name,
            description => $desc,
            type => $skill->{type} || 'custom',
            scope => $scope,
            source => $skill->{source} || $skill->{_source_file},
            readonly => $skill->{readonly} ? 1 : 0,
            variables => $skill->{variables} || [],
            group => $skill->{group} // '',
            alias => $skill->{alias},
            dir => $skill->{dir},
            resources => $skill->{resources} || [],
        };
    }

    return \@catalog;
}

=head2 render_skill_content

Render a single skill's full content (after frontmatter stripping) so it
can be appended to a system prompt. Returns the content string, or empty
string if the skill is unknown.

Arguments:
- $name: Skill name

Returns: String (skill content with frontmatter removed) or ""

=cut

sub render_skill_content {
    my ($self, $name) = @_;

    my $skill = $self->get_skill($name);
    return '' unless $skill;

    my $content = $skill->{prompt} || '';
    $content = _strip_frontmatter($content);
    return $content;
}

=head2 get_skill_full

Get a skill with its full prompt content and metadata. Used by the
skill_operations tool's "load" operation. Does not mutate session state.
The returned hashref includes scope and source so the agent knows where
the skill lives and whether it can be modified.

Arguments:
- $name: Skill name

Returns: Skill hashref with prompt, metadata, scope, source, readonly, or undef if not found

The result also carries C<dir> (the skill directory, for directory-layout
skills), C<group> (its parent group below the scan root), C<alias> (the
path-style name it can be loaded by) and C<resources> (files next to
C<SKILL.md> that the skill may instruct the agent to open).

=cut

sub get_skill_full {
    my ($self, $name) = @_;

    my $skill = $self->get_skill($name);
    return undef unless $skill;

    return {
        name => $skill->{name},
        description => $skill->{description} || '',
        prompt => $skill->{prompt} || '',
        variables => $skill->{variables} || [],
        type => $skill->{type} || 'custom',
        scope => $skill->{scope} // 'user',
        source => $skill->{source} || $skill->{_source_file},
        readonly => $skill->{readonly} ? 1 : 0,
        group => $skill->{group} // '',
        dir => $skill->{dir},
        alias => $skill->{alias},
        resources => $skill->{resources} || [],
    };
}

=head2 execute_skill

Execute a prompt by substituting variables with context values.

Arguments:
- $name: Skill name
- $context: Hashref of variable values

Returns: { success => 1, rendered_prompt => $text, prompt => $prompt } 
         or { success => 0, error => $msg }

=cut

sub execute_skill {
    my ($self, $name, $context) = @_;
    
    my $prompt = $self->get_skill($name);
    unless ($prompt) {
        return { 
            success => 0, 
            error => "Skill '$name' not found" 
        };
    }
    
    # Substitute variables
    my $rendered = $self->_substitute_variables($prompt->{prompt}, $context);
    
    # Update usage count for any skill whose backing store is a writable
    # .json file. Built-in, repository, and freeform skills are immutable
    # from the runtime's perspective.
    if (!$prompt->{readonly} && $prompt->{_source_file}) {
        $prompt->{usage_count}++;
        $prompt->{modified} = time();
        $self->_save_skills();
    }
    
    log_debug('SkillManager', "Executed prompt '$name'");
    
    return {
        success => 1,
        rendered_prompt => $rendered,
        prompt => $prompt
    };
}

=head2 load_skill

Load a skill into the session's system prompt. The skill content is merged
into the system prompt for the duration of the session.

Arguments:
- $name: Skill name
- $session_state: Session::State object (stores loaded_skills)

Returns: { success => 1 } or { success => 0, error => $msg }

=cut

sub load_skill {
    my ($self, $name, $session_state) = @_;
    
    unless ($session_state) {
        return { success => 0, error => "No session state available" };
    }
    
    my $skill = $self->get_skill($name);
    unless ($skill) {
        return { success => 0, error => "Skill '$name' not found" };
    }
    # Record the canonical name so duplicate detection and unload work
    # regardless of whether the caller used an alias or a path.
    $name = $skill->{name};
    
    # Check if already loaded
    my $loaded = $session_state->{loaded_skills} || [];
    for my $ls (@$loaded) {
        if ($ls->{name} eq $name) {
            return { success => 0, error => "Skill '$name' is already loaded" };
        }
    }
    
    # Extract the skill content (strip frontmatter for cleaner prompt injection)
    my $content = $skill->{prompt} || '';
    $content = _strip_frontmatter($content);
    
    # Add to loaded skills
    push @{$session_state->{loaded_skills}}, {
        name => $name,
        description => $skill->{description} || '',
        content => $content,
        loaded_at => time(),
    };
    
    log_debug('SkillManager', "Loaded skill '$name' into session prompt (" . length($content) . " bytes)");
    
    return { success => 1 };
}

=head2 unload_skill

Remove a loaded skill from the session's system prompt.

Arguments:
- $name: Skill name
- $session_state: Session::State object

Returns: { success => 1 } or { success => 0, error => $msg }

=cut

sub unload_skill {
    my ($self, $name, $session_state) = @_;
    
    unless ($session_state) {
        return { success => 0, error => "No session state available" };
    }

    # Accept an alias or path, same as load_skill.
    my $resolved = $self->_resolve_skill_name($name);
    $name = $resolved if defined $resolved;
    
    my $loaded = $session_state->{loaded_skills} || [];
    my $initial_count = scalar @$loaded;
    
    @{$session_state->{loaded_skills}} = grep { $_->{name} ne $name } @$loaded;
    
    my $removed = $initial_count - scalar(@{$session_state->{loaded_skills}});
    
    if ($removed > 0) {
        log_debug('SkillManager', "Unloaded skill '$name' from session prompt");
        return { success => 1 };
    }
    
    return { success => 0, error => "Skill '$name' is not currently loaded" };
}

=head2 get_loaded_skills

Get all skills currently loaded into the session's system prompt.

Arguments:
- $session_state: Session::State object

Returns: Arrayref of loaded skill records

=cut

sub get_loaded_skills {
    my ($self, $session_state) = @_;
    
    return [] unless $session_state;
    return $session_state->{loaded_skills} || [];
}

=head2 _strip_frontmatter

Remove YAML frontmatter from skill content for cleaner prompt injection.

=cut

sub _strip_frontmatter {
    my ($content) = @_;
    
    # Strip YAML frontmatter (--- ... ---)
    if ($content =~ /\A---\s*\n.*?\n---\s*\n(.*)\z/s) {
        return $1;
    }
    
    return $content;
}

=head2 _substitute_variables

Substitute ${variables} in template with context values.

Arguments:
- $template: Template string with ${var} placeholders
- $context: Hashref of variable values

Returns: String with variables substituted

=cut

sub _substitute_variables {
    my ($self, $template, $context) = @_;

    my $result = $template // '';
    $context ||= {};

    # Single-pass substitution. The original loop (`while` + `s///g`)
    # re-scanned the string after each replacement, so a value that
    # contained another `${var}` reference (e.g. outer=>'${inner}')
    # was recursively expanded -- silently turning data into injected
    # variables and losing the literal value the caller supplied.
    # A single s///ge walk over the original template substitutes each
    # placeholder exactly once, using the original context values and
    # never re-scanning substituted text.
    $result =~ s{\$\{([a-zA-Z0-9_:]+)\}}{
        my $var = $1;
        my $value = exists $context->{$var} ? $context->{$var} : '';
        defined $value ? $value : '';
    }ge;

    return $result;
}

=head2 _extract_variables

Extract all ${variables} from a template.

Arguments:
- $template: Template string

Returns: Array of variable names (unique)

=cut

sub _extract_variables {
    my ($self, $template) = @_;
    
    my @vars = ();
    my %seen = ();
    
    while ($template =~ /\$\{([a-zA-Z0-9_:]+)\}/g) {
        my $var = $1;
        unless ($seen{$var}) {
            push @vars, $var;
            $seen{$var} = 1;
        }
    }
    
    return @vars;
}

=head2 _build_freeform_content

Build a SKILL.md document (YAML frontmatter + body) for a skill created
via add_skill or add_freeform_skill. Centralised here so both call paths
produce identical file formats.

Arguments:
- $name: Skill name (kebab-case slug)
- $description: One-line description (may be empty)
- $prompt_text: The skill body / template

Returns: String with frontmatter + body

=cut

sub _build_freeform_content {
    my ($self, $name, $description, $prompt_text) = @_;

    $description //= '';
    $description =~ s/\n/ /g;  # Keep frontmatter on single line
    $description =~ s/"/'/g;   # Avoid quote escaping issues
    unless (length $description) {
        $description = "(no description)";
    }

    return "---\nname: $name\ndescription: \"$description\"\n---\n$prompt_text";
}

=head2 _save_skills

Save custom skills to their backing .json files. Deprecated for new
 writes — user and project skills now live in .md files (see
add_freeform_skill). This method persists only session-scoped custom
skills, which remain JSON-backed because sessions are ephemeral and
have no directory scan.

=cut

sub _save_skills {
    my ($self) = @_;
    
    # Group skills by their backing file. Each scope has its own .json
    # file (user, project, session). Read-only sources (builtin,
    # repository, freeform) are excluded from writes because we never
    # own their backing store.
    my %by_file;
    for my $name (keys %{$self->{skills}}) {
        my $skill = $self->{skills}{$name};
        next if $skill->{readonly};
        next unless $skill->{_source_file};
        push @{$by_file{$skill->{_source_file}}}, $name;
    }

    my $total_written = 0;
    for my $file (keys %by_file) {
        my $skills_in_file = {};
        my $active_in_file = undef;
        for my $name (@{$by_file{$file}}) {
            my $skill = $self->{skills}{$name};
            # Strip internal-only fields before persisting.
            my $clean = { %$skill };
            delete $clean->{_source_file};
            $skills_in_file->{$name} = $clean;
            $active_in_file //= $name;
        }

        my $data = {
            version => '1.0',
            skills => $skills_in_file,
            active_prompt => $file eq $self->{user_skills_file} ? $self->{active_prompt} : undef,
            metadata => {
                last_updated => time(),
                total_prompts => scalar(keys %$skills_in_file)
            }
        };

        # Ensure directory exists.
        my ($volume, $dir, $name_part) = File::Spec->splitpath($file);
        my $full_dir = File::Spec->catpath($volume, $dir, '');
        make_path($full_dir) unless -d $full_dir;
    
        # Write JSON atomically: temp file then rename, so a crash
        # mid-write never leaves a half-truncated skills.json behind.
        my $tmp_file = "$file.tmp.$$";
        open my $fh, '>:encoding(UTF-8)', $tmp_file or do {
            log_debug('SkillManager', "Cannot write to $tmp_file: $!");
            next;
        };
        print $fh encode_json($data);
        close $fh or do {
            log_debug('SkillManager', "Cannot close $tmp_file: $!");
            next;
        };
        rename $tmp_file, $file or do {
            log_debug('SkillManager', "Cannot rename $tmp_file to $file: $!");
            next;
        };
    
        $total_written += scalar(keys %$skills_in_file);
        log_debug('SkillManager', "Saved " . scalar(keys %$skills_in_file) .
            " skills to $file");
    }
    
    if ($total_written == 0) {
        log_debug('SkillManager', "No writable skills to save");
    }
}

=head2 _file_for_scope

Resolve the on-disk file that backs a given scope. Returns undef for
the session scope when no session_skills_file is configured.

=cut

sub _file_for_scope {
    my ($self, $scope) = @_;

    return $self->{user_skills_file}    if $scope eq 'user';
    return $self->{project_skills_file} if $scope eq 'project';
    return $self->{session_skills_file} if $scope eq 'session' && $self->{session_skills_file};
    return undef;
}

=head2 scope_for_skill

Return the scope of a registered skill, or undef if the name is unknown.

=cut

sub scope_for_skill {
    my ($self, $name) = @_;
    my $skill = $self->{skills}{$name} or return undef;
    return $skill->{scope} // 'user';
}

=head2 source_for_skill

Return the on-disk file or path backing a skill. Built-in skills return
undef since they have no backing file.

=cut

sub source_for_skill {
    my ($self, $name) = @_;
    my $skill = $self->{skills}{$name} or return undef;
    return $skill->{source} || $skill->{_source_file};
}

=head2 reload

Drop the in-memory skill cache and re-read from disk. Useful after
editing a freeform .md file or after manually changing a skills.json.

=cut

sub reload {
    my ($self) = @_;
    $self->_load_skills();
    return 1;
}

1;

__END__

=head1 AUTHOR

Fewtarius

=head1 LICENSE

Copyright (c) 2026 CLIO Project

=cut

1;
