<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# AGENTS.md

**Version:** 3.3
**Date:** 2026-10-15
**Purpose:** Technical reference for CLIO development (methodology in .clio/instructions.md)

---

## Project Overview

**CLIO** (Command Line Intelligence Orchestrator) is an AI-powered development assistant built in Perl.

- **Language:** Perl 5.32+
- **Architecture:** Tool-calling AI assistant with terminal UI
- **Philosophy:** The Unbroken Method (see .clio/instructions.md)

---

## Quick Setup

```bash
# Run CLIO (no dependencies - pure core Perl)
./clio --new

# Debug mode
./clio --debug --new

# Quick test
./clio --input "test query" --exit
```

---

## Architecture

```
User Input -> Terminal UI (Chat.pm, SessionReplay) -> AI Agent (APIManager -> Provider)
  -> Tool Selection (WorkflowOrchestrator) -> Tool Execution (ToolExecutor)
  -> Result Processing -> Markdown (Markdown.pm) -> Terminal Output
```

Tool modules: file_operations, version_control, terminal_operations, memory_operations,
todo_operations, web_operations, code_intelligence, interact, apply_patch,
remote_execution, agent_operations, skill_operations, bus_operations [conditional],
MCPBridge [dynamic], PluginBridge [dynamic]

A module publishes either one callable under its own name
(`terminal_operations`, `interact`, `apply_patch`) or one callable per
operation (`read_file`, `grep_search`, `todo_add`, ...), in which case the
module name is not callable. The tool definitions on the wire are the
authority - read them, do not infer from the module name.

---

## Directory Structure

| Path | Purpose |
|------|---------|
| `lib/CLIO.pm` | Root package loader |
| `lib/CLIO/Update.pm` | Self-update flow |
| `lib/CLIO/Core/` | System core (APIs, workflow, config, prompts, diagnostics) |
| `lib/CLIO/Core/API/` | APIManager sub-modules (ResponseHandler, MessageValidator, ErrorHandler, PayloadSanitizer) |
| `lib/CLIO/Core/SkillRepository.pm` | Skill repository configuration and management |
| `lib/CLIO/Core/SkillManager.pm` | Skill catalog, scopes, and markdown skill creation (`auto_create_skills`) |
| `lib/CLIO/Core/RepositoryLoader.pm` | Load skills from cached Git repositories |
| `lib/CLIO/Code/` | Code intelligence primitives (Scanner, Extractor) |
| `lib/CLIO/Test/` | Test infrastructure (MockAPI) |
| `lib/CLIO/Tools/` | AI-callable tools (15 modules) + 2 infrastructure files (Registry.pm, Tool.pm) |
| `lib/CLIO/UI/` | Terminal UI (Chat, Markdown, Theme, Commands, SessionReplay, Multiplexer) |
| `lib/CLIO/UI/Commands/` | Slash command handlers (23 command modules + Base.pm + 3 API sub-command modules) |
| `lib/CLIO/UI/Multiplexer/` | Terminal multiplexer support |
| `lib/CLIO/Session/` | Session management (Manager, State, FileVault, Lock, Export, Maintenance, TodoStore, ToolResultStore) |
| `lib/CLIO/Memory/` | Context/memory system (YaRN, TokenEstimator, ShortTerm, LongTerm) |
| `lib/CLIO/Profile/` | User personality profile (Analyzer, Manager) |
| `lib/CLIO/Protocols/` | Complex workflows (Puppeteer) |
| `lib/CLIO/Providers/` | Native API provider modules (Anthropic, Google, NVIDIA, Base — 4 files) |
| `lib/CLIO/Coordination/` | Multi-agent coordination (Broker, Client, SubAgent) |
| `lib/CLIO/Bus/` | Inter-agent bus (Wire, Store, Config, Peer, Adapter, Profile, Service, Launch, Format) |
| `lib/CLIO/Sandbox/` | OS sandbox launch (OS: bwrap / sandbox-exec plan and re-exec, read policy, extra writable/read-only dirs) |
| `lib/CLIO/MCP/` | Model Context Protocol (Manager, Client, Transport::HTTP, Transport::Stdio, Auth/OAuth) |
| `lib/CLIO/Logging/` | Structured logging (ToolLogger, ProcessStats) |
| `lib/CLIO/Compat/` | Compatibility layers (Terminal, HTTP) |
| `lib/CLIO/Util/` | Utilities (PathResolver, TextSanitizer, JSON, JSONRepair, YAML, ImageAttachment, ImageDisplay, ConfigPath, AtomicWrite, DisplayWidth, RateLimit, GitIgnore, AnthropicXMLParser, CABundle, Curl, InputHelpers, Proxy, ShellSyntax, Temp, UUID) |
| `lib/CLIO/Spec/` | OpenSpec integration (Manager) |
| `lib/CLIO/Core/model-data/` | `heuristics.json` - model-family patterns, the only collected model data |
| `docs/` | User/dev documentation |
| `skills/templates/` | AGENTS.md / instructions.md templates used by `/init` (also mirrored in `docs/templates/`) |
| `skills/` | Shipped system-install skills (init, design, explain, etc.) loaded at runtime |
| `prompts/` | System-install prompt files (default.md, chat.md), **not shipped** - falls back to embedded heredocs when absent |
| `styles/` | Terminal color styles (26 styles: dark, light, retro, cyberpunk, monokai, etc.) |
| `themes/` | UI output themes (compact, console, default, dense, spacious, verbose) |
| `tools/` | Repo-local tooling (assess_codebase.pl, cache_health.pl, context_inspector.pl, prompt_diff.pl, session_stats.pl, trim_dryrun.pl, etc.) |
| `tests/unit/` | Single module tests |
| `tests/integration/` | Cross-module tests (e2e, subagent, broker) |
| `tests/manual/` | Manual test scripts |
| `tests/benchmark.pl` | Performance benchmark suite |
| `tests/run_all_tests.pl` | Test runner |
| `reference/` | Reference projects directory (currently empty/unused) |
| `terminal-bench/` | Terminal-Bench evaluation harness (clio_tb_agent.py) |
| `tb-results/` | Terminal-Bench run results (CSV summaries) |
| `runs/` | Per-run artifacts |
| `sessions/` | Long-lived session storage |
| `ai-assisted/` | Session handoff notes (YYYYMMDD/HHMM/ folders) |
| `scripts/` | Release scripts |
| `scratch/` | Gitignored working docs (analysis, plans, audits) |

