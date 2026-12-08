# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Security::SandboxPath;

use strict;
use warnings;
use utf8;
use Carp qw(croak);
use Exporter 'import';
use File::Spec;
use Cwd ();

use CLIO::Util::PathResolver qw(expand_tilde);

our @EXPORT_OK = qw(resolve_path path_within containment);

=head1 NAME

CLIO::Security::SandboxPath - symlink-safe path containment for sandbox mode

=head1 SYNOPSIS

    use CLIO::Security::SandboxPath qw(containment);

    my $check = containment('/tmp/x', '/home/me/project');
    if (!$check->{allowed}) {
        return $self->error_result($check->{error});
    }

=head1 DESCRIPTION

Every soft-sandbox check in CLIO asks the same question: does this path
resolve inside the project directory? The check used to be answered with
C<abs_path($path) || $path>, which is wrong for a path that does not exist
yet. C<abs_path> returns undef for a missing leaf, the caller falls back to
the lexical path, and the containment test passes for a path whose parent
is a symlink pointing outside the project. A write through that path then
lands outside the boundary while every check reported it was inside.

C<resolve_path> answers the same question correctly: it resolves the
longest existing ancestor with C<abs_path> and appends the remaining
components, so a symlinked directory anywhere in the chain is followed to
its real target before the comparison. Resolution fails closed - an
undecidable path is denied rather than guessed at.

This module is the single implementation of that logic. FileOperations,
ApplyPatch, VersionControl, and TerminalOperations all delegate here.

=head1 FUNCTIONS

=head2 resolve_path

Arguments:
- $path: Path to resolve (relative or absolute, C<~> allowed)
- $base: Directory relative paths are resolved against (optional, default: cwd)

Returns: The fully resolved absolute path, or undef when no component of the
path could be resolved.

Relative paths are resolved against C<$base>. Every existing prefix is
resolved through C<abs_path>, so symlinks are followed. Components that do
not exist yet are appended to the resolved prefix.

=cut

sub resolve_path {
    my ($path, $base) = @_;

    return undef unless defined $path && length $path;

    $path = expand_tilde($path);

    if (!File::Spec->file_name_is_absolute($path)) {
        $base = Cwd::getcwd() unless defined $base && length $base;
        $path = File::Spec->rel2abs($path, $base);
    }

    $path = File::Spec->canonpath($path);
    return _resolve_existing_prefix($path);
}

=head2 _resolve_existing_prefix (Internal)

Resolve the longest existing ancestor of an absolute path and reattach the
missing tail.

Arguments:
- $abs: Canonical absolute path

Returns: Resolved absolute path, or undef when even the root cannot resolve.

=cut

sub _resolve_existing_prefix {
    my ($abs) = @_;

    my @tail;
    my $head = $abs;

    while (1) {
        my $real = Cwd::abs_path($head);
        if (defined $real && length $real) {
            return @tail ? File::Spec->catfile($real, @tail) : $real;
        }

        my ($volume, $dirs, $leaf) = File::Spec->splitpath($head);
        # Nothing left to strip: the root itself did not resolve. Fail closed.
        return undef unless defined $leaf && length $leaf;

        unshift @tail, $leaf;

        my $parent = File::Spec->catpath($volume, $dirs, '');
        $parent = File::Spec->canonpath($parent);
        return undef if $parent eq $head;
        $head = $parent;
    }
}

=head2 path_within

Arguments:
- $child: Absolute resolved path
- $parent: Absolute resolved path

Returns: 1 when C<$child> is C<$parent> or sits below it, 0 otherwise.

=cut

sub path_within {
    my ($child, $parent) = @_;

    return 0 unless defined $child && defined $parent;
    return 0 unless length $child && length $parent;

    my $c = _normalize($child);
    my $p = _normalize($parent);

    return 1 if $c eq $p;
    return 1 if index($c, "$p/") == 0;
    return 0;
}

=head2 _normalize (Internal)

Normalize separators and strip trailing separators for comparison.

=cut

sub _normalize {
    my ($path) = @_;
    $path =~ s{\\}{/}g;
    $path =~ s{/+$}{} unless $path eq '/';
    return $path;
}

=head2 containment

Arguments:
- $path: Path to check
- $project_dir: Boundary directory, or arrayref of boundary directories
  (default: cwd). When an arrayref is not given, C<CLIO_SANDBOX_WRITE_DIRS>
  (colon-separated) adds boundaries: the OS sandbox launcher exports the
  paths it mounted writable, and the tool checks have to agree with the
  boundary the process actually runs inside.
- $base: Directory a relative C<$path> resolves against (optional, default: C<$project_dir>)

Returns: Hashref with
- allowed: 1 when the path resolves inside the boundary
- resolved: The resolved path (undef when resolution failed)
- project: The resolved boundary that matched
- error: Message to return to the model when C<allowed> is false

A path that cannot be resolved is denied. Treating an unresolvable path as
inside the sandbox is how the previous check let a symlinked directory carry
a write out of the project.

=cut

sub containment {
    my ($path, $project_dir, $base) = @_;

    my @given = ref($project_dir) eq 'ARRAY'
        ? @$project_dir
        : (defined $project_dir && length $project_dir ? $project_dir : Cwd::getcwd());

    # The OS sandbox launcher exports every path it mounted writable. Adding
    # them here keeps the accident guard (the agent should not wander out of
    # its session) consistent with the real boundary (an extra project the
    # operator opted into is inside it).
    if (ref($project_dir) ne 'ARRAY' && defined $ENV{CLIO_SANDBOX_WRITE_DIRS}) {
        push @given, grep { length } split(/:/, $ENV{CLIO_SANDBOX_WRITE_DIRS});
    }

    my %seen;
    my @boundaries = grep { !$seen{$_}++ } @given;

    my @resolved_boundaries;
    for my $dir (@boundaries) {
        my $resolved = resolve_path($dir);
        return {
            allowed  => 0,
            resolved => undef,
            project  => undef,
            error    => "Sandbox mode: cannot resolve project directory '$dir'.",
        } unless defined $resolved;
        push @resolved_boundaries, $resolved;
    }

    my $default_base = $resolved_boundaries[0];
    my $resolved = resolve_path($path, defined $base ? $base : $default_base);
    unless (defined $resolved) {
        return {
            allowed  => 0,
            resolved => undef,
            project  => $default_base,
            error    => "Sandbox mode: Access denied to '$path' - the path could not be resolved inside project directory '$default_base'",
        };
    }

    for my $boundary (@resolved_boundaries) {
        next unless path_within($resolved, $boundary);
        return {
            allowed  => 1,
            resolved => $resolved,
            project  => $boundary,
            error    => undef,
        };
    }

    return {
        allowed  => 0,
        resolved => $resolved,
        project  => $default_base,
        error    => "Sandbox mode: Access denied to '$path' - path resolves outside project directory '$default_base'",
    };
}

1;
