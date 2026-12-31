<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# CLIO Architecture

**Last Updated:** October 2026

---------------------------------------------------

## Quick Overview

CLIO is a **terminal-first AI code assistant** built in Perl. It integrates AI models (GitHub Copilot, Anthropic, OpenAI, Google, OpenRouter, Ollama Cloud, MiniMax, Z.AI, NVIDIA NIM, DeepSeek, llama.cpp, gufo, LM Studio) with local tools (file operations, git, terminal) to help developers work more effectively.

**Core concept:** User types → CLIO thinks → CLIO uses tools → Results displayed

```text
User Input
   ↓
Terminal UI (Chat.pm)
   ↓
AI Agent (WorkflowOrchestrator.pm)
   ↓
Tool Selection & Execution
     - File Operations (FileOperations.pm)
     - Git (VersionControl.pm)
     - Terminal (TerminalOperations.pm)
     - Memory (MemoryOperations.pm)
     - Other tools...
   ↓
Response Processing
   ↓
Markdown Rendering (Markdown.pm)
   ↓
Terminal Output
```

---------------------------------------------------

## System Components

### 1. User Interface Layer
**Files:** `lib/CLIO/UI/`

| Component | File | Purpose |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| Terminal UI | `Chat.pm` | Main interaction loop, streaming output |
| Markdown Renderer | `Markdown.pm` | Convert markdown to ANSI |
| Color/ANSI | `ANSI.pm` | ANSI escape sequences |
| Themes | `Theme.pm` | Color themes and styling |
| Display | `Display.pm` | Display utilities (writeline, colors) |
| Tool Output Formatter | `ToolOutputFormatter.pm` | Format tool operation output |
| Command Handler | `CommandHandler.pm` | Route slash commands to handler modules |
| Progress Spinner | `ProgressSpinner.pm` | Animated busy indicator |
| Multiplexer | `Multiplexer.pm` | Terminal multiplexer detection and pane management |
| Streaming Controller | `StreamingController.pm` | Manage streaming response display and pagination |
| Pagination Manager | `PaginationManager.pm` | Page-based output display for long content |
| Diff Renderer | `DiffRenderer.pm` | Unified diff display with syntax coloring |
| Terminal Capabilities | `Terminal.pm` | Terminal feature detection (color depth, image protocols) |
| Host Protocol | `HostProtocol.pm` | Structured communication protocol for GUI host apps |
| Commands Base | `Commands/Base.pm` | Base class providing display delegation for all slash command modules |

**How it works:**
1. User types message
2. Chat.pm sends to AI
3. Stream responses back to terminal
4. Markdown rendering converts formatting
5. Apply theme colors

### 2. Core AI & Workflow
**Files:** `lib/CLIO/Core/`

| Component | File | Purpose |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| API Manager | `APIManager.pm` | AI provider integration, token management |
| Workflow Orchestrator | `WorkflowOrchestrator.pm` | Main agent loop, tool orchestration |
| Simple AI Agent | `SimpleAIAgent.pm` | Lightweight AI agent for internal tasks |
| Tool Executor | `ToolExecutor.pm` | Invokes tools, applies secret redaction |
| Tool Call Extractor | `ToolCallExtractor.pm` | Extract tool calls from AI responses |
| Prompt Manager | `PromptManager.pm` | System prompts + custom instructions |
| Prompt Builder | `PromptBuilder.pm` | Prompt construction utilities |
| Instructions Reader | `InstructionsReader.pm` | Reads `.clio/instructions.md` and `AGENTS.md` |
| **Context Builder** | `ContextBuilder.pm` | **Per-request projection: recent-window selection, repeat collapse, LTM relevance scoring, compressed tail** |
| **Message History** | `MessageHistory.pm` | **Prose renderer for the dynamic userContext block (prepended to the user message)** |
| Config | `Config.pm` | API keys, provider selection, model aliases |
| ReadLine | `ReadLine.pm` | Command history & editing |
| Editor | `Editor.pm` | Core editing functionality |
| Hashtag Parser | `HashtagParser.pm` | Parse hashtag commands |
| Tab Completion | `TabCompletion.pm` | Tab completion support |
| Skill Manager | `SkillManager.pm` | Manage AI skills |
| Skill Repository | `SkillRepository.pm` | Skill repository configuration and management |
| Repository Loader | `RepositoryLoader.pm` | Load skills from cached Git repositories |
| Copilot User API | `CopilotUserAPI.pm` | GitHub Copilot user management |
| Device Registry | `DeviceRegistry.pm` | Named devices and groups for remote execution |
| Agent Loop | `AgentLoop.pm` | Persistent agent execution loop |
| Conversation Manager | `ConversationManager.pm` | Conversation history management |
| Model Registry | `ModelRegistry.pm` | AI model metadata and management |
| Tool Error Guidance | `ToolErrorGuidance.pm` | Contextual error recovery hints |
| Error Context | `ErrorContext.pm` | Error taxonomy and structured error context |
| Message Validator | `API/MessageValidator.pm` | Validate and proactively trim messages for AI providers |
| Response Handler | `API/ResponseHandler.pm` | Parse and process AI provider responses |
| GitHub Auth | `GitHubAuth.pm` | GitHub OAuth authentication |
| GitHub Copilot Models API | `GitHubCopilotModelsAPI.pm` | Access GitHub Copilot models |
| Performance Monitor | `PerformanceMonitor.pm` | Track timing metrics |
| Rate Limiter | `RateLimiter.pm` | API rate limit tracking and enforcement |
| Plugin Manager | `PluginManager.pm` | Plugin system management |
| Defaults | `Defaults.pm` | Default configuration values |
| Logger | `Logger.pm` | Debug and trace output |
| Diagnostics | `Diagnostics.pm` | Diagnostics and health checks |
| Interrupt | `Interrupt.pm` | Interrupt handling |
| Message Fingerprinter | `MessageFingerprinter.pm` | Message fingerprinting for dedup |
| Model Capabilities Manager | `ModelCapabilitiesManager.pm` | Model capability discovery (API first) |
| Model Data Loader | `ModelDataLoader.pm` | Family heuristics loader |
| Route Manager | `RouteManager.pm` | Route management and strategy |
| Task Classifier | `TaskClassifier.pm` | Task classification |
| Workflow Completion | `WorkflowCompletion.pm` | Workflow completion check |
| API Settings | `APISettings.pm` | Canonical `/api set` settings table |
| Error Handler | `API/ErrorHandler.pm` | API error handling and reactive trim |
| Payload Sanitizer | `API/PayloadSanitizer.pm` | Payload sanitization |
| Retry Policy | `API/RetryPolicy.pm` | Retry budgets, backoff, and message formatting |
| Anthropic Auth | `AnthropicAuth.pm` | Anthropic credential resolution |

