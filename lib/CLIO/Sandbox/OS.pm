# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Sandbox::OS;

use strict;
use warnings;
use utf8;
use Carp qw(croak);
use Cwd qw(abs_path getcwd);
use File::Basename qw(dirname);
use File::Spec;

=head1 NAME

CLIO::Sandbox::OS - run CLIO inside an operating-system sandbox

=head1 SYNOPSIS

    use CLIO::Sandbox::OS;

    # Replace this process with a sandboxed one. Does not return on success.
    CLIO::Sandbox::OS->exec_sandboxed(
        project    => '/home/me/project',
        config_dir => '/home/me/.clio',
        clio_bin   => '/home/me/.local/clio/clio',
        clio_src   => '/home/me/.local/clio',
        perl       => '/usr/bin/perl',
        args       => ['--new'],
        net        => 'model',
        ports      => [ 443, 8080, 9090 ],
    );

    # Inspect the launch without running it (tests, diagnostics).
    my $plan = CLIO::Sandbox::OS->plan(%opts);

=head1 DESCRIPTION

C<--sandbox> confines CLIO's own tools. It cannot confine a shell command or
an arbitrary write, because a shell goes wherever the user can and the path
checks only see what the tool tells them. The boundary that actually holds is
an OS sandbox around the process.

This module builds that boundary and re-executes CLIO inside it, so
C<--sandbox-os-confined> is an assertion of something true rather than a
promise from the operator:

=over 4

=item Linux - bubblewrap

A mount namespace where the project directory and the CLIO config directory
are the only writable mounts. C<$HOME> is not mounted, so credentials,
other projects, and other processes are absent rather than merely denied.
The network is shared with the host unless the scope is C<none>; bwrap
cannot filter by port without elevated privileges.

=item macOS - sandbox-exec

No mount namespace exists, so a policy profile is used instead: writes are
denied outside the project, the config directory, and the temp directories;
reads are scoped per C<read_policy>; the pasteboard and keychain are not
reachable; signals reach only processes this launch created; network is
scoped per C<net>.

=back

Both backends are additive: C<writable> adds directories the agent may
write, C<readonly> adds directories it may read. A session that spans two
projects passes both through C<writable>.

Both backends get the same environment handling: the child starts with a
whitelist of variables (C<TERM>, locale, colour, and C<CLIO_*>), so an API
key in the parent environment is passed through deliberately rather than by
accident with everything else.

=head1 READ POLICIES

=over 4

=item strict

Data reads are denied outside the project, the config directory, the CLIO
checkout, and a fixed set of system paths. Metadata reads stay open because
path resolution stats every component on the way down. A shell inside the
sandbox cannot read C</etc/passwd> or anything else the session was not
given. This is the default.

=item credentials

All reads are allowed except the named credential locations. Weaker, and
only appropriate when the session genuinely needs to read elsewhere.

=back

=head1 NETWORK SCOPES

=over 4

=item none

No network at all. The model must be unreachable, so this scope is for
offline work.

=item loopback

Loopback only, every port. macOS only in practice: bwrap has no port filter,
so on Linux this behaves like C<all>.

=item model

DNS plus outbound TCP to the ports in C<ports> (default 443, 8080, 9090).
The provider host is not known ahead of time, so the port set is the control.
This is the default.

=item all

Unrestricted outbound. Needed when a provider or a tool reaches a port
outside the configured set.

=back

=head1 METHODS

=head2 active

Returns true when this process is already running inside the sandbox.

=cut

sub active {
    return (defined $ENV{CLIO_SANDBOX_ACTIVE} && $ENV{CLIO_SANDBOX_ACTIVE}) ? 1 : 0;
}

=head2 backend_available

Arguments:
- $preferred: Optional backend name to require ('bwrap' or 'sandbox-exec')

Returns: The backend name that will be used, or undef when none is available.

=cut

sub backend_available {
    my ($class, $preferred) = @_;

    if (defined $preferred && length $preferred) {
        return $preferred if _backend_usable($preferred);
        return undef;
    }

    return 'sandbox-exec' if $^O eq 'darwin' && _backend_usable('sandbox-exec');
    return 'bwrap'        if _backend_usable('bwrap');
    return undef;
}

