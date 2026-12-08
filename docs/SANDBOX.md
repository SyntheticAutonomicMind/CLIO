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
| **Container** | `clio-container` | Docker: only the project is mounted | yes, with Docker |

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
| `memory_operations`, `todo_operations`, `interact` | Unaffected |

Tools that the sandbox refuses are not registered, so they do not appear in
the tool list the model is shown. The model is told the boundary in the
`## Sandbox` section of the system prompt rather than discovering it by
failing.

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
clio --sandbox-os --sandbox-net none --new
```

`--sandbox-os` starts an operating-system sandbox around the CLIO process and
re-executes CLIO inside it. It implies `--sandbox` and it implies
`--sandbox-os-confined`, because after the re-exec the process really is
confined.

### Backends

| Platform | Backend | Mechanism |
|----------|---------|-----------|
| Linux | `bwrap` (bubblewrap) | Mount namespace, empty environment, project and CLIO config are the only writable mounts |
| macOS | `sandbox-exec` | SBPL policy profile: writes denied outside the project, credential locations denied reads, network scoped |

On Linux, install bubblewrap (`apt install bubblewrap`, `dnf install
bubblewrap`, `pacman -S bubblewrap`). On macOS, `sandbox-exec` ships with the
system; it is deprecated by Apple but still the only built-in way to sandbox a
CLI process. For stronger isolation on macOS, use a container.

`--sandbox-os` fails with a clear message when no backend is available. It is
never silently ignored.

### What the OS layer changes

**Linux (bubblewrap)**

- The project directory and the CLIO config directory are the only writable
  mounts
- `$HOME` is not mounted. `~/.ssh`, other projects, and other users' data are
  absent rather than denied
- `/usr`, `/usr/local`, and `/etc` are read-only; `/bin`, `/sbin`, `/lib`,
  `/lib64` are recreated as their host symlinks or mounts
- `~/.gitconfig` and `~/.config/git` are mounted read-only so commits keep
  their author identity
- `/tmp` is a private tmpfs; `/proc` and `/dev` are minimal
- The child starts with a cleared environment: `TERM`, locale, colour, and
  `CLIO_*` variables (including provider API keys) are passed explicitly

**macOS (sandbox-exec)**

- Writes are denied outside the project, the config directory,
  `/private/tmp`, `/private/var/folders`, `/dev/null`, and the controlling tty
- Reads are open except for credential locations: `~/.ssh`, `~/.gnupg`,
  `~/.aws`, `~/.kube`, `~/.docker`, `~/Library/Keychains`, cloud and package
  manager config, and shell histories
- The pasteboard and keychain are not reachable
- Signals reach only processes this launch created, so the agent cannot signal
  your shell or editor
- The terminal pty is writable and `file-ioctl` is allowed, or the UI cannot
  set raw mode

### Network scopes

```bash
--sandbox-net none       # no sockets at all
--sandbox-net loopback   # loopback only, every port (macOS in practice)
--sandbox-net model      # DNS + outbound TCP to --sandbox-net-port (default)
--sandbox-net all        # unrestricted outbound
```

`model` is the default because it is the narrowest scope that still reaches a
model: DNS plus outbound TCP to the configured ports, default **443, 8080,
9090**. 443 covers hosted providers; 8080 and 9090 cover the usual local
servers. Override with:

```bash
clio --sandbox-os --sandbox-net model --sandbox-net-port 443 --new
```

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
  falls outside the project.
- `file_operations` and `version_control` are unchanged.

Still refused, because the OS layer does not narrow them:

- `web_operations` - network is the container's or the host's business, not
  the path sandbox's
- `remote_execution`, `agent_operations` - they reach outside by design
- MCP and plugin tools - they spawn external processes whose confinement this
  layer does not assert
- `code_intelligence` - whole-tool block; use `grep_search` and `read_file`

### Informational commands

`--sandbox-os` is skipped for `--help`, `--sessions`, and the `--list-*`
modes. They read the config directory and exit; requiring a sandbox backend to
print a list would be a dependency for no gain.

---

## Container Sandbox (`clio-container`)

For complete filesystem isolation, `clio-container` runs CLIO in Docker with
the project as the only mount.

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
| Filesystem access | Limited to the mounted project directory |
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
- An explicit `working_directory` outside the project is refused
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
| Agent must edit and run inside a boundary | `--sandbox-os` |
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
/config set redact_level standard   # PII, crypto, API keys, tokens
/config set redact_level pii        # PII only
/config set redact_level off        # Disabled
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
3. Use `--sandbox-os` when the agent needs to write and run inside a boundary
4. Use containers for untrusted code
5. Decide about network explicitly: `--sandbox-net` for `--sandbox-os`,
   `--network` for containers
6. Enable secret redaction

## See also

- [USER_GUIDE.md](USER_GUIDE.md) - general usage
- [SECURITY.md](SECURITY.md) - security architecture
- [REMOTE_EXECUTION.md](REMOTE_EXECUTION.md) - remote execution (blocked in sandbox)
