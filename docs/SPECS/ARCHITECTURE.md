<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# CLIO Architecture Specification

**System design and technical architecture for CLIO**

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## Overview

CLIO (Command Line Intelligence Orchestrator) is built on a modular Perl architecture that prioritizes extensibility, transparency, and user experience. This document describes the system components, data flows, and design decisions.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## Design Principles

### 1. No External Dependencies

CLIO uses **only core Perl modules** (standard library). No CPAN dependencies required.

**Rationale:** Simplifies installation, reduces maintenance burden, ensures portability.

**Core modules used:**
- `JSON::PP` - JSON parsing (core since 5.14)
- `HTTP::Tiny` - HTTP client (core since 5.14)
- `MIME::Base64` - Encoding (core)
- `File::Spec`, `File::Path` - File operations (core)
- `Time::HiRes` - Timing (core)

### 2. Tool-Powered Architecture

AI doesn't hallucinate system state - it uses **real tools** to interact with the environment.

**Benefits:**
- Accurate file contents (read_file tool)
- Actual command output (terminal_operations tool)
- Real git status (version_control tool)
- Verifiable operations (action descriptions)

### 3. Action Transparency

Every tool operation shows **exactly what it's doing** via action descriptions.

**Example:**
```bash
SYSTEM: [file_operations] - Reading ./src/main.c (247 lines)
SYSTEM: [version_control] - Executing git status in ./
SYSTEM: [terminal_operations] - Executing: perl -c lib/Module.pm
```

**Rationale:** Users should always know what CLIO is reading, writing, or executing.

### 4. Session Persistence

Conversations are **automatically saved** with full history and can be resumed exactly.

**Storage:** JSON files in `~/.clio/projects/<uuid>/sessions/`  
**Format:** Complete conversation history + metadata  
**Resumption:** Full state restoration including tool results

### 5. Terminal-First UX

Professional terminal UI with markdown rendering, syntax highlighting, and color coding.

**Components:**
- ANSI escape codes for formatting
- Streaming markdown renderer
- Theme system for color schemes
- Real-time action descriptions

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## System Architecture

### High-Level Component Diagram

```mermaid
graph TD
    UI[User Interface<br/>Chat, Markdown, ANSI] --> Agent[Core AI Agent<br/>SimpleAIAgent, APIManager]
    
    Agent --> Registry[Tool Registry<br/>Tool Executor]
    Agent --> Session[Session Manager<br/>State Persistence]
    
    Registry --> Tools[Tools Layer]
    
    Tools --> FileOps[FileOperations]
    Tools --> Git[VersionControl]
    Tools --> Terminal[TerminalOperations]
    Tools --> Memory[MemoryOperations]
    Tools --> Todo[TodoList]
    Tools --> Web[WebOperations]
    Tools --> CodeIntel[CodeIntelligence]
    Tools --> Interact[Interact]
    Tools --> SubAgent[SubAgentOperations]
    Tools --> Remote[RemoteExecution]
    Tools --> Patch[ApplyPatch]
    Tools --> MCP[MCPBridge]
    
    style UI fill:#e1f5ff
    style Agent fill:#fff4e1
    style Registry fill:#e8f5e9
    style Session fill:#e8f5e9
    style Tools fill:#f3e5f5
```

### Core Components

#### 1. SimpleAIAgent (`lib/CLIO/Core/SimpleAIAgent.pm`)

**Responsibilities:**
- Manage conversation flow
- Orchestrate tool execution
- Handle streaming responses
- Coordinate with API manager

**Key Methods:**
- `new()` - Initialize agent
- `chat()` - Process user message
- `execute_tools()` - Execute selected tools
- `process_response()` - Handle AI response

**Data Flow:**
```mermaid
flowchart TD
    A[User Message] --> B[SimpleAIAgent]
    B --> C[APIManager]
    C --> D[AI Provider]
    B --> E[Tool Selection]
    E --> F[Tool Execution]
    F --> G[Result Collection]
    G --> H[AI Response Generation]
    H --> I[Markdown Rendering]
    I --> J[User Output]
    
    style A fill:#e1f5ff
    style D fill:#fff4e1
    style J fill:#e8f5e9
```

#### 2. APIManager (`lib/CLIO/Core/APIManager.pm`)

**Responsibilities:**
- Abstract AI provider APIs
- Handle authentication
- Manage streaming responses
- Error handling and retries

**Supported Providers:**
- GitHub Copilot (default)
- OpenAI
- Google Gemini
- DeepSeek
- OpenRouter
- Ollama Cloud
- MiniMax
- Z.AI
- llama.cpp (local inference)
- LM Studio (local inference)
- Additional providers configurable