**How it works:**
1. APIManager connects to AI provider (GitHub Copilot, OpenAI, Google, OpenRouter, MiniMax, Z.AI, Ollama Cloud, NVIDIA NIM, DeepSeek, llama.cpp, gufo, LM Studio, etc.)
2. PromptBuilder builds the system prompt (messages[0]) - base prompt + tools section + skills catalog + user profile + plugin instructions + puppeteer topology. Cache-stable across turns.
3. WorkflowOrchestrator calls ContextBuilder::build_projection to select the recent turns, collapse repeated tool calls, score LTM, and compress the dropped turns into a `<thread_summary>`. The selected turns are pushed as role-based messages; the projection's dynamic fields are rendered by MessageHistory::messages_to_prose_dynamic and prepended to the user message.
4. WorkflowOrchestrator appends the user input and any current-turn exchanges.
5. Before every API call (including the first), the proactive trim (MessageValidator::validate_and_truncate) keeps the messages under the model's effective budget. It protects the system prompt, the first user message, the last user message (which carries the dynamic userContext), any `<thread_summary>`, and tool_call/tool_result pairs while dropping the oldest exchanges first.
6. ToolExecutor invokes selected tools; results return as native role-based tool messages.
7. On token_limit_exceeded, ErrorHandler::trim_for_token_limit fires a three-tier reactive trim (keep-budget on retry 1, last-25% on retry 2, minimal on retry 3+), each tier compressing the dropped messages into a `<thread_summary>` folded into the last user message. This is a separate code path from the proactive validate_and_truncate walk, retained for its progressive-aggressiveness strategy.
8. On 400 Bad Request: silent retry -> tool_call repair -> context trim -> error surface.
9. On a retryable failure, ErrorHandler asks `API/RetryPolicy.pm` for the attempt budget and the wait, then builds the status line from the same numbers it sleeps on. RetryPolicy is pure: budgets, backoff, `Retry-After` handling, jitter, and message formatting take values in and return numbers and strings, so the message and the sleep cannot disagree.

#### Retry Decision Chain

```text
provider response
      │
      ▼
ResponseHandler ── error_type, retry_after, curl_exit, connection_subtype
      │
      ▼
RetryPolicy::budget ── attempt limit for the class (0 = unlimited)
RetryPolicy::delay  ── Retry-After, then curve, then ceiling, then jitter, floor 1s
RetryPolicy::describe ── the line the user sees, built from the same delay
      │
      ▼
ErrorHandler::_interruptible_sleep(delay)
```

Classification inputs come from the transport as well as the provider. `curl_exit` 28 with `connection_subtype = connect_timeout` means nothing answered, which is a different failure from a request that connected and then outran CLIO's own ceiling (`request_timeout`). Keeping the two apart at the call site matters: a self-imposed deadline is not retried as a truncated stream.

#### Prompt Cache Contract

CLIO separates **workflow identity**, **stable model-facing prefix**, and
**dynamic context projection** so provider-side prompt caching (OpenRouter,
Anthropic, OpenAI, etc.) survives across multi-turn workflows.

```text
                 CLIO SESSION
                      │
                      │ stable identity (UUID, survives resume)
                      ▼
              OpenRouter session_id
                      │  (clio:<uuid>, ≤256 chars)
                      ▼
             PROVIDER AFFINITY
                      │
                      ▼
        ┌──────────────────────────┐
        │ STABLE MODEL PREFIX      │
        │                          │
        │ system prompt            │
        │ deterministic tools      │
        │ stable policy            │
        └────────────┬─────────────┘
                     │
                     ▼
        ┌──────────────────────────┐
        │ DYNAMIC PROJECTION       │
        │                          │
        │ ContextBuilder           │
        │ LTM usage block          │
        │ todos                    │
        │ history (recent turns)   │
        │ tool results             │
        │ current user input       │
        └────────────┬─────────────┘
                     │
                     ▼
              CURRENT TURN
```

Three concepts, explicitly distinguished:

1. **Workflow Identity** — the CLIO session UUID (generated by
   `Session::Manager`). Stable for the lifetime of a workflow, survives
   process restarts via session save/resume. Each sub-agent gets its own
   UUID.

2. **Stable Prefix** — serialized system prompt and tool definitions sent
   to the model. Built by `PromptBuilder::build_system_prompt()`, cached
   in `_system_prompt_cache`, invalidated only by explicit configuration
   changes (profile file mtime, custom instructions edit, tool
   registration changes, skill catalog changes). Does NOT include LTM,
   per-turn state, timestamps, or dynamic context.

3. **Dynamic Projection** — everything that changes per request: LTM usage
   block (via `MessageHistory::messages_to_prose_dynamic`), todos,
   selected history, tool results, current user input, ContextBuilder
   recent-turn selection. Delivered as user-context appended to the
   current user message or as trailing system messages — never in the
   system prompt.

**OpenRouter session_id:**