sub _backend_usable {
    my ($backend) = @_;

    return 0 unless defined $backend && length $backend;

    if ($backend eq 'bwrap') {
        return 0 unless $^O eq 'linux';
        return _find_in_path('bwrap') ? 1 : 0;
    }
    if ($backend eq 'sandbox-exec') {
        return 0 unless $^O eq 'darwin';
        return (-x '/usr/bin/sandbox-exec' || _find_in_path('sandbox-exec')) ? 1 : 0;
    }
    return 0;
}

sub _find_in_path {
    my ($name) = @_;
    for my $dir (File::Spec->path()) {
        next unless defined $dir && length $dir;
        my $candidate = File::Spec->catfile($dir, $name);
        return $candidate if -f $candidate && -x $candidate;
    }
    return undef;
}

=head2 plan

Build the sandboxed launch without executing it.

Arguments (all required unless noted):
- project: Directory the agent may write (absolute, must exist)
- config_dir: CLIO config directory (absolute, must exist)
- clio_bin: Path to the clio entry point
- clio_src: Directory containing clio and lib/
- perl: Perl interpreter to run
- args: Arrayref of arguments to pass to CLIO
- net: Network scope (default: model)
- ports: Arrayref of allowed outbound ports for the model scope
- backend: Force a backend (optional)
- home: Home directory used to locate credential paths (optional)
- writable: Arrayref of extra directories the sandbox may write (optional)
- readonly: Arrayref of extra directories the sandbox may read (optional)
- read_policy: C<strict> (default) or C<credentials>

C<read_policy> decides what the sandbox may read. C<strict> denies
C<file-read-data> outside the project, the config directory, the CLIO
checkout, and a fixed set of system paths - a shell inside the sandbox
cannot read C</etc/passwd> or anything else in the user's home. Metadata
reads stay open, because resolving a path (C<abs_path>, C<FindBin>) stats
every component on the way down and a metadata deny breaks module loading.
C<credentials> is the older, weaker policy: all reads are allowed except
the named credential locations.

C<writable> and C<readonly> carry the opt-in extra paths: a session that
works in two projects passes both through C<writable>.

Returns: Hashref with C<backend>, C<argv>, C<env>, C<profile> (macOS only),
C<project>, C<config_dir>, C<writable>, C<readonly>, C<read_policy>,
C<net>, C<ports>, and C<warnings>.

=cut

sub plan {
    my ($class, %opts) = @_;

    my $project = _absolute_existing($opts{project}, 'project');
    my $config  = _absolute_existing($opts{config_dir}, 'config_dir');

    my $writable = _absolute_existing_list($opts{writable}, 'writable');
    my $readonly = _absolute_existing_list($opts{readonly}, 'readonly');

    my $read_policy = defined $opts{read_policy} && length $opts{read_policy}
        ? $opts{read_policy}
        : 'strict';
    croak "read_policy must be strict or credentials (got: $read_policy)"
        unless $read_policy =~ /\A(?:strict|credentials)\z/;

    my $clio_bin = $opts{clio_bin};
    croak 'clio_bin is required' unless defined $clio_bin && length $clio_bin;
    $clio_bin = abs_path($clio_bin) || _abs_lexical($clio_bin);
    croak "clio_bin does not exist: $clio_bin" unless -f $clio_bin;

    my $clio_src = $opts{clio_src} || dirname($clio_bin);
    $clio_src = abs_path($clio_src) || _abs_lexical($clio_src);

    # $^X is not always absolute: a script started through
    # "#!/usr/bin/env perl" reports the bare name, and a relative interpreter
    # path resolves against the sandboxed cwd, which is the project.
    my $perl = $opts{perl} || $^X;
    if (!File::Spec->file_name_is_absolute($perl) || !-x $perl) {
        $perl = _find_in_path($perl) || $perl;
    }
    croak "perl interpreter not found: $perl" unless -x $perl;
    $perl = abs_path($perl) || _abs_lexical($perl);

    my $args = $opts{args};
    croak 'args must be an array reference' unless ref($args) eq 'ARRAY';

    my $net = defined $opts{net} && length $opts{net} ? $opts{net} : 'model';
    croak "net must be none, loopback, model or all (got: $net)"
        unless $net =~ /\A(?:none|loopback|model|all)\z/;

    my $ports = _normalize_ports($opts{ports});

    my $backend = $class->backend_available($opts{backend});
    croak _no_backend_message($opts{backend}) unless defined $backend;

    my $home = $opts{home};
    $home = $ENV{HOME} unless defined $home && length $home;

    my %plan = (
        backend  => $backend,
        project  => $project,
        config_dir => $config,
        clio_bin => $clio_bin,
        clio_src => $clio_src,
        perl     => $perl,
        net      => $net,
        ports    => $ports,
        writable => $writable,
        readonly => $readonly,
        read_policy => $read_policy,
        warnings => [],
    );

    if ($backend eq 'bwrap') {
        my @argv = _bwrap_argv(%plan);
        $plan{argv} = \@argv;
        $plan{env}  = { _child_env() };
        if ($net ne 'none') {
            push @{ $plan{warnings} },
                'bwrap cannot filter network by port; the sandbox shares the host network '
                . "(scope '$net' behaves like 'all'). Use --sandbox-net none, or a container "
                . 'or host firewall, for a network boundary.';
        }
    }
    else {
        my $profile = build_profile(%plan, home => $home);
        $plan{profile} = $profile;
        $plan{env}     = { _child_env() };
        $plan{argv}    = [ 'sandbox-exec', '-p', $profile, $perl, $clio_bin, @$args ];
    }

    return \%plan;
}