**Key Files:**

- `clio` - Main executable
- `clio-sandbox` - Launcher: `--sandbox-os` with per-project state and a sandbox `$HOME`
- `clio-container` - Launcher: CLIO in Docker with only the project mounted
- `lib/CLIO/Core/WorkflowOrchestrator.pm` - Tool orchestration, message array construction, role-based history push
- `lib/CLIO/Core/APIManager.pm` - AI provider integration
- `lib/CLIO/UI/Chat.pm` - Terminal interface
- `lib/CLIO/UI/SessionReplay.pm` - Session history visual replay renderer
- `lib/CLIO/Core/ToolExecutor.pm` - Tool invocation
- `lib/CLIO/Tools/FileOperations.pm` - File system operations (16 canonical operations)
- `lib/CLIO/Tools/Registry.pm` - Tool registration
- `lib/CLIO/Core/PluginManager.pm` - Plugin lifecycle
- `lib/CLIO/Core/PromptBuilder.pm` - Prompt construction (system prompt, the cache-stable [0])
- `lib/CLIO/Core/PromptManager.pm` - Prompt template storage
- `lib/CLIO/Core/ContextBuilder.pm` - Per-request projection: budget-driven turn selection, compressed tail, LTM relevance, cross-turn dedup
- `lib/CLIO/Core/MessageHistory.pm` - Prose renderer for the dynamic user context block
- `lib/CLIO/Core/ConversationManager.pm` - History loading + role-based tail walk + reasoning-content stripping
- `lib/CLIO/Core/API/MessageValidator.pm` - `_role_based_tail_walk` (proactive/reactive trim); protects system_prompt, dynamic userContext, current user_input, tool_call/tool_result pairs
- `lib/CLIO/Core/ModelDataLoader.pm` - Loads the family heuristics
- `lib/CLIO/Core/ModelCapabilitiesManager.pm` - Model capability discovery (API first, family heuristics fill gaps)
- `lib/CLIO/Core/model-data/heuristics.json` - Model-family patterns (the only collected model data)