When using OpenRouter, CLIO sends a top-level `session_id` field
(`clio:<session_uuid>`) and an `x-session-id` HTTP header. This gives
OpenRouter a stable sticky-routing key that does NOT depend on the
message prefix. Without it, OpenRouter derives conversation identity by
hashing the first system message + first non-system message, which can
change between turns (after trimming, resume, or projection shifts),
causing cache affinity loss (cached_tokens dropping from ~192K to ~2K
in the same workflow).

The `session_id` is:
- Stable across normal turns, tool loops, retries, truncation recovery,
  continuation, and session resume
- NOT regenerated per request
- NOT derived from prompt content
- NOT changed by ContextBuilder projection shifts
- Only sent to OpenRouter-compatible endpoints (guarded by `openrouter`
  flag in endpoint config)
- 41 characters (`clio:` + 36-char UUID), well within OpenRouter's 256-char maximum

**Cache diagnostics:**

When debug mode is enabled (`--debug`), CLIO logs SHA-256 fingerprints
(truncated to 16 hex chars) of the system prompt, first non-system
message, tools, and request prefix, along with the session_id, provider,
model, request sequence number, message count, tool count, and observed
`cached_tokens`/`cache_write_tokens`/`finish_reason` from the provider
response. This enables diagnosing cache misses WITHOUT exposing
sensitive prompt content.

**Important:** A stable `session_id` does NOT guarantee `cached_tokens > 0`.
Provider-side caching depends on cache TTL, model/provider capabilities,
minimum cache length, changed request prefix, provider failure/fallback,
model changes, and explicit provider routing. `session_id` provides
routing/session identity; `cached_tokens` reports the observed reuse.


### 3. Tool System
**Files:** `lib/CLIO/Tools/`

| Tool | File | Operations |
|------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| File Operations | `FileOperations.pm` | read, write, search, create, delete, rename, etc. |
| Version Control | `VersionControl.pm` | git status, log, diff, commit, branch, push, pull, blame, stash, tag, worktree |
| Terminal | `TerminalOperations.pm` | exec - run shell commands safely (fork+process group, ESC-interruptible) |
| Memory | `MemoryOperations.pm` | store, retrieve, search, list, delete |
| Todo | `TodoList.pm` | create, update, complete, list, track tasks |
| Code Intelligence | `CodeIntelligence.pm` | list_usages, outline, search_history |
| Web | `WebOperations.pm` | fetch_url, search_web |
| Interact | `Interact.pm` | request_input - checkpoint prompts |
| Sub-Agent Operations | `SubAgentOperations.pm` | Spawn and manage parallel agents |
| Remote Execution | `RemoteExecution.pm` | Execute AI tasks on remote systems |
| Apply Patch | `ApplyPatch.pm` | Apply lightweight diff patches |
| Skill Operations | `SkillOperations.pm` | Manage AI skills |
| Bus Operations | `BusOperations.pm` | Send/inspect inter-agent bus messages (`bus_send`, `bus_inbox`, ...) |
| MCP Bridge | `MCPBridge.pm` | Bridge to MCP tool servers |
| Plugin Bridge | `PluginBridge.pm` | Bridge to plugin tools |
| Base Tool | `Tool.pm` | Abstract base class for all tools |
| Registry | `Registry.pm` | Tool registration and lookup |

**Architecture:**
- Base class: `Tool.pm` provides abstract interface
- Each tool extends Tool.pm and implements route_operation() (or dispatch_table())
- `Registry.pm` maintains tool registry and handles lookup
- `ToolExecutor.pm` (in Core) invokes tools and manages execution
- `ToolResultStore.pm` (in Session) caches large tool outputs for efficiency

**Tool Filtering:**
Tools can be restricted via `--enable` (allowlist) or `--disable` (blocklist) CLI flags, or the persistent `enabled_tools`/`disabled_tools` config keys. Filtering is applied in `WorkflowOrchestrator::_register_default_tools()` before any tool is registered. CLI flags override config. No tool is immune from filtering.

### 4. Session Management
**Files:** `lib/CLIO/Session/`

| Component | File | Purpose |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| Session Manager | `Manager.pm` | Create/load/resume sessions |
| Session State | `State.pm` | Conversation history, metadata |
| Todo Store | `TodoStore.pm` | Persist todos across sessions |
| Tool Result Store | `ToolResultStore.pm` | Cache tool results for large output |
| File Vault | `FileVault.pm` | Targeted file backup for undo/revert |
| Session Export | `Export.pm` | Export sessions to self-contained HTML |
| Session Lock | `Lock.pm` | Lock files to prevent concurrent access |

**How it works:**
1. New session: Create `~/.clio/projects/<uuid>/sessions/UUID.json`
2. Each message appended to conversation history
3. Sessions persist on disk (in `~/.clio/projects/<uuid>/sessions/`)
4. Resume: Load session from disk, continue conversation

### 5. Memory System
**Files:** `lib/CLIO/Memory/`
**Deep Dive:** [Memory Architecture](MEMORY.md)

| Component | File | Purpose |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| Short-Term | `ShortTerm.pm` | Session context (sliding window) |
| Long-Term | `LongTerm.pm` | Project-level knowledge (~/.clio/projects/<uuid>/ltm.json) |
| YaRN | `YaRN.pm` | Conversation archival and compression |
| Token Estimator | `TokenEstimator.pm` | Token count estimation with learned ratio |

**How it works:**
- Short-term memory maintains a sliding window of recent messages for the active context
- Long-term memory accumulates discoveries, solutions, and patterns across sessions
- YaRN archives full conversations and compresses dropped messages during trimming
- Token estimator learns from API responses to calibrate proactive trimming thresholds
- See [MEMORY.md](MEMORY.md) for the complete architecture

### 5b. User Profile
**Files:** `lib/CLIO/Profile/`

| Component | File | Purpose |
|-----------|------|---------|
| Analyzer | `Analyzer.pm` | Scan session history for personality patterns |
| Manager | `Manager.pm` | Load/save/inject profile into prompts |

