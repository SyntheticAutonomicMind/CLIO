<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# CLIO Tools Reference

**Complete reference for all CLIO tool operations**

---

## Overview

CLIO provides comprehensive tooling across multiple categories. Every tool operation displays an **action description** showing exactly what it's doing in real-time.

**Tool Categories:**
1. [file_operations](#file_operations) - 16 operations
2. [version_control](#version_control) - 11 operations
3. [terminal_operations](#terminal_operations) - 2 operations
4. [memory_operations](#memory_operations) - 13 operations (session + LTM)
5. [todo_operations](#todo_operations) - 4 operations (CRUD)
6. [web_operations](#web_operations) - 2 operations
7. [code_intelligence](#code_intelligence) - 3 operations
8. [interact](#interact) - 1 operation
9. [agent_operations](#agent_operations) - 12 operations
10. [remote_execution](#remote_execution) - 7 operations
11. [apply_patch](#apply_patch) - 1 operation
12. [bus_operations](#bus_operations) - 6 operations (conditional)
13. [skill_operations](#skill_operations) - 3 operations (conditional)

## Calling convention

Each operation is published to the model as its own callable name. Call the
name, and pass that operation's parameters at the top level. There is no
`operation` field on a per-operation callable:

```json
{"name": "read_file", "parameters": {"path": "README.md"}}
{"name": "todo_write", "parameters": {"todoList": [...]}}
{"name": "memory_store", "parameters": {"key": "k", "content": "v"}}
```

Operation names that would be ambiguous on their own are namespaced:
`read` -> `todo_read`, `write` -> `todo_write`, `delete` -> `memory_delete`,
`search` -> `memory_search`, `list` -> `memory_list`, `store` -> `memory_store`.
File operations already carry a domain prefix (`read_file`, `write_file`,
`delete_file`, `grep_search`).

`interact` and `apply_patch` are single-callable and take no operation field.
`terminal_operations` keeps the field because it has two operations (`exec`
and `validate`).

For text-based tool-call formats emitted by local models, the canonical tool
name with an explicit operation is also accepted:

```json
{"name": "file_operations", "arguments": "{\"operation\": \"read_file\", \"path\": \"README.md\"}"}
```

The operation must be explicit. A canonical tool name without an operation is
rejected; it is never inferred from the shape of the parameters.

---

## file_operations

**Tool:** `file_operations`

**Callable surface:** each operation below is emitted as its own tool name.
`file_operations` itself is not callable - calling it returns
"Unknown tool". The grouping name survives only inside text-format tool
calls that CLIO parses (`[file_operations read_file]`), which the
extractor normalizes to the real callable before dispatch.

### Search Operations

#### grep_search

**Description:** Search file contents for a pattern (text or regex). Accepts either a file or a directory as the search target — when a file is given, only that file is searched.

**Parameters:**
- `query` (string, **required**) - Search term to find in files
- `pattern` (string, optional) - Glob pattern to filter which files to search (e.g., `*.pm`, `**/*.pl`); only applies in directory mode
- `path` (string, optional) - File or directory to search (default: current directory). When a file path is given, only that file is searched.
- `is_regex` (boolean, optional) - Whether `query` is a regex pattern (default: false)

**Example Call:**
```json
{"operation": "grep_search", "query": "TODO", "path": "lib", "pattern": "**/*.pm"}
```

Search a single file:
```json
{"operation": "grep_search", "query": "TODO", "path": "lib/CLIO/Tools/FileOperations.pm"}
```

#### file_search

**Description:** Find files matching a glob pattern. Accepts either a file or a directory as the search target - when a file is given, the pattern is matched against that file alone.

**Parameters:**
- `pattern` (string, **required**) - Glob pattern (e.g., `**/*.pm`, `src/**/*.c`)
- `directory` (string, optional) - File or directory to search (default: current directory). When a file path is given, only that file is matched.

**Example Call:**
```json
{"name": "file_search", "parameters": {"pattern": "**/*.pm", "directory": "lib"}}
```

Check whether a known file matches a pattern:
```json
{"name": "file_search", "parameters": {"pattern": "**/Scanner.pm", "directory": "lib/CLIO/Code/Scanner.pm"}}
```

#### semantic_search

**Description:** Natural language code search (AI-powered).

**Parameters:**
- `query` (string, **required**) - Natural language search query
- `scope` (string, optional) - Directory to search (default: current directory)

#### read_tool_result

**Description:** Read persisted large tool results in chunks.

**Parameters:**
- `toolCallId` (string, **required**) - Tool call ID to retrieve stored result chunks
- `offset` (integer, optional) - Byte offset to start reading from (default: 0)
- `length` (integer, optional) - Number of bytes to read (default: 8192, max: 32768)

### Read Operations

#### read_file

**Description:** Read contents of a file with optional line range. The path must be a file; a directory returns "Path is a directory, not a file".

**Parameters:**
- `path` (string, **required**) - File path to read
- `start_line` (integer, optional) - Starting line number (1-indexed, inclusive)
- `end_line` (integer, optional) - Ending line number (inclusive)

#### list_dir

**Description:** List contents of a directory. The path must be a directory; a file path returns "Path is a file, not a directory".

**Parameters:**
- `path` (string, **required**) - Directory path to list
- `recursive` (boolean, optional) - List recursively (default: false)

#### file_exists

**Description:** Check if file or directory exists.

**Parameters:** `path` (string, **required**)

#### get_file_info

**Description:** Get file metadata (size, type, modified time).

**Parameters:** `path` (string, **required**)

#### get_errors

**Description:** Get compilation/lint errors for file (Perl-specific).

**Parameters:** `path` (string, **required**) or `paths` (array of strings)

### Write Operations

#### write_file (create_file / append_file)

**Description:** Write content to a file. `create_file` and `append_file` are aliases for `write_file`. `write_file` creates or overwrites; pass `append=true` (alias `append_file`) to append instead.

**Parameters:**
- `path` (string, **required**)
- `content` (string, **required**) - File content
- `append` (boolean, optional) - If true, append to existing file instead of overwriting

#### replace_string

**Description:** Find and replace text in file.

**Parameters:**
- `path` (string, **required**)
- `old_string` (string, **required**)
- `new_string` (string, **required**)

#### multi_replace_string

**Description:** Batch replace operations across multiple files.

**Parameters:**
- `replacements` (array, **required**) - Array of {path, old_string, new_string}

#### insert_at_line

**Description:** Insert content at specific line number.

**Parameters:**
- `path` (string, **required**)
- `line` (integer, **required**)
- `content` (string, **required**)

#### delete_file

**Description:** Delete file or directory.

**Parameters:**
- `path` (string, **required**)
- `recursive` (boolean, optional) - Required for directories

#### rename_file

**Description:** Rename or move files.

**Parameters:**
- `old_path` (string, **required**)
- `new_path` (string, **required**)

#### create_directory

**Description:** Create directory (with parents).

**Parameters:**
- `path` (string, **required**)
- `recursive` (boolean, optional)

---

## version_control

**Tool:** `version_control`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `status` | Show working tree status | None |
| `log` | Show commit history | `limit` (optional, default: 10) |
| `diff` | Show changes between commits | `ref1` (optional), `ref2` (optional), `file` (optional) |
| `branch` | List/create/delete/switch branches | `action` (optional): list, create, delete, switch |
| `commit` | Create a new commit | `message` (required) |
| `push` | Push commits to remote | `branch` (optional), `remote` (optional) |
| `pull` | Pull changes from remote | `branch` (optional), `remote` (optional) |
| `blame` | Show file annotation | `file` (required) |
| `stash` | Stash operations | `action` (optional): save, list, apply, drop; `index` (optional) |
| `tag` | Tag operations | `action` (optional): list, create, delete; `name` (optional) |
| `worktree` | Worktree operations | `action` (optional): list, add, remove, prune |

**Shared Parameters:**
- `repository_path` (string, optional) - Git repo path (default: `.`)

**Examples:**
```json
{"operation": "status"}
{"operation": "log", "limit": 10}
{"operation": "commit", "message": "fix: resolve bug"}
{"operation": "diff", "ref1": "HEAD~1", "ref2": "HEAD"}
```

---

## terminal_operations

**Tool:** `terminal_operations`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `exec` | Execute a shell command | `command` |
| `validate` | Check command safety before execution | `command` |

**Parameters:**
- `command` (string, **required**) - Shell command to execute
- `timeout` (integer, optional) - Idle timeout in seconds (default: 300). Command is killed only after this many seconds with no output. Active commands keep running. Hard ceiling 600s (configurable via CLIO_TERMINAL_MAX_TIMEOUT).
- `working_directory` (string, optional) - Working directory (default: `.`)
- `passthrough` (boolean, optional) - Force direct terminal access

**Examples:**
```json
{"operation": "exec", "command": "ls -la"}
{"operation": "exec", "command": "make test", "timeout": 120}
```

---

## memory_operations

**Tool:** `memory_operations`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `store` | Store session memory | `key` (required), `content` (required) |
| `retrieve` | Retrieve session memory | `key` (required) |
| `search` | Search session memory | `query` (required) |
| `list` | List all session memory | None |
| `delete` | Delete session memory | `key` (required) |
| `recall_sessions` | Search previous sessions | `query` (required), `max_sessions` (optional), `max_results` (optional) |
| `add_discovery` | Store LTM discovery | `fact` (required), `confidence` (optional) |
| `add_solution` | Store LTM solution | `error` (required), `solution` (required) |
| `add_pattern` | Store LTM pattern | `pattern` (required), `confidence` (optional) |
| `add_corroboration` | Add corroboration to LTM entry | `search_text` (required), `source_agent`/`source_session` (optional) |
| `update_ltm` | Update existing LTM entry | `search_text` (required), `replacement` (required) |
| `prune_ltm` | Clean old LTM entries | `max_age_days` (optional), `min_confidence` (optional) |
| `ltm_stats` | Show LTM statistics | None |

---

## todo_operations

**Tool:** `todo_operations`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `read` | Get current todo list | None |
| `write` | Create/replace todo list | `todoList` (array, required; IDs auto-assigned if omitted) |
| `update` | Update todo status | `todoUpdates` (array, required) |
| `add` | Add new todos | `newTodos` (array, required; IDs auto-assigned) |

---

## web_operations

**Tool:** `web_operations`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `fetch_url` | Fetch content from URL | `url` (required), `timeout` (optional) |
| `search_web` | Web search | `query` (required), `max_results` (optional) |

---

## code_intelligence

**Tool:** `code_intelligence`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `list_usages` | Find every reference to a symbol, definitions first | `symbol_name` (required), `file_paths` (optional), `context_lines` (optional), `max_results` (optional) |
| `outline` | Symbols, signatures and line ranges for a file, no bodies | `path` (required) |
| `search_history` | Semantic search git history | `query` (required), `max_results` (optional), `since` (optional) |

---

## interact

**Tool:** `interact`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `request_input` | Request user input | `message` (required), `listen_broker` (optional), `timeout` (optional) |

---

## agent_operations

**Tool:** `agent_operations`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `spawn` | Create a new sub-agent | `task` (required), `model` (optional), `working_dir` (optional) |
| `list` | List all active agents | None |
| `status` | Get agent status | `agent_id` (required) |
| `wait` | Wait for agent activity | `timeout` (optional), `poll_interval` (optional) |
| `kill` | Terminate specific agent | `agent_id` (required) |
| `killall` | Terminate all agents | None |
| `inbox` | Check unread messages | None |
| `acknowledge` | Mark messages as read | `message_ids` (optional) |
| `history` | View all messages | None |
| `send` | Send message to agent | `agent_id` (required), `message` (required) |
| `broadcast` | Send message to all agents | `message` (required) |
| `report` | Send a status report to the coordinator | `agent_id` (required) |

---

## bus_operations

**Tool:** `bus_operations` (registered only when `bus_connect` is on)

The inter-agent bus. A peer on the bus is not a sub-agent: use the bus callables for it, not `agent_operations`.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `send` | Send a message to a peer | `peer` (required), `text` (required); optional `kind`, `in_reply_to`, `thread` |
| `inbox` | Read recent inbound peer messages | `limit` (optional) |
| `acknowledge` | Send a short ack to the peer for one message | `id` (required) |
| `history` | Show recent bus traffic, both directions | `peer`, `limit` (optional) |
| `status` | Show the bus state: identity, peers, traffic | None |
| `peers` | List configured peers | None |

See [BUS.md](../BUS.md) for the envelope, the HTTP-inbox protocol and the `/bus` command.

---

## skill_operations

**Tool:** `skill_operations` (registered only when `auto_discover_skills` is on)

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `list` | List installed skills | None |
| `load` | Return the full prompt template for one skill | `name` (required) |
| `create` | Write a new markdown skill | `name`, `description`, `content` (required); optional `scope` |

---

## remote_execution

**Tool:** `remote_execution`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

| Operation | Description | Required Parameters |
|-----------|-------------|---------------------|
| `execute_remote` | Run task on remote system | `host` (required), `command` (required) |
| `execute_parallel` | Run task on multiple devices | `targets` (required), `command` (required) |
| `prepare_remote` | Pre-stage CLIO on remote | `host` (required) |
| `cleanup_remote` | Remove CLIO from remote | `host` (required) |
| `check_remote` | Verify remote connectivity | `host` (required) |
| `transfer_files` | Copy files to remote | `host` (required), `files` (required) |
| `retrieve_files` | Fetch files from remote | `host` (required), `files` (required) |

---

## apply_patch

**Tool:** `apply_patch`

**Callable surface:** each operation below is emitted as its own tool name. The parent tool name with an explicit `operation` is also accepted.

**Parameters:**
- `patch` (string, **required**) - Patch text in format:
  ```
  *** Begin Patch
  *** Add File: <path>
  +new line content
  *** Update File: <path>
  @@ context line
  -old line to remove
  +new line to add
   unchanged context line
  *** Delete File: <path>
  *** End Patch
  ```

---

**For more information:**
- [ARCHITECTURE.md](ARCHITECTURE.md) - System design
- [DEVELOPER_GUIDE.md](../DEVELOPER_GUIDE.md) - Extension guide
- [USER_GUIDE.md](../USER_GUIDE.md) - Usage examples

## See Also

- [Architecture Spec](ARCHITECTURE.md) - Architecture specifications
- [Developer Guide](../DEVELOPER_GUIDE.md) - Development standards