## Image Support

CLIO supports multimodal image upload and display:

**Upload (User -> Model):** ImageAttachment.pm (read, validate, base64-encode),
Chat.pm parses `@path/to/image.png`, WorkflowOrchestrator builds array-format
multimodal content, APIManager handles arrayref content in payloads.

**Display (Model -> User):** ImageDisplay.pm renders via kitty/iTerm/sixel protocols,
Terminal.pm detects terminal image support.

**Token Estimation:** TokenEstimator.pm (85 tokens per image)

**Message Handling:** ConversationManager handles arrayref content in merging/truncation

**Investigate, don't assume:** Use `git log --oneline -20`, `find lib -name "*.pm"`, read actual code.

---

## Code Style

**Perl Conventions:**

- Perl 5.32+ with `use strict; use warnings; use utf8; use feature 'say';`
- **UTF-8 encoding** for all files
- **4 spaces** indentation (never tabs)
- **POD documentation** for all modules
- **SPDX license headers** on every `.pm` file
- **Minimal CPAN deps** (prefer core Perl)

**Module Template:**

```perl
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

package CLIO::Module::Name;

use strict;
use warnings;
use utf8;
use feature 'say';
# STDOUT/STDERR binmode only needed for modules that print directly
# (interactive commands, test scripts). Library modules typically do not.
binmode(STDOUT, ':encoding(UTF-8)') if -t STDIN;
binmode(STDERR, ':encoding(UTF-8)') if -t STDIN;

use Carp qw(croak);

=head1 NAME

CLIO::Module::Name - Brief description

=head1 SYNOPSIS

    use CLIO::Module::Name;
    my $obj = CLIO::Module::Name->new();
    $obj->method();

=head1 DESCRIPTION

Detailed description of module purpose and behavior.

=cut

# Implementation...
1;  # MANDATORY: End every .pm file with 1;
```

**Logging levels:**

| Level | Use | Examples |
|-------|-----|---------|
| DEBUG | Operational details (vast majority) | trim details, token budgets, state transitions, tool dispatch |
| INFO | Reserved — no current use | Notable events (model routing, provider auto-selection) |
| WARNING | Something wrong AND not handled | Errors that crash without retry/reroute/fallback |
| ERROR | Unrecoverable failures | Process or user must intervene |

If the system handles the condition (retry, reroute, fallback), use `log_debug`, not `log_warning`.

```bash
# Set log level:
/config set log_level DEBUG     # persisted
/loglevel DEBUG                  # immediate + persisted
./clio --debug --new            # session only
```

---

## Module Naming Conventions

