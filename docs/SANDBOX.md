<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# CLIO Sandbox Mode

> **For the full security architecture overview, see [SECURITY.md](SECURITY.md).**
> This document covers the sandbox layers and what each one actually bounds.

CLIO has three ways to bound a session, and they are not the same kind of
control:

| Mode | Flag | What bounds the process | Portable |
|------|------|------------------------|----------|
| **Soft sandbox** | `--sandbox` | CLIO's own path checks and tool gates | yes |
| **OS sandbox** | `--sandbox-os` | bubblewrap (Linux) or `sandbox-exec` (macOS) around the whole process | no |
| **Container** | `clio-container` | Docker: the project plus a CLIO auth volume are mounted | yes, with Docker |

`clio-sandbox` is a launcher for `--sandbox-os` with per-project state; it is
not a fourth layer.

The soft sandbox is a policy layer. It stops accidents and keeps the agent
inside the project, but a shell command escapes it by existing: the checks
only see the paths a tool says it will touch. The OS sandbox and the container
are boundaries. Use them when the answer cannot be "trust the agent".

---

## Soft Sandbox (`--sandbox`)

```bash
clio --sandbox --new
clio --sandbox --resume
```

Restricts file access to the project directory, blocks network tools, and
refuses the tools that cannot be contained by a path check.

### What gets restricted

| Tool | Behavior under `--sandbox` |
|------|---------------------------|
| `file_operations` | Allowed inside the project, refused outside |
| `version_control` | Repository path must resolve inside the project |
| `apply_patch` | Refused entirely |
| `terminal_operations` | Refused entirely |
| `web_operations` | Refused entirely |
| `remote_execution` | Refused entirely |
| `agent_operations` | Refused entirely |
| `code_intelligence` | Refused entirely |
| MCP tools | Refused entirely |
| Plugin tools | Refused entirely |
| `bus_operations` | Refused when registered (see note) |
| `memory_operations`, `todo_operations`, `interact` | Unaffected |