=head2 exec_sandboxed

Build the plan and replace the current process with the sandboxed one.

Arguments: the same as C<plan>.

Returns: never on success. On exec failure the process dies.

=cut

sub exec_sandboxed {
    my ($class, %opts) = @_;

    croak 'already running inside an OS sandbox (CLIO_SANDBOX_ACTIVE is set)'
        if active();

    my $plan = $class->plan(%opts);

    for my $warning (@{ $plan->{warnings} }) {
        print STDERR "clio: $warning\n";
    }

    # Replace the environment wholesale so nothing inherited by accident
    # reaches the sandboxed process. exec() inherits this hash.
    %ENV = %{ $plan->{env} };
    $ENV{CLIO_SANDBOX_ACTIVE} = 1;

    exec { $plan->{argv}[0] } @{ $plan->{argv} }
        or croak "cannot start $plan->{backend}: $!";
}

=head2 _no_backend_message (Internal)

Explain why no backend is available and what to install.

=cut

sub _no_backend_message {
    my ($preferred) = @_;

    if ($^O eq 'linux') {
        return "no OS sandbox backend available: install bubblewrap (bwrap)" unless defined $preferred;
        return "requested sandbox backend '$preferred' is not usable on this system";
    }
    if ($^O eq 'darwin') {
        return "no OS sandbox backend available: /usr/bin/sandbox-exec was not found"
            unless defined $preferred;
        return "requested sandbox backend '$preferred' is not usable on this system";
    }
    return 'OS sandboxing is supported on Linux and macOS only; use clio-container on this platform';
}

sub _absolute_existing {
    my ($path, $label) = @_;

    croak "$label is required" unless defined $path && length $path;
    my $abs = abs_path($path);
    croak "$label does not exist: $path" unless defined $abs;
    return $abs;
}

=head2 _absolute_existing_list (Internal)

Resolve an optional list of paths, dropping duplicates and refusing a path
that does not exist. A missing extra path is a launch error rather than a
silently narrower sandbox: the operator asked for a directory to be
reachable, and mounting nothing where they expected a directory would fail
later and further from the cause.

Arguments:
- $paths: Arrayref, single path, or undef
- $label: Name used in the error message

Returns: Arrayref of resolved absolute paths (possibly empty).

=cut

sub _absolute_existing_list {
    my ($paths, $label) = @_;

    return [] unless defined $paths;

    my @list = ref($paths) eq 'ARRAY' ? @$paths : ($paths);
    my (%seen, @clean);
    for my $path (@list) {
        next unless defined $path && length $path;
        my $abs = _absolute_existing($path, $label);
        push @clean, $abs unless $seen{$abs}++;
    }
    return \@clean;
}