| Prefix | Purpose | Examples |
|--------|---------|----------|
| `CLIO::Core::` | System core | APIManager, WorkflowOrchestrator, ToolExecutor, Config, PromptManager, PromptBuilder, ContextBuilder, MessageHistory, ConversationManager, SkillManager, SkillRepository, RepositoryLoader |
| `CLIO::Core::API::` | API sub-modules | ResponseHandler, MessageValidator, ErrorHandler, PayloadSanitizer |
| `CLIO::Tools::` | AI-callable tools (15) | FileOperations, VersionControl, TerminalOperations, MemoryOperations, Interact, ApplyPatch, CodeIntelligence, RemoteExecution, SubAgentOperations, TodoList, WebOperations, SkillOperations, BusOperations, MCPBridge, PluginBridge |
| `CLIO::Tools::` | Tool infrastructure | Registry (tool registration/lookup), Tool (base class for operation-based tools) |
| `CLIO::UI::` | Terminal interface | Chat, Markdown, Theme, ANSI, CommandHandler, DiffRenderer, Display, HostProtocol, Multiplexer, PaginationManager, ProgressSpinner, SessionReplay, Spinners, StreamingController, Terminal, ToolOutputFormatter |
| `CLIO::UI::Commands::` | Slash command handlers | AI, API, Billing, Bus, Config, Context, Device, File, Git, Log, Memory, Mux, Profile, Project, Prompt, Session, Skills, Spec, Stats, SubAgent, System, Todo, Update |
| `CLIO::Session::` | Session management | Manager, State, FileVault, Lock, Export, Maintenance, TodoStore, ToolResultStore |
| `CLIO::Memory::` | Context/memory | ShortTerm, LongTerm, YaRN, TokenEstimator |
| `CLIO::Providers::` | Provider registry + native providers | 25 providers in `Providers.pm`: GitHub Copilot, OpenAI, Anthropic, Google, DeepSeek, llama.cpp, gufo, LM Studio, Ollama Cloud, OpenRouter, Vercel AI Gateway, OrcaRouter, KiloCode, Opper, Charm Hyper, Cheaper Inference, cheapaimodel, Standard Compute, MartLLM, Synap by Linkrra, MiniMax, MiniMax Token Plan, Z.A.I (Chat), Z.A.I (Coding), NVIDIA NIM |
| `CLIO::Coordination::` | Multi-agent | Broker, Client, SubAgent |
| `CLIO::MCP::` | Model Context Protocol | Manager, Client, Transport::Stdio, Transport::HTTP, Auth::OAuth |
| `CLIO::Profile::` | User profiling | Analyzer, Manager |
| `CLIO::Protocols::` | Complex workflows | Puppeteer |
| `CLIO::Security::` | Auth/authz | Auth, Authz, AuthorizationRelay, CommandAnalyzer, Consent, GrantStore, InvisibleCharFilter, PathAuthorizer, SandboxPath, SecretRedactor |
| `CLIO::Sandbox::` | OS sandboxing | OS (bubblewrap and sandbox-exec launch, network scopes) |
| `CLIO::Logging::` | Structured logging | ToolLogger, ProcessStats |
| `CLIO::Compat::` | Compatibility | Terminal (ReadKey, ReadMode), HTTP |
| `CLIO::Util::` | Utilities | PathResolver, TextSanitizer, JSON, JSONRepair, YAML, ImageAttachment, ImageDisplay, ConfigPath, AtomicWrite, DisplayWidth, RateLimit, GitIgnore, AnthropicXMLParser, CABundle, Curl, InputHelpers, Proxy, ShellSyntax, Temp, UUID |
| `CLIO::Code::` | Code intelligence | Scanner, Extractor |
| `CLIO::Spec::` | OpenSpec integration | Manager |
| `CLIO::Test::` | Test infrastructure | MockAPI |

---

## Testing

```bash
# Syntax check specific module
perl -I./lib -c lib/CLIO/Core/MyModule.pm

# All syntax checks
find lib -name "*.pm" -exec perl -I./lib -c {} \;

# Run unit test
perl -I./lib tests/unit/test_mymodule.pl

# Run all unit tests for a component
cd tests/unit && for t in test_<component>*.pl; do perl -I../../lib $t; done

# Integration test
./clio --debug --input "test your change" --exit

# Check for errors
./clio --input "complex test" --debug --exit 2>&1 | grep ERROR
```

**Test Locations:** `tests/unit/` (single module), `tests/integration/` (cross-module)

**Test Requirements:** Syntax must pass, unit tests must exist, tests must pass (exit 0), complex features need e2e verification.

**Strict mode warnings:** `perl tests/run_strict_tests.pl` runs the unit suite under `-W` and attributes every warning to a file and line. Each test's stdout and stderr are captured and discarded unless that test needs reporting, so a clean run prints one verdict line instead of the suite's whole chatter, and findings stream out as they happen.

Exit codes keep the two questions separate: `0` clean, `1` a test broke (non-zero exit, hung, or missing), `2` every test passed but CLIO-originated warnings were found. Vendor warnings are informational and never change the exit code. `--verbose` adds a line per test, `--full` stops truncating failure evidence, `--json` emits a machine-readable report, and `--baseline` records the current warning set to `tests/.strict-baseline.json` so later runs report only new warnings. Use `$SIG{__WARN__}` capture pattern in tests for suspected paths (see `test_command_handler.pl`).