**Provider Configuration:**
Configure via `/api set provider <name>` or environment variables. Run `/api providers` to see available providers. Model selection is provider-specific - use `/api set model <model>` to choose.

**Note:** Specific models vary by provider and change over time. Configure the model that fits your needs after selecting a provider.

**Provider Detection:**
```perl
# Auto-detect based on environment variables
if ($ENV{GITHUB_COPILOT_TOKEN}) {
    # Use GitHub Copilot provider (default)
} elsif ($ENV{OPENAI_API_KEY}) {
    # Use OpenAI provider
} elsif ($ENV{DEEPSEEK_API_KEY}) {
    # Use DeepSeek provider
}
```

**Request Format:**
```json
{
  "model": "<configured-model>",
  "messages": [...],
  "tools": [...],
  "stream": true
}
```

#### 3. Tool Registry (`lib/CLIO/Tools/Registry.pm`)

**Responsibilities:**
- Register all available tools
- Route operations to appropriate tools
- Provide tool definitions for AI
- Manage tool execution

**Tool Registration:**
```perl
$registry->register_tool(CLIO::Tools::FileOperations->new());
$registry->register_tool(CLIO::Tools::VersionControl->new());
$registry->register_tool(CLIO::Tools::TerminalOperations->new());
# ... etc
```

**Tool Definition Format:**

Each operation is published as its own callable, so the model never has to
nest an `operation` field inside another tool's arguments. For example:

```json
{
  "type": "function",
  "function": {
    "name": "read_file",
    "description": "Read file content with optional line range",
    "parameters": {
      "type": "object",
      "properties": {
        "path": {...},
        "start_line": {...},
        "end_line": {...}
      },
      "required": ["path"]
    }
  }
}
```

The grouping module name (`file_operations`) is not callable in that case -
the registry derives the per-operation definitions from the tool's dispatch
table and contract. A module that has a single operation keeps its own name
(`terminal_operations`, `interact`, `apply_patch`).

#### 4. Session Manager (`lib/CLIO/Session/Manager.pm`)

**Responsibilities:**
- Create new sessions
- Load existing sessions
- Persist conversation history
- Manage session state

**Session Structure:**
```json
{
  "created_at": 1795983757,
  "selected_model": "<provider>/<model>",
  "working_directory": "/path/to/project",
  "history": [
    {
      "role": "user",
      "content": "Hello"
    },
    {
      "role": "assistant",
      "content": "Hi! How can I help?"
    }
  ],
  "stm": [],
  "yarn": {},
  "billing": {},
  "context_stats": []
}
```

The session id is the file name (`<session-uuid>.json`), not a field inside
the file.

**Session Lifecycle:**
```text
Create → Add Messages → Execute Tools → Save → [Resume] → Continue
```

#### 5. UI Components

**Chat** (`lib/CLIO/UI/Chat.pm`)
- Chat interface
- Input handling
- Output formatting

**Markdown Renderer** (`lib/CLIO/UI/Markdown.pm`)
- Parse markdown
- Render with ANSI codes
- Syntax highlighting
- Streaming support

**ANSI Handler** (`lib/CLIO/UI/ANSI.pm`)
- ANSI escape codes
- @-code system (PhotonBBS style)
- Color definitions

**Theme System** (`lib/CLIO/UI/Theme.pm`)
- Color schemes
- Output templates
- Style management

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## Data Flow Diagrams

### User Request Flow

```mermaid
flowchart TD
    A[User Input] --> B[Chat - Read Input]
    B --> C[SimpleAIAgent - Process Message]
    C --> D[APIManager - Send to AI Provider]
    D --> E[AI Provider - Select Tools]
    E --> F[Tool Registry - Route to Tools]
    F --> G[Tool Execution - Perform Operations]
    G --> H[Action Descriptions - Display Progress]
    H --> I[Collect Results - Return to AI]
    I --> J[AI Provider - Generate Response]
    J --> K[Markdown Renderer - Format Output]
    K --> L[User Output]
```

### Tool Execution Flow

```mermaid
flowchart TD
    A[AI Request: tool call] --> B[Tool Registry - Identify Tool]
    B --> C[Tool - Validate Parameters]
    C --> D[Tool - Set Action Description]
    D --> E[Display Action:<br/>SYSTEM: tool - description]
    E --> F[Tool - Execute Operation]
    F --> G[Tool - Return Result]
    G --> H[Store Result - For AI Context]
    H --> I[Back to AI Agent]
```