sub _abs_lexical {
    my ($path) = @_;
    return File::Spec->file_name_is_absolute($path)
        ? File::Spec->canonpath($path)
        : File::Spec->rel2abs($path, getcwd());
}

sub _normalize_ports {
    my ($ports) = @_;

    my @list;
    if (ref($ports) eq 'ARRAY') {
        @list = @$ports;
    }
    elsif (defined $ports && length $ports) {
        @list = split(/[\s,]+/, $ports);
    }
    else {
        @list = (443, 8080, 9090);
    }

    my @clean;
    for my $port (@list) {
        next unless defined $port && length $port;
        croak "sandbox port must be numeric (got: $port)" unless $port =~ /\A\d+\z/;
        croak "sandbox port out of range (got: $port)" unless $port > 0 && $port < 65536;
        push @clean, int($port);
    }
    croak 'at least one sandbox port is required for the model network scope'
        unless @clean;

    my %seen;
    return [ grep { !$seen{$_}++ } @clean ];
}

=head2 _system_read_paths (Internal)

Directories the strict read policy always allows: the system runtime, the
Perl installation, and any interpreter root the running process reports
through C<@INC>.

Returns: List of existing directory paths.

=cut

sub _system_read_paths {
    my @candidates = (
        '/usr', '/bin', '/sbin', '/System', '/Library', '/dev',
        '/private/tmp', '/private/var/db/timezone', '/private/var/select',
        '/opt/homebrew', '/nix',
    );

    # Apple's /usr/bin/git is a shim that execs the real tool through xcrun,
    # so a sandbox that allows /usr but not the developer directory turns
    # every git command into a dlopen failure. The tooling is world-readable
    # by design and holds no credentials.
    push @candidates, '/Library/Developer';
    push @candidates, glob('/Applications/Xcode*.app');

    # The interpreter may live outside the system paths: Homebrew perl, a
    # local build, or a version-manager install. Its @INC entries are where
    # `use` finds modules, and denying them turns every load into a failure
    # before the sandboxed session does anything useful.
    push @candidates, grep { File::Spec->file_name_is_absolute($_) && -d $_ } @INC;

    my (%seen, @paths);
    for my $path (@candidates) {
        next unless -d $path;
        next if $seen{$path}++;
        push @paths, $path;
    }
    return @paths;
}

=head2 _darwin_user_temp_dir (Internal)

The per-user temporary directory macOS hands out through
C<confstr(_CS_DARWIN_USER_TEMP_DIR)>. It is not C<$TMPDIR>: Apple's developer
tooling (xcrun, and so every git command that goes through the shim) calls
the confstr itself, so pointing C<$TMPDIR> at C</tmp> does not move it, and a
sandbox that denies the write turns each of those commands into an error.

Returns: The directory with a trailing slash removed, or undef when it
cannot be determined.

=cut

sub _darwin_user_temp_dir {
    return undef unless $^O eq 'darwin';

    my $dir = $ENV{DARWIN_USER_TEMP_DIR};
    if (!defined $dir || !length $dir) {
        # getconf is part of libc's command-line surface and reports the same
        # value confstr returns. A failure here is not fatal: the profile
        # simply keeps the write denied and the user sees the tool's error.
        $dir = `getconf DARWIN_USER_TEMP_DIR 2>/dev/null`;
    }
    return undef unless defined $dir && length $dir;
    chomp $dir;
    $dir =~ s{/+\z}{};
    return undef unless length $dir && -d $dir;

    # The profile names real paths; macOS reports /var as /private/var, and
    # a rule written against the unresolved spelling matches nothing.
    return abs_path($dir) || $dir;
}

=head2 _child_env (Internal)

Build the environment whitelist for the sandboxed process.

Returns: Hashref of variable name to value.

=cut