**How it works:**
- Profile stored at `~/.clio/profile.md` (global, never in git)
- Analyzer scans `~/.clio/projects/<uuid>/sessions/` across sibling projects
- Manager injects profile into system prompt via PromptBuilder
- `/profile build` triggers analysis + AI-assisted collaborative refinement

### 6. Code Analysis
**Files:** `lib/CLIO/Code/`

| Component | File | Purpose |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| Scanner | `Scanner.pm` | Blank comments, POD, and string literals while preserving offsets |
| Extractor | `Extractor.pm` | Typed symbols and reference classification from scanned source |

**How it works:**
- Scanner removes non-code without changing line or column positions, so a match still maps back to the original file
- Extractor turns scanned source into typed symbols (package, function, variable, import) used by `outline` and by reference ranking in `list_usages`

### 7. Security
**Files:** `lib/CLIO/Security/`

| Component | File | Purpose |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| Auth | `Auth.pm` | GitHub OAuth, token storage |
| Authz | `Authz.pm` | Check file access permissions |
| Path Authorizer | `PathAuthorizer.pm` | Control file access |
| Secret Redactor | `SecretRedactor.pm` | PII and secret redaction from tool output |
| Command Analyzer | `CommandAnalyzer.pm` | Intent-based command risk classification |
| Invisible Char Filter | `InvisibleCharFilter.pm` | Detect and strip invisible Unicode characters from user input |
| Consent | `Consent.pm` | Shared wording for the approval prompts |
| Grant Store | `GrantStore.pm` | Persistent approval grants |
| Authorization Relay | `AuthorizationRelay.pm` | Routes security prompts from a headless sub-agent to the primary session |
| Sandbox Path | `SandboxPath.pm` | Sandbox path resolution |

**How it works:**
1. User runs `/api login` → GitHub device flow
2. Token stored securely in `~/.clio/`
3. File operations check PathAuthorizer
4. Tool output passes through SecretRedactor before display/AI transmission
5. Audit logging of all operations

### 8. Logging & Monitoring
**Files:** `lib/CLIO/Logging/`, `lib/CLIO/Core/`

| Component | File | Purpose |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| Logger | `Core/Logger.pm` | Debug/trace output |
| Tool Logger | `Logging/ToolLogger.pm` | Log tool operations |
| Performance Monitor | `Core/PerformanceMonitor.pm` | Track timing |
| Process Stats | `Logging/ProcessStats.pm` | RSS/VSZ memory and resource tracking |

**How it works:**
- Debug mode: `clio --debug`
- Output goes to STDERR with `[DEBUG]`, `[ERROR]`, `[TRACE]` prefixes
- Tool operations logged via ToolLogger

---------------------------------------------------

### 9. Utilities
**Files:** `lib/CLIO/Util/`

| Component | File | Purpose |
|-----------|------|---------|
| Path Resolver | `PathResolver.pm` | Tilde expansion, path canonicalization |
| Text Sanitizer | `TextSanitizer.pm` | Sanitize text for safe display |
| JSON | `JSON.pm` | Opportunistic fast JSON (JSON::XS > Cpanel::JSON::XS > JSON::PP) |
| JSON Repair | `JSONRepair.pm` | Repair malformed JSON from AI responses |
| Config Path | `ConfigPath.pm` | Resolve config file/directory locations (XDG-aware) |
| Atomic Write | `AtomicWrite.pm` | Atomic file writes (temp + rename) to prevent corruption |
| Display Width | `DisplayWidth.pm` | Terminal display width measurement |
| Rate Limit | `RateLimit.pm` | Rate limiting utilities |
| Shell Syntax | `ShellSyntax.pm` | Shell syntax parsing |
| Temp | `Temp.pm` | Temporary path helpers |
| Git Ignore | `GitIgnore.pm` | Auto-manage `.clio/` entries in `.gitignore` |
| Input Helpers | `InputHelpers.pm` | Terminal input utilities |
| XML Tool Parser | `AnthropicXMLParser.pm` | Parse XML-format tool calls from AI responses |
| YAML | `YAML.pm` | Lightweight YAML parser (no CPAN required) |
| CA Bundle | `CABundle.pm` | CA certificate bundle management |
| Curl | `Curl.pm` | Curl wrapper for HTTP operations |
| Proxy | `Proxy.pm` | Proxy configuration |
| Image Attachment | `ImageAttachment.pm` | Image file reading, validation, base64 encoding |
| Image Display | `ImageDisplay.pm` | Inline image rendering via kitty/iTerm/sixel protocols |
| UUID | `UUID.pm` | UUID v4 generation |

### 10. Multi-Project Topology
**Files:** `lib/CLIO/Protocols/Puppeteer.pm`

`Puppeteer.pm` is a helper class (not a registered protocol) called directly from `SubAgent.pm` and `PromptManager.pm` to discover child projects and load their instructions. It is not part of the tool architecture.

CLIO has no other protocol modules. The tool architecture in `lib/CLIO/Tools/` is the active, working layer.

### 11. Multi-Agent Coordination
**Files:** `lib/CLIO/Coordination/`, `lib/CLIO/UI/HostProtocol.pm`

| Component | File | Purpose |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| Broker | `Broker.pm` | Unix socket coordination server (messaging, locks, status relay) |
| Client | `Client.pm` | Broker connection API |
| SubAgent | `SubAgent.pm` | Process spawning and lifecycle management |
| HostProtocol | `HostProtocol.pm` | OSC event emission and broker relay for agent status |

**How it works:**
1. Puppeteer detects child projects via `.gitmodules` and `.clio/` directories
2. PromptManager injects topology into the agent's system prompt
3. Main session spawns sub-agents, optionally scoped to child projects (`--project` / `working_dir`)
4. Child agents load the target project's `.clio/` context (LTM, instructions, memory)
5. Broker provides coordination via Unix socket (file locks, git locks, message bus, status relay)
6. Child agent status changes relay through broker to primary, then to host app via OSC events
7. API rate limiting is shared across all agents

