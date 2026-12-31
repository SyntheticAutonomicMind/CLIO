<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# CLIO Developer Guide

**Complete guide to extending and contributing to CLIO**

---------------------------------------------------

## Table of Contents

1. [Introduction](#introduction)
2. [Architecture Overview](#architecture-overview)
3. [Code Organization](#code-organization)
4. [Development Setup](#development-setup)
5. [Adding New Tools](#adding-new-tools)
6. [Adding New AI Providers](#adding-new-ai-providers)
7. [Testing](#testing)
8. [Code Standards](#code-standards)
9. [Contribution Workflow](#contribution-workflow)
10. [Resources](#resources)
11. [Next Steps](#next-steps)

---------------------------------------------------

## Introduction

### Welcome!

CLIO is built with extensibility in mind. Whether you want to add new tools, integrate additional AI providers, or enhance existing features, this guide will help you contribute effectively.

### Prerequisites

Before contributing, you should be familiar with:

- **Perl**: Object-oriented Perl, modules, references
- **Terminal UI**: ANSI escape codes, terminal interaction
- **AI APIs**: REST APIs, JSON, streaming responses
- **Git**: Branching, commits, pull requests

### Development Philosophy

CLIO follows these principles:

1. **No CPAN Dependencies**: Use core Perl modules only
2. **Tool-Powered**: AI interacts through well-defined tools
3. **Action Transparency**: Every operation shows what it's doing
4. **Session Persistence**: State survives across restarts
5. **Professional UX**: Terminal UI should be polished and usable

---------------------------------------------------

## Architecture Overview

### High-Level Design

```mermaid
graph TD
    UI["User Interface<br/>Chat, Markdown, ANSI"]
    Agent["Core AI Agent<br/>WorkflowOrchestrator, APIManager"]
    Registry["Tool Registry<br/>Tool Executor"]
    Session["Session Manager<br/>Persistence"]
    Tools["Tools Layer<br/>FileOps | VersionControl | Terminal | Memory | etc."]
    
    UI --> Agent
    Agent --> Registry
    Agent --> Session
    Registry --> Tools
    
    style UI fill:#e1f5ff
    style Agent fill:#fff3e0
    style Registry fill:#e8f5e9
    style Session fill:#fce4ec
    style Tools fill:#f3e5f5
```

### Core Components

**1. WorkflowOrchestrator** (`lib/CLIO/Core/WorkflowOrchestrator.pm`)
- Main agent loop for interactive and non-interactive operation
- Orchestrates the full turn cycle: message building, API calls, tool execution
- Handles proactive context trimming before each API call
- Manages streaming responses and keypress interrupt detection

**2. APIManager** (`lib/CLIO/Core/APIManager.pm`)
- Abstracts AI provider APIs
- Handles authentication
- Manages streaming responses
- Error handling and retries

**3. Tool Registry** (`lib/CLIO/Tools/Registry.pm`)
- Registers all available tools
- Routes operations to appropriate tools
- Manages tool definitions for AI

**4. Session Manager** (`lib/CLIO/Session/*.pm`)
- Persists conversation history
- Manages session state
- Handles session resumption

**5. UI Components** (`lib/CLIO/UI/*.pm`)
- Chat: Chat interface and main interactive loop
- Markdown: Markdown rendering
- ANSI: ANSI escape code management
- Theme: Color schemes and templates
- Display: Display utilities
- ToolOutputFormatter: Tool output formatting

### Data Flow

**User Input Flow:**
```text
User Input → Chat → WorkflowOrchestrator → APIManager → AI Provider
                                     ↓
                              Tool Selection
                                     ↓
                             Tool Execution
                                     ↓
                            Result Collection
                                     ↓
                          AI Response Generation
                                     ↓
                            Markdown Rendering
                                     ↓
                              User Output
```

**Tool Execution Flow:**
```text
AI Request → Tool Registry → Route to Tool → Execute Operation
                                                    ↓
                                              Return Result
                                                    ↓
                                           Action Description
                                                    ↓
                                            Back to AI Agent
```

---------------------------------------------------

## Code Organization

### Directory Structure

```text
clio/
  clio                      # Main executable
  install.sh                # Installation script
  check-deps                # Dependency checker
  lib/CLIO/                 # Core library
      Core/                 # Core components
          APIManager.pm     # AI provider integration, token management
          WorkflowOrchestrator.pm  # Main agent loop and tool orchestration
          SimpleAIAgent.pm  # Lightweight AI agent for internal tasks
          ToolExecutor.pm   # Tool invocation and secret redaction
          Config.pm         # Configuration management
          Logger.pm         # Logging utilities
          PromptManager.pm  # System prompt management
          PromptBuilder.pm  # Prompt construction utilities
          InstructionsReader.pm  # Custom instructions reader
          ConversationManager.pm  # Conversation history management
          ModelRegistry.pm  # AI model metadata and management
          ToolCallExtractor.pm  # Extract tool calls from AI responses
          ToolErrorGuidance.pm  # Contextual error recovery hints
          ErrorContext.pm   # Error taxonomy and structured context
          AgentLoop.pm      # Persistent agent execution loop
          DeviceRegistry.pm # Named devices for remote execution
          SkillManager.pm   # AI skill management
          SkillRepository.pm # Skill repository configuration
          RepositoryLoader.pm # Load skills from Git repos
          PerformanceMonitor.pm  # Performance tracking
          RateLimiter.pm    # API rate limiting
          PluginManager.pm  # Plugin system
          Defaults.pm       # Default configuration values
          ContextBuilder.pm # Context projection and LTM relevance
          MessageHistory.pm # Message rendering
          Diagnostics.pm    # Diagnostics and health checks
          Interrupt.pm      # Interrupt handling
          MessageFingerprinter.pm # Message fingerprinting for dedup
          ModelCapabilitiesManager.pm # Model capability discovery (API first)
          ModelDataLoader.pm # Family heuristics loader
          RouteManager.pm   # Route management and strategy
          TaskClassifier.pm # Task classification
          WorkflowCompletion.pm # Workflow completion
          API/              # API sub-modules
              MessageValidator.pm  # Message validation and proactive trimming
              ResponseHandler.pm   # AI provider response parsing
              ErrorHandler.pm      # API error handling
              PayloadSanitizer.pm  # Payload sanitization
          ReadLine.pm  Editor.pm
          HashtagParser.pm  TabCompletion.pm
          GitHubAuth.pm  GitHubCopilotModelsAPI.pm  CopilotUserAPI.pm
      Tools/                # Tool implementations
          Tool.pm           # Base tool class
          Registry.pm       # Tool registry
          FileOperations.pm # File tools (16 operations)
          VersionControl.pm # Git tools (11 operations)
          TerminalOperations.pm
          MemoryOperations.pm
          TodoList.pm
          WebOperations.pm
          CodeIntelligence.pm   # Code analysis
          Interact.pm  # User interaction
          SubAgentOperations.pm # Multi-agent
          RemoteExecution.pm    # Remote SSH execution
          ApplyPatch.pm         # Patch application
          SkillOperations.pm    # Skill catalog and loading
          BusOperations.pm      # Inter-agent bus
          MCPBridge.pm          # MCP tool bridge
          PluginBridge.pm       # Plugin tool bridge
      UI/                   # User interface
          Chat.pm           # Chat interface
          Markdown.pm       # Markdown renderer
          ANSI.pm           # ANSI codes
          Theme.pm          # Theming system
          Display.pm        # Display utilities
          ToolOutputFormatter.pm  # Tool output formatting
          CommandHandler.pm # Slash command routing
          ProgressSpinner.pm  # Animated busy indicator
          Multiplexer.pm    # Multiplexer detection and pane management
          StreamingController.pm # Streaming response display and pagination
          PaginationManager.pm # Page-based output display
          DiffRenderer.pm   # Unified diff display with syntax coloring
          Terminal.pm       # Terminal capability detection
          HostProtocol.pm   # Structured protocol for GUI host apps
          Multiplexer/      # Multiplexer drivers
              Tmux.pm  Screen.pm  Zellij.pm
          Commands/         # Slash command handlers
              Base.pm       # Base class with display delegation for all command modules
              AI.pm  API.pm  Billing.pm  Config.pm  Context.pm
              Device.pm  File.pm  Git.pm  Log.pm  Memory.pm
              Mux.pm  Profile.pm  Project.pm  Prompt.pm
              Session.pm  Skills.pm  Spec.pm  Stats.pm
              SubAgent.pm  System.pm  Todo.pm  Update.pm
              API/          # API sub-command handlers
                  Auth.pm  Config.pm  Models.pm
      Session/              # Session management
          Manager.pm        # Session manager
          State.pm          # Session state
          TodoStore.pm      # Todo persistence
          ToolResultStore.pm # Large result storage
          FileVault.pm      # Targeted file backup for undo
          Export.pm         # Session export to HTML
          Lock.pm           # Session locking
          Maintenance.pm    # Session retention and pruning
      Coordination/         # Multi-agent coordination
          Broker.pm         # Coordination server (auto-exits after 5 min idle)
          Client.pm         # Broker connection API
          SubAgent.pm       # Process spawning
      Security/             # Auth/authz
          Auth.pm           # Authentication
          Authz.pm          # Authorization
          AuthorizationRelay.pm  # Authorization relay
          CommandAnalyzer.pm    # Command risk classification
          PathAuthorizer.pm # File access control
          SecretRedactor.pm # PII/secret redaction
          InvisibleCharFilter.pm  # Invisible Unicode character defense
          Consent.pm        # Interactive consent prompts
          GrantStore.pm     # Persistent approval grants
          SandboxPath.pm    # Sandbox path resolution
      Memory/               # Context/memory
          ShortTerm.pm      # Conversation context
          LongTerm.pm       # Persistent memory
          YaRN.pm           # Context windowing
          TokenEstimator.pm # Token counting
      Profile/              # User personality profile
          Analyzer.pm       # Session history analysis
          Manager.pm        # Profile storage and injection
      Providers/            # Native API providers
          Base.pm           # Provider base class
          Anthropic.pm      # Anthropic native API
          Google.pm         # Google Gemini native API
          NVIDIA.pm         # NVIDIA NIM native API
      MCP/                  # Model Context Protocol
          Manager.pm        # MCP server management
          Client.pm         # MCP client
          Auth/OAuth.pm     # MCP OAuth 2.0 support
          Transport/Stdio.pm  Transport/HTTP.pm
      Code/                 # Code intelligence
          Scanner.pm        # Non-code stripping
          Extractor.pm      # Typed symbol extraction
      Logging/              # Logging system
          ToolLogger.pm     # Tool operation logging
          ProcessStats.pm   # Process statistics
      Util/                 # Utilities
          PathResolver.pm   # Path resolution and tilde expansion
          TextSanitizer.pm  # Text sanitization
          JSONRepair.pm     # JSON repair for malformed AI output
          JSON.pm           # JSON module selection (XS > PP fallback)
          GitIgnore.pm      # Auto-manage .clio/ in .gitignore
          InputHelpers.pm   # Terminal input utilities
          AnthropicXMLParser.pm  # XML-format tool call parser
          YAML.pm           # Lightweight YAML parser
          ConfigPath.pm     # Config path resolution
          AtomicWrite.pm    # Atomic file writes
          DisplayWidth.pm   # Terminal display width
          RateLimit.pm      # Rate limit helpers
          ShellSyntax.pm    # Shell syntax parsing
          Curl.pm           # curl transport wrapper
          Proxy.pm          # Proxy environment handling
          UUID.pm           # UUID generation
          ImageAttachment.pm  ImageDisplay.pm
          CABundle.pm       # CA bundle resolution
          Temp.pm           # Temporary path helpers
      Spec/                 # OpenSpec integration
          Manager.pm        # Spec lifecycle management
      Test/                 # Testing utilities
          MockAPI.pm        # Mock API for tests
      Compat/               # Compatibility layers
          HTTP.pm  Terminal.pm
  docs/                     # User documentation
  styles/                   # Color style files (26 styles, not themes)
  tests/                    # Test suites
  # Sessions are stored in ~/.clio/projects/<uuid>/sessions/
```

### Module Naming Conventions

- **Core modules**: `CLIO::Core::*` - System components
- **Tools**: `CLIO::Tools::*` - Tool implementations
- **UI**: `CLIO::UI::*` - User interface components
- **Session**: `CLIO::Session::*` - Session management
- **Coordination**: `CLIO::Coordination::*` - Multi-agent coordination
- **Security**: `CLIO::Security::*` - Authentication and authorization
- **Memory**: `CLIO::Memory::*` - Context and memory system
- **Providers**: `CLIO::Providers::*` - Native API provider modules
- **MCP**: `CLIO::MCP::*` - Model Context Protocol integration
- **Code**: `CLIO::Code::*` - Code intelligence and analysis
- **Util**: `CLIO::Util::*` - Utilities

### File Naming

- Perl modules: `CamelCase.pm` (e.g., `FileOperations.pm`)
- Scripts: `lowercase_underscore.sh`
- Documentation: `UPPERCASE.md` or `CamelCase.md`

---------------------------------------------------

## Development Setup

### Clone and Install

```bash
# Clone repository
git clone https://github.com/SyntheticAutonomicMind/CLIO.git
cd CLIO

# Install for development (user mode, no sudo)
./install.sh --user

# Or install system-wide
sudo ./install.sh
```

### Running from Source

**Without installing:**

```bash
# Run directly from source
perl -I lib clio --new

# With debug output
perl -I lib clio --debug --new
```

**With installed version:**

```bash
clio --debug
```

### Development Tools

**Syntax checking:**

```bash
# Check specific module
perl -I./lib -c lib/CLIO/Core/MyModule.pm

# Check all modules
find lib -name "*.pm" -exec perl -I./lib -c {} \;
```

**Testing:**

```bash
# Run all unit tests
perl tests/run_all_tests.pl

# Run a specific unit test
perl -I lib tests/unit/test_myfeature.pl

# Run all tests for a component
cd tests/unit && for t in test_<component>*.pl; do perl -I../../lib $t; done

# Strict mode: run the suite under -W, warnings attributed to file:line
perl tests/run_strict_tests.pl              # 0 clean, 1 broken, 2 warnings
perl tests/run_strict_tests.pl --verbose    # one line per test
perl tests/run_strict_tests.pl --json       # machine-readable report

# Manual testing
./clio --new
```

---------------------------------------------------

## Adding New Tools

### Tool Structure

Every tool inherits from `CLIO::Tools::Tool` and implements a standard interface.

### Step-by-Step: Create a New Tool

**1. Create the Tool Module**

Create `lib/CLIO/Tools/MyNewTool.pm`:

```perl
package CLIO::Tools::MyNewTool;

use strict;
use warnings;
use feature 'say';
use parent 'CLIO::Tools::Tool';

=head1 NAME

CLIO::Tools::MyNewTool - Brief description

=head1 DESCRIPTION

Detailed description of what this tool does and when to use it.

=cut

sub new {
    my ($class, %opts) = @_;
    
    # For tools that do file I/O (FileOperations, ApplyPatch, etc.),
    # pass session_dir so PathAuthorizer can enforce path containment.
    # WorkflowOrchestrator sets session_dir from session->working_directory
    # when constructing file_operations and apply_patch tools.
    # If your tool needs path authorization, store session_dir from $opts
    # and pass it to PathAuthorizer in your operation handlers.
    
    return $class->SUPER::new(
        name => 'my_new_tool',
        description => 'What this tool does and when to use it',
        supported_operations => [qw(operation1 operation2)],
        debug => $opts{debug} || 0,
    );
}

sub route_operation {
    my ($self, $operation, $params, $context) = @_;
    
    if ($operation eq 'operation1') {
        return $self->handle_operation1($params, $context);
    }
    elsif ($operation eq 'operation2') {
        return $self->handle_operation2($params, $context);
    }
    else {
        return $self->operation_error("Unknown operation: $operation");
    }
}

# Optional: Override before_route for pre-dispatch security checks.
# The base class calls this before dispatching to the operation handler.
# External tools (MCPBridge, PluginBridge) use this to enforce sandbox mode.
sub before_route {
    my ($self, $operation, $params, $context) = @_;
    
    # Return undef to proceed with dispatch, or return an error result
    # to block execution.
    return undef;
}

sub get_additional_parameters {
    my ($self) = @_;
    
    return {
        param1 => {
            type => "string",
            description => "Description of parameter 1",
        },
        param2 => {
            type => "integer",
            description => "Description of parameter 2",
        },
    };
}

sub handle_operation1 {
    my ($self, $params, $context) = @_;
    
    # Extract parameters
    my $param1 = $params->{param1};
    
    # Validate
    unless ($param1) {
        return $self->operation_error("Missing required parameter: param1");
    }
    
    # Set action description (CRITICAL for UX)
    $self->set_action_description("Brief description of what this operation is doing");
    
    # Do the work
    my $result = "Result of operation1";
    
    # Return success
    return $self->operation_success($result);
}

sub handle_operation2 {
    my ($self, $params, $context) = @_;
    
    # Similar structure...
    $self->set_action_description("Operation 2 description");
    
    my $result = "Result of operation2";
    return $self->operation_success($result);
}

1;  # End of module MUST return true
```

**2. Register the Tool**

The tool surface is data-driven: `WorkflowOrchestrator::_register_default_tools` registers the specs that `CLIO::Tools::Registry` publishes, and `Registry::get_tool_definitions` turns the same specs into the definitions the model sees.

Add the module to `standard_tool_specs` in `lib/CLIO/Tools/Registry.pm`:

```perl
sub standard_tool_specs {
    return [
        { name => 'file_operations',     module => 'CLIO::Tools::FileOperations' },
        # ... existing tools ...
        { name => 'my_new_tool',         module => 'CLIO::Tools::MyNewTool' },
    ];
}
```

Tools in that list are registered for every session and are subject to `--enable`/`--disable` filtering.

A tool that registers only when a config key is set lives in `conditional_tool_specs` instead:

```perl
{
    name             => 'my_new_tool',
    module           => 'CLIO::Tools::MyNewTool',
    config_key       => 'enable_my_tool',  # registered only when this config key is truthy
    subagent_blocked => 1,                 # optional: omit in sub-agent sessions
},
```

**3. Test Your Tool**

```bash
# Syntax check
perl -I lib -c lib/CLIO/Tools/MyNewTool.pm

# Test in CLIO
./clio --new

# In conversation:
YOU: Use my_new_tool with operation1 and param1="test value"
```

### Tool Best Practices

**Action Descriptions:**

Always set clear action descriptions:

```perl
$self->set_action_description("reading ./config.yaml (45 lines)");
$self->set_action_description("executing git status in ./");
$self->set_action_description("searching ./lib for pattern 'TODO'");
```

Format: `<verb>ing <target> (<additional context>)`

**Error Handling:**

```perl
eval {
    # Operation that might fail
};
if ($@) {
    my $error = $@;
    log_error('MyNewTool', "Operation failed: $error");
    return $self->operation_error($error);
}
```

**Parameter Validation:**

```perl
# Check required parameters
unless ($params->{required_param}) {
    return $self->operation_error("Missing required parameter: required_param");
}

# Validate types
unless ($params->{count} =~ /^\d+$/) {
    return $self->operation_error("Parameter 'count' must be an integer");
}

# Validate paths (for file operations)
use File::Spec;
my $safe_path = File::Spec->canonpath($params->{path});
```

**Return Values:**

```perl
# Success with result
return $self->operation_success($result_data);

# Success with message
return $self->operation_success($result_data, "Custom success message");

# Error
return $self->operation_error("Error message explaining what went wrong");
```

---------------------------------------------------

## Adding New AI Providers

### Provider Architecture

CLIO's provider system is built into APIManager.pm. Each provider is defined by its configuration (endpoints, headers, payload format) rather than a separate class. The `_prepare_api_request` method builds provider-specific payloads, and `ResponseHandler.pm` parses responses.

**Key files to modify:**
- `lib/CLIO/Core/APIManager.pm` - Add provider config, endpoint logic
- `lib/CLIO/Core/API/ResponseHandler.pm` - Handle provider-specific response formats
- `lib/CLIO/Core/ModelRegistry.pm` - Add model definitions and metadata
- `lib/CLIO/Core/Config.pm` - Add provider defaults (base URL, etc.)

**Step 1: Add provider config in Config.pm**

Add your provider to `_get_provider_defaults()`:

```perl
myprovider => {
    base_url => 'https://api.myprovider.com/v1',
    model => 'my-model-latest',
},
```

**Step 2: Add endpoint logic in APIManager**

In `_prepare_api_request()`, add a case for your provider to build the correct URL, headers, and payload format. Most providers follow the OpenAI chat completions format (`/chat/completions` endpoint with messages array).

**Step 3: Add model metadata in ModelRegistry**

Define available models with their context windows and capabilities:

```perl
'my-model-latest' => {
    context_window => 128000,
    supports_tools => 1,
    supports_streaming => 1,
},
```

**Step 4: Handle response quirks in ResponseHandler**

If the provider returns tool calls, reasoning content, or error codes differently from the OpenAI format, add handling in ResponseHandler.pm.

**Step 5: Add to PROVIDERS.md documentation**

**Reference implementation:** See the MiniMax provider (commits `72e7080` through `93556e1`) for a recent example of adding a new provider with Token Plan billing, static model lists, and reasoning content support.

---------------------------------------------------

## Testing

### Manual Testing

**Basic functionality:**

```bash
# Test tool execution
echo "list files in current directory" | ./clio --new --exit

# Test session persistence
./clio --new
# Have a conversation
# Exit and resume
./clio --resume
```

**Edge cases:**

```bash
# Large files
echo "read a 10MB file" | ./clio --new --exit

# Invalid input
echo "read a file that doesn't exist" | ./clio --new --exit

# Complex operations
echo "search for TODO in all Perl files, create a summary" | ./clio --new --exit
```

### Automated Testing

**Unit tests** are in `tests/unit/` (300+ single-module test scripts). They use a lightweight `ok()`/`is()` harness with `use strict; use warnings;` — see any file in `tests/unit/` for the pattern.

```bash
# Run a specific unit test
perl -I lib tests/unit/test_memory_operations.pl

# Run all unit tests
perl tests/run_all_tests.pl

# Strict mode: run every unit test under -W, warnings attributed to file:line
perl tests/run_strict_tests.pl              # 0 clean, 1 broken/hung/missing, 2 warnings
perl tests/run_strict_tests.pl --baseline   # report only warnings new since baseline
perl tests/run_strict_tests.pl tests/unit/test_memory_operations.pl  # one file
```

**Integration tests** are in `tests/integration/` and exercise cross-module behavior (API error handling, session persistence, multi-agent flow).

```bash
# Run an integration test
perl -I lib tests/integration/demo_multi_agent_system.pl

# Or run all integration tests
./clio --debug --input "run all integration tests" --exit
```

**E2E tests** are in `tests/e2e/` for full end-to-end workflows.

**Testing conventions:**

- Use `perl tests/run_all_tests.pl` as the primary entry point
- Use `$SIG{__WARN__}` capture pattern for suspected warning paths (see `tests/unit/test_command_handler.pl`)
- Syntax must pass: `perl -I lib -c lib/CLIO/Core/MyModule.pm`
- Tests must exit 0 on success

**See Also:** `AGENTS.md` -> Testing section for the complete reference.

---------------------------------------------------

## Code Standards

> **See Also:** [Developer Documentation Guide](DEVELOPER_DOCUMENTATION_GUIDE.md) for complete POD documentation standards, code commenting guidelines, and technical writing best practices.

### Perl Best Practices

**Module Structure:**

```perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Module::Name;

use strict;
use warnings;
use utf8;
use feature 'say';
use Carp qw(croak);

# POD documentation
=head1 NAME

CLIO::Module::Name - Brief description

=head1 DESCRIPTION

Detailed description.

=cut

# Code here

1;  # Module MUST return true
```

> **Note:** Match the AGENTS.md module template exactly. See AGENTS.md -> Code Style for the canonical template.

**Naming:**

```perl
# Variables: snake_case
my $file_path = "/path/to/file";
my $line_count = 0;

# Subroutines: snake_case
sub read_file { ... }
sub parse_response { ... }

# Packages: CamelCase
package CLIO::Core::AIAgent;

# Constants: UPPERCASE
use constant MAX_RETRIES => 3;
```

**Error Handling:**

```perl
# Use croak from Carp for exceptions (not bare die)
use Carp qw(croak);
eval {
    # Code that might die
};
if ($@) {
    my $error = $@;
    log_error('MyModule', "Operation failed: $error");
    croak("Operation failed: $error");
}
```

**Logging:**

```perl
use CLIO::Core::Logger qw(log_debug log_warning log_error should_log);

# Debug logging (only emitted when --debug flag is set)
log_debug('MyModule', 'Processing request');

# Warning and error logging
log_warning('MyModule', 'Retrying after failure');
log_error('MyModule', "Fatal: $@");

# Conditional guard (use when constructing an expensive message)
log_debug('MyModule', 'Details: ' . $detail) if should_log('DEBUG');

# Note: log_info exists but is reserved — no current use in the codebase.
```

**No CPAN Dependencies:**

```perl
# ✅ Use core modules
use JSON::PP;      # Core since 5.14
use HTTP::Tiny;    # Core since 5.14
use File::Spec;    # Core

# ❌ Don't use CPAN modules
use Moo;           # Not core
use LWP::UserAgent # Not core
```

**Terminal and Process Safety:**

When spawning child processes (shell commands, ssh, compilers, etc.), always use process groups to ensure cleanup on timeout or interrupt:

```perl
# CORRECT: use process groups so kill() reaches all descendants
use POSIX qw(setpgid WNOHANG);

my $pid = fork();
if ($pid == 0) {
    # Child: create own process group
    setpgid(0, 0);
    exec($command) or die "exec failed: $!";
}

# Parent: kill the whole group on timeout/interrupt
kill('-TERM', $pid);   # SIGTERM to process group (negative = group)
sleep(2);
kill('-KILL', $pid) if kill(0, $pid);  # SIGKILL if still alive
waitpid($pid, WNOHANG);
```

**NEVER use `alarm()` or `local $SIG{ALRM}` in tool execution code.** Chat.pm's 1-second ALRM timer drives ESC interrupt detection. Clobbering it breaks keyboard responsiveness. For timeouts, use a fork+waitpid poll loop instead:

```perl
# CORRECT: poll loop with Time::HiRes (doesn't touch ALRM)
use Time::HiRes qw(time);
my $deadline = time() + $timeout;
while (1) {
    my $done = waitpid($pid, WNOHANG);
    last if $done;
    last if time() > $deadline;
    select(undef, undef, undef, 0.1);  # 100ms poll interval
}

# WRONG: destroys the ESC interrupt timer
local $SIG{ALRM} = sub { kill 'TERM', $pid };
alarm($timeout);
waitpid($pid, 0);
alarm(0);
```

### Documentation Standards

**POD for modules:**

```perl
=head1 NAME

CLIO::Tools::MyTool - Brief description

=head1 SYNOPSIS

    use CLIO::Tools::MyTool;
    
    my $tool = CLIO::Tools::MyTool->new();
    my $result = $tool->route_operation('op', $params, $context);

=head1 DESCRIPTION

Detailed description of the module.

=head2 method_name

Description of what this method does.

Arguments:
- $arg1: Description
- $arg2: Description

Returns: Description of return value

=cut
```

**Inline comments:**

```perl
# Explain WHY, not WHAT
# Bad:
my $count = 0;  # Initialize count to zero

# Good:
my $count = 0;  # Track number of failed retries for exponential backoff
```

---------------------------------------------------

## Contribution Workflow

### Before Contributing

1. **Read The Unbroken Method**: `cat .clio/instructions.md`
2. **Check existing issues**: Search for related work
3. **Discuss major changes**: Open an issue first for large features
4. **Consider using CLIO**: CLIO is developed using CLIO itself. Using CLIO for your contributions helps you understand the tool from a user's perspective and ensures your changes work well in practice.

### Development Workflow

**1. Fork and Clone:**

```bash
# Fork on GitHub, then:
git clone https://github.com/YOUR_USERNAME/CLIO.git
cd CLIO
git remote add upstream https://github.com/SyntheticAutonomicMind/CLIO.git
```

**2. Create Feature Branch:**

```bash
git checkout -b feature/my-new-feature
```

**3. Make Changes:**

```bash
# Edit code
# Test changes
perl -I lib -c lib/CLIO/Tools/MyNewTool.pm
./clio --debug
```

**4. Commit:**

```bash
git add -A
git commit -m "feat(tools): add MyNewTool for X functionality

**Problem:**
[what was missing or broken]

**Solution:**
[how you fixed or built it]

**Testing:**
✅ Syntax: PASS (perl -c)
✅ Manual: [what you tested]
✅ Edge cases: [what you verified]"
```

**Commit message format:**
```text
type(scope): brief description

**Problem:**
What was broken or missing

**Solution:**
How you fixed it

**Testing:**
What you tested
```

**Types:** feat, fix, refactor, docs, test, chore

**5. Push and PR:**

```bash
git push origin feature/my-new-feature
```

Then open a Pull Request on GitHub.

### Code Review

**Expect reviewers to check:**
- Code quality and style
- Test coverage
- Documentation completeness
- No CPAN dependencies
- Action descriptions present
- Error handling

**Be prepared to:**
- Answer questions about design decisions
- Make requested changes
- Add tests if missing
- Update documentation

---------------------------------------------------

## Resources

**Documentation:**
- `docs/SPECS/` - Technical specifications (Architecture, Tools)
- `docs/ARCHITECTURE.md` - Architecture overview
- `docs/ARCHITECTURE_REMOTE_EXECUTION.md` - Remote execution design spec
- `docs/COMMAND_OUTPUT_STANDARDS.md` - Command output styling standards
- `docs/DEVELOPER_DOCUMENTATION_GUIDE.md` - Developer documentation standards
- `docs/DOCUMENTATION_GUIDE.md` - User-facing documentation standards
- `docs/PERFORMANCE.md` - Performance benchmarks and optimization
- `docs/FORMULA_RENDERING.md` - Mathematical formula rendering
- `docs/STYLE_GUIDE.md` / `docs/STYLE_QUICKREF.md` - Color theme reference

**Code Examples:**
- `lib/CLIO/Tools/FileOperations.pm` - Comprehensive tool example
- `lib/CLIO/Tools/TodoList.pm` - State management example
- `lib/CLIO/UI/Markdown.pm` - UI component example

**Community:**
- [GitHub Issues](https://github.com/SyntheticAutonomicMind/CLIO/issues)
- [GitHub Discussions](https://github.com/orgs/SyntheticAutonomicMind/discussions)

---------------------------------------------------

## Next Steps

1. **Set up your development environment**
2. **Read existing code** - Understand patterns
3. **Pick a small task** - Start with documentation or minor feature
4. **Ask questions** - Use GitHub Discussions
5. **Submit your first PR!**

**Welcome to CLIO development!**