### Session Persistence Flow

```mermaid
flowchart TD
    A[User Interaction] --> B[Conversation Messages]
    B --> C[Tool Executions]
    C --> D[AI Responses]
    D --> E[Session Manager - Collect State]
    E --> F[Serialize to JSON]
    F --> G[Write to ~/.clio/projects/<uuid>/sessions/UUID.json]
    G --> H[Later: Resume Session]
    H --> I[Load from JSON]
    I --> J[Restore Conversation History]
    J --> K[Restore Tool Results]
    K --> L[Continue from Last Message]
```

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## Tool Architecture

### Base Tool Class (`lib/CLIO/Tools/Tool.pm`)

**Methods provided to all tools:**
- `operation_success($result)` - Return success
- `operation_error($message)` - Return error
- `set_action_description($desc)` - Set action description
- `get_action_description()` - Retrieve action description

**Tool Interface:**
```perl
package CLIO::Tools::MyTool;
use parent 'CLIO::Tools::Tool';

sub new {
    return $class->SUPER->new(
        name => 'tool_name',
        description => 'What it does',
        supported_operations => [qw(op1 op2)],
    );
}

sub route_operation {
    my ($self, $operation, $params, $context) = @_;
    
    $self->set_action_description("doing something");
    
    # Execute operation
    my $result = ...;
    
    return $self->operation_success($result);
}
```

### Available Tools

**FileOperations** (`lib/CLIO/Tools/FileOperations.pm`)
- read_file, read_tool_result, write_file, replace_string, multi_replace_string
- insert_at_line, delete_file, rename_file, create_directory
- list_dir, file_exists, get_file_info, get_errors
- file_search, grep_search, semantic_search
- Note: create_file and append_file are aliases, not separate operations

**VersionControl** (`lib/CLIO/Tools/VersionControl.pm`)
- status, log, diff, branch, commit, push, pull, blame, stash, tag, worktree

**TerminalOperations** (`lib/CLIO/Tools/TerminalOperations.pm`)
- exec (with ESC interrupt and process group isolation)
- validate

**MemoryOperations** (`lib/CLIO/Tools/MemoryOperations.pm`)
- store, retrieve, search, list, delete
- recall_sessions, add_discovery, add_solution, add_pattern, add_corroboration
- update_ltm, prune_ltm, ltm_stats

**TodoList** (`lib/CLIO/Tools/TodoList.pm`)
- read, write, update, add

**WebOperations** (`lib/CLIO/Tools/WebOperations.pm`)
- fetch_url, search_web

**CodeIntelligence** (`lib/CLIO/Tools/CodeIntelligence.pm`)
- list_usages, outline, search_history

**Interact** (`lib/CLIO/Tools/Interact.pm`)
- request_input (collaboration checkpoints)

**SubAgentOperations** (`lib/CLIO/Tools/SubAgentOperations.pm`)
- spawn, list, status, wait, kill, killall
- inbox, acknowledge, history, send, broadcast, report

**RemoteExecution** (`lib/CLIO/Tools/RemoteExecution.pm`)
- execute_remote, execute_parallel, prepare_remote
- cleanup_remote, check_remote, transfer_files, retrieve_files

**ApplyPatch** (`lib/CLIO/Tools/ApplyPatch.pm`)
- apply_patch (diff-based file editing)

**SkillOperations** (`lib/CLIO/Tools/SkillOperations.pm`)
- list, load, create (registered when `auto_discover_skills` is on)

**BusOperations** (`lib/CLIO/Tools/BusOperations.pm`)
- send, inbox, acknowledge, history, status, peers (registered when `bus_connect` is on)

**MCPBridge** (`lib/CLIO/Tools/MCPBridge.pm`)
- Bridge to MCP tool servers

**PluginBridge** (`lib/CLIO/Tools/PluginBridge.pm`)
- Plugin system integration

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## Security Considerations

### Path Sanitization

File operations sanitize paths to prevent directory traversal:

```perl
use File::Spec;
my $safe_path = File::Spec->canonpath($path);
```

### Command Injection Prevention

`TerminalOperations` classifies every command with
`CLIO::Security::CommandAnalyzer` (risk categories: network, credential
access, system destructive) and asks for approval on high-risk commands.
Commands run in their own process group with an idle timeout.

### API Token Security

Tokens live in the config directory, not in code or session files:

- `~/.clio/config.json` - `api_keys` (one per provider)
- `~/.clio/github_tokens.json` - GitHub Copilot OAuth tokens (chmod 0600)
- `CLIO_API_KEY` - environment fallback for CI and remote execution

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## Configuration System