### 12. Terminal Multiplexer Integration
**Files:** `lib/CLIO/UI/Multiplexer.pm`, `lib/CLIO/UI/Multiplexer/`

| Component | File | Purpose |
|-----------|------|---------|
| Multiplexer | `Multiplexer.pm` | Detection, driver abstraction, pane lifecycle management |
| Tmux Driver | `Multiplexer/Tmux.pm` | tmux pane operations via CLI (split-window, kill-pane) |
| Screen Driver | `Multiplexer/Screen.pm` | GNU Screen window operations via CLI (-X commands) |
| Zellij Driver | `Multiplexer/Zellij.pm` | Zellij pane operations via action commands |
| Mux Commands | `Commands/Mux.pm` | `/mux` slash commands (status, agent, close, auto) |

**How it works:**
1. On initialization, detects multiplexer via environment variables (`$TMUX`, `$STY`, `$ZELLIJ`)
2. Detection priority: tmux > GNU Screen > Zellij
3. When `/agent spawn` is called inside a multiplexer, auto-opens a pane with `tail -f` of the agent's log
4. All operations are graceful no-ops when no multiplexer is detected
5. Each driver translates CLIO's pane API to multiplexer-specific CLI commands
6. Managed panes are tracked and can be listed/closed via `/mux` commands

### 13. AI Providers
**Files:** `lib/CLIO/Providers/`, `lib/CLIO/Providers.pm`

| Component | File | Purpose |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|
| Provider Registry | `Providers.pm` | AI provider registration and lookup (25 providers) |
| Base | `Base.pm` | Abstract base class for providers |
| Anthropic | `Anthropic.pm` | Native Anthropic Messages API |
| Google | `Google.pm` | Native Google Gemini API |
| NVIDIA | `NVIDIA.pm` | Native NVIDIA NIM API |

**How it works:**
- Base.pm defines the provider interface
- Each native provider implements its own API communication
- 25 providers in `Providers.pm`: GitHub Copilot, OpenAI, Anthropic, Google Gemini, DeepSeek, llama.cpp, gufo, LM Studio, Ollama Cloud, OpenRouter, Vercel AI Gateway, OrcaRouter, KiloCode, Opper, Charm Hyper, Cheaper Inference, cheapaimodel, Standard Compute, MartLLM, Synap by Linkrra, MiniMax, MiniMax Token Plan, Z.A.I (Chat), Z.A.I (Coding), NVIDIA NIM
- OpenAI-compatible providers (OpenAI, DeepSeek, MiniMax, Z.AI, OpenRouter, etc.) and GitHub Copilot are handled directly by APIManager

### 14. OpenSpec Integration
**Files:** `lib/CLIO/Spec/`, `lib/CLIO/Util/YAML.pm`, `lib/CLIO/UI/Commands/Spec.pm`

| Component | File | Purpose |
|-----------|------|---------|
| Spec Manager | `Spec/Manager.pm` | Spec and change lifecycle management |
| YAML Parser | `Util/YAML.pm` | Lightweight YAML parser for OpenSpec config/schema files |
| Spec Commands | `UI/Commands/Spec.pm` | `/spec` slash command handler |

**How it works:**
1. User runs `/spec init` to create `openspec/` directory structure
2. `/spec propose <name>` creates a change and sends structured prompt to AI
3. AI generates planning artifacts (proposal, specs, design, tasks) via file_operations
4. User implements against tasks.md using normal CLIO workflow
5. `/spec archive` moves completed change to archive
6. PromptManager auto-injects spec context into system prompt when `openspec/` exists
7. File format is 100% compatible with the OpenSpec Node.js CLI

---------------------------------------------------

## Data Flow

### Typical Interaction

```mermaid
graph TD
    A["1. User Input (Chat.pm)<br/>User: 'Please read config.py and explain what it does'"] --> B
    B["2. AI Processing (APIManager -> AI Provider)<br/>- Load system prompt (PromptManager)<br/>- Inject custom instructions (.clio/instructions.md)<br/>- Send to GitHub Copilot/OpenAI/etc.<br/>- Get response with tool calls"] --> C
    C["3. Tool Call Resolution<br/>- Providers return native tool calls on the response<br/>- Text-only models fall back to ToolCallExtractor, which<br/>  reads tool_call JSON, bracket tool+operation form,<br/>  CALL syntax, DSML, or JSON code blocks, then resolves<br/>  the callable against the registry<br/>- Example: a bracket line naming file_operations and<br/>  write_file, followed by a JSON argument object"] --> D
    D["4. Tool Execution (ToolExecutor)<br/>- Invoke the read_file callable with path config.py<br/>- Tool performs operation on real filesystem<br/>- Return results"] --> E
    E["5. Response Processing<br/>- Build response with tool results<br/>- Stream back to AI for analysis/explanation<br/>- Or display results to user"] --> F
    F["6. Display (Markdown.pm + Theme.pm)<br/>- Convert markdown formatting to ANSI<br/>- Apply theme colors<br/>- Stream to terminal"] --> G
    G[User sees response]
    
    style A fill:#e1f5ff
    style B fill:#fff3e0
    style C fill:#f3e5f5
    style D fill:#e8f5e9
    style E fill:#fce4ec
    style F fill:#e1bee7
    style G fill:#c8e6c9
```

### Session Persistence

```mermaid
graph TD
    A[User Action] --> B[Add to Session.State.conversation]
    B --> C[Save ~/.clio/projects/<uuid>/sessions/UUID.json]
    C --> D[User resumes later]
    D --> E[Load ~/.clio/projects/<uuid>/sessions/UUID.json]
    E --> F[Conversation history restored]
    F --> G[Continue from where left off]
    
    style A fill:#e1f5ff
    style C fill:#fff3e0
    style E fill:#e8f5e9
    style G fill:#c8e6c9
```