---

## Commit Format

```
type(scope): brief description

Problem: What was broken/incomplete
Solution: How you fixed it
Testing: How you verified the fix
```

**Types:** `feat`, `fix`, `refactor`, `docs`, `test`, `chore`

**Pre-Commit Checklist:**

- `perl -c` passes on all changed .pm files
- POD documentation updated if API changed
- Commit message explains WHAT and WHY
- No `TODO`/`FIXME` comments
- Test coverage for new code
- No handoff files in `ai-assisted/` staged

**Git operations:**

```bash
git status
git diff
git log --oneline -20
git add -A && git commit -m "type(scope): description"
```

---

## Common Patterns

**Error Handling:**

```perl
use Carp qw(croak);
eval { /* operation */ };
if ($@) {
    return error_result("Operation failed: $@");
}
```

**JSON Encoding:**

```perl
use CLIO::Util::JSON qw(encode_json decode_json);
my $json = encode_json($data);  # Auto-selects JSON::XS > Cpanel::JSON::XS > JSON::PP
my $decoded = eval { decode_json($json) };
if ($@) { /* handle parse error */ }
```

**File I/O:**

```perl
# Always specify UTF-8
open my $fh, '<:encoding(UTF-8)', $file or die "Cannot read: $!";
my $content = do { local $/; <$fh> };
close $fh;

# Atomic writes (prevents corruption)
my $temp = $file . '.tmp';
open my $fh, '>:encoding(UTF-8)', $temp or die;
print $fh $content;
close $fh;
rename $temp, $file or die;  # Atomic on Unix
```

---

## Documentation Standards

### User-Facing Docs (README.md, USER_GUIDE.md, INSTALLATION.md)

**Tone:** Direct, concise, no corporate fluff. Active voice. Address user as "you".

### Module Documentation (POD)

Every `.pm` file needs:

```perl
=head1 NAME

CLIO::Module::Name - Brief one-line description

=head1 DESCRIPTION

Detailed description of module purpose and behavior.

=head1 METHODS

=cut

=head2 method_name

Arguments: $arg1 (required), $arg2 (optional, default: undef)
Returns: What it returns and its structure
Example: my $result = $obj->method_name($arg1)

=cut

# Internal methods (not public API):
=head2 _internal_method (Internal)
Do not call directly. Internal implementation detail.
=cut
```

### UI/UX Patterns

**Three-color rule for structured output:**
- DIM (chrome) - bullets, arrows, separators
- ASSISTANT (names) - headers, tool names
- DATA (content) - values, descriptions

**Always use `colorize()`** — never hardcode ANSI codes.

**Theme tokens for slash commands:** success_message (green), error_message (red),
warning_message (yellow), info_message (cyan), command_header (bold cyan),
command_label (cyan), command_value (white).

**Command headers:** 70-char `═` borders via `display_command_header()`.

**Slash commands:** Extend `CLIO::UI::Commands::Base`, use display helpers:
`$self->display_key_value($label, $value)`, `$self->display_success_message()`, `$self->display_error_message()`.

### Terminology (use consistently)

| Use This | Not This |
|----------|----------|
| API key | api key, API-key, api_key |
| API provider | provider, api provider |
| slash command | command, CLIO command |
| configuration | config, settings |
| file path | filepath, file-path |
| session | conversation, chat |
| terminal | console, command line |

### Documentation Files