### Environment Variables

```bash
CLIO_API_KEY          # Credential fallback when the provider has no key configured
CLIO_CONFIG_DIR       # Config directory (default ~/.clio)
CLIO_HOME             # Alternative base/config directory
CLIO_LOG_LEVEL        # Log level (set by --debug)
CLIO_SESSION_DIR      # Session directory (used by skill_operations)
ANTHROPIC_API_KEY     # Anthropic credential (Anthropic provider only)
```

### Configuration File

`~/.clio/config.json` (JSON; written by `/api set` and `/config set`):

```json
{
  "provider": "github_copilot",
  "model": "github_copilot/gpt-4.1",
  "api_keys": { "openai": "sk-..." },
  "working_directory": "/path/to/project",
  "style": "dark",
  "theme": "default"
}
```

**Precedence:** Environment variables > Config file > Defaults

**Note:** Use `/api providers` to see available providers and `/api help` for configuration guidance. Model availability depends on the selected provider.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## Extension Points

### Adding Tools

1. Create `lib/CLIO/Tools/NewTool.pm` extending `Tool.pm`
2. Declare the operations in `dispatch_table()`, `operation_contract()` and `operation_summaries()`
3. Add the tool's spec to `CLIO::Tools::Registry` (`standard_tool_specs` or `conditional_tool_specs`)

### Adding AI Providers

1. Add the entry to `%PROVIDERS` in `lib/CLIO/Providers.pm`
2. Set `third_party_gateway`, `reasoning_schema`, and `max_context_tokens`
3. Add the provider row to `docs/PROVIDERS.md`

### Adding UI Themes

1. Define color scheme in `themes/` (`.theme`)
2. Add a color style in `styles/` (`.style`)
3. Switch via `/theme` or `/style`

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## Performance Considerations

### Streaming Responses

AI responses stream in real-time for better UX:
```perl
# Process chunks as they arrive
while (my $chunk = read_stream()) {
    render_partial_markdown($chunk);
}
```

### Markdown Rendering Optimization

**Periodic buffer flush:**
```perl
# Flush buffer every 100ms or 1KB
# Prevents accumulation while maintaining smooth rendering
```

### Session File Size

**Mitigation strategies:**
- JSON files (human-readable but compact)
- Optional compression for large sessions
- Periodic cleanup of old sessions

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

## Appendix: Module Dependency Graph

```mermaid
flowchart TD
    clio[clio entry point]
    clio --> Agent[CLIO::Core::SimpleAIAgent]
    clio --> Chat[CLIO::UI::Chat]
    clio --> ANSI[CLIO::UI::ANSI]
    clio --> Theme[CLIO::UI::Theme]
    clio --> Session[CLIO::Session::Manager]
    clio --> Logger[CLIO::Core::Logger]
    
    Agent --> API[CLIO::Core::APIManager]
    Agent --> WO[CLIO::Core::WorkflowOrchestrator]
    Agent --> Markdown[CLIO::UI::Markdown]
    
    WO --> Registry[CLIO::Tools::Registry]
    WO --> TE[CLIO::Core::ToolExecutor]
    
    API --> HTTP[HTTP::Tiny core]
    
    Registry --> FileOps[CLIO::Tools::FileOperations]
    Registry --> VC[CLIO::Tools::VersionControl]
    Registry --> Term[CLIO::Tools::TerminalOperations]
    Registry --> Mem[CLIO::Tools::MemoryOperations]
    Registry --> Todo[CLIO::Tools::TodoList]
    Registry --> Web[CLIO::Tools::WebOperations]
    Registry --> CodeIntel[CLIO::Tools::CodeIntelligence]
    Registry --> Interact[CLIO::Tools::Interact]
    Registry --> SubAgent[CLIO::Tools::SubAgentOperations]
    Registry --> Remote[CLIO::Tools::RemoteExecution]
    Registry --> Patch[CLIO::Tools::ApplyPatch]
    Registry --> MCPBridge[CLIO::Tools::MCPBridge]
    
    style clio fill:#e1f5ff
    style Agent fill:#fff4e1
    style Registry fill:#e8f5e9
    style Chat fill:#ffebee
```

**Module count:** 113 `.pm` files across 17 module families

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

**For more information:**
- [DEVELOPER_GUIDE.md](../DEVELOPER_GUIDE.md) - How to extend CLIO
- [TOOLS.md](TOOLS.md) - Complete tool reference