---------------------------------------------------

## Entry Points

### `clio` Script (Main Executable)
```perl
#!/usr/bin/env perl
1. Load required modules
2. Parse command-line arguments (--new, --resume, --debug, etc.)
3. Initialize configuration
4. Create/load session
5. Instantiate Chat.pm UI
6. Start interactive loop
```

### `clio --new`
- Start fresh session
- Create new `sessions/UUID.json` in `~/.clio/projects/<uuid>/sessions/`
- Begin conversation

### `clio --resume`
- Find most recent session
- Load conversation history
- Resume from where left off

### `clio --input "text" --exit`
- Non-interactive mode
- Process input and exit immediately
- Used for scripting/automation

---------------------------------------------------

## Configuration

### Locations
- **API Keys:** `~/.clio/config.json` (or `~/.config/clio/config.json` on XDG systems)
- **Sessions:** `~/.clio/projects/<uuid>/sessions/` (per-project data directory)
- **Custom Instructions:** `./.clio/instructions.md` (project directory)
- **System Prompts:** `~/.clio/system-prompts/` (user home, or `~/.config/clio/` on XDG)

### Setup Process
```bash
clio --new           # First run
: /api login        # Authorize with GitHub Copilot
: /config show      # View config
: /api show         # Check the current provider and model
```

---------------------------------------------------

## Dependencies

### Required (Perl Core Only)
- `strict`, `warnings` (language features)
- `JSON::PP` (JSON parsing, core since 5.14)
- `HTTP::Tiny` (HTTP requests, core since 5.14)
- `MIME::Base64` (base64 encoding, core since 5.8)
- `Digest::SHA` (SHA hashing, core since 5.10)
- `File::Spec` (cross-platform paths, core)
- `File::Path` (directory operations, core)
- `File::Temp` (temporary files, core)
- `File::Find` (file tree traversal, core)
- `File::Basename` (path manipulation, core)
- `Time::HiRes` (high-resolution timers, core since 5.8)
- `POSIX` (POSIX functions, core)
- `Cwd` (working directory, core)
- Plus other core modules

### Optional (Non-Core, Graceful Degradation)
- `JSON::XS` / `Cpanel::JSON::XS` (faster JSON; `CLIO::Util::JSON` falls back to core JSON::PP when neither is installed)

### External Tools Required
- System `git` (for version control operations)
- System `perl` 5.32+ (for script execution)

### NOT Used
- ❌ CPAN modules (except the optional JSON accelerators above, which degrade to JSON::PP)
- ❌ External npm/pip packages  
- ❌ Build tools like Make or Gradle
- ❌ Term::ReadLine (not required, uses basic readline if missing)

---------------------------------------------------

## Testing

### Test Infrastructure
- `lib/CLIO/Test/MockAPI.pm` - Mock API for testing
- `tests/run_all_tests.pl` - Test runner
- `tests/unit/*.pl` - Unit tests
- `tests/integration/*.pl` - Integration tests
- `tests/e2e/*.pl` - End-to-end tests

### Running Tests
```bash
# Run all tests
./tests/run_all_tests.pl --all

# Run a specific unit test
perl -I./lib tests/unit/test_json_repair.pl

# Syntax check a module
perl -I./lib -c lib/CLIO/Core/Config.pm
```

---------------------------------------------------

## Performance Considerations

### Speed
- Direct tool invocation (no remote API for file ops)
- Streaming responses from AI (no wait for full response)
- Token counting for efficient context usage

### Memory
- Session data in `~/.clio/projects/<uuid>/sessions/` (JSON files)
- In-memory conversation history
- Token estimator helps avoid OOM

### Terminal Safety
- `TerminalOperations` uses fork+exec with `POSIX::setpgid(0,0)` in the child, creating a process group
- On timeout or ESC interrupt, `kill(-TERM, $pgid)` sends SIGTERM to the entire process group (kills ssh, sh -c wrappers, and grandchildren)
- SIGKILL follows after 2 seconds if processes survive SIGTERM
- `/reset` runs `kill_stale_children()` to clean up any orphaned processes from the current session
- ESC interrupt is detected via ALRM timer (1Hz) throughout all execution phases - API calls, tool execution, and streaming

### Scalability
- Not designed for 1000s of projects
- Designed for individual developer workflows
- Can handle large codebases (>1GB)

---------------------------------------------------

## Architectural Considerations

### Design Principles
1. **Modularity** - Each component has a single, well-defined responsibility
2. **Extensibility** - Tools and protocols can be added without modifying core
3. **Separation of Concerns** - UI, AI, tools, and storage are independent layers
4. **Graceful Degradation** - Optional features fail safely (e.g., the JSON accelerators fall back to JSON::PP)

### Extension Points
- **Tools**: Create the tool module in `lib/CLIO/Tools/`, add its spec to `standard_tool_specs` (or `conditional_tool_specs`) in `CLIO::Tools::Registry`
- **Protocols**: Add a workflow protocol in `lib/CLIO/Protocols/` — see `Puppeteer.pm`
- **UI Themes**: Add theme file in `themes/`, define color scheme
- **AI Providers**: Add the provider entry to `lib/CLIO/Providers.pm` (see [PROVIDERS.md](PROVIDERS.md))

---------------------------------------------------

## Module Organization