| File | Purpose |
|------|---------|
| `README.md` | Project overview |
| `AGENTS.md` | Technical reference (this file) |
| `.clio/instructions.md` | Project methodology (Unbroken Method) |
| `docs/USER_GUIDE.md` | How to use CLIO |
| `docs/FEATURES.md` | Complete feature reference |
| `docs/ARCHITECTURE.md` | System design |
| `docs/DEVELOPER_GUIDE.md` | Extension and contribution guide |
| `docs/DEVELOPER_DOCUMENTATION_GUIDE.md` | POD, commenting, and technical writing standards |
| `docs/DOCUMENTATION_GUIDE.md` | Writing standards for the user-facing docs (tone, structure, examples) |
| `docs/CUSTOM_INSTRUCTIONS.md` | How `.clio/instructions.md` and `AGENTS.md` are loaded into the prompt |
| `docs/ANTIPATTERNS.md` | Prompt-engineering antipatterns: what not to write into model-facing text |
| `docs/FORMULA_RENDERING.md` | LaTeX-in-terminal rendering |
| `docs/ARCHITECTURE_REMOTE_EXECUTION.md` | Remote execution architecture reference |
| `docs/DEPENDENCIES.md` | System and Perl dependency requirements |
| `docs/INSTALLATION.md` | Installation instructions |
| `docs/STYLE_QUICKREF.md` | UI styling quick reference |
| `docs/STYLE_GUIDE.md` | Full UI style guide |
| `docs/SECURITY.md` | Security model and six-layer protection |
| `docs/PROVIDERS.md` | Provider setup and configuration |
| `docs/MEMORY.md` | Memory architecture and LTM design |
| `docs/CONTEXT_MANAGEMENT.md` | Context pipeline: what is sent, budget math, selection, trim, measurement |
| `docs/MCP.md` | Model Context Protocol integration |
| `docs/SANDBOX.md` | Sandbox mode |
| `docs/REMOTE_EXECUTION.md` | Remote execution via SSH |
| `docs/MULTI_AGENT_COORDINATION.md` | Multi-agent coordination |
| `docs/BUS.md` | The inter-agent bus: envelope, HTTP-inbox protocol, `/bus`, `bus_operations`, security |
| `docs/PUPPETEER_MODE.md` | Puppeteer workflow protocol |
| `docs/AUTOMATION.md` | Automation and scripting |
| `docs/PERFORMANCE.md` | Performance optimization guide |
| `docs/COMMAND_OUTPUT_STANDARDS.md` | Tool output formatting standards |
| `docs/SPECS/` | Technical specifications (ARCHITECTURE, TOOLS) |
| `docs/templates/` | AGENTS.md / instructions.md templates (legacy mirror; `skills/templates/` is canonical) |
| `skills/` | Shipped system-install skills (init, design, explain, etc.) loaded at runtime |
| `INSTALL.md` | Pointer to `docs/INSTALLATION.md` (the canonical install guide) |
| `CONTRIBUTING.md` | Contribution workflow |
| `SECURITY.md` | GitHub security policy |

**Rule:** Full rewrite, never changelog patches. Test docs: `clio --input "read docs/YOUR_FILE.md" --exit`.

---

## Anti-Patterns (What NOT To Do)

| Anti-Pattern | What To Do |
|--------------|------------|
| Label a bug "out of scope" | Fix bugs you find |
| Assume code behavior | Read the code, investigate first |
| Create duplicate utility code | Search the codebase for an existing implementation first |
| Commit without testing | Test syntax, run integration tests |
| Create giant modules (>1000 lines) | Split into focused, cohesive modules |
| Skip collaboration checkpoints | Use interact at key decision points |
| Technical jargon in action_desc | User-focused descriptions |
| Negative framing in messages | State what IS true and what to do |
| Changelog-style comments in code | Write comments for the current state - git history holds the why; never narrate what changed or what was removed |
| Test names narrate history | Assert current behavior - state what IS true; git history is the place for "we used to do X" |
| Leak framework narration to the model | Inject work product only; never explain the mechanism |
| Name a model in the tree | Use a placeholder; keep only provider-required identifiers and the `heuristics.json` family patterns |

Rules stated elsewhere in this file: `perl -c` before commit and no TODO/FIXME (Pre-Commit Checklist), `croak` not `die` (Module Template), logging levels and `log_debug` over `log_warning` (Logging levels), `scratch/` for working docs (directory table).

---

## No Fallbacks (Unless Required)

CLIO always rebuilds sessions and manages resume state internally. No backwards-compatibility shims:

- Don't add deprecated key handlers — update all call sites
- Don't add format migrations — discard old sessions, not migrate
- Don't add alias layers — move all callers
- Don't add fallback defaults for missing data — surface the error

If a fallback is genuinely unavoidable, fix at the source (normalize the response) rather than adding a compatibility shim.

---

## Maintenance Routines

Check these periodically when starting a session:

### Model Capability Data

The provider API is the source of truth. `ModelCapabilitiesManager` queries it
first; the model-family heuristics in `lib/CLIO/Core/model-data/heuristics.json`
fill only the fields the API did not report (an IDs-only listing, a network
failure). There is no model database and no per-Model table.

Two providers have no listing endpoint, so their documented lineup lives in the
registry: Z.AI (`$ZAI_DOCUMENTED_MODELS` in `Providers.pm`) and, for the offline
fallback, Anthropic (`@ANTHROPIC_DOCUMENTED_MODELS` in MCM). IDs only -
capabilities come from the heuristics / generation rules. A `documented_models`
entry also tells MCM not to call `/v1/models` for that provider: there is
nothing there to ask, so capability lookups go straight to the heuristics.

**When to update heuristics:** a user reports "-" for context/output on a model
whose family no pattern covers, or a new model family appears. Add one
family-level pattern, not a per-model row.

**When to check the documented lineups:** when the provider announces a new
generation and `/api models` for it looks stale. Z.AI: the model tables on
https://docs.z.ai/guides/overview/pricing. Anthropic: the models overview on
platform.claude.com.

### Provider Defaults

Review `lib/CLIO/Providers.pm` + `lib/CLIO/Core/Defaults.pm` when:
- Provider changes default model
- Context window norms shift
- New providers added

### Provider Rate Limit Guards

| Provider | Limit Type | Detection | Retry |
|----------|-----------|-----------|-------|
| OpenAI | RPM/TPM | `x-ratelimit-*` headers + 429 | Retry-After |
| Anthropic | RPM/ITPM/OTPM | 429 + `anthropic-ratelimit-*` headers | Retry-After + RFC 3339 |
| Google Gemini | RPM/TPM/RPD | 429 `RESOURCE_EXHAUSTED`, 503 | Default 60s |
| NVIDIA NIM | Worker concurrency | SSE `ResourceExhausted` mid-stream | 30s |
| GitHub Copilot | AI credits | Custom quota headers | Varies |
| MiniMax | RPM (tokens) | `authorized_error` + HTTP code | Default |
| Z.A.I | RPM/Concurrency/Usage | Codes 1302/1303/1305 (retry), 1308/1310 (non-retry) | 3-30s |
| OpenRouter | Credit + RPM | `X-RateLimit-*` + 402/429 | Header |
| DeepSeek | **Concurrency** (not RPM) | HTTP 429 | Default |

**DeepSeek concurrency:** `deepseek-v4-pro`: 500 concurrent, `deepseek-v4-flash`: 2500 concurrent (per provider docs).

**Key code paths:** `Util/RateLimit.pm`, `Core/API/ResponseHandler.pm`, `Core/APIManager.pm` (`_model_input_token_throttle_check/record`, `report_api_tokens`), `Providers/Anthropic.pm` (`cache_creation_input_tokens` from SSE), `Coordination/Broker.pm` (cross-agent ITPM).

Tests: `test_anthropic_rate_limit.pl`, `test_anthropic_input_token_throttle.pl`, `test_broker.pl`

---

## Quick Reference

```bash
# Syntax check
perl -I./lib -c lib/CLIO/Core/MyModule.pm

# Run all syntax checks
find lib -name "*.pm" -exec perl -I./lib -c {} \;

# Run unit test
perl -I./lib tests/unit/test_feature.pl

# Debug session
./clio --debug --new

# Quick test
./clio --input "test query" --exit

# Search codebase
git grep "function_name" lib/

# Git operations
git status; git diff; git log --oneline -10
git add -A && git commit -m "type(scope): description"
```

---

*For project methodology and workflow, see .clio/instructions.md*
*For universal agent behavior, see system prompt*
