<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# CLIO Feature Guide

**The complete guide to everything CLIO can do.**

CLIO is a terminal-native AI coding tool. It can read code, edit files, run commands, use git, fetch information, remember project-specific knowledge, and work through tasks with you in the loop.

This guide covers every feature, how the components work together, and how to get the most out of CLIO.

If you are new to CLIO, the simple model is:

- you describe a task in plain English
- CLIO investigates the codebase and surrounding context
- CLIO uses tools to do work in the repository
- CLIO pauses when your judgment is needed
- CLIO verifies results and reports back

That makes CLIO useful for more than explanation. It can help with bug investigation, refactoring, documentation updates, test writing, repository exploration, remote diagnostics, and larger tasks split across sub-agents.

This document is the deep reference - the place to understand the detailed capabilities after the basic product model makes sense.

---

## Table of Contents

1. [The AI Agent](#1-the-ai-agent)
2. [Tools](#2-tools)
3. [AI Providers](#3-ai-providers)
4. [Session Management](#4-session-management)
5. [Memory System](#5-memory-system)
6. [User Profile](#6-user-profile)
7. [Context Management](#7-context-management)
8. [Slash Commands](#8-slash-commands)
9. [Hashtag Context Injection](#9-hashtag-context-injection)
10. [Custom Instructions](#10-custom-instructions)
11. [Skills System](#11-skills-system)
12. [Multi-Agent Coordination](#12-multi-agent-coordination)
13. [Remote Execution](#13-remote-execution)
14. [MCP Integration](#14-mcp-integration)
15. [Security](#15-security)
16. [Themes and Styles](#16-themes-and-styles)
17. [Undo System](#17-undo-system)
18. [Billing and Usage Tracking](#18-billing-and-usage-tracking)
19. [Host Application Protocol](#19-host-application-protocol)
20. [How It All Comes Together](#20-how-it-all-comes-together)
21. [OpenSpec Integration](#21-openspec-integration)

---

## 1. The AI Agent

At its core, CLIO is an autonomous AI agent. You give it a task - "fix the bug in login.pm", "add tests for the parser", "refactor the database module" - and it works through it end-to-end. It reads code, makes changes, runs tests, commits results, and iterates on errors until the job is done.

What makes this different from ordinary chat is that CLIO has structured tool access and a workflow built around investigation, execution, verification, and collaboration.

### How the Agent Works

When you type a message, CLIO sends it to an AI model along with:
- A **system prompt** that defines CLIO's behavior and capabilities
- Your **conversation history** (what you've discussed so far)
- **Tool definitions** describing what CLIO can do (read files, run commands, etc.)
- **Custom instructions** from your project (if configured)
- **Long-term memory** (discoveries and patterns from previous sessions)

The AI responds with either a text message or **tool calls** - requests to perform actions. CLIO executes each tool call, feeds the results back to the AI, and the cycle continues until the AI has a complete answer.

```text
You type a message
    |
    v
CLIO builds context (system prompt + history + tools + memory)
    |
    v
AI decides what to do
    |
    +--> Text response --> Displayed to you
    |
    +--> Tool calls --> CLIO executes them
                            |
                            v
                        Results sent back to AI
                            |
                            v
                        AI decides next step (more tools, or respond)
```

A single request might involve dozens of tool calls - reading files, searching code, making edits, running tests - all handled autonomously.

### Streaming Output

Responses stream in real-time, token by token. You see the AI "thinking" as it types. Tool operations show live action descriptions so you know exactly what's happening.

### Thinking/Reasoning Display and Modes

CLIO exposes two independent controls for thinking/reasoning:

1. **Visibility** (`/api set thinking on|off`) - whether reasoning blocks render
   in the chat UI. Off by default. Independent of whether thinking happens.
2. **Mode** (`/api set thinking_mode auto|enabled|disabled`) - whether and how
   the harness sends thinking parameters to the model. Default: `auto`.
3. **Effort** (`/api set thinking_effort low|medium|high|xhigh|max`) - reasoning
   depth when the model is in adaptive or budget mode. Default: `medium`.

```text
/api set thinking on|off                              # Show thinking in UI
/api set thinking_mode auto|enabled|disabled          # How thinking is sent
/api set thinking_effort low|medium|high|xhigh|max    # Reasoning depth
```

`thinking_mode` values:

- `auto` (default, recommended) - For Anthropic models, sends adaptive thinking
  automatically. The model decides when to think based on request complexity
  (at low effort, simple queries may skip thinking entirely). For other
  providers, gates on `thinking on|off` like before.
- `enabled` - Force thinking ON. Uses the model's native mode (adaptive for
  current Anthropic, enabled with `budget_tokens` for legacy).
- `disabled` - Force thinking OFF. Overridden to adaptive with a warning for
  models that require it (Fable 5, Mythos 5, Mythos Preview) because their
  API rejects `{type: "disabled"}` with HTTP 400.

`thinking_effort` is provider-aware. Anthropic adaptive supports
`low|medium|high|xhigh|max` (xhigh requires Fable 5, Mythos 5, Opus 4.7/4.8,
or Sonnet 5). Other providers accept the values their API supports.

When thinking is visible, reasoning content appears in a distinct visual
style before the main response, giving you visibility into the model's
thought process. Higher effort levels produce more thorough reasoning at
the cost of speed and tokens.

For Anthropic 4.6+ and newer, **adaptive thinking is the recommended mode**
per Anthropic's docs - it lets the model decide when to think rather than
allocating a fixed token budget. The harness defaults to adaptive for these
models so you get the better-quality default behavior without configuration.

### Sampling Parameters

CLIO uses conservative sampling defaults tuned for reliable tool use. When working with models that benefit from different settings (e.g. creative tasks, or providers like MiniMax that recommend higher temperature), you can override any of these:

```text
/api set temperature 1.0          # Override temperature (0-2)
/api set top_p 0.95               # Override top_p (0-1)
/api set top_k 40                 # Override top_k (whole number, 0 = off)
/api set min_p 0.05               # Override min_p (0-1)
/api set presence_penalty 0.5     # Override presence penalty (-2 to 2)
/api set repetition_penalty 1.1   # Override repetition penalty (0+, 1.0 = off)
/api set temperature reset        # Revert to provider default
```

`/api set` values are saved globally and visible in `/api show`. Add `--session` to keep a value for the current session only. Provider-recommended defaults (e.g. MiniMax's `temperature=1.0`) are applied automatically when no override is set - you only need to set these if you want to change from the provider recommendation.

The same parameters can be set for a single run from the command line. These flags are never written to `config.json` or the session file:

```bash
clio --temperature 0.2 --top-p 0.9 --new
clio --top-k 40 --min-p 0.05 --new
clio --presence-penalty -0.5 --repetition-penalty 1.1 --new
```

The underscore spellings (`--top_p`, `--top_k`, `--min_p`, `--presence_penalty`, `--repetition_penalty`) are accepted too. What each parameter means depends on the provider: llama.cpp and OpenRouter accept all six; Anthropic accepts `temperature`, `top_p`, `top_k` (subject to its API version and model); Google accepts `temperature`, `topP`, `topK`, `presencePenalty`. Parameters a provider has no field for are dropped rather than sent.

### Capability Overrides

Each model reports its own capabilities (context window, max output, tool/vision/reasoning support). You can override any of these from the slash command line:

**Token caps** - reduce the model's reported value to save tokens:

```text
/api set context_window 128k        # Cap DeepSeek's 1M context to 128k
/api set context_window 256000      # Same, raw tokens
/api set max_output 16k             # Cap max output tokens
/api set max_prompt 200k            # Cap max prompt tokens
/api set context_window reset       # Clear cap, use model default
```

Token values accept `k` and `M` suffixes (`128k`, `1.5M`) as well as raw integers. Caps never increase a model's value - if your cap exceeds the model's max, the model default wins.

**Capability forces** - turn a capability on or off regardless of what the model reports:

```text
/api set tools on        # Force tool calling on
/api set tools off       # Force tool calling off (e.g. for pure chat)
/api set vision on       # Force vision support on
/api set reasoning off   # Force reasoning off (skip thinking parameters)
/api set tools auto      # Clear override, use model default
```

All overrides accept `--session` for session-only application:

```text
/api set context_window 256k --session  # Only this session
```

Caps and forces flow through to conversation trimming, `/context` display, `/api models --capabilities`, and tool/vision/reasoning detection - changing them takes effect immediately without restarting.

### Chat Mode

For conversational AI without file modifications, use chat mode:

```bash
clio --chat --new
```

Chat mode:
- Auto-enables sandbox mode for safety
- Restricts tools to: file read, memory, interact, todos
- Uses a lighter system prompt optimized for chat

Because chat mode is sandboxed and the sandbox blocks outbound network
access, web tools are unavailable in it. Run a session without `--sandbox`
(`clio --enable web_operations --new`) when you need web research.

This is useful for:
- Quick questions without modifying code
- Explaining concepts or code
- General debugging help

### Tool-less Persona Sessions

Chat mode and `--prompt` combine into a plain conversational agent with a
different identity and no tools at all:

```bash
clio --chat --enable none --prompt pirate --incognito
```

Each flag does one thing:

- `--chat` - conversational mode, sandboxed, lighter prompt
- `--enable none` - register no tools; the model gets no tool-calling
  instructions at all
- `--prompt <name>` - swap the system prompt for a persona
- `--incognito` - read no project context, write no conversation data to disk

`--enable none` is the explicit tool-less sentinel. Passing `--enable ""` does
not work: an empty string is falsy, so it falls through to registering every
tool. The alternative, `--disable` with all twelve names spelled out, goes stale
the moment a tool is added.

When no tool is callable, `PromptBuilder` omits the tools section entirely
rather than emitting it with a count of zero. A tool-less model is not told it
has tools, is not given the calling syntax, and is not told to enumerate its
toolset. The persona prompt is the whole system prompt:

```
# Captain Prompt

You are Captain, a pirate. Nothing else.
```

Custom prompts resolve from `~/.clio/system-prompts/custom/<name>.md`, then the
shipped `prompts/<name>.md`, then an embedded default. List them with
`/prompt list`.

This is the shape to use when embedding CLIO in another program: the host
supplies the identity, CLIO supplies the model loop, and nothing is persisted
between turns.
- Explaining concepts or debugging help

### Iteration and Error Recovery

When something goes wrong - a syntax error, a failed test, an unexpected file structure - CLIO doesn't stop. It reads the error, adjusts its approach, and tries again. In interactive mode CLIO has no iteration limit. In non-interactive mode (scripting, sub-agents) a default of 75 iterations applies. Both are configurable.

---

### API Error Classification

When an API call fails, CLIO classifies the error into a specific type and chooses the appropriate recovery strategy. The classification covers most common provider error patterns:

**Non-retryable errors** (no amount of waiting fixes these):

- **`billing_error`** - Account is out of credits, hit a billing limit, or returned HTTP 402 Payment Required. Action: add credits or upgrade your plan.
- **`model_not_found`** - The specified model doesn't exist for this provider or your account. Action: switch models with `/api model <provider>/<model>`.
- **`region_unavailable`** - The model exists but isn't accessible from your region or data-residency setting. Action: pick a model deployed in a supported region.
- **`account_disabled`** - Your account or organization has been deactivated/suspended by the provider. Action: contact provider support or your account admin.
- **`provider_unavailable`** - The model's backend function is in a DEGRADED state on the provider's infrastructure (e.g. NVIDIA NIM `DEGRADED function cannot be invoked`). Action: try a different model or wait and retry later.
- **`quota_exceeded`** - Account-level quota (credits, monthly limit) is exhausted. Distinct from rate_limit.
- **`auth_failed`** - Permanent authentication failure (invalid API key, missing subscription).

**Retryable errors** (transient - retry may help):

- **`timeout`** - Upstream provider timed out (HTTP 408/504 or 5xx with "timeout" in body). Retried with longer backoff (30s base, exponential).
- **`overloaded`** - Upstream engine/model is overloaded (`engine_overloaded`, `model_overloaded`, `upstream_error`). Retried with backoff (10s base, exponential).
- **`server_error`** - Generic 5xx response. Retried with exponential backoff.
- **`connection_error`** - Network/HTTP transport failure. The retry message names the specific failure (DNS, connect timeout, connection reset, TLS) when the transport reported one.
- **`truncated`** - The provider closed the response without a `finish_reason`. The retry message states how many tokens arrived before the drop.
- **`rate_limit`** - HTTP 429 with retry guidance from the provider.
- **`concurrency_limit`** - CLIO's own per-provider concurrency slot was full. Treated exactly like a rate limit.

**Self-imposed deadlines** (retried once, then reported):

- **`request_timeout`** - The request outran the ceiling CLIO set for it. Retrying restarts the same work against the same ceiling, so this class gets one retry and then a message that says what to raise.

### How Retries Are Scheduled

Each retry class has its own attempt budget and its own delay curve:

| Class | Default budget | Delay |
|-------|----------------|-------|
| Transient (`server_error`, `connection_error`, `timeout`, `overloaded`, `truncated`) | unlimited | Exponential from the class's base, capped at 300s |
| Rate limit (`rate_limit`, `concurrency_limit`) | unlimited | Provider's `Retry-After`, capped at 900s, no exponential growth |
| Deterministic (`request_timeout`) | 1 retry | The configured request ceiling |
| Unclassified (`malformed_tool_json`, unclassified 400) | 3 retries | Exponential from 2s |

Unlimited means exactly that: CLIO keeps retrying until the request succeeds or you interrupt it. A rate limit that says "come back in fifteen minutes" gets a fifteen-minute wait rather than a quick retry that earns another 429.

Two rules keep the schedule honest:

- The number in the retry message is the number CLIO sleeps. Both are computed by `CLIO::Core::API::RetryPolicy` from the same inputs, after the provider's `Retry-After` and the delay ceiling have been applied.
- No wait is ever shorter than one second, even when a provider sends `Retry-After: 0`. A zero-second wait turns a rate limit into a hot loop.

### Retry and Transport Configuration

Set these with `/config set <key> <value>`. They take effect on the next request.

| Key | Default | Meaning |
|-----|---------|---------|
| `retry_max_attempts` | `3` | Retries for unclassified errors |
| `retry_max_server_attempts` | `0` | Retries for transient errors; `0` is unlimited |
| `retry_max_rate_limit_attempts` | `0` | Retries for rate limits; `0` is unlimited |
| `retry_max_delay` | `300` | Ceiling on one transient wait, in seconds |
| `retry_rate_limit_max_delay` | `900` | Ceiling on one rate-limit wait, in seconds |
| `retry_jitter` | `0.2` | Fractional jitter on computed waits; clamped to `0`-`0.5` |
| `http_connect_timeout` | `10` | Seconds one attempt may spend opening a socket |
| `http_stall_timeout` | `0` | Seconds a transfer may sit idle before it is abandoned; `0` disables |

Non-numeric or out-of-range values fall back to the default rather than reaching the retry loop, so a typo in `config.json` cannot become a zero-second backoff or an attempt budget of `-1`.

`http_connect_timeout` keeps a dead network from consuming the whole request ceiling on a connect that was never going to succeed, which is what makes the first retry happen in seconds instead of minutes. It applies to the curl transport, which every streaming API call uses. `http_stall_timeout` is off by default because a reasoning model can sit silent for a long time before its first token, and cutting that off would break working requests to catch broken ones.

**Trim-and-retry errors** (context-related):

- **`token_limit_exceeded`** - Provider reports context window exceeded. Triggers the three-layer reactive trimming strategy.
- **`malformed_tool_json`** - Provider rejected the AI's tool call due to bad JSON. Removed, schema guidance injected, retried.

**Unclassified 400** (the catch-all):

- **`bad_request`** - Provider returned HTTP 400 with no recognizable pattern. The actual provider error message is preserved and shown to the user. After the configured retry limit, CLIO bails with the original message plus guidance (a different model, and the log path `/tmp/clio_api_400.log`).

If you see an error message you can't interpret, check `/tmp/clio_api_400.log` for the full provider response body, and `/tmp/clio_diag_persistent_400.log` for diagnostic dumps of unclassified failures.


## 2. Tools

Tools are CLIO's hands and eyes. They let the AI interact with your filesystem, terminal, version control, and more. CLIO has a comprehensive toolset covering file operations, version control, terminal execution, memory, web search, code intelligence, and more - plus dynamic MCP and plugin bridges that extend capabilities further.

### How Tool Names Reach the Model

A tool that groups related operations (`file_operations`, `todo_operations`,
`memory_operations`) publishes each operation as its own callable: `read_file`,
`todo_add`, `memory_store`. The model sees those names on the wire and calls
them with their parameters at the top level. The grouping name is not callable
- `file_operations` with `operation: "read_file"` is an error, not a synonym.

Some tools are published as a single callable under their own name (`interact`,
`apply_patch`, `terminal_operations`). Of those, only `terminal_operations`
takes an `operation` field; the tool definitions the model receives are the
authority on which form applies, and nothing in the prompt is written from a
separate list.

When the model calls a name that is not in the current tool set, dispatch
refuses it and returns guidance that names the callable it should have used:

```text
WHAT WENT WRONG: 'file_operations' is not a callable name in this build's tool set, so nothing ran.
HOW TO FIX: You meant the 'replace_string' operation. Call the callable
'replace_string' directly - it is the same operation under its published name:
  {"name": "replace_string", "parameters": {"path": "x.pm", "old_string": "a", "new_string": "b"}}
```

The refusal is deliberate. Silently redirecting a grouping name to an operation
teaches the model that the wrong shape works, which is how a session ends up
repeating the same invented call. An error that names the right callable ends
the loop in one turn.

### File Operations

The most-used tool. 16 canonical operations for working with files:

| Operation | What It Does |
|-----------|-------------|
| `read_file` | Read a file's content (with optional line range) |
| `read_tool_result` | Read persisted large tool results in chunks |
| `write_file` | Write content to a file (creates or overwrites; `append` for append) |
| `replace_string` | Find and replace text in a file |
| `multi_replace_string` | Batch replacements across multiple files |
| `insert_at_line` | Insert content at a specific line number |
| `delete_file` | Delete a file or directory |
| `rename_file` | Move or rename a file |
| `create_directory` | Create a directory (with parents) |
| `list_dir` | List directory contents (optionally recursive) |
| `file_exists` | Check if a file or directory exists |
| `get_file_info` | Get file metadata (size, type, modified time) |
| `get_errors` | Get compilation/lint errors for a Perl file |
| `file_search` | Find files matching a glob pattern |
| `grep_search` | Search file contents with text or regex |
| `semantic_search` | Hybrid keyword + symbol search across the codebase |

**`create_file` and `append_file`** are aliases for `write_file` (without and with `append=true` respectively), not separate operations.

**Semantic search** understands code structure. Asking "where is authentication implemented" will find relevant files even if they don't contain the word "authentication."

### Version Control (Git)

A dedicated git tool with 11 operations - not just "run git via shell" but structured operations with proper output parsing:

| Operation | What It Does |
|-----------|-------------|
| `status` | Repository status and changes |
| `log` | Commit history |
| `diff` | Differences between commits or working tree |
| `branch` | List, create, switch, or delete branches |
| `commit` | Create commits with messages |
| `push` | Push to remote |
| `pull` | Pull from remote |
| `blame` | File annotation/blame |
| `stash` | Save, list, apply, or drop stashed changes |
| `tag` | List, create, or delete tags |
| `worktree` | Manage git worktrees (list, add, remove) |

**Unified diff display:** When CLIO shows diffs (via `/status`, `/diff`, `git diff`, or the undo system), it renders them with syntax coloring - additions in green, deletions in red, context in dim, and hunk headers highlighted. This makes reviewing changes significantly easier in the terminal.

### Terminal Operations

Execute shell commands with safety validation and timeout protection. CLIO can run build commands, test suites, linters, or any other shell command your workflow requires.

Commands are validated before execution. CLIO shows the command text before running it, then executes using one of three modes:

- **Captured mode** (default) - Command runs in a subshell with output redirected to a log file. No pty is created, preventing terminal corruption. Safe for all non-interactive commands.
- **Passthrough mode** - User gets interactive TTY access (for SSH, editors, etc.). Output is captured via `tee`. CLIO suspends its input handling while the command owns the terminal, then restores terminal state cleanly.
- **Multiplexer pane** - When running inside tmux, GNU Screen, or Zellij, commands open in a new pane. Output is captured via log file while the pane stays live.

**Process safety:** Commands are spawned in their own process group (via `setpgid`). On ESC interrupt or timeout, CLIO sends SIGTERM to the entire group (killing shells, ssh connections, and any grandchild processes), then SIGKILL after 2 seconds if needed. This prevents orphaned processes accumulating in the background.

**Activity-based timeouts:** CLIO uses idle timeout detection rather than wall-clock timeouts. If a command is actively producing output (build logs, test results), it keeps running. Commands are only killed after the idle timeout (default 300 seconds) with no output. A hard ceiling (default 600 seconds, configurable via `CLIO_TERMINAL_MAX_TIMEOUT`) prevents infinite runs.

### Apply Patch

A lightweight diff-based tool for efficient multi-file changes. Instead of rewriting entire files, CLIO can apply surgical patches:

```text
*** Update File: lib/auth.pm
@@ sub validate_token
-    return 0 if !$token;
+    return 0 if !$token || length($token) < 10;
```

This is more efficient than full file rewrites and produces cleaner diffs.

### Code Intelligence

Three operations for understanding code:

- **list_usages** - Find every reference to a symbol. Matches that exist only in comments, POD or string literals are filtered out, and each hit is labelled with the role it plays (definition, call, assignment, reference) so the definition is easy to find.
- **outline** - List a file's symbols with their signatures and line ranges, without the bodies. The cheap way to find out whether a module contains what you need before reading it.
- **search_history** - Semantic search through git commit messages (e.g., "when did we fix the login bug?"). Ranked by stemmed terms weighted by how rare they are in the history.

### Web Operations

- **fetch_url** - Retrieve content from any URL
- **search_web** - Web search via SerpAPI or DuckDuckGo

Useful for looking up documentation, checking API references, or researching solutions.

### Memory Operations

Store and recall information within and across sessions. See the [Memory System](#5-memory-system) section for details.

### Todo Operations

Track multi-step tasks with status, priorities, and dependencies. See [Session Management](#4-session-management).

### User Collaboration

A structured way for the AI to ask you questions or present options during a task. Instead of stopping work entirely, CLIO can checkpoint its progress, ask a specific question, and continue based on your answer.

### Sub-Agent Operations

Spawn additional AI agents to work in parallel. See [Multi-Agent Coordination](#12-multi-agent-coordination).

### Remote Execution

Run CLIO on remote machines via SSH. See [Remote Execution](#13-remote-execution).

### MCP Bridge

Connect to external tool servers via the Model Context Protocol. See [MCP Integration](#14-mcp-integration).

---

## 3. AI Providers

CLIO supports 25 AI providers out of the box. Switch between them at any time - even mid-session.

| Provider | Type | Authentication |
|----------|------|---------------|
| **GitHub Copilot** | Cloud | GitHub OAuth (device flow) |
| **Anthropic** | Cloud | API key |
| **OpenAI** | Cloud | API key |
| **Google Gemini** | Cloud | API key |
| **DeepSeek** | Cloud | API key |
| **Charm Hyper** | Cloud | API key |
| **OpenRouter** | Cloud | API key |
| **OrcaRouter** | Cloud | API key |
| **KiloCode** | Cloud | API key |
| **Opper** | Cloud | API key |
| **Cheaper Inference** | Cloud | API key |
| **cheapaimodel** | Cloud | API key |
| **Standard Compute** | Cloud | API key |
| **MartLLM** | Cloud | API key |
| **Synap by Linkrra** | Cloud | API key or x402 pay-per-call |
| **Ollama Cloud** | Cloud | API key |
| **MiniMax** | Cloud | API key |
| **MiniMax Token Plan** | Cloud | API key (usage-based) |
| **Z.A.I (Chat)** | Cloud | API key |
| **Z.A.I (Coding)** | Cloud | API key |
| **NVIDIA NIM** | Cloud | API key |
| **Vercel AI Gateway** | Cloud | API key |
| **llama.cpp** | Local | None |
| **gufo** | Local | None |
| **LM Studio** | Local | None |

### Switching Providers

```text
/api set provider openai
/api set key sk-your-key-here
/config save
```

See [PROVIDERS.md](PROVIDERS.md) for complete setup instructions for each provider.

Or within a conversation:
```text
/api provider github_copilot
```

### GitHub Copilot Setup

GitHub Copilot is supported as an optional provider. For the recommended option, use OpenRouter with MiniMax:

**Recommended: OpenRouter with MiniMax**
```text
/api provider openrouter
/api set key <your-openrouter-key>
```

**Optional: GitHub Copilot** (requires GitHub Copilot subscription)
```text
/api login
```

This opens a browser for GitHub authorization. Once authenticated, tokens are managed automatically - including refresh when they expire.

### Model Selection

Each provider offers multiple models. CLIO automatically queries available models:

```text
/api models              # List available models
/api set model <model-name>   # Switch to a specific model
```

### Model Routing

When a provider returns an API error (rate limit, billing error, server error, etc.), CLIO can automatically retry against a different model. A pool of models from different vendors acts as a resilient fallback chain.

There are two flavors: ad-hoc lists passed on the command line, and persistent named profiles saved in config.

**Ad-hoc multi-model (temporary)**

Pass several space-separated models to `--model` (or `/api set model`). On any API error, CLIO cycles to the next model. The first model's provider is used for initial provider selection, and the full candidate list is stored for the retry logic to cycle through.

```bash
clio --model "openrouter/minimax/minimax-m3 kilo/poolside/laguna-s-2.1 vercel/poolside/laguna-s-2.1" --new
```

Within a session:
```text
/api set model "openrouter/foo kilo/bar"
```

Total attempts before giving up is controlled by `route_max_attempts` (default 15), and the router waits `route_retry_delay` seconds (default 1.0) between switches so the upstream provider has time to recover. After the budget is exhausted CLIO reports the last model tried and the last error, e.g. "Model routing exhausted: tried 3 models over 15 attempts (last: vercel/foo). Last error: ...". Each model's provider, API base, and API key are resolved from its `provider/model` prefix on every request, so candidates can belong to different providers. Set `/api route verbose off` to suppress the per-cycle "API X, rerouting to Y" message while routing is active.

**Named routing profiles (persistent)**

Save a model list as a named, reusable profile. Profiles are stored in config under `model_routes` (a hash of name -> [models]) and persist across sessions.

```text
/api route add <name> <model1> [model2 model3 ...]   # Save a profile
/api route list                                      # List saved profiles (also shows current settings)
/api route use <name>                                # Activate a profile
/api route replace <name> <models...>                # Replace an existing profile's models
/api route remove <name>                             # Delete a profile
```

**Tune the router while a profile is active:**

```text
/api route verbose on|off          # Show or hide "rerouting to X" system messages (default: on)
/api route set delay 0.5          # Seconds to wait between model switches (default: 1.0)
/api route set max_attempts 30     # Max total routing attempts before giving up (default: 15)
/api route set wait_for_rate_limits on|off  # Wait for per-provider rate-limit cooldowns (default: on)
```

The current settings are shown at the bottom of `/api route list` and persist across sessions. Set `delay 0` to cycle as fast as possible (useful for testing); raise `max_attempts` to ride out longer provider outages. Non-actionable errors (model not found, billing error, auth failure, weekly/monthly usage caps) skip routing entirely and surface the error directly - no point burning attempts on a problem the next model in the route can't fix.

When `wait_for_rate_limits` is on (default), CLIO tracks per-provider 429 cooldowns during routing. Each provider that returns a 429 is remembered with its `Retry-After` window. When the router cycles back to a provider that's still cooling down, it waits for the cooldown to expire before sending the request - rather than hammering a rate-limited provider over and over. If every provider in the route is rate-limited at once, the router finds the one that recovers soonest and jumps directly to it instead of cycling through each with a series of waits. The routing retry budget (`routing_attempts`) resets to zero after every successful API call, so a recovered provider gets a fresh start.

Start a session using a saved profile:

```bash
clio --route <name> --new
```

Example workflow:

```text
/api route add laguna openrouter/poolside/laguna-s-2.1 kilo/poolside/laguna-s-2.1 vercel/poolside/laguna-s-2.1
clio --route laguna --new
```

When a profile is activated (via `/api route use` or `--route`), the first model's provider is used for provider selection and the full candidate list is stored for automatic fallback on API errors. Profile names are matched case-insensitively.

### Role-Aware Routing

Role-aware routing assigns different models to different kinds of work within a single route. Instead of a flat fallback list, each role (e.g. `coding`, `reasoning`, `documentation`, `design`) gets its own specialist model, with optional per-role fallbacks.

**Strategies:**

| Strategy | Behavior |
|---|---|
| `sequential` | Original sequential fallback: models tried in order on any API error (rate limit, timeout, etc.). |
| `role-aware` | Each role maps to a specialist model. Role is determined by keyword rules on the task text. No LLM classification calls. |
| `intelligent` | Role-aware plus adaptive LLM classification: when keyword rules are ambiguous, an LLM planner classifies the task. Rules-first means confident matches never trigger an LLM call. |

**Role assignments:**

```text
/api route strategy <name> <sequential|role-aware|intelligent>
/api route role <name> <role> <model>          # Assign a model to a role
/api route role list <name>                     # List role assignments
/api route role remove <name> <role>            # Remove a role assignment
/api route default-role <name> <role>           # Set the default role
/api route fallback <name> <role> <model>...   # Set per-role fallback models
```

**Example: configure a development route**

```text
# Create a route with role-aware strategy
/api route add dev openrouter/deepseek-v3
/api route strategy dev role-aware

# Assign specialists
/api route role dev coding openrouter/deepseek-v3
/api route role dev reasoning kilo/deepseek-v3
/api route role dev documentation vercel/gemini-2-0-flash-lite
/api route role dev design openai/o1-preview

# Set a default role (used when classification is ambiguous)
/api route default-role dev reasoning

# Per-role fallbacks
/api route fallback dev coding kilo/deepseek-v3 openrouter/deepseek-v3

# Activate
/api route use dev

# Inspect
/api route explain        # Show active route, strategy, role, selected model
/api route history        # Show recent routing decisions and recovery outcomes
```

**Role resolution:**

When CLIO processes a request with an active role-aware route:

1. If there is only one role defined, that role is selected immediately (no classification needed).
2. If multiple roles are defined, keyword rules classify the task text. If a rule matches a role confidently, that role is selected.
3. If rules are ambiguous and the strategy is `intelligent`, an LLM planner classifies the task. The classifier receives only a compact task description (never the full conversation).
4. If no rule matches and no LLM planner is configured (or classification fails), the `default_role` is used.

**Fallback behavior:**

- A fallback is another model **capable of the same role**, not just the next model in a global list.
- On a provider error (rate limit, timeout, etc.), CLIO tries the next eligible model within the active role's candidate list.
- Authentication errors, billing errors, and model-not-found errors are not retryable — they surface immediately.
- Context overflow triggers CLIO's existing context-recovery mechanism (not a model switch).
- When all candidates within a role are exhausted, CLIO reports the failure and asks how to proceed.

**Backward compatibility:**

Existing `/api route` profiles (flat model lists) continue to work unchanged with the `sequential` strategy. They do not acquire role-aware semantics unless explicitly converted via `/api route strategy`.

**Inspect and explain:**

```text
/api route explain        # Show active route, strategy, role, model, candidates, and recent decisions
/api route history [N]    # Show last N routing decisions (default 20, max 50)
```

### Model Aliases and Quick Switch

Create short aliases for frequently-used models:

```text
/api alias fast <model-name>    # Create alias 'fast'
/api alias                      # List all aliases
/model fast                     # Quick switch to 'fast' model (resolves alias)
/model <model-name>             # Quick switch to any model by name
/model                          # Show current model and aliases
```

The `/model` command is a shortcut for model switching that resolves aliases. It's faster than `/api set model` for frequent switches during a session.

### Local Models

For complete privacy, use local providers (llama.cpp, gufo, LM Studio). Your data never leaves your machine. Local models work with smaller context windows, so CLIO automatically adjusts its trimming thresholds.

### Proxy Support

CLIO supports routing all outbound requests (API calls, model listing, update checks) through an HTTP or SOCKS proxy. This is useful in corporate environments, restricted networks, or when routing through a VPN.

**Configure via command:**

```text
/config set http_proxy http://proxy.example.com:8080
```

**Configure via environment variable:**

```bash
export HTTPS_PROXY=http://proxy.example.com:8080
export HTTP_PROXY=http://proxy.example.com:8080
export ALL_PROXY=socks5://proxy.example.com:1080
```

**Supported proxy URL formats:**

| Format | Protocol |
|--------|----------|
| `http://host:port` | HTTP proxy |
| `https://host:port` | HTTPS proxy |
| `socks5://host:port` | SOCKS5 proxy (DNS resolved locally) |
| `socks5h://host:port` | SOCKS5 proxy (DNS resolved remotely) |
| `socks4://host:port` | SOCKS4 proxy |

**Precedence:** Config `http_proxy` > `HTTPS_PROXY` > `HTTP_PROXY` > `ALL_PROXY`. The config setting takes priority over environment variables.

### Vision and Image Support

CLIO supports sending images to vision-capable models. Attach images using the `@path` syntax:

```text
Describe what you see in @screenshot.png
Compare these two images: @before.png and @after.png
Analyze @"/path/with spaces/image.jpg"
```

When you attach an image, CLIO:
1. Reads and validates the image file
2. Converts it to base64 for the API
3. Sends it in the multimodal format the model expects
4. Stores a text description in session history (not the full image data)

Supported image formats: PNG, JPEG, GIF, WebP.

Vision support depends on the model. Most modern models (GPT-4o, Gemini 2.5, Claude 3.5, GLM-5.x) support images. CLIO automatically detects vision capability from the model's metadata and only sends images when the model supports them.

For terminals that support inline images (kitty, iTerm), CLIO can also display images received from the model inline. On other terminals, images are saved to `~/.clio/images/` and the path is shown.

---

## 4. Session Management

Every conversation in CLIO is a **session**. Sessions persist to disk automatically, so you can close CLIO and pick up exactly where you left off.

### Session Basics

```bash
clio --new              # Start a new session
clio --resume           # Resume the most recent session
clio --session <id>     # Resume a specific session
clio --sessions         # List all sessions from the command line
```

### Session Commands

| Command | What It Does |
|---------|-------------|
| `/session list` | Show all saved sessions |
| `/session switch <id>` | Switch to a different session |
| `/session view [N\|all]` | Replay session history into the terminal |
| `/session rename <name>` | Give the current session a friendly name |
| `/session delete <id>` | Delete a session |
| `/session info` | Show current session details |
| `/session export` | Export session data |

### Session History Replay

When you resume a session (`--resume` or `/session switch`), CLIO automatically
renders the conversation history into the terminal. This gives you full visual
context of what happened before, including tool call headers, action details,
and formatted output — identical to what you saw during the original session.

Replay is **on by default** and can be configured:

```bash
# Disable replay for this session only (not persisted):
./clio --no-session-replay --resume

# Disable replay permanently:
/config set session_replay off

# Set a message limit (default: 100, 0 = unlimited):
/config set session_replay_max 50

# Explicitly replay history at any time:
/session view          # Replay up to session_replay_max messages
/session view 50       # Replay last 50 messages
/session view all      # Replay entire session
```

Replay is automatically disabled in non-interactive mode (`--input`), since
terminal rendering is not useful when output is piped or captured.

For sessions saved before replay support, CLIO reconstructs the display from
the raw message data — results may differ slightly from the original rendering.

### Session Retention

Sessions accumulate. Each one is a JSON file plus a directory holding its
todos, spilled tool results, and session memory, and nothing removes them
unless you ask.

Automatic pruning is opt-in:

```bash
/config set session_auto_prune on         # default: off
/config set session_prune_days 30         # default: 30
/config set session_maintenance_hours 24  # default: 24
```

One pass runs at startup, at most once per interval, across every project
under the config directory. It removes expired sessions with their
directories, reclaims session directories whose session file is already gone,
and drops file-undo snapshots older than `session_vault_days` (default: 7).
The running session and any session another process holds open are never
removed; the lock is checked with `flock`, so a lock file left behind by a
dead process does not protect its session.

`/session trim [days]` is the manual equivalent for the current project, with
a confirmation listing what will go.

### What's Saved

Sessions persist:
- Complete conversation history (every message, tool call, and result)
- Todo list state
- Session metadata (creation time, model used, message count)

### Auto Session Naming

CLIO derives a session name automatically from your first message when the
session starts. The heuristic strips conversational filler ("please",
"can you"), trims punctuation, and capitalizes the result. The name shows
up in the terminal header and in `/session list` so past sessions are easy
to find.

You can override the auto-generated name at any time:

- `/session rename <name>` - rename through the slash command
- Type `<!--session:my-new-name-->` anywhere in the conversation to rename via inline marker

The name is purely cosmetic and has no effect on session behavior, resume,
or context.

### Session State Repair

If a session file gets corrupted (e.g., from a crash), CLIO automatically detects and repairs common issues like orphaned tool calls, malformed JSON, and inconsistent message ordering.

### Todo Tracking

The AI uses todo lists to track progress on multi-step tasks:

```text
/todo                    # Show current todo list
/todo add "Fix tests"    # Add a task manually
```

Todos have statuses (not-started/pending, in-progress, completed, blocked), priorities (low/medium/high/critical), and descriptions. The AI updates them as it works.

---

## 5. Memory System

CLIO has a three-tier memory system that gives it continuity across sessions. For the full technical deep-dive, see [Memory Architecture](MEMORY.md).

### Short-Term Memory

Key-value storage within a session. The AI stores temporary notes, investigation findings, and working data:

```text
# AI calls internally:
memory_store(key: "auth_bug_root_cause", content: "Missing null check in token validation")
memory_retrieve(key: "auth_bug_root_cause")
```

### Long-Term Memory (LTM)

Persistent knowledge that survives across sessions. Three types:

| Type | Purpose | Example |
|------|---------|---------|
| **Discoveries** | Facts about the codebase | "Config files are stored in ~/.clio/" |
| **Solutions** | Problem-fix pairs | "If JSON parse fails, check for BOM characters" |
| **Patterns** | Coding conventions | "Always use atomic writes for session files" |

LTM entries have confidence scores (0.0-1.0) that increase when patterns are confirmed and decrease with age. Low-confidence entries are automatically pruned.

**Every new session starts with relevant LTM entries injected** into the
dynamic userContext (not the cache-stable system prompt). Entry relevance is
scored per-request against the current query, so the agent only sees memories
pertaining to its current task — not a blanket dump of everything ever
learned. Entries carry [TRUSTED] or [UNVERIFIED] tier badges so the model can
calibrate trust before acting on procedural suggestions.

### Cross-Session Recall

Search through previous session transcripts:

```text
# AI calls internally:
recall_sessions(query: "authentication refactor")
```

This finds relevant conversations from past sessions, even if the current session has no direct context.

### Memory Commands

```text
/memory list             # Show stored memories
/memory search <query>   # Search memory
/memory stats            # LTM statistics
/memory prune            # Clean up old/low-confidence entries
```

---

## 6. User Profile

CLIO can learn your working style and personalize collaboration across all projects and sessions.

### How It Works

Your profile is stored at `~/.clio/profile.md` (global, never in any git repo) and is automatically injected into the system prompt of every session. It tells the AI how you communicate, what you prefer, and how to work with you effectively.

### Building Your Profile

Run `/profile build` after you've accumulated some session history (~10+ sessions). CLIO will:

1. Scan session history across all your projects
2. Extract communication patterns, preferences, and working style
3. Generate a draft profile
4. Walk through it with you for review and refinement
5. Save the result to `~/.clio/profile.md`

### Profile Commands

| Command | What It Does |
|---------|-------------|
| `/profile` | Show profile status |
| `/profile build` | Analyze sessions and build/refine profile (AI-assisted) |
| `/profile show` | Display current profile content |
| `/profile edit` | Open profile in your editor |
| `/profile clear` | Remove the profile |
| `/profile path` | Show the profile file location |

### What's in a Profile

A typical profile includes:
- **Communication style** - How you give feedback, approve work, and course-correct
- **Working style** - How you assign tasks, iterate, and provide context
- **Preferences** - Git workflow, code style, dependency philosophy
- **Technical focus** - Languages, platforms, and domains you work in

### Privacy

- Your profile lives at `~/.clio/profile.md` in your home directory
- It's never committed to any git repository
- It's skipped when running with `--incognito` mode
- You control exactly what's in it via `/profile edit`

---

## 7. Context Management

CLIO manages a limited context window (the amount of conversation the AI can "see" at once). This is critical for long sessions. For the full technical details, see [Memory Architecture](MEMORY.md).

### How Context Is Delivered to the Model

CLIO builds the per-request model-facing context as a stack of role-based messages plus one dynamic user context block. The cache-stable prefix is `[system prompt, selected history]`; the dynamic suffix is `[user context + user input, current turn exchanges]`. The split is what keeps long sessions fast.

```text
messages array sent to the API:
  [0]     system            system prompt (cache-stable)
  [1..N]  user/assistant/tool   history selected by the projection
  [N+1]   user              user context + current input (one message)
  [N+2..] assistant/tool    current turn tool exchanges
```

The user context (working directory, date, language, active todos, compressed tail, context files) is prepended to the user message, not pushed as a separate system message. A system message between history and user input breaks tool calling on OpenAI-compatible providers and breaks llama.cpp's Jinja templates.

#### System prompt `[0]` (cache-stable prefix anchor)

Built by `PromptBuilder::build_system_prompt`. Includes the base prompt, installed-skills section, user-profile section, plugin instructions, and puppeteer topology. Only changes when these inputs change. The thinking-steering section is added for Anthropic adaptive-mode models only (other providers' native thinking does not benefit from it and M3 was observed producing low-quality thinking when steered).

#### Selected history `[1..N]` (cache-stable)

Selected by `ContextBuilder::build_projection` from the role-based history:

- **Selection is budget-driven, not a turn count.** Turns are added newest-first while they fit within 70% of the available prompt budget (model budget minus system prompt and tool schema). When the total exceeds that, old turns are dropped until the remainder is below 55%. The gap is headroom, so the next turn does not re-trigger a drop. The last two turns always survive.
- **The two-turn floor is budget-aware.** When the kept window still exceeds the 55% watermark and more than one turn is kept, the oldest kept turn is cut from its front in whole message units (an assistant `tool_call` together with its results, or a single message) until the window fits; what is cut joins the dropped set. The newest turn stays whole - it is the work in progress.
- **The original task travels in the dynamic user context, not as an anchor turn.** The projection carries no anchor message: the `active_task` field rendered in the user context comes from the current or most recent substantive user request (>=50 chars), falling back to `YaRN::recover_substantive_task` (which walks the durable YaRN thread) when history has been trimmed past it.
- Turns dropped by the projection are compressed into a `<thread_summary>` block that is prepended to the current user message. The block's size scales with what it replaces: max(0.5% of the context window, 10% of the dropped tokens), and never more than 15% of the budget the kept turns leave free (the 0.5% floor is a floor).

History is role-based: each turn is the structured assistant `tool_calls` and tool results the APIs expect natively - not a serialized XML block.

#### User context block `[N+1]` (dynamic suffix)

Rendered by `MessageHistory::messages_to_prose_dynamic` as markdown and prepended to the user input. Changes every turn (datetime, todo mutations, environment), so it is placed AFTER the cache-stable prefix to avoid invalidating it. Sections:

```text
Active todos:        (current in-progress + pending + blocked)
[CONTEXT FILES]      (block from /context add, if any)
## Long-Term Memory   (top-5 scored entries, when relevant)
```

Environment (working directory, date, language) comes from `PromptBuilder::get_user_context` and is prepended to the input, so it has a single source. The compressed tail is folded in by `WorkflowOrchestrator` rather than rendered here.

The dynamic user context carries no framework narration - no "After context trimming" footer, no "Use `memory_operations` to retrieve" instruction. The model treats such lines as directives and spends turns on tool calls they ask for.

#### Repeated tool-call collapse

Two collapses remove duplicate tool calls from the projection. Both record the run length and render it in front of the tool result, so the model can see that it repeated the call.

**Cross-turn.** Within the recent turns, identical-tool-call turns (same tool + same args + same result, where the second turn's user message is a short continuation prompt like "continue", "ok", "go on") are collapsed. This recovers budget for the common "model re-reads the same file after a retry" case without losing signal.

**Agent tool loop.** A run of tool exchanges with no user message between them (the shape a tool loop produces) lives inside a single turn, because turns start at a user message. The cross-turn collapse cannot see it, so those runs are collapsed per turn: the last exchange is kept (the most recent result is the current state) and the run length is recorded. Each copy of a repeated call reinforces the repetition, so leaving 40 of them in the context is what turns a stray repeat into a runaway loop.

The rendered marker is prefixed to the tool result:

```
[repeated call: this exact call ran 12 times in succession. The result shown is from the last run; all 12 runs took effect.]
```

### What Gets Preserved During Trimming

When the role-based tail walk has to drop messages to fit the budget, CLIO protects (in order):

1. **System prompt** `[0]` — never dropped (would invalidate the cache-stable prefix anchor).
2. **First user message** — never dropped, however large. If the pinned set alone exceeds the limit, the validator returns the array as-is and logs it; the provider's rejection then drives the reactive trim.
3. **Current turn's user input** (carrying the user context block) — never dropped (the model has to know what the user just asked, and the context block rides with it).
4. **Existing `<thread_summary>` blocks** — never dropped, so cross-cycle carryover survives.
5. **Tool call/result pairs** — always kept together, never orphaned.
6. **Recent tool exchanges** — newest first, oldest dropped first.

If the trim still exceeds budget after protecting these, the proactive trim yields and the reactive trim fires (below).

### Trim Layers

1. **Proactive trim** (before every API call, including the first iteration) — `MessageValidator::validate_and_truncate` walks the array newest-to-oldest, dropping whole tool_call/tool_result batches while pinning the system prompt `[0]`, the first user message, any message carrying a `<thread_summary>`, and the current (last) user message. It trims to a target of 75% of the effective limit, not to the limit itself, so a trim buys headroom instead of firing every few turns. Dropped messages are re-compressed into a `<thread_summary>` folded into the last user message. `compute_prompt_budget($caps)` sets the budget: context window minus output reserve minus estimation buffer; then the tool schema is subtracted.

2. **Reactive trim** (after API rejection) — `ErrorHandler::trim_for_token_limit` fires when the provider returns `token_limit_exceeded`. It uses a three-tier strategy: tier 1 (retry 1) keeps messages that fit `compute_prompt_budget`; tier 2 (retry 2) keeps the last 25%; tier 3 (retry 3+) keeps the current user message + the last two messages. Each tier compresses what it drops into a `<thread_summary>` folded into the last user message.

Both paths fold their summary into the last user message, so the array stays
`SYSTEM(system_prompt) → history → USER(current + thread_summary)`.
The final message is always the current user request so the provider treats it as the active turn.

### Token Estimation

CLIO estimates token counts using a learned character-to-token ratio that calibrates itself against actual API responses over time. When no observation exists yet, the estimator's default (4.0 chars/token) is used, and the validator follows the estimator's ratio rather than a lower constant of its own.

The budget is computed once, by `TokenEstimator::compute_prompt_budget($caps)`: context window minus the model's output reserve (clamped to 131072) minus an estimation buffer (8192 + 5% of the window, capped at 51200). The tool schema is then subtracted from that to get the effective limit, and the trim target is 75% of the effective limit.

Every request records what the budget was and what filled it. Use `/context` for the last request, or `tools/context_trace.pl <session.json>` for the per-request table. See [Context Management](CONTEXT_MANAGEMENT.md) for the full pipeline.

---

## 8. Slash Commands

CLIO has 40+ slash commands organized by category. Type `/help` for the full list.

### Core Commands

| Command | Description |
|---------|-------------|
| `/help` | Show all commands |
| `/exit` | Exit CLIO |
| `/clear` | Clear the screen |
| `/reset` | Reset terminal to known-good state and kill orphaned child processes |
| `/debug` | Toggle debug mode |
| `/shell` | Open an interactive shell |
| `/multi-line` | Enter multi-line input mode |

### AI-Powered Commands

These send structured prompts to the AI:

| Command | Description |
|---------|-------------|
| `/explain <file>` | Explain what a file does |
| `/review <file>` | Code review a file |
| `/test <file>` | Generate tests for a file |
| `/fix <file>` | Fix issues in a file |
| `/doc <file>` | Generate documentation for a file |

### Provider Commands

| Command | Description |
|---------|-------------|
| `/api login` | Authenticate with GitHub Copilot |
| `/api logout` | Remove authentication |
| `/api set provider <name>` | Switch AI provider |
| `/api set model <name>` | Switch AI model |
| `/api set key <key>` | Set API key |
| `/api set thinking on\|off` | Show model reasoning output in UI |
| `/api set thinking_effort low\|medium\|high\|xhigh\|max` | Set reasoning depth (xhigh/max require Anthropic 4.6+ adaptive) |
| `/api set thinking_mode auto\|enabled\|disabled` | Set thinking mode (default: auto; auto=adaptive for Anthropic) |
| `/api set temperature <value>` | Override sampling temperature (0-2) |
| `/api set top_p <value>` | Override top_p sampling (0-1) |
| `/api set top_k <value>` | Override top_k sampling (whole number, 0 = off) |
| `/api set min_p <value>` | Override min_p sampling (0-1) |
| `/api set presence_penalty <value>` | Override presence penalty (-2 to 2) |
| `/api set repetition_penalty <value>` | Override repetition penalty (0+, 1.0 = off) |
| `/api set max_iterations <value>` | Agent iteration limit (0 = unlimited) |
| `/api set github_pat <token>` | GitHub PAT for extended Copilot models |
| `/api set serpapi_key <key>` | SerpAPI key used by `web_search` |
| `/api set search_engine google\|bing\|duckduckgo` | Search engine used by SerpAPI |
| `/api set search_provider auto\|serpapi\|brave\|duckduckgo_direct` | Search backend for `web_search` |
| `/api models` | List available models |
| `/api show` | Display current configuration |
| `/api providers` | List the provider ids and setup hints |
| `/api alias <name> <model>` | Create a model alias |
| `/api alias` | List all model aliases |
| `/api alias <name> --delete` | Remove a model alias |
| `/model <name>` | Quick model switch (resolves aliases) |
| `/model` | Show current model and aliases |

### Session Commands

| Command | Description |
|---------|-------------|
| `/session list` | List all sessions |
| `/session switch <id>` | Switch session |
| `/session rename <name>` | Rename session |
| `/session delete <id>` | Delete session |
| `/session info` | Current session info |

### Configuration

| Command | Description |
|---------|-------------|
| `/config` | Show current configuration |
| `/config set <key> <value>` | Set a config value |
| `/config save` | Save config to disk |
| `/theme <name>` | Switch color theme |
| `/style <name>` | Switch UI style |
| `/loglevel <level>` | Set logging level (persists to config) |

### Git Commands

| Command | Description |
|---------|-------------|
| `/git status` | Repository status |
| `/git diff` | Show changes |
| `/git log` | Commit history |
| `/git commit <message>` | Create a commit |

### Project Commands

| Command | Description |
|---------|-------------|
| `/init` | Initialize project instructions |
| `/design` | Start a design/PRD session |
| `/skills` | Manage reusable prompt templates |
| `/skills repo add <name> <url>` | Add a skill repository |
| `/skills repo list` | List configured repositories |
| `/spec` | OpenSpec spec-driven development |

### Other Commands

| Command | Description |
|---------|-------------|
| `/todo` | View/manage todo list |
| `/billing` | Token usage and costs |
| `/memory` | Memory system management |
| `/context` | Context window info |
| `/stats` | Memory and performance snapshot |
| `/stats history` | Per-iteration memory timeline |
| `/stats log [N]` | Raw log entries (last N, default 20) |
| `/undo` | Revert last AI changes |
| `/update` | Check for CLIO updates |
| `/update status` | Show cached update status (no network call) |
| `/update check` | Force a fresh check against GitHub releases |
| `/update list` | List available releases with dates and prerelease markers |
| `/update install` | Download and install the latest release |
| `/update switch <ver>` | Download and install a specific version |
| `/update help` | Show the /update command reference |
| `/log` | View session log |
| `/device` | Manage remote devices |
| `/subagent spawn <task>` | Spawn a sub-agent |
| `/subagent list` | List all sub-agents |
| `/subagent inbox` | View messages from sub-agents |
| `/subagent send <id> <msg>` | Send message to a sub-agent |
| `/mux status` | Show multiplexer status and managed panes |
| `/mux agent <id>` | Open a pane tailing an agent's log |
| `/mux close <id\|all>` | Close managed pane(s) |
| `/mux auto [on\|off]` | Toggle auto-pane on agent spawn |
| `/mcp` | MCP server management |
| `/prompt` | View/edit system prompt |
| `/profile build` | Analyze sessions and build user profile |
| `/profile show` | Display current profile |
| `/file read <path>` | Read and display a file |
| `/file edit <path>` | Open file in external editor |
| `/file list [path]` | List directory contents |

---

## 9. Hashtag Context Injection

Hashtags let you inject file contents, directory structures, or other context directly into your messages.

### Available Hashtags

| Hashtag | What It Does | Example |
|---------|-------------|---------|
| `#file:path` | Inject a file's contents | `Explain #file:lib/auth.pm` |
| `#folder:path` | Inject a directory listing | `What's in #folder:lib/` |
| `#codebase` | Inject the full repository structure | `Review #codebase for issues` |
| `#selection` | Inject current text selection | `Fix #selection` |
| `#terminalLastCommand` | Inject last terminal command output | `Explain #terminalLastCommand` |
| `#terminalSelection` | Inject terminal selection | `What does #terminalSelection mean?` |

### Token Budgeting

Hashtag context is subject to a 32,000-token budget. If you inject a very large file or codebase, CLIO automatically truncates to fit within the budget while preserving the most important content.

### How It Works

When you type `Explain #file:lib/auth.pm`, CLIO:
1. Parses the hashtag from your message
2. Reads the file content
3. Injects it as context alongside your message
4. Sends both to the AI

The AI sees the full file content in its context and can reference it directly.

---

## 10. Custom Instructions

Every project can have custom instructions that tell CLIO how to work with that specific codebase.

### Two Instruction Sources

1. **`.clio/instructions.md`** - CLIO-specific instructions
2. **`AGENTS.md`** - Universal AI agent instructions (works with Cursor, Copilot, etc.)

Both are automatically loaded when you start a session in that directory. They're merged and injected into the system prompt.

### What to Put in Instructions

- Code style preferences (indentation, naming conventions)
- Testing requirements (frameworks, coverage expectations)
- Project architecture notes
- Workflow preferences (commit message format, branch strategy)
- Technology constraints (language version, dependency policies)

### Setup

```bash
mkdir -p .clio
cat > .clio/instructions.md << 'EOF'
# Project Instructions

```
## Code Style
- Use 4 spaces for indentation
- Follow PEP 8 naming conventions

## Testing
- All new code must have tests
- Run `pytest` before committing

## Commit Format
- Use conventional commits: type(scope): description
EOF
```text

Or use the `/init` command to have the AI generate instructions based on your codebase analysis.

```
---

## 11. Skills System

Skills are reusable prompt templates. Instead of typing the same complex instructions repeatedly, save them as skills and invoke them by name.

### Managing Skills

```text
/skills list                          # Show all skills grouped by scope
/skills list --scope=<scope>          # Filter list (user|project|session|system|repository|builtin)
/skills add <name> "text" [--scope=]  # Create a new skill (scope: user|project|session)
/skills delete <name>                 # Remove a skill
/skills use <name> [file]             # Execute a skill as a user message (with optional file context)
/skills show <name>                   # Display skill contents (includes scope and source file)
/skills load <name>                   # Load a skill into the system prompt (persistent for session)
/skills unload <name>                 # Remove a loaded skill from the system prompt
/skills loaded                        # Show currently loaded skills
/skills search [query]                # Search the skills catalog
/skills install <name> [--scope=]     # Install a skill from the catalog (default: project)
/skills autocreate [on|off]          # Toggle automatic skill creation by the agent
```

`/skills add` writes to a JSON skills file (one of `user`, `project`, `session`). For longer, version-controlled content, drop a `SKILL.md` file into `<project>/.clio/skills/` or `<project>/.agents/skills/` - CLIO picks it up automatically and lists it under the **project** scope. See [Skill File Layout](#skill-file-layout).

### Automatic Skill Creation

When `auto_create_skills` is on (the default), the system prompt instructs the agent to call the `skill_operations` tool with `operation=create` after it finishes substantial, reusable work. "Substantial" means a multi-step procedure that produced a working result - not every one-off answer, and not work that is already covered by an existing skill.

The `create` operation writes a markdown skill to `<project>/.clio/skills/<name>.md` (or `~/.clio/skills/<name>.md` with `scope=user`). The file is written atomically so a crash mid-write cannot corrupt the catalog. The name must be a kebab-case slug, must not shadow a built-in skill, and lives next to the code it documents so the team can review it like any other source file.

Tune the behavior with:

```text
/skills autocreate            # show current state
/skills autocreate on         # enable (default)
/skills autocreate off        # disable; the create tool operation still works manually
```

The setting persists in config as `auto_create_skills` (0/1). Disable it if you would rather not have the agent write new skill files in your project, or if the catalog is noisy.

### Skill Scopes

Skills live in one of **six** scopes. The list and show commands surface the scope and the backing file so it is always clear where a skill is stored and what to edit.

| Scope | Source | Editable | Use for |
|-------|--------|----------|---------|
| `user` | `~/.clio/skills.json` | yes | Personal skills you want in every project |
| `project` | `<cwd>/.clio/skills.json`, `<cwd>/.clio/skills/`, `<cwd>/.agents/skills/` | yes | Skills tied to a single codebase, commit to the repo |
| `session` | `.clio/sessions/<id>/skills.json` | yes | Throwaway skills for the current session, cleared on exit |
| `system` | `<clio-install>/skills/*.md` | no (upgrade CLIO instead) | Shipped markdown skills bundled with the CLIO installation; override with a project or user skill of the same name |
| `repository` | `~/.clio/skill-cache/<repo>/` | no (re-sync instead) | Skills pulled from a configured Git repository |
| `builtin` | bundled with CLIO | no | Read-only skills shipped with CLIO |

`/skills add` and `/skills install` accept a scope flag. The flag can be `--global`, `--user`, `--project`, `--session`, or `--scope=user|project|session`. When the flag is omitted, the skill lands in **project** if the current working directory contains a `.clio/` directory, otherwise **user**.

### Skill File Layout

A skill is either a single Markdown file or a directory containing `SKILL.md`. Both forms are discovered automatically under each skills root (`.clio/skills/`, `.agents/skills/`, `~/.clio/skills/`).

| Layout | Structure | Notes |
|--------|-----------|-------|
| Single file | `<root>/<name>.md` | Simplest form; name is the filename |
| Directory | `<root>/<name>/SKILL.md` | Reference files, scripts, and assets sit next to `SKILL.md` |
| Grouped | `<root>/<group>/<name>/SKILL.md` | Groups keep a large catalog organized without changing the skill's name |

Discovery stops at the first directory that contains `SKILL.md`, so a group directory is never registered as a skill - only the leaf is. Sibling files are reported as the skill's resources, and a loaded skill tells the agent its `dir` so it can read them.

Every discovered skill is loadable by:

- its **name** - from frontmatter `name:` when present, otherwise the directory or file name (`benchmark-model`)
- its **path below the skills root** (`evals/benchmark-model`)
- a **full path** to the `SKILL.md` or its directory (`/repo/.agents/skills/evals/benchmark-model`)

Name collisions inside one scope resolve deterministically: the canonical name goes to the first match in sorted order, and the others stay reachable by their path. When you type a name that does not exist, `skill_load` reports the closest installed names instead of a dead-end error, and the system prompt lists path-qualified skills with their path so the agent never has to search the filesystem.

`.claude/skills/` is not scanned - `.agents/skills/` is the shared convention CLIO follows.

### Skill Repositories

Add external Git repositories as skill sources. Skills from all configured repositories are available alongside built-in and custom skills.

```text
/skills repo add <name> <url>    # Add a skill repository
/skills repo remove <name>       # Remove a repository and its cache
/skills repo list                 # List configured repositories
/skills repo sync [name]         # Sync all repos (or a specific one)
/skills repo enable <name>       # Enable a disabled repository
/skills repo disable <name>      # Disable without removing
```

Example - add the ComposioHQ skills collection:

```text
/skills repo add awesome https://github.com/ComposioHQ/awesome-claude-skills
```

CLIO clones the repository to a local cache (`~/.clio/skill-cache/`) and scans for `SKILL.md` files. Three repository layouts are supported:

| Layout | Structure | Example |
|--------|-----------|---------|
| Root-level | `repo/skill-name/SKILL.md` | ComposioHQ/awesome-claude-skills |
| Subdirectory | `repo/.github/skills/name/SKILL.md`, `repo/.agents/skills/name/SKILL.md` | Claude Code and AGENTS.md conventions |
| Grouped | `repo/skills/group/name/SKILL.md` | Collections grouped by topic |
| Single skill | `repo/SKILL.md` | Individual skill repos |

Repository skills load by name, by their path below the repository's skills root (`group/name`), or by full path.

Optional flags when adding a repository:

```text
/skills repo add my-skills https://github.com/user/skills --branch develop
/skills repo add nested https://github.com/user/skills --subpath .github/skills
```

Repository skills are read-only. They appear in `/skills list` under the "REPOSITORY SKILLS" section with their source repository shown. Custom skills override repository skills with the same name.

### Skill Loading vs Execution

Skills can be used in two ways:

- **Execute** (`/skills use <name>`) - Runs the skill as a one-shot user message to the AI
- **Load** (`/skills load <name>`) - Injects the skill into the system prompt for the rest of the session, giving the AI persistent instructions or persona

### Variable Substitution

Skills support variables that get replaced at execution time:

```markdown
# Skill: code-review
Review {{file}} for:
- Security vulnerabilities
- Performance issues
- Code style violations

Provide fixes for each issue found.
```

When you run `/skills use code-review`, CLIO prompts you for `{{file}}` and substitutes your answer.

### Skill Priority

When skills have the same name across sources, the priority order is:

1. **Session** skills (highest - current session only)
2. **Project** skills (`.clio/skills.json`, `.clio/skills/`, `.agents/skills/`)
3. **User** skills (`~/.clio/skills.json`, `~/.clio/skills/`)
4. **System** skills (`<clio-install>/skills/*.md`)
5. **Repository** skills (from configured Git repos)
6. **Built-in** skills (lowest - shipped with CLIO)

A skill's scope comes from where it lives, not from its storage format: a `SKILL.md` under `.agents/skills/` is a project skill and outranks every user-scope skill. Inside one scope the later source wins, so `.clio/skills/` shadows `.agents/skills/`, and a JSON entry shadows a markdown file of the same name.

### Built-in vs Custom

Built-in skills are read-only and shipped with CLIO. Custom skills are JSON entries in either `~/.clio/skills.json` (user) or `<project>/.clio/skills.json` (project), or markdown files under any skills root. Commit the project-level skills file or directory to share skills with the rest of the team.

### Skipping System-Install Skills

CLIO ships markdown skill files in its `skills/` directory (the system-install skills). These override the older Perl-baked builtin skills but can themselves be shadowed by user, project, and session skills. To audit which shipped skills are influencing behavior, or to run in a mode where only explicitly-authored skills apply, use the `--no-system-skills` CLI flag:

```bash
clio --no-system-skills --new        # Skip shipped skills/*.md (builtins still load)
```

This flag sets `CLIO_SKIP_SYSTEM_SKILLS=1` and is respected by every `SkillManager` instance - including those created independently by `PromptBuilder` and `SkillOperations` - so system skills are skipped consistently across the session. Without the flag, system-install skills are loaded from `<install_dir>/skills/` and sit at tier 2 in the priority chain, above repository skills and below user skills.

---

## 12. Multi-Agent Coordination

CLIO can spawn sub-agents - independent AI processes that work in parallel on different tasks. Agents coordinate through a broker, communicate via messages, and report status through OSC events when running inside a host application.

### How It Works

```text
You: Spawn two agents - one to write tests for auth.pm and one to update the documentation

CLIO spawns:
  Agent 1: Writing tests for auth.pm
  Agent 2: Updating documentation

Both work simultaneously, sending progress messages back to your session.
```

### Puppeteer Mode

When your working directory contains child projects (subdirectories with their own `.clio/` configurations), CLIO activates puppeteer mode. You can delegate work to any child project - each sub-agent loads the target project's instructions, LTM, and conventions automatically.

```text
You: Fix the authentication bug in the backend

CLIO (in ecosystem project):
  1. Detects backend as a child project with .clio/ context
  2. Spawns agent in backend/ directory
  3. Child agent loads backend's LTM and instructions
  4. Child agent investigates, fixes, tests
  5. Reports results back to primary session
```

This is useful for monorepos, multi-project ecosystems, and any setup where you manage several repositories that each have their own development conventions. See the full [Puppeteer Mode Guide](PUPPETEER_MODE.md) for setup instructions, model selection strategies, real-world examples, and troubleshooting.

### Coordination Features

Sub-agents aren't just independent processes - they coordinate:

- **File locks** prevent two agents from editing the same file simultaneously
- **Git locks** serialize commit operations to prevent conflicts
- **API rate limiting** is shared across all agents to stay within provider limits
- **Message bus** lets agents communicate (questions, status updates, completions)
- **Status relay** forwards agent state changes to the primary session and host apps
- **Authorization relay** routes security prompts from headless agents to the user

### Agent Commands

```text
/subagent list               # Show running agents
/subagent status <id>        # Detailed agent info
/subagent send <id> <msg>    # Send guidance to an agent
/subagent kill <id>           # Terminate an agent
/subagent killall            # Terminate all agents
/subagent inbox              # View messages from agents
/subagent projects           # List detected child projects
```

### Agent Lifecycle

1. Main session spawns agents with specific tasks
2. Each agent runs as a separate process with its own AI session
3. In Puppeteer mode, the agent starts in the target project's directory and loads its `.clio/` context
4. Agents poll an inbox for messages and send updates back
5. Status changes relay to the primary session and host apps via OSC events
6. When complete, agents report results
7. Main session verifies the work

---

## 13. Remote Execution

CLIO can SSH into remote machines, deploy itself, run an AI task, and return the results.

### Basic Usage

The AI handles this automatically when you ask it to work on remote systems:

```text
You: Check disk usage on staging-server and clean up old logs

CLIO:
  1. SSHs into staging-server
  2. Copies itself to the remote machine
  3. Runs the task with a remote AI agent
  4. Returns the results
  5. Cleans up after itself
```

### Device Registry

Register named devices for quick access:

```text
/device add staging user@staging.example.com
/device add prod user@prod.example.com
/device list
```

### Device Groups

Group devices for parallel execution:

```text
/group create webservers staging prod
```

Now you can run tasks across all web servers simultaneously:

```text
You: Check the nginx config on all webservers
```

### Parallel Execution

The `execute_parallel` operation runs the same task on multiple devices at once and aggregates results.

### Auto-Populated Configuration

When executing remotely, CLIO automatically populates the remote agent's configuration from the current session:

- **Model** - Current session's model
- **API Provider** - Current session's provider
- **API Key** - Current session's API key (passed via `CLIO_API_KEY` environment variable, never written to disk)
- **API Base** - Current session's API base URL

The remote config.json contains only provider, model, and api_base (no secrets). The API key exists only in process memory on the remote system.

### Security

- API keys are passed as environment variables, never written to disk on remote systems
- CLIO is cleaned up from remote systems after execution by default
- SSH key authentication is supported

---

## 14. MCP Integration

The [Model Context Protocol](https://modelcontextprotocol.io) (MCP) lets CLIO connect to external tool servers. This extends CLIO's capabilities beyond its built-in tools.

### What MCP Provides

MCP servers can offer:
- Database access tools
- API integration tools
- Specialized analysis tools
- Custom workflow tools

### Configuration

Add MCP servers to `.clio/mcp.json`:

```json
{
  "mcpServers": {
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem", "/path/to/files"]
    }
  }
}
```

### Management Commands

```text
/mcp status              # Show connected MCP servers
/mcp add <name> <cmd>    # Add a new MCP server
/mcp remove <name>       # Remove an MCP server
```

### How It Works

CLIO connects to MCP servers via stdio or HTTP transport. Tools from MCP servers are automatically discovered and made available to the AI as `mcp_<server>_<tool>`. The AI can use them just like built-in tools.

---

## 15. Security

### Path Authorization

CLIO tracks which paths a session may touch outside the working directory.
In a normal session, access outside the project needs approval (auto-approve
is the default for convenience). In sandbox mode the project directory is the
boundary: paths outside it are refused outright rather than approved.

Configuration options:
- **Sandbox mode** - Blocks web/remote/agent/MCP access, restricts file operations to the working directory
- **OS sandbox** - `--sandbox-os` adds a bubblewrap or `sandbox-exec` boundary around the whole process, with reads allowlisted by default
- **Per-project launcher** - `clio-sandbox` runs that boundary with per-project state, a sandbox `$HOME`, and opt-in extra projects
- **Auto-approve** - Allow all paths (default for convenience)
- **Per-path rules** - Allow or deny specific paths

See [docs/SANDBOX.md](SANDBOX.md) for details.

### Secret Redaction

CLIO automatically detects and redacts sensitive information from tool output before it's displayed or sent to AI providers. The `SecretRedactor` intercepts all tool results at the `ToolExecutor` level, so secrets are caught regardless of which tool produced them.

#### Redaction Levels

| Level | PII | Private Keys | DB Passwords | API Keys | Tokens |
|-------|-----|-------------|-------------|----------|--------|
| **strict** | Redact | Redact | Redact | Redact | Redact |
| **standard** (default) | Redact | Redact | Redact | Redact | Redact |
| **api_permissive** | Redact | Redact | Redact | Allow | Allow |
| **pii** | Redact | - | - | - | - |
| **off** | - | - | - | - | - |

- **strict / standard** - Redact everything: PII, cryptographic material, API keys, and tokens. Recommended for most use cases.
- **api_permissive** - Allow API keys and tokens through (useful when the AI legitimately needs to work with them), but still redact PII and cryptographic material.
- **pii** - Only redact personally identifiable information: SSN, credit cards, phone numbers, email addresses, UK National Insurance numbers.
- **off** - No redaction. Use with caution.

#### What's Detected

Four pattern categories, each with multiple specific patterns:

- **PII** - Email addresses, US Social Security numbers, US phone numbers, credit card numbers, UK National Insurance numbers
- **Cryptographic material** - PEM-encoded private keys (RSA, DSA, EC, OpenSSH), database connection strings with passwords (PostgreSQL, MySQL, MongoDB, Redis, ODBC), password assignments
- **API keys** - AWS access keys and secrets, GitHub tokens (PAT, OAuth, fine-grained), Stripe keys, Google Cloud API keys, OpenAI keys, Anthropic keys, Slack tokens/webhooks, Discord tokens/webhooks, Twilio SIDs, and generic key/secret assignment patterns
- **Tokens** - JWT tokens, Bearer authorization headers, Basic auth headers

#### Configuration

```text
/config set redact_level standard    # Redact everything (default)
/config set redact_level pii         # Only PII
/config set redact_level off         # Disable redaction
```

A built-in whitelist prevents false positives on common safe values like `localhost`, `127.0.0.1`, `true`, `false`, `example`, `test`, etc.

### Authentication

GitHub Copilot uses a secure OAuth device flow. Tokens are stored locally in `~/.clio/github_tokens.json` and refreshed automatically when they expire.

For API key providers, keys are stored in CLIO's config file. Use environment variables for CI/CD environments.

### Role-Based Access

CLIO supports roles (admin, user, guest) with configurable permissions and an audit log of security-relevant actions.

### Invisible Character Defense

CLIO automatically detects and strips invisible Unicode characters from user input. This defends against prompt injection attacks that use zero-width characters, bidirectional text overrides, and other invisible Unicode sequences to hide malicious instructions.

When invisible characters are detected, CLIO reports which characters were found (by Unicode name), strips them from the input, and proceeds with the cleaned text. This protection applies to all user input before it reaches the AI.

---

## 16. Themes and Styles

CLIO separates **color** (themes) from **layout** (styles), giving you full control over appearance.

### Themes (Colors)

6 built-in themes:

| Theme | Description |
|-------|-------------|
| `default` | Standard output format with all elements visible |
| `compact` | Minimal output format - less visual noise |
| `dense` | Maximum information density - minimal spacing, short labels |
| `spacious` | Maximum breathing room - generous spacing, descriptive labels |
| `verbose` | Detailed output format with extra context |
| `console` | Traditional console output - plain text, minimal decoration |

```text
/theme default
/theme compact
```

### Styles (Layout + Colors)

26 built-in styles that control both colors and UI formatting:

| Style | Description |
|-------|-------------|
| `default` | Standard CLIO appearance |
| `dark` | Dark mode optimized |
| `light` | Light terminal optimized |
| `matrix` | Green-on-black hacker aesthetic |
| `dracula` | Popular dark color scheme |
| `nord` | Arctic blue palette |
| `monokai` | Classic code editor colors |
| `solarized-dark` | Ethan Schoonover's dark palette |
| `solarized-light` | Ethan Schoonover's light palette |
| `synthwave` | Retro 80s neon |
| `cyberpunk` | Neon pink and cyan |
| `ocean` | Deep blue tones |
| `forest` | Green nature tones |
| `amber-terminal` | Classic amber monochrome |
| `green-screen` | Phosphor green CRT |
| `vt100` | 1970s terminal emulation |
| `commodore-64` | Commodore 64 blue |
| `apple-ii` | Apple II green |
| `dos-blue` | DOS edit blue |
| `bbs-bright` | BBS bright colors |
| `retro-rainbow` | Rainbow ANSI art |
| `greyscale` | Monochrome grayscale |
| `slate` | Subdued gray-blue |
| `photon` | Clean, modern |
| `console` | Simple console |
| `hotdog-stand` | Carnival/fairground palette - mustard yellow, ketchup red, relish green |

```text
/style dracula
/style matrix
```

### Markdown Rendering

CLIO renders markdown in the terminal with full support for:
- **Headers** (with color-coded levels)
- **Bold**, *italic*, ~~strikethrough~~, `inline code`
- Code blocks with language labels
- Tables with alignment
- Ordered and unordered lists (nested)
- Blockquotes
- Horizontal rules
- Mathematical formulas (LaTeX rendering in terminal)
- Links and references

---

## 17. Undo System

CLIO automatically tracks every file change made by the AI agent, giving you instant undo capability at any time.

### How It Works

Before the AI modifies any file through its tools (file operations, apply_patch), CLIO silently backs up the original content. These backups are targeted - only the specific files being changed are captured, making undo fast and lightweight regardless of project size.

### Commands

```text
/undo              # Revert all file changes from the last AI turn
/undo list         # Show recent turns with file change counts
/undo diff         # Preview what would be reverted (unified diff)
```

### What's Covered

The undo system tracks changes made through CLIO's file tools:
- **File writes** - `write_file` (all write modes, including append)
- **Text edits** - `replace_string`, `multi_replace_string`, `insert_at_line`
- **File management** - `delete_file`, `rename_file`
- **Patches** - `apply_patch` (create, update, delete operations)

### What's Not Covered

Changes made by **shell commands** (`terminal_operations`) are not tracked. If the AI runs a shell command that modifies files (e.g., `sed`, `mv`, `rm`), those changes cannot be undone with `/undo`. Use version control (`git`) for those cases.

### Key Behaviors

- **Per-turn granularity** - Each AI response is one "turn". `/undo` reverts everything from the last turn.
- **Multi-undo** - You can undo multiple turns in sequence (up to 20 recent turns).
- **Safe for repeated edits** - If the AI modifies the same file multiple times in one turn, undo restores the original pre-turn state, not an intermediate version.
- **Always available** - Unlike the previous git-based system, undo works from any directory (home, project, anywhere) with no dependencies.

---

## 18. Billing and Usage Tracking

CLIO tracks token usage and costs across providers:

```text
/billing           # Show current billing summary
/billing detail    # Detailed breakdown
/billing reset     # Reset counters
```

For GitHub Copilot, CLIO tracks AI Credit usage and warns when approaching limits. It shows:
- Total tokens used (input and output)
- Cost estimates per provider
- AI Credit usage (total_nano_aiu, token_details)
- Model-specific categories (powerful, versatile, lightweight)

### Z.AI (Coding)

The Z.AI Coding Plan provides quota-based access (not API billing) with specific limits:

**Peak Hours:** 14:00-18:00 CST (UTC+8) - GLM-5.x models cost 3x quota; 2x off-peak.

**Quota Limits:** 80-1,600 prompts per 5 hours depending on plan tier.

**Models Included:** GLM-5.1, GLM-5-Turbo, GLM-4.7, GLM-4.5-Air (all included in plan).

CLIO handles rate limits automatically and displays human-readable reset times when limits are reached.

See [coding plan docs](https://docs.z.ai/devpack/overview) for details.

---

## 19. Host Application Protocol

When CLIO is embedded inside a GUI application, it emits structured events via OSC escape sequences that the host intercepts to drive native UI elements.

**Enable host protocol:**
```bash
export CLIO_HOST_PROTOCOL=1
```

### Core Events

| Event Type | Description |
|-----------|-------------|
| `status` | Agent state changes (thinking, streaming, tools, idle) |
| `tool` | Tool execution lifecycle (start/end with operation details) |
| `spinner` | Activity indicator events (start/stop) |
| `session` | Session metadata (ID, title, model) |
| `tokens` | Real-time token usage updates |
| `todo` | Todo list state changes |
| `title` | Conversation title updates |

### Agent Events

These events track sub-agent and remote execution lifecycle, enabling host apps to render agent hierarchies and real-time status.

| Event Type | Actions | Description |
|-----------|---------|-------------|
| `agent` | spawn, status, message, exit | Sub-agent lifecycle - spawned, state changes, inbox messages, termination |
| `remote` | start, progress, complete, error | Remote execution lifecycle on SSH targets |
| `tree` | (snapshot) | Full agent tree topology - emitted on any topology change so the host can render hierarchy |

### Agent Status Relay

When sub-agents run in Puppeteer mode (project-scoped child agents), their status changes are relayed back to the primary session through the coordination broker:

```text
Child Agent (working in SAM/)
  |-- HostProtocol detects broker relay mode
  |-- Status changes (thinking, tools, idle) sent to broker
  |
Primary Session
  |-- Polls broker for status updates
  |-- Re-emits as clio:agent status events
  |
Host Application (host GUI, etc.)
  |-- Receives clio:agent events
  |-- Renders agent hierarchy with live status
```

This works transparently - the child agent doesn't need `CLIO_HOST_PROTOCOL` set. The broker relay handles forwarding.

### Wire Format

Events are encoded as OSC 0 title-change sequences with a `clio:` prefix:

```text
\033]0;clio:<event_type>:<json_payload>\007
```

The host application's terminal title callback intercepts sequences starting with `clio:` and parses the JSON payload. Zero overhead when not in host mode - the module is a no-op when `CLIO_HOST_PROTOCOL` is unset.

---

## 20. How It All Comes Together

CLIO's power comes from how these components integrate. Here's what happens during a typical session:

### Starting a Session

1. You run `clio --new` or `clio --resume`
2. CLIO loads your **configuration** (provider, model, preferences)
3. **Custom instructions** are read from `.clio/instructions.md` and `AGENTS.md`
4. **Long-term memory** is loaded; relevance scoring runs against the
   session's context and matching entries are injected into the dynamic userContext
5. **Session history** is restored (if resuming)
6. **MCP servers** are connected (if configured)
7. The terminal UI initializes with your chosen **theme** and **style**

### Processing a Request

1. You type a message (possibly with **hashtags** for context injection)
2. CLIO builds the full message array: system prompt + LTM + instructions + history + your message
3. **Context management** ensures the message fits within the model's token limit
4. The request is sent to your configured **AI provider**
5. The AI responds with text and/or **tool calls**
6. **Tools** are executed (file operations, git commands, searches, etc.)
7. Results are fed back to the AI
8. Steps 5-7 repeat until the AI has a complete answer
9. The response is rendered through the **markdown engine** with your theme
10. The full exchange is saved to the **session**

### During Long Sessions

- **Context trimming** keeps the conversation within token limits
- **Compression** preserves a summary of trimmed messages
- **Task recovery** injects current todo state if trimming is aggressive
- **Memory** stores important discoveries for future sessions
- **File backups** protect your files with automatic undo capability

### Across Sessions

- **Sessions** persist your full conversation history
- **Long-term memory** carries forward discoveries, solutions, and patterns
- **Cross-session recall** lets the AI search previous sessions for context
- **Skills** give you reusable workflows
- **Custom instructions** ensure consistent behavior

### Across Machines

- **Remote execution** lets CLIO work on distant servers
- **Device registry** tracks your fleet
- **Parallel execution** scales to multiple machines
- **MCP** extends capabilities through external tools

The result is an AI assistant that gets smarter with every session, works autonomously on complex tasks, and adapts to your project's specific needs - all from your terminal, using less than 100MB of RAM.

---

## 21. OpenSpec Integration

CLIO has native support for [OpenSpec](https://github.com/Fission-AI/OpenSpec), a spec-driven development framework that helps you and the AI agree on what to build before any code is written.

### What It Does

OpenSpec adds a lightweight spec layer to your project. Instead of jumping straight from idea to code, you create structured artifacts - a proposal (why), specs (what), design (how), and tasks (checklist) - then implement against them. This produces more predictable results because both you and the AI are aligned on the goal before writing starts.

CLIO's integration is file-format compatible with the OpenSpec Node.js CLI. You can use either tool interchangeably on the same project - they read and write the same `openspec/` directory structure.

### The Workflow

```text
/spec init               Set up openspec/ directory
    |
/spec propose <name>     Create a change + AI generates planning artifacts
    |
  (proposal.md -> specs/ -> design.md -> tasks.md)
    |
  Implement against tasks.md using normal CLIO workflow
    |
/spec archive <name>     Archive the completed change
```

### Commands

| Command | Description |
|---------|-------------|
| `/spec` | Show spec overview (specs + active changes) |
| `/spec init` | Initialize `openspec/` directory |
| `/spec list` | List all specs and active changes |
| `/spec show <domain>` | Display a spec's contents |
| `/spec new <name>` | Create a new change (directory scaffold only) |
| `/spec propose <name>` | Create change + AI generates all planning artifacts |
| `/spec status [name]` | Show which artifacts are done, ready, or blocked |
| `/spec tasks [name]` | Show tasks from `tasks.md` with completion status |
| `/spec archive <name>` | Archive a completed change |
| `/spec help` | Show command help |

### How `/spec propose` Works

The `/spec propose <name>` command is the quick-start path. It creates the change directory, then sends a structured prompt to the AI that instructs it to generate all planning artifacts (proposal, specs, design, tasks) using CLIO's file_operations tools. After the AI finishes, you review the artifacts and implement against them.

This is different from `/design`, which creates a single monolithic PRD at `.clio/PRD.md`. `/spec propose` creates multiple focused artifacts in `openspec/changes/<name>/`, following the OpenSpec structure where each document has a clear purpose and dependency chain.

### Directory Structure

```text
openspec/
  config.yaml              Project config (schema, context, rules)
  specs/                   Source of truth - how your system currently works
    auth/spec.md
    billing/spec.md
  changes/                 Proposed changes (one folder per change)
    add-dark-mode/
      .openspec.yaml       Change metadata
      proposal.md          Why: motivation and scope
      design.md            How: technical approach
      tasks.md             Checklist: implementation steps
      specs/               What: delta specs (added/modified/removed requirements)
        ui/spec.md
    archive/               Completed changes
      2026-03-05-fix-auth/
```

### System Prompt Integration

When CLIO detects an `openspec/` directory in the project root, it automatically injects spec context into the system prompt. The AI sees which specs exist, which changes are active, and their artifact completion status - so it can reference requirements during implementation without you having to explain them.

### When to Use What

| Scenario | Use |
|----------|-----|
| Quick PRD for a new project from scratch | `/design` |
| Structured change to an existing codebase | `/spec propose` |
| Team project with multiple parallel changes | `/spec new` per change |
| Need interop with OpenSpec Node CLI users | `/spec` (fully compatible) |

### Configuration

The `openspec/config.yaml` file lets you customize the experience:

```yaml
schema: spec-driven

context: |
  Tech stack: Perl 5.32+, core modules only
  Testing: TAP format, tests/unit/
  Style: 4 spaces, strict + warnings + utf8

rules:
  specs:
    - Use Given/When/Then format for scenarios
  design:
    - Document cross-platform considerations
  tasks:
    - Each task should be completable in one session
```

The `context` is injected into every artifact's creation instructions. The `rules` are per-artifact additional guidance.

See also: [User Guide](USER_GUIDE.md) - detailed usage instructions.

---

## Quick Reference

### Essential Shortcuts

| Action | Command |
|--------|---------|
| Start new session | `clio --new` |
| Resume last session | `clio --resume` |
| Get help | `/help` |
| Switch provider | `/api set provider <name>` |
| Switch model | `/api set model <name>` |
| Change appearance | `/style <name>` |
| Undo AI changes | `/undo` |
| Check costs | `/billing` |
| Exit | `/exit` |

### Key Hashtags

| Hashtag | Use When |
|---------|----------|
| `#file:path` | You want the AI to see a specific file |
| `#codebase` | You want the AI to understand your project structure |
| `#folder:path` | You want the AI to see what's in a directory |

### Getting Started

1. Install CLIO (see [INSTALLATION.md](INSTALLATION.md))
2. Run `clio --new`
3. Type `/api login` to authenticate with GitHub Copilot
4. Start asking CLIO to do things!

---

**For technical details:**
- [Architecture](ARCHITECTURE.md) - System design internals
- [Developer Guide](DEVELOPER_GUIDE.md) - Contributing to CLIO