```text
lib/CLIO/
  Providers.pm             # AI provider registry (GitHub Copilot, OpenAI, Ollama, Z.AI, etc.)
  Update.pm                # Self-update system
  UI/                      # Terminal interface
      Chat.pm              # Main interactive loop
      Markdown.pm          # Markdown to ANSI
      ANSI.pm              # Color codes
      Theme.pm             # Color themes
      Display.pm           # Display utilities
      ToolOutputFormatter.pm # Tool output formatting
      CommandHandler.pm    # Slash command routing
      ProgressSpinner.pm   # Progress indicators
      StreamingController.pm # Streaming response display
      PaginationManager.pm # Page-based output
      DiffRenderer.pm      # Unified diff display
      Terminal.pm          # Terminal capability detection
      HostProtocol.pm      # GUI host app protocol
      SessionReplay.pm     # Session history visual replay
      Spinners.pm          # Spinner sets
      Commands/            # Slash command handlers
          Base.pm          # Base class with display delegation for all command modules
          AI.pm            # AI-powered commands (/explain, /review, /doc)
          API.pm           # API/provider commands (/api, /model)
          API/Auth.pm      # API authentication sub-commands
          API/Config.pm    # API configuration sub-commands
          API/Models.pm    # API model listing sub-commands
          Billing.pm       # Billing/usage commands (/billing, /usage)
          Bus.pm           # Inter-agent bus commands (/bus)
          Config.pm        # Configuration commands (/config, /theme)
          Context.pm       # Context window commands (/context)
          Device.pm        # Device management commands (/device)
          File.pm          # File commands (/file, /read, /edit)
          Git.pm           # Git commands (/git, /status, /diff)
          Log.pm           # Log commands (/log)
          Memory.pm        # Memory commands (/memory)
          Mux.pm           # Multiplexer commands (/mux)
          Profile.pm       # User profile commands (/profile)
          Project.pm       # Project setup commands (/design, /init)
          Prompt.pm        # Prompt commands (/prompt)
          Session.pm       # Session management commands (/session)
          Skills.pm        # Skill system commands (/skills)
          Spec.pm          # OpenSpec commands (/spec)
          Stats.pm         # Stats commands (/stats)
          SubAgent.pm      # Sub-agent commands (/subagent)
          System.pm        # System commands (/clear, /exit, /shell)
          Todo.pm          # Todo commands (/todo)
          Update.pm        # Update commands (/update)
      Multiplexer.pm       # Terminal multiplexer detection and abstraction
      Multiplexer/         # Multiplexer drivers
          Tmux.pm          # tmux driver
          Screen.pm        # GNU Screen driver
          Zellij.pm        # Zellij driver
  Core/                    # Core AI functionality
      APIManager.pm        # AI provider integration
      SimpleAIAgent.pm     # AI request/response
      PromptManager.pm     # System prompts
      PromptBuilder.pm     # Prompt construction
      InstructionsReader.pm # Custom instructions
      WorkflowOrchestrator.pm # Multi-step workflows
      ToolExecutor.pm      # Tool invocation
      ToolCallExtractor.pm # Extract tool calls
      ToolErrorGuidance.pm # Tool error assistance
      ConversationManager.pm # Conversation management
      Config.pm            # Configuration
      ModelRegistry.pm     # Model management
      ReadLine.pm          # Command history
      Editor.pm            # Core editing
      HashtagParser.pm     # Hashtag commands
      TabCompletion.pm     # Tab completion
      SkillManager.pm      # AI skills
      SkillRepository.pm   # Skill repository config
      RepositoryLoader.pm  # Load skills from Git repos
      GitHubAuth.pm        # OAuth
      GitHubCopilotModelsAPI.pm # Copilot models
      CopilotUserAPI.pm    # Copilot user API
      DeviceRegistry.pm    # Device management
      AgentLoop.pm         # Persistent agent loop
      PerformanceMonitor.pm # Performance tracking
      RateLimiter.pm       # API rate limiting
      PluginManager.pm     # Plugin system
      Defaults.pm          # Default configuration values
      APISettings.pm       # Canonical /api set settings table
      AnthropicAuth.pm     # Anthropic credential resolution
      Logger.pm            # Logging
      ContextBuilder.pm    # Context projection and LTM relevance
      MessageHistory.pm    # Message rendering
      Diagnostics.pm       # Diagnostics and health checks
      Interrupt.pm         # Interrupt handling
      MessageFingerprinter.pm # Message fingerprinting for dedup
      ModelCapabilitiesManager.pm # Model capability discovery (API first)
      ModelDataLoader.pm   # Family heuristics loader
      RouteManager.pm      # Route management and strategy
      TaskClassifier.pm    # Task classification
      WorkflowCompletion.pm # Workflow completion
      API/                 # API sub-modules
          MessageValidator.pm # Message format validation and proactive trimming
          ResponseHandler.pm  # AI provider response parsing
          ErrorHandler.pm    # API error handling
          PayloadSanitizer.pm # Payload sanitization
          RetryPolicy.pm     # Retry budgets, backoff, and message formatting
      ErrorContext.pm      # Error taxonomy and structured context
  Tools/                   # Tool implementations
      Tool.pm              # Base class
      Registry.pm          # Tool registry
      FileOperations.pm    # File I/O (16 canonical operations)
      VersionControl.pm    # Git (11 operations)
      TerminalOperations.pm # Shell execution
      MemoryOperations.pm  # Memory operations
      TodoList.pm          # Todo tracking
      CodeIntelligence.pm  # Code analysis
      Interact.pm          # User checkpoints
      SubAgentOperations.pm # Multi-agent management
      RemoteExecution.pm   # Remote SSH execution
      ApplyPatch.pm        # Patch application
      SkillOperations.pm   # Skill catalog and loading
      BusOperations.pm     # Inter-agent bus (bus_send, bus_inbox, ...)
      PluginBridge.pm      # Plugin tool bridge
      MCPBridge.pm         # MCP tool bridge
      WebOperations.pm     # Web operations
  Session/                 # Session management
      Manager.pm           # Session CRUD
      State.pm             # Conversation state
      TodoStore.pm         # Todo persistence
      ToolResultStore.pm   # Large result storage
      FileVault.pm         # Targeted file backup for undo
      Export.pm            # Session export
      Lock.pm              # Session locking
      Maintenance.pm       # Session retention and pruning
  Memory/                  # Memory systems
      ShortTerm.pm         # Session context
      LongTerm.pm          # Persistent storage
      YaRN.pm              # Context windowing
      TokenEstimator.pm    # Token counting
  Code/                    # Code analysis
      Scanner.pm           # Non-code stripping, offset preserving
      Extractor.pm         # Typed symbol extraction
  Coordination/            # Multi-agent coordination
      Broker.pm            # Coordination server
      Client.pm            # Broker connection API
      SubAgent.pm          # Process spawning
  Protocols/               # Protocol handlers
      Puppeteer.pm         # Puppeteer multi-agent workflow protocol
  Providers/               # Native API provider modules
      Base.pm              # Provider base class
      Anthropic.pm         # Anthropic Messages API
      Google.pm            # Google Gemini native API
      NVIDIA.pm            # NVIDIA NIM native API
  MCP/                     # Model Context Protocol
      Manager.pm           # MCP server management
      Client.pm            # MCP JSON-RPC client
      Auth/OAuth.pm        # MCP OAuth support
      Transport/Stdio.pm   # Stdio transport
      Transport/HTTP.pm    # HTTP/SSE transport
  Security/                # Security & auth
      Auth.pm              # OAuth
      Authz.pm             # Authorization
      AuthorizationRelay.pm # Authorization relay
      CommandAnalyzer.pm   # Command risk classification
      Consent.pm           # Shared approval prompt wording
      GrantStore.pm        # Persistent approval grants
      PathAuthorizer.pm    # File access control
      SandboxPath.pm       # Sandbox path resolution
      SecretRedactor.pm    # PII/secret redaction
      InvisibleCharFilter.pm # Invisible Unicode character defense
  Bus/                     # Inter-agent bus
      Wire.pm  Store.pm  Config.pm  Peer.pm
      Adapter.pm  Profile.pm  Service.pm  Launch.pm  Format.pm
  Sandbox/                 # OS sandbox launch
      OS.pm                # bwrap / sandbox-exec plan and re-exec
  Logging/                 # Logging system
      ToolLogger.pm        # Tool operation logging
      ProcessStats.pm      # Process statistics
  Compat/                  # Compatibility layers
      HTTP.pm              # HTTP compatibility
      Terminal.pm          # Terminal compatibility
  Util/                    # Utilities
      PathResolver.pm      # Path resolution
      TextSanitizer.pm     # Text sanitization
      JSONRepair.pm        # JSON repair
      JSON.pm              # JSON module selection
      ConfigPath.pm        # Config path resolution
      DisplayWidth.pm      # Terminal display width
      InputHelpers.pm      # Input helpers
      AnthropicXMLParser.pm # XML-format tool call parser
      YAML.pm              # Lightweight YAML parser (OpenSpec support)
      GitIgnore.pm         # Auto-manage .clio/ entries in .gitignore
      AtomicWrite.pm       # Atomic file writes
      RateLimit.pm         # Rate limiting
      ShellSyntax.pm       # Shell syntax parsing
      Temp.pm              # Temporary path helpers
      CABundle.pm          # CA bundle management
      Curl.pm              # Curl wrapper
      Proxy.pm             # Proxy configuration
      ImageAttachment.pm   # Image file handling
      ImageDisplay.pm      # Inline image display
      UUID.pm              # UUID generation
  Spec/                    # OpenSpec integration
      Manager.pm           # Spec lifecycle management
  Test/                    # Testing utilities
      MockAPI.pm           # Mock API for tests
  Profile/                 # User personality profile
      Analyzer.pm          # Session history analysis
      Manager.pm           # Profile storage and injection
```

