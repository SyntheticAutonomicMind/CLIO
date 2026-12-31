<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# Remote Execution Architecture

Architecture reference for CLIO's distributed agent execution system.

For user-facing documentation, see [REMOTE_EXECUTION.md](REMOTE_EXECUTION.md).

---

## Overview

CLIO's remote execution system enables a local agent to execute tasks on remote systems via SSH. A local CLIO instance copies itself to the remote, runs a task, and retrieves results - all within a single tool call.

### Key Modules

| Module | Lines | Purpose |
|--------|-------|---------|
| `CLIO::Tools::RemoteExecution` | ~2155 | Tool implementation (7 operations) |
| `CLIO::Core::DeviceRegistry` | ~540 | Device/group management (`devices.json`) |

---

## Distribution Method

Remote execution uses **rsync** to copy the local CLIO installation to the remote system:

```text
Local CLIO install --rsync--> /tmp/clio-<random>/ on remote
```

This ensures:
- Version consistency (remote always matches local)
- No dependency on GitHub releases or network connectivity from the remote
- Works on air-gapped networks (only needs SSH between local and remote)

Rsync excludes `.git/`, `~/.clio/projects/<uuid>/sessions/`, and other non-essential files.

---

## Security Model

### Credential Handling

- **API key** is passed via environment variable (`CLIO_API_KEY`), never persisted on remote
- **GitHub Copilot tokens** are auto-populated from the local session's active token
- No `config.json` is written on the remote with credentials
- Cleanup removes the entire CLIO installation after execution (default behavior)

### SSH

- Standard SSH key authentication (uses system default or specified key)
- The connectivity probe runs `ssh -o BatchMode=yes -o ConnectTimeout=5`, so a host-key or password prompt fails fast instead of hanging
- Port configurable (default 22)
- Host/port validation prevents injection attacks

---

## Operations

### execute_remote

Primary operation. Runs a single task on one remote system:

1. Validate SSH connectivity
2. Rsync CLIO to remote temp directory
3. Create minimal config with API credentials
4. Execute CLIO in non-interactive mode (`--input "task" --exit`)
5. Capture stdout/stderr
6. Retrieve specified output files
7. Cleanup (if enabled)

### execute_parallel

Runs the same task on multiple devices simultaneously:

1. Resolve targets (device names, group name, or `"all"`)
2. Fork one process per target
3. Each child runs `execute_remote` independently
4. Parent collects results from all children
5. Returns aggregated results

### Other Operations

| Operation | Purpose |
|-----------|---------|
| `prepare_remote` | Pre-stage CLIO without executing |
| `cleanup_remote` | Remove CLIO from remote |
| `check_remote` | Verify SSH connectivity and requirements |
| `transfer_files` | Copy files to remote |
| `retrieve_files` | Fetch files from remote |

---

## Device Registry

Devices and groups are stored in `devices.json` - project-local `.clio/devices.json` when the directory has a `.clio/`, otherwise `~/.clio/devices.json`:

```json
{
    "devices": {
        "build-server": {
            "host": "user@build.local",
            "ssh_key": "~/.ssh/build_key",
            "description": "ARM build server"
        }
    },
    "groups": {
        "handhelds": ["steam-deck", "legion-go", "ally-x"]
    }
}
```

Managed via the `/device` command:
- `/device add <name> <host>` - Register a device
- `/device remove <name>` - Unregister
- `/device list` - Show all devices and groups
- `/device info <name>` - Show device details
- `/group create <name> <devices...>` - Create a group
- `/group addto <group> <device>` - Add device to group

The `execute_parallel` operation accepts group names or device names as targets.

---

## Feature Toggle

Remote execution can be disabled via configuration:

```text
/config set enable_remote off
```

When disabled, the `remote_execution` tool is not registered in the tool registry and is unavailable to the AI agent.

---

## Data Flow

```mermaid
graph TD
    Request[User/Agent Request] --> Route
    Route["RemoteExecution.route_operation()"] --> ExecRemote
    Route --> ExecParallel
    Route --> CheckRemote

    ExecRemote["execute_remote"] --> VEP["_validate_execute_params()"]
    VEP --> VSS["_validate_ssh_setup()"]
    VSS --> Rsync["rsync local CLIO to remote"]
    Rsync --> SshExec["_ssh_exec(clio --input 'task' --exit)"]
    SshExec --> Retrieve["retrieve output files"]
    Retrieve --> Cleanup["cleanup (if enabled)"]

    ExecParallel["execute_parallel"] --> ResolveTargets["_resolve_targets() via DeviceRegistry"]
    ResolveTargets --> Fork["fork() per target"]
    Fork --> ChildExec["each child: execute_remote()"]
    ChildExec --> Aggregate["collect & aggregate results"]

    CheckRemote["check_remote"] --> SshTest["SSH connectivity test"]

    style Request fill:#e1f5ff
    style Route fill:#fff3e0
    style ExecRemote fill:#f3e5f5
    style ExecParallel fill:#e8f5e9
    style CheckRemote fill:#fce4ec
```

---

## Limitations

- **No streaming:** Remote execution returns results after completion (no incremental output)
- **No interactive prompts:** Remote CLIO runs in `--input --exit` mode only
- **SSH required:** No support for other transport protocols
- **Single model per task:** Each remote execution uses one model (can differ per device in parallel)