sub _child_env {
    my %env;

    # Terminal and locale: the sandboxed process still draws a UI.
    for my $name (qw(TERM COLORTERM NO_COLOR LANG LANGUAGE TZ USER LOGNAME SHELL)) {
        $env{$name} = $ENV{$name} if defined $ENV{$name};
    }
    for my $name (grep { /^LC_/ } keys %ENV) {
        $env{$name} = $ENV{$name} if defined $ENV{$name};
    }
    for my $name (grep { /^XDG_/ } keys %ENV) {
        $env{$name} = $ENV{$name} if defined $ENV{$name};
    }

    # CLIO's own variables, including API keys and log level. The sandbox
    # marker is set by exec_sandboxed, not inherited.
    for my $name (grep { /^CLIO_/ && $_ ne 'CLIO_SANDBOX_ACTIVE' } keys %ENV) {
        $env{$name} = $ENV{$name} if defined $ENV{$name};
    }

    # PATH is set explicitly for bwrap; the macOS profile uses the real one.
    $env{PATH} = '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin';
    $env{HOME} = $ENV{HOME} if defined $ENV{HOME};

    # File::Temp and most toolchains honour TMPDIR. Pointing it at /tmp keeps
    # the profile from having to allow the whole per-user Darwin temp root
    # (/private/var/folders), which is shared with every other process the
    # user is running.
    $env{TMPDIR} = '/tmp';

    return %env;
}

=head2 _bwrap_argv (Internal)

Build the bubblewrap argument list.

=cut

sub _bwrap_argv {
    my (%plan) = @_;

    my $project  = $plan{project};
    my $config  = $plan{config_dir};
    my $clio_src = $plan{clio_src};
    my $perl     = $plan{perl};
    my $net      = $plan{net};

    my @argv = (
        'bwrap',
        '--die-with-parent',
        '--unshare-all',
        '--new-session',
        '--clearenv',
    );
    push @argv, '--share-net' unless $net eq 'none';

    my %env = _child_env();
    for my $name (sort keys %env) {
        my $value = $env{$name};
        next unless defined $value && length $value;
        push @argv, '--setenv', $name, $value;
    }

    # Mounts, keyed by target. The project and config mounts are writable and
    # take priority: when the CLIO checkout is also the project directory
    # (developing CLIO with CLIO), a read-only bind of the checkout must not
    # win over the writable project bind.
    my (@mount_order, %mounts);
    my $mount = sub {
        my ($args, $priority) = @_;
        my $target = $args->[-1];
        if (exists $mounts{$target}) {
            return unless $priority;
        }
        else {
            push @mount_order, $target;
        }
        $mounts{$target} = $args;
    };

    for my $dir (qw(/usr /usr/local /etc)) {
        $mount->([ '--ro-bind', $dir, $dir ]) if -d $dir;
    }

    # /bin, /sbin, /lib, /lib64 are symlinks into /usr on usrmerged systems
    # and real directories elsewhere. Recreate whichever the host has, or the
    # dynamic loader and /bin/sh are missing inside the namespace.
    for my $dir (qw(/bin /sbin /lib /lib64)) {
        next unless -e $dir;
        if (-l $dir) {
            my $target = readlink($dir);
            $mount->([ '--symlink', $target, $dir ]);
        }
        else {
            $mount->([ '--ro-bind', $dir, $dir ]);
        }
    }

    $mount->([ '--ro-bind', $clio_src, $clio_src ]);
    $mount->([ '--ro-bind', $perl, $perl ]) if $perl =~ m{^/} && -f $perl;
    $mount->([ '--bind', $project, $project ], 1);
    $mount->([ '--bind', $config, $config ], 1);

    # Opt-in extra projects and read-only roots.
    for my $dir (@{ $plan{writable} || [] }) {
        $mount->([ '--bind', $dir, $dir ], 1);
    }
    for my $dir (@{ $plan{readonly} || [] }) {
        $mount->([ '--ro-bind', $dir, $dir ]);
    }

    # Commits need an author identity. Expose the configuration files
    # read-only instead of the whole home directory.
    my $home = $ENV{HOME} || '';
    for my $path (File::Spec->catfile($home, '.gitconfig'),
                  File::Spec->catdir($home, '.config', 'git')) {
        $mount->([ '--ro-bind', $path, $path ]) if -e $path;
    }

    # /etc is bound read-only so NSS and the loader cache work. The password
    # databases are the one part of it a sandboxed process has no business
    # reading, so they are masked with an empty device.
    for my $path (qw(/etc/shadow /etc/gshadow)) {
        $mount->([ '--ro-bind', '/dev/null', $path ]) if -e $path;
    }

    push @argv, map { @{ $mounts{$_} } } @mount_order;

    push @argv, '--proc', '/proc' if -d '/proc';
    push @argv, '--dev', '/dev';
    push @argv, '--tmpfs', '/tmp';

    push @argv, '--chdir', $project;
    push @argv, '--', $perl, $plan{clio_bin}, @{ $plan{args} };

    return @argv;
}