Tools that the sandbox refuses are not registered, so they do not appear in
the tool list the model is shown. The model is told the boundary in the
`## Sandbox` section of the system prompt rather than discovering it by
failing. `bus_operations` is the one exception to "not registered": it is
registered whenever the session has joined the bus, independent of sandbox
mode, and then refuses every call at runtime ("The --sandbox flag blocks all
bus operations").

### Path resolution

Every path is resolved to absolute form before the containment test:

- Relative paths resolve against the session working directory
- `~` is expanded
- Symlinks are followed through the deepest existing ancestor, so a symlinked
  directory inside the project cannot carry a write to its target outside it
- A path that cannot be resolved is refused

```text
# The boundary is the project directory
/Users/me/project/file.txt          allowed
/Users/me/project/../other/file.txt refused
/etc/passwd                         refused
```

### Limitations

The soft sandbox cannot contain a shell command, which is why
`terminal_operations` and `apply_patch` are refused outright. Two further
limits matter:

- `memory_operations` and `todo_operations` write to CLIO's own data
  directories (sessions, project data, `~/.clio`). That is CLIO state, not
  project content, and it is outside the soft boundary by design.
- `skill_create` with `scope: user` writes prompt content to `~/.clio/skills`.
  Skills are instructions, not actions, but the file persists into later
  sessions. Do not treat a soft-sandboxed session as unable to leave anything
  behind.

For a real boundary, use an OS sandbox or a container.

---

## OS Sandbox

```bash
clio --sandbox-os --new
clio --sandbox-os --sandbox-read credentials --new
clio --sandbox-os --sandbox-write-dir ~/other-project --new
```

`--sandbox-os` starts an operating-system sandbox around the CLIO process and
re-executes CLIO inside it. It implies `--sandbox` and it implies
`--sandbox-os-confined`, because after the re-exec the process really is
confined.

`clio-sandbox` (next section) is the launcher for daily use: it sets up
per-project state and the sandbox home, then hands the process to
`--sandbox-os`. There is one sandbox implementation, not two.

### Backends

| Platform | Backend | Mechanism |
|----------|---------|-----------|
| Linux | `bwrap` (bubblewrap) | Mount namespace, empty environment, project and CLIO config are the only writable mounts, `/etc/shadow` masked |
| macOS | `sandbox-exec` | SBPL policy profile: reads and writes allowlisted per policy, network scoped |

On Linux, install bubblewrap (`apt install bubblewrap`, `dnf install
bubblewrap`, `pacman -S bubblewrap`). On macOS, `sandbox-exec` ships with the
system; it is deprecated by Apple but still the only built-in way to sandbox a
CLI process. For stronger isolation on macOS, use a container.

`--sandbox-os` fails with a clear message when no backend is available. It is
never silently ignored.

### Read policy

Reads are governed by `--sandbox-read`:

| Policy | What the session may read |
|--------|---------------------------|
| `strict` (default) | The project, the config directory, the CLIO checkout, a fixed set of system paths, and anything passed to `--sandbox-read-dir` |
| `credentials` | Everything except the named credential locations |

`strict` is the default because a sandbox that lets a shell read
`/etc/passwd`, `~/.ssh/id_ed25519`, or another project is not a boundary worth
the name. Metadata reads stay open: resolving a path stats every component on
the way down, so denying metadata makes the loader resolve the entry point
against `/` and module loading fails before any user code runs.

Allowed as data under `strict`:

- The project directory and the config directory
- The CLIO checkout the process is running from
- `/usr`, `/bin`, `/sbin`, `/System`, `/Library`, `/dev`, `/private/tmp`,
  `/private/var/select`, the timezone database, `/opt/homebrew`, `/nix`, the
  Xcode or Command Line Tools directory (Apple's `/usr/bin/git` is a shim that
  loads through xcrun), and the interpreter's `@INC` roots
- The TLS trust store (`/private/etc/ssl`, `/etc/ssl`) and the terminal
  capability database (`/private/etc/terminfo`, `/etc/terminfo`)
- The name-resolution and timezone files: `/private/etc/hosts`,
  `/private/etc/resolv.conf`, `/private/etc/localtime`,
  `/private/etc/protocols`, `/private/etc/services`

Denied under `strict`:

- Everything outside that list, as data. `cat /etc/passwd` returns
  `Operation not permitted` because `/private/etc` is not on the list and the
  password file is not one of the individual files that are.
- Credential locations, even when they sit inside an allowed subtree:
  `~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.kube`, `~/.docker`,
  `~/Library/Keychains`, `/Library/Keychains`, `~/.config/gh`,
  `~/.config/gcloud`, `~/.local/share/keyrings`, `~/.netrc`,
  `~/.git-credentials`, `~/.npmrc`, `~/.pypirc`, and the shell histories.

`credentials` is the older, weaker policy: all reads allowed, with the same
credential locations carved back out. Use it when a session genuinely needs to
read elsewhere and `--sandbox-read-dir` would be a list of everything.

### Write boundary

Writes are denied outside the project, the config directory, `/private/tmp`,
`/dev/null`, and the controlling terminal. Two flags widen it, and both are
repeatable:

```bash
clio --sandbox-os --sandbox-write-dir ~/project-b --new
clio --sandbox-os --sandbox-read-dir ~/reference --new
```

`--sandbox-write-dir` adds a directory the session may write; it is also
readable. `--sandbox-read-dir` adds a directory that is readable only. Both
accept a path that exists - a missing path is a launch error, not a silently
narrower sandbox.

The writable set reaches the tools, not only the profile: the launcher exports
`CLIO_SANDBOX_WRITE_DIRS`, and `file_operations`, `version_control`,
`apply_patch`, and the `working_directory` check in `terminal_operations`
accept a path inside any entry. The boundary the process runs inside and the
boundary the tools believe in are the same set.

Passing either flag without `--sandbox-os` prints a note on stderr; nothing is
silently dropped.

### What the OS layer changes

**Linux (bubblewrap)**

- The project directory and the CLIO config directory are the only writable
  mounts
- `$HOME` is not mounted. `~/.ssh`, other projects, and other users' data are
  absent rather than denied
- `/usr`, `/usr/local`, and `/etc` are read-only; `/bin`, `/sbin`, `/lib`,
  `/lib64` are recreated as their host symlinks or mounts
- `/etc/shadow` and `/etc/gshadow` are masked with `/dev/null`
- `~/.gitconfig` and `~/.config/git` are mounted read-only so commits keep
  their author identity
- `/tmp` is a private tmpfs; `/proc` and `/dev` are minimal
- The child starts with a cleared environment: `TERM`, locale, colour,
  `XDG_*`, and `CLIO_*` variables are passed explicitly. A provider key
  survives only if it is a `CLIO_*` name such as `CLIO_API_KEY`; a
  provider-specific name like `ANTHROPIC_API_KEY` is cleared and does not
  reach the sandboxed process

**macOS (sandbox-exec)**

- Writes are denied outside the project, the config directory, `/private/tmp`,
  the per-user temp directory (Apple tooling writes its xcrun cache there
  through `confstr`, not through `$TMPDIR`), `/dev/null`, and the controlling
  tty
- Reads follow `--sandbox-read` as described above
- The pasteboard and keychain are not reachable
- Signals reach only processes this launch created, so the agent cannot signal
  your shell or editor
- The terminal pty is writable and `file-ioctl` is allowed, or the UI cannot
  set raw mode

### Network scopes

```bash
--sandbox-net none       # no sockets at all
--sandbox-net loopback   # loopback only, every port
--sandbox-net model      # DNS + outbound TCP to --sandbox-net-port (default)
--sandbox-net all        # unrestricted outbound
```

`model` is the default because it is the narrowest scope that still reaches a
model: name lookup plus outbound TCP to the configured ports, default
**443, 8080, 9090**. 443 covers hosted providers; 8080 and 9090 cover the
usual local servers. Override with:

```bash
clio --sandbox-os --sandbox-net model --sandbox-net-port 443 --new
```

The `model` scope keeps one unix socket open - mDNSResponder's - because macOS
resolves names through the system resolver, not by opening a socket to port
53. It also allows the SystemConfiguration services that supply resolver
configuration. Without them every provider call fails with a DNS error that
looks like a network problem.

Two constraints are worth knowing:

- **bwrap cannot filter by port** without elevated privileges. On Linux,
  `loopback` and `model` both share the host network and behave like `all`;
  only `none` is enforced. The launcher says so on startup.
- A provider on a non-standard port needs `--sandbox-net all` or that port
  added to `--sandbox-net-port`.

### Tool surface inside the OS sandbox

With `--sandbox-os`, the write tools the soft sandbox refuses become available
because the OS layer is now the boundary:

- `terminal_operations` runs. CommandAnalyzer classification still applies;
  critical-risk commands are denied when there is no interactive TTY.
- `apply_patch` runs. Every path in a patch is resolved and refused if it
  falls outside the project or another `--sandbox-write-dir`.
- `file_operations` and `version_control` are unchanged, with the same
  widened boundary.

Still refused, because the OS layer does not narrow them:

- `web_operations` - network is the container's or the host's business, not
  the path sandbox's
- `remote_execution`, `agent_operations` - they reach outside by design
- MCP and plugin tools - they spawn external processes whose confinement this
  layer does not assert
- `code_intelligence` - whole-tool block; use `grep_search` and `read_file`
- `bus_operations` - the bus is a peer channel, not a filesystem path; the
  runtime refusal under `--sandbox` still applies, because `--sandbox-os`
  implies `--sandbox`

### Informational commands

`--sandbox-os` is skipped for `--help`, `--sessions`, and the `--list-*`
modes. They read the config directory and exit; requiring a sandbox backend to
print a list would be a dependency for no gain.

---

## Per-project launcher (`clio-sandbox`)

```bash
./clio-sandbox                    # current directory, new session
./clio-sandbox ~/project          # named project
./clio-sandbox ~/project --resume # resume that project's last session
```

`clio-sandbox` is a launcher, not a second sandbox. It resolves the project,
gives it its own CLIO state, sets the sandbox home, and execs
`clio --sandbox-os`. Everything it enforces comes from the OS layer described
above.

### State layout

```text
~/.clio-sandbox/
├── profile/                 seed copied from ~/.clio on first run; never mounted
│   ├── config.json
│   ├── skills.json  skill-repositories.json
│   └── skills/  skill-cache/
├── home/                    the sandbox's HOME (git, npm, caches)
└── projects/
    └── writing-7faff67f/    CLIO_CONFIG_DIR for ~/writing
        ├── config.json      providers and aliases, copied once
        ├── skills.json  skill-repositories.json  skills/  skill-cache/
        ├── sessions/
        └── projects/<uuid>/ (long-term memory, per-project data)
```

Each project gets its own config directory, so sessions, long-term memory,
skills, and configuration overrides do not leak between projects. The
directory name is the project's basename plus a digest of its absolute path:
two checkouts that share a name stay separate.

`config.json` is copied into a new project once and then belongs to it. Editing
a provider in one project does not change another. Skills are copied rather
than linked, because the sandbox can write its own state but must not be able
to write the seed; delete the copy in a project to pick up the seed's version
again.

`$HOME` inside the sandbox is `~/.clio-sandbox/home`, and the XDG roots point
inside it. A `.gitconfig` is seeded with `user.name` and `user.email` from the
host so commits have an author; credential helpers and URL rewrite rules are
deliberately not copied, because that is where tokens live.

### One project by default, more on request

The session may write the project directory, its own state directory, and the
sandbox home. That is the whole list. To work across two projects in one
session, opt in explicitly:

```bash
CLIO_SANDBOX_PROJECTS="$HOME/novel:$HOME/worldbook" ./clio-sandbox ~/novel
```

Colon-separated, each entry must exist, and every entry becomes both writable
and readable. Everything else stays out of reach. `--sandbox-write-dir` does
the same thing without the launcher.

### Environment

| Variable | Purpose | Default |
|----------|---------|---------|
| `CLIO_SANDBOX_STATE` | State root | `~/.clio-sandbox` |
| `CLIO_SANDBOX_PROJECTS` | Extra writable projects, colon-separated | none |
| `CLIO_SANDBOX_READ` | Read policy: `strict` or `credentials` | `strict` |
| `CLIO_SANDBOX_READ_DIRS` | Extra readable directories, colon-separated | none |
| `CLIO_SANDBOX_NET` | Network scope | `model` |
| `CLIO_SANDBOX_PORTS` | Ports the `model` scope may reach | `443 8080 9090` |
| `CLIO_SANDBOX_TOOLS` | Restrict the tool set (passed as `--enable`) | sandbox default set |
| `CLIO_SANDBOX_SEED` | Directory the profile is seeded from | `~/.clio` |
| `CLIO_SANDBOX_SRC` | CLIO checkout to run | this script's directory |
| `CLIO_SANDBOX_DRY_RUN` | Print the plan and run nothing | unset |

A dry run prints the resolved project, state directory, sandbox home, network
scope, and the exact command line:

```bash
CLIO_SANDBOX_DRY_RUN=1 ./clio-sandbox ~/project
```

---

## Container Sandbox (`clio-container`)

For complete filesystem isolation, `clio-container` runs CLIO in Docker with
the project mounted at `/workspace`. A second volume holds CLIO's auth state
(provider configuration) at `/root/.clio` so it persists across runs.

### Requirements

- Docker installed and running
- macOS: Docker Desktop or [Colima](https://github.com/abiosoft/colima)
- Linux: Docker Engine

### Usage

```bash
./clio-container                           # current directory
./clio-container ~/projects/myapp          # specific project
./clio-container ~/projects/myapp --resume # resume a session
./clio-container ~/projects/myapp --debug --new
```

### What it does

1. Checks Docker
2. Creates an auth volume so provider configuration persists
3. Pulls the latest image
4. Starts the container with `--cap-drop ALL`,
   `--security-opt no-new-privileges`, the project mounted at `/workspace`,
   and `--sandbox --sandbox-os-confined`
5. Destroys the container on exit; the auth volume survives

The `--sandbox-os-confined` flag is the container's assertion: Docker is the
OS boundary, so the agent may run commands and apply patches inside it.

### Security properties

| Property | Status |
|----------|--------|
| Filesystem access | Limited to the mounted project directory and the auth volume |
| Write tools | Enabled inside the container |
| Sandbox mode | Enabled |
| Container capabilities | All dropped |
| Privilege escalation | Blocked |
| Network access | Unrestricted |

Docker isolation is a mount and capability boundary, not a network boundary.
The container reaches the provider API, and any other host the model can ask a
shell to reach. Add `--network none` (and a local model) if the session must
be offline.

### Manual Docker usage

```bash
docker volume create clio-auth

docker run -it --rm \
    --cap-drop ALL \
    --security-opt no-new-privileges \
    -v "$(pwd)":/workspace \
    -v clio-auth:/root/.clio \
    -w /workspace \
    ghcr.io/syntheticautonomicmind/clio:latest \
    --sandbox --sandbox-os-confined --new
```

### Environment variables

| Variable | Description | Default |
|----------|-------------|---------|
| `CLIO_IMAGE` | Override container image | `ghcr.io/syntheticautonomicmind/clio:latest` |

---

## Asserting confinement

`--sandbox-os-confined` tells CLIO that an OS sandbox already confines this
process. It lifts the `terminal_operations` and `apply_patch` whole-tool
blocks under `--sandbox`; nothing else changes.

Use it when CLIO runs inside a boundary it did not create: a container, a
bubblewrap invocation, a `sandbox-exec` profile, a CI runner with its own
isolation.

```bash
# Meaningful together with --sandbox
clio --sandbox --sandbox-os-confined --new

# Or let CLIO create the boundary itself
clio --sandbox-os --new
```

Without `--sandbox` the flag does nothing and says so on stderr:

```text
clio: --sandbox-os-confined has no effect without --sandbox; use --sandbox-os to run inside an OS sandbox
```

What still applies with the flag:

- CommandAnalyzer classification for `terminal_operations`
- An explicit `working_directory` outside the project (and outside any
  `CLIO_SANDBOX_WRITE_DIRS` entry) is refused
- Per-path containment for `apply_patch`, `file_operations`, and
  `version_control`
- Every other sandbox restriction (network, remote, agent, MCP, plugin, code
  intelligence)

What it does not do: it does not confine anything. Passing it in a bare
session leaves a shell command free to read and write anywhere you can.

---

## When to use each mode

| Scenario | Recommendation |
|----------|----------------|
| Conversational work on your own machine | `--chat` (sandboxed, restricted tools) |
| Trusted local development | No sandbox |
| Exploring an unfamiliar codebase | `--sandbox` |
| Agent must edit and run inside a boundary | `clio-sandbox` or `--sandbox-os` |
| CI or unattended automation | `clio-container` or `--sandbox-os`, never bare `--sandbox-os-confined` |
| Maximum isolation | `clio-container` with `--network none` |

---

## Additional security features

These work independently of sandbox mode.

### Tool filtering

```bash
clio --sandbox --enable file_operations,version_control --new
clio --disable web_operations,remote_execution,agent_operations --new
```

Filtering happens at registration: a disabled tool never loads, so the model
cannot call it. Sandbox mode uses the same mechanism for the tools it refuses.

For persistent configuration:

```text
/config set disabled_tools web_operations,remote_execution
```

### Secret redaction

```text
/config set redact_level strict         # PII, crypto, API keys, tokens
/config set redact_level standard       # same as strict (default)
/config set redact_level api_permissive # lets API keys through
/config set redact_level pii            # PII only
/config set redact_level off            # Disabled
```

See `CLIO::Security::SecretRedactor`.

### Invisible character filtering

CLIO strips zero-width and directional-override characters from user input so
a prompt injection cannot hide behind them. See
`CLIO::Security::InvisibleCharFilter`.

### Path authorization

Outside sandbox mode, `CLIO::Security::PathAuthorizer` tracks which paths the
session may touch and asks before widening that set.

---

## Best practices

1. Review changes before committing
2. Use `--sandbox` when exploring unfamiliar code
3. Use `clio-sandbox` when the agent needs to write and run inside a boundary;
   it gives each project its own state and a sandbox home
4. Keep `--sandbox-read strict` unless the session genuinely needs to read
   elsewhere; widen with `--sandbox-read-dir` rather than turning the policy
   off
5. Use containers for untrusted code
6. Decide about network explicitly: `--sandbox-net` for `--sandbox-os`,
   `--network` for containers
7. Enable secret redaction

## See also

- [USER_GUIDE.md](USER_GUIDE.md) - general usage
- [SECURITY.md](SECURITY.md) - security architecture
- [REMOTE_EXECUTION.md](REMOTE_EXECUTION.md) - remote execution (blocked in sandbox)