---------------------------------------------------

## For Developers

### Getting Started
1. **Read:** `docs/CUSTOM_INSTRUCTIONS.md` - How projects customize CLIO
2. **Read:** `docs/DEVELOPER_GUIDE.md` - Development guide and conventions
3. **Explore:** Individual module POD docs

### Understanding Code
- Start with `clio` script entry point
- Follow to `Chat.pm` for UI loop
- Check `WorkflowOrchestrator.pm` for main agent loop and tool orchestration
- See `SimpleAIAgent.pm` for the lightweight internal agent used in session naming and internal tasks
- See `ToolExecutor.pm` for tool invocation

### Adding Features
1. Implement in appropriate module
2. Add tests in `tests/`
3. Run `perl -I./lib -c` on all changed modules
4. Test with `./clio --debug --input "test" --exit`
5. Update relevant docs

### Common Tasks
- **Fix bug:** Find module → Read code → Fix → Test → Commit
- **Add tool:** Create `lib/CLIO/Tools/MyTool.pm` → add its spec in `CLIO::Tools::Registry`
- **Add protocol:** Not a registration point - `lib/CLIO/Protocols/` holds helper classes called directly (see `Puppeteer.pm`)
- **Update UI:** Modify `lib/CLIO/UI/Chat.pm` or `Theme.pm`

---------------------------------------------------

## Summary

CLIO follows a **layered architecture** with clear separation of concerns:
```mermaid
graph TB
    A["User Interface Layer<br/>(UI/)"]
    B["AI & Workflow Layer<br/>(Core/)"]
    C["Tool Execution Layer<br/>(Tools/)"]
    D["Storage & Persistence<br/>(Session/, Memory/)"]
    
    A --> B --> C --> D
    
    style A fill:#e1f5ff
    style B fill:#fff3e0
    style C fill:#e8f5e9
    style D fill:#fce4ec
```
**Key Architectural Features:**
- **Plugin-based tool system** - Tools register dynamically
- **Protocol-driven AI interaction** - Structured AI communication
- **Persistent session state** - Conversation history survives restarts
- **Zero external dependencies** - Runs with Perl core modules only
- **Modular design** - Each component can evolve independently

The architecture prioritizes **clarity, maintainability, and extensibility** - making it straightforward for developers to understand the codebase and add new capabilities.