=head2 build_profile

Build the macOS sandbox policy profile (SBPL).

Arguments: the keys from C<plan>, plus C<home> to locate credential paths.

Returns: Profile text.

=cut

sub build_profile {
    my (%plan) = @_;

    my $project = $plan{project};
    my $config  = $plan{config_dir};
    my $clio    = $plan{clio_src};
    my $net     = $plan{net};
    my $ports   = $plan{ports} || [];
    my $home    = defined $plan{home} && length $plan{home} ? $plan{home} : ($ENV{HOME} || '');
    my $policy  = $plan{read_policy} || 'strict';
    my @writable = ($project, $config, @{ $plan{writable} || [] });
    my @readonly = @{ $plan{readonly} || [] };

    # The profile names real paths. macOS resolves /var to /private/var, so a
    # rule written against the unresolved spelling matches nothing and the
    # project ends up read-only.
    for my $path (\$project, \$config, \$clio, \$home, \(@writable), \(@readonly)) {
        next unless defined $$path && length $$path;
        my $resolved = abs_path($$path);
        $$path = $resolved if defined $resolved;
    }

    for my $path ($project, $config, $clio, $home, @writable, @readonly) {
        next unless defined $path && length $path;
        croak "sandbox profile cannot express a path containing a quote or backslash: $path"
            if $path =~ /["\\]/;
    }

    my %seen_writable;
    @writable = grep { !$seen_writable{$_}++ } @writable;
    my %seen_readonly;
    @readonly = grep { !$seen_readonly{$_}++ } @readonly;

    my @lines;

    push @lines, '(version 1)', '(deny default)';

    # Execution and signals. A child of this launch is the boundary for
    # signals: another process on the host is not in that set, and process
    # groups are deliberately absent because a background job shares the
    # invoking shell's group.
    push @lines, '(allow process-exec*)', '(allow process-fork)';
    push @lines, '(allow signal (target self))';
    push @lines, '(allow signal (target children))';
    push @lines, '(allow signal (target same-sandbox))';
    push @lines, '(allow sysctl-read)';

    # Only the mach services the Perl runtime reaches for at startup. The
    # pasteboard, keychain, and launchd job control stay denied.
    for my $service (qw(
        com.apple.cfprefsd.agent
        com.apple.cfprefsd.daemon
        com.apple.system.logger
        com.apple.system.notification_center
        com.apple.system.opendirectoryd.libinfo
        com.apple.system.DirectoryService.libinfo_v1
        com.apple.bsd.dirhelper
        com.apple.SystemConfiguration.configd
        com.apple.system.networkd.settings
    )) {
        push @lines, "(allow mach-lookup (global-name \"$service\"))";
    }

    if ($policy eq 'credentials') {
        # Weaker policy: all reads allowed, credential locations denied by
        # name. Enumerating what the Perl runtime touches is brittle, but a
        # readable secret plus an allowed socket is still a leak, so the
        # obvious credential paths are carved back out.
        push @lines, '(allow file-read*)';
    }
    else {
        # Strict policy: data reads only where the session legitimately
        # needs them. Metadata reads stay open because path resolution
        # (abs_path, FindBin) stats every component on the way down - a
        # metadata deny on /Users makes the loader resolve the entry point
        # against '/' and module loading fails before any user code runs.
        push @lines, '(allow file-read-metadata)';
        push @lines, '(allow file-read* (literal "/"))';

        for my $dir (_system_read_paths()) {
            push @lines, "(allow file-read* (subpath \"$dir\"))";
        }

        # Name resolution, TLS trust, and the timezone database. These are
        # files, not directories: allowing /private/etc wholesale would put
        # the password file back in reach, which is the thing this policy
        # exists to prevent.
        for my $dir (qw(/private/etc/ssl /private/etc/terminfo /etc/ssl /etc/terminfo)) {
            push @lines, "(allow file-read* (subpath \"$dir\"))" if -d $dir;
        }
        for my $file (qw(
            /private/etc/hosts /private/etc/resolv.conf /private/etc/localtime
            /private/etc/protocols /private/etc/services
        )) {
            push @lines, "(allow file-read* (literal \"$file\"))" if -e $file;
        }

        for my $dir (grep { defined && length } @writable, @readonly, $clio) {
            push @lines, "(allow file-read* (subpath \"$dir\"))";
        }
    }

    # Credential locations are denied under both policies. Under strict they
    # are already outside the allowlist; the explicit deny keeps them closed
    # when one of them happens to sit inside an allowed subtree.
    if (length $home) {
        for my $secret (map { File::Spec->catdir($home, $_) } qw(
            .ssh .gnupg .aws .kube .docker
            Library/Keychains
            .config/gh .config/gcloud .local/share/keyrings
        )) {
            push @lines, "(deny file-read* (subpath \"$secret\"))";
        }
        for my $secret (map { File::Spec->catfile($home, $_) } qw(
            .netrc .git-credentials .npmrc .pypirc .zsh_history .bash_history
        )) {
            push @lines, "(deny file-read* (literal \"$secret\"))";
        }
    }
    push @lines, "(deny file-read* (subpath \"/Library/Keychains\"))";

    # Writes only inside the project (plus any opt-in extra project), CLIO's
    # own state, and the temp dirs a build or a test run needs.
    push @lines, '(deny file-write*)';
    for my $dir (@writable) {
        push @lines, "(allow file-write* (subpath \"$dir\"))";
    }
    push @lines, '(allow file-write* (subpath "/private/tmp"))';
    push @lines, '(allow file-write* (literal "/dev/null"))';

    # Apple's developer tooling writes a cache into the per-user temp
    # directory through confstr, not through $TMPDIR, so setting TMPDIR is
    # not enough to keep it inside /tmp.
    if (my $user_temp = _darwin_user_temp_dir()) {
        push @lines, "(allow file-read* (subpath \"$user_temp\"))";
        push @lines, "(allow file-write* (subpath \"$user_temp\"))";
    }

    # The controlling terminal is a pty device (/dev/ttysNNN), not /dev/tty,
    # so a literal rule never matches. file-ioctl is what tcgetattr,
    # tcsetattr, and TIOCGWINSZ go through; without it the terminal stays in
    # cooked mode with echo on and the UI is unusable.
    push @lines, '(allow file-write* (regex #"^/dev/tty[^/]*$"))';
    push @lines, '(allow file-ioctl (regex #"^/dev/tty[^/]*$"))';

    if ($net eq 'none') {
        push @lines, '(deny network*)';
    }
    elsif ($net eq 'loopback') {
        push @lines, '(deny network*)';
        push @lines, '(allow network-outbound (remote ip "localhost:*"))';
    }
    elsif ($net eq 'model') {
        # Name lookup goes through mDNSResponder over a unix socket that no
        # port matches, so the blanket allow comes first, the deny that
        # follows matches IP sockets only, and the unix socket plus the
        # per-port allows are evaluated after it.
        push @lines, '(deny network*)';
        push @lines, '(allow network-outbound)';
        push @lines, '(deny network-outbound (remote ip "*:*"))';
        push @lines, '(allow network-outbound (literal "/private/var/run/mDNSResponder"))';
        for my $port (@$ports) {
            push @lines, "(allow network-outbound (remote ip \"*:$port\"))";
        }
    }
    else {
        push @lines, '(allow network-outbound)';
    }

    return join("\n", @lines) . "\n";
}

1;
