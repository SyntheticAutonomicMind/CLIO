<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# CLIO Memory Architecture

**How CLIO remembers, learns, and maintains continuity across sessions.**

---

## Overview

CLIO has a three-tier memory system designed to give AI agents the ability to learn and improve over time, maintain context during long sessions, and recover gracefully when context windows overflow.

Unlike most AI assistants that start fresh every conversation, CLIO accumulates project-specific knowledge that persists indefinitely. An agent working on your codebase today benefits from everything learned in previous sessions - discovered patterns, solved problems, and established conventions.

```text
                       CLIO Memory Architecture

 Within a Session                    Across Sessions
 ==================                  ==================

 Short-Term Memory (STM)             Long-Term Memory (LTM)
 - Sliding window of recent          - Discoveries about the codebase
   messages                          - Problem-solution pairs
 - Working context for the AI        - Code patterns and conventions
 - Auto-pruned when full             - Persisted in ~/.clio/projects/<uuid>/ltm.json

 YaRN Threads                        Session-Level Store
 - Full conversation archive          - Per-session key-value pairs in
 - Compression for recovery            ~/.clio/projects/<uuid>/sessions/<session-id>/memory/
 - Never loses messages              - Investigation notes, checkpoints
                                     - Visible only to the session that wrote them
```

---

## Short-Term Memory

**Module:** `lib/CLIO/Memory/ShortTerm.pm`

Short-Term Memory is the sliding window of recent messages that forms the AI's working context for the current turn. It holds the most recent conversation history used when building the API request.

### How It Works

1. Every message (user, assistant, tool call, tool result) is added to STM
2. When STM exceeds its configured maximum size, oldest messages are pruned
3. The pruned messages aren't lost - they're preserved in YaRN threads and session history

### Key Characteristics

- **Fixed-size FIFO** - Oldest messages are dropped first when the window is full
- **Defensive normalization** - Handles legacy formats, strips conversation markup, validates message structure
- **Embedded in session files** - STM state is saved as part of the session JSON, allowing seamless session resume

STM is not something users interact with directly. It operates transparently as part of the context management pipeline.

---

## YaRN (Yet another Recurrence Navigation)

**Module:** `lib/CLIO/Memory/YaRN.pm`

YaRN is CLIO's conversation archival and compression system. While STM keeps a sliding window, YaRN keeps **everything** - the complete conversation history for each session, organized into threads.

### Why YaRN Matters

When context trimming drops messages from the active window (because the AI's context limit is approaching), those messages aren't lost. YaRN preserves them. More importantly, YaRN can **compress** dropped messages into concise summaries that capture the essential information:

- What the user asked
- What files were read and modified
- What git commits were made
- What decisions were reached through collaboration
- What tools were used and how often

### Compression

When the context window needs trimming, `compress_messages()` takes the messages about to be dropped and extracts:

| Category | What's Extracted | 128K default | Scales with context |
|----------|-----------------|-------------|---------------------|
| **User requests** | User messages, verbatim. The oldest surviving request is marked `[original]` and is always kept. Exact repeats collapse to one. | 12 at 128K | Yes (4 at 32K, up to 48 at 1M) |
| **Current task** | Most recent substantive user message (>= 50 chars) | — | Short acks (yes, go ahead) are filtered |
| **Work completed** | Per-path outcome of state-changing calls: `created` / `written` / `edited` / `moved` / `deleted`, plus `verified` test runs with their verdict. Carried forward from earlier cycles, because the calls that produced it have already been dropped. | 8 paths per verb, 5 verifications | Yes |
| **Git commits** | Commit hashes and subjects, from `[branch hash] subject`, `[branch (root-commit) hash] subject`, and `git log --oneline` | 30 | Yes (down to 5 at 32K, up to 120 at 1M) |
| **Files touched** | File paths that were read or otherwise touched but not changed; paths already listed under Work completed are excluded | 50 | Yes (down to 10 at 32K, up to 200 at 1M) |
| **Key decisions** | Collaboration exchanges with metadata or [COLLABORATION] prefix | 8 | Yes (down to 2 at 32K, up to 32 at 1M) |
| **Discussion** | Collaboration Q/A pairs from interact tool calls, **verbatim and uncapped** | 10 | Yes (count only) |

**Work completed is what stops finished work being redone.** Requests alone record intent. An agent resuming after a trim that sees only intent cannot tell a finished task from a pending one, so it starts over. The section pairs each state-changing call with its result and reports an outcome only when the tool confirmed success; a failed call, or a call whose result was trimmed away, is not claimed. A file created and then edited is reported once, as `created` - the most informative verb wins, not the most recent, and `deleted` outranks everything.

**Completed todos are included in the projection** for the same reason, sorted after the active ones and capped at five so the renderer's total cap drops them first.

**Verbatim content is never sliced.** User messages and interact Q/A are the record of human and agent intent, and their tails carry the acceptance criteria, the "do not do X" constraints, and a sub-agent's conclusion. They are rendered whole or dropped whole. Every drop is counted in an omission marker (`- [N items omitted to fit the summary budget]`), so the model can see that material is missing rather than silently reading half a message.

**Derived excerpts** (decisions, discoveries, blockers, next action) are sentences picked out of assistant prose. Those are cut at a word boundary, with the caps in the table above. Discovery candidates are filtered: process narration ("Let me check...") and remarks about the context machinery itself are rejected, because either one reads to a later reader as a finding about the work.

**Eviction priority.** When the assembled summary exceeds its cap, whole items are evicted lowest-priority section first: files, commits, discoveries, decisions, work completed, blockers, next action, discussion, user requests. Verbatim collaboration Q/A and the next action outlast the derived work list. The `Current task` line is protected and is never evicted. If protected content alone exceeds the cap, the summary is returned oversized and a debug line records the overrun - an oversized summary is recoverable, a sliced requirement is not.

**Context-aware budgeting:** The trim-path summary cap scales with the model's context window at ~2.5% of the context window in tokens (converted to characters via the TokenEstimator ratio). For 128K contexts this produces ~12,800 chars (up from the previous hardcoded 4,000). For 256K it is ~25,600 chars; for 1M it is capped at 60,000 chars. The per-turn compressed tail is sized by what it replaces rather than by the window alone: max(0.5% of the context window, 10% of the dropped tokens), bounded above by 15% of the budget that is actually free (available prompt budget minus what the recent window spends). Sizing that ceiling against the whole prompt budget instead let a small recent window leave most of the budget unspent while a large archive compressed into a fraction of what it replaced. See [Context Management](CONTEXT_MANAGEMENT.md).

**Multi-line content round-trips.** Continuation lines inside a summary item are indented two spaces, so a user message containing newlines (a pasted stack trace, an `Error: ...` line) is read back as item content rather than mistaken for the next section header.

**Token estimation** uses `CLIO::Memory::TokenEstimator` (learned ratio from API feedback, default 4.0 chars/token) rather than a hardcoded 2.5 ratio.

The result is a `<thread_summary>` block folded into the last user message (for all providers) at the end of the message array. Critically, the `<thread_summary>` is **preserved across multiple trim cycles** - each new compression merges with the previous summary, building an accumulating record of the entire session. Cross-cycle carryover preserves ALL sections (user requests, work completed, verification runs, decisions, files, commits, discussion), not just user requests. Work completed is the section that most depends on it: its tool calls have already been dropped, so the previous summary is the only place the record can come from.

### Lossless Durable History

YaRN's thread store is the **lossless source of truth**. `State::add_message` stores every message in both `$self->{history}` (the active window, which is trimmed by the projection) and `$self->{yarn}` (the durable thread, which is never trimmed). The `<thread_summary>` is a **lossy projection** — a disposable view over the durable truth — and is never written back to the thread. When the active history has been trimmed past the original user task, `recover_substantive_task` walks the durable YaRN thread to find and restore it.

### Seamless Recovery

After context trimming, CLIO agents continue working without announcing that context was lost. The thread_summary provides enough continuity that no recovery stumbling is needed:

- No "I've recovered context" announcements
- No re-reading handoff documents
- No asking the user what to do next
- Just continuing work as if nothing changed

The recovery injection includes neutral language ("Older conversation history has been summarized") rather than disruption signals, and explicitly instructs the agent to keep working.

### Active Task Tracking

The `# Active task` line in the dynamic userContext is the model's current-focus signal. CLIO derives it from the most recent active session goal (reversed iteration of `session_goals`), with a YaRN fallback to the most recent substantive user message from history when no goals are set. Short acknowledgements like "proceed" or "yes" do not promote into a new goal - the length guard lives upstream in the goal-recording path, so `_active_task_text` can trust that what is in `session_goals` is the current focus.

This is deliberately the **opposite** rule from the trim-preservation anchor (which freezes the first substantive user message to keep long-task history visible). The active task label is meant to track *what the user is working on right now* so the model does not treat a brand-new request as scope creep against the first thing the user asked for.

The YaRN fallback uses `find_substantive_task`, which prefers user messages of at least 50 characters (so short acknowledgements like "yes", "proceed", or "do it" do not overwrite a meaningful active task). When no substantive user message is found in the dropped messages, a carried task from the previous `<thread_summary>` (set via cross-cycle carryover) takes precedence over the caller's `original_task`, since the carried task represents the accumulated direction across trim cycles.

### Session Recovery

After aggressive context trimming, the AI might otherwise "forget" what it was working on. YaRN compression plus the recovery injection system means the AI gets:

1. A merged summary of everything dropped (accumulated across trim cycles)
2. The active task label (most recent active goal - what is being worked on NOW)
3. The current todo/task state
4. Recent git activity (commits, working tree status)

With YaRN compression plus the recovery injection system, CLIO agents maintain continuity through context trimming. The system provides:
1. A merged summary of everything dropped (accumulated across trim cycles)
2. The active task label (most recent active goal - what is being worked on NOW)
3. The current todo/task state
4. Recent git activity (commits, working tree status)

---

## Long-Term Memory (LTM)

**Module:** `lib/CLIO/Memory/LongTerm.pm`  
**Storage:** `~/.clio/projects/<uuid>/ltm.json` (per project)

Long-Term Memory is CLIO's project-level knowledge base. It persists across all sessions and accumulates knowledge about your specific codebase and workflows.

### Project Data Isolation

CLIO stores all runtime data (sessions, LTM, memory, vault, logs) under a per-project
data directory at `~/.clio/projects/<uuid>/`, where `<uuid>` is a per-project identifier
stored in `.clio/project_uuid` at the project root.

- **First launch:** A UUID v4 is generated and written to `.clio/project_uuid`
- **Subsequent launches:** The UUID is read from `.clio/project_uuid`, giving a stable,
  repeatable directory path
- **Project moves:** Since the UUID file travels with the project, moving the project
  directory doesn't break data continuity
- **Migration:** On first launch with the new CLIO, existing `.clio/sessions/`,
  `.clio/ltm.json`, `.clio/memory/`, `.clio/vault/`, and `.clio/logs/` are automatically
  moved to the new location. The project tree stays clean of runtime data.

**What stays in the project `.clio/` directory:**
- `instructions.md` (user-authored)
- `skills.json`, `skills/` (user-authored)
- `devices.json` (user-authored)
- `project_uuid` (the UUID mapping file)

### What Gets Stored

| Type | Purpose | Example |
|------|---------|---------|
| **Discoveries** | Facts about the codebase | "CLIO uses CLIO::Util::JSON for all JSON encoding" |
| **Solutions** | Problem-fix pairs | "If streaming 400 errors occur, increase retry budget to 20" |
| **Patterns** | Coding conventions | "Always use atomic writes (temp + rename) for session files" |

Each entry includes:
- **Confidence score** (0.0-1.0) - Higher scores indicate well-verified knowledge
- **Timestamps** - When first discovered and last confirmed
- **Examples** - File paths demonstrating the pattern
- **Application count** - How many times a solution has been used

### Relevance-Based Injection into Dynamic User Context

LTM entries are NOT injected into the system prompt as a static dump.
Instead, `ContextBuilder::score_ltm` scores entries per-request against
the current user input, active task, and unresolved error state using
keyword overlap. Only entries meeting the relevance threshold
(score >= 5, or >= 3 for framework-meta memories when the user is
working on CLIO itself) are selected, capped at 5 entries maximum.

The selected entries are rendered as prose — with **[TRUSTED]** or
**[UNVERIFIED]** tier badges — into the dynamic userContext that is
prepended to the user message. Because the dynamic userContext already
churns every turn (active todos, compressed tail, context files),
adding relevant LTM causes no additional cache invalidation against
the stable system-prompt prefix.

This means an agent only sees LTM entries relevant to its current
question, not a blanket dump of everything ever learned. Stale memories
from previous, unrelated work are unlikely to match the current
query's keywords and won't be injected.

The injection includes:
- **Discoveries** - Facts about the codebase, tagged with trust tier
- **Problem Solutions** - Error/solution pairs with application counts
- **Code Patterns** - Verified conventions with example file paths
- **Workflows** - Sequences of steps with success rates
- **Failures** - What broke, the impact, and how to prevent it

Entries tagged [TRUSTED] have been corroborated by two or more
independent agent:session pairs (or manually promoted via `/memory
promote`). Entries tagged [UNVERIFIED] are single-source — verify
before acting on procedural patterns.

**Trust but Verify:** Check [TRUSTED] entries first, but validate
[UNVERIFIED] entries — especially procedural patterns ("always do X")
which bypass normal reasoning. After independently confirming an entry,
call `add_corroboration(...)` to
increment its corroboration count.

LTM scoring and injection can be disabled with `--no-ltm`, and the whole memory
store can be made read-only for a session with `--incognito`. See
[Incognito Mode](#incognito-mode) for which flag suppresses what.

### How Agents Learn

During a session, the AI adds new entries with the memory tools:

```text
# Discover a fact about the codebase
add_discovery(fact: "Config uses YAML not JSON", confidence: 0.9)

# Record a problem and its solution
add_solution(error: "Session save fails with permission denied",
    solution: "Check .clio/ directory ownership, must match current user",
    examples: ["lib/CLIO/Session/State.pm"])

# Document a coding pattern
add_pattern(pattern: "All file writes use atomic temp+rename pattern",
    confidence: 0.95,
    examples: ["lib/CLIO/Memory/LongTerm.pm", "lib/CLIO/Session/State.pm"])
```

Agents are instructed to add LTM entries when they discover something significant - a new pattern, a bug fix that could recur, or a fact about the codebase structure. This happens organically during normal work sessions.

### Corroboration Gate (Trust Tiers)

LTM entries have a trust tier system to defend against memory poisoning attacks. Every entry is tagged with a tier:

| Tier | Badge | Description |
|------|-------|-------------|
| **Unverified** | `[UNVERIFIED]` | Single-source entry, not yet corroborated. Ranking penalty (0.3x score multiplier so trusted entries sort above at equal lexical relevance), fast decay (30-day age-out), low confidence floor (0.7). |
| **Trusted** | `[TRUSTED]` | Corroborated by ≥2 independent sources (distinct agent:session pairs) OR manually promoted after verified outcome. Full score weight at injection, normal decay (90-day age-out), standard confidence floor (0.5). |

**Identity and source tracking.**

Every corroboration is stamped with a `source_agent` and `source_session` joined as `agent:session` (e.g. `main:sess_abc123`). CLIO sets these automatically at startup so the source key is meaningful rather than collapsing to `unknown:unknown`:

- `clio` (top-level process) sets `CLIO_AGENT_ID=main` and `CLIO_SESSION_ID=<session uuid>` after the session is created or loaded. A fresh `./clio --new` session therefore has a distinct `agent:session` key from a previous session, so cross-session corroboration works.
- `SubAgent.pm` (spawned sub-agents) sets `CLIO_AGENT_ID=<broker agent_id>` and `CLIO_SESSION_ID=<session uuid>`, giving each sub-agent its own identity distinct from the parent's `main`.
- The `memory_operations` tool and the `/memory corroborate` slash command both fall back to the active session's `session_id` and `agent_id` from context if the env vars are unset, so external scripts and tests still get a usable identity rather than silently disabling promotion.

`corroboration_sources` is the dedup key list on every LTM entry. Corroborations from the same `agent:session` pair never double-count, which is the sybil-resistance mechanism: a single agent cannot self-promote its own entries within a session.

**How corroboration works:**

```text
# Agent independently verifies an existing memory.
# Identity is auto-resolved from env vars / session context.
# Explicit source_agent/source_session are accepted ONLY when they
# match the runtime identity (CLIO_AGENT_ID/CLIO_SESSION_ID) —
# forged identities are rejected to prevent the model self-promoting
# by passing two different names:

add_corroboration(search_text: "Config uses YAML not JSON")
# The agent:session key is derived from CLIO_AGENT_ID/CLIO_SESSION_ID
# at the live entry point (clio or SubAgent), never from model-supplied
# arguments.
```

**When promotion happens automatically:**

- A parent + child agent corroborate the same entry (different `agent_id`).
- Two sessions of the same agent corroborate the same entry (different `session_id`).
- Two distinct top-level sessions corroborate the same entry across the user's day.

**When promotion does NOT happen automatically:**

- A single session re-corroborates (dedup silently drops it; the response carries `already_corroborated=1`).
- The agent:session pair cannot be resolved at all (env vars unset AND context lookup fails). This is the failure mode the `test_ltm_corroboration.pl` regression test pins down - in this case every corroboration collapses to `unknown:unknown` and the threshold can never be reached. Use the `/memory promote <search_text>` override or restart the session to recover.

**Trust but verify:** `[UNVERIFIED]` entries (especially procedural patterns like "always do X") should be validated before acting on them. Use `add_corroboration` when you independently confirm a memory, or `/memory promote <search_text>` after a verified successful outcome. The `/memory tier <search_text>` command shows the current tier, the corroboration count, and the recorded sources so you can audit why an entry is or isn't promoted.

**Content edits reset trust.** When `update_ltm` rewrites an entry's text, the tier is reset to `[UNVERIFIED]`, `corroboration_sources` is cleared, and `corroboration_count` is zeroed. A rewritten claim has not been independently verified — its new content should earn trust on its own merits, not inherit a badge from the old text.

### Pruning

Old or low-confidence entries are cleaned up to keep LTM focused:

```text
prune_ltm(max_age_days: 90, min_confidence: 0.3)
ltm_stats()  # Check current LTM size
```

The `/memory prune` command and the `prune_ltm` tool both call `LongTerm::prune`, which applies the same tier-differentiated age-out as `consolidate`: unverified entries age out at 30 days with a 0.7 confidence floor, while trusted entries survive to 90 days with a 0.5 floor. This ensures the user-facing cleanup command agrees with the automated consolidation pass.

### Atomic Persistence

LTM saves are atomic: data is written to a temporary file (with PID suffix to handle concurrent agents) and then renamed to the target path. This prevents corruption if a process is killed mid-write.

---

## Session-Level Store

**Module:** `lib/CLIO/Tools/MemoryOperations.pm`  
**Storage:** `~/.clio/projects/<uuid>/sessions/<session-id>/memory/<key>.json`

The session-level store is a simple key-value system for temporary notes, investigation findings, and working data. Unlike LTM (which accumulates project knowledge), the session store is for per-task scratch data that an agent needs to reference during a session.

**The store belongs to one session.** It is keyed on the session id, not the
project, so two sessions running in the same project never see each other's
keys. `store`, `retrieve`, `search`, `list`, and `delete` all resolve the
calling session's directory; none of them can reach another session's entry.

That boundary is the difference between a scratch pad and a leak. A store
keyed on the project alone lets a session that just started `list` a set of
keys it did not write, read notes about work it is not doing, and delete
another session's state - and every session in the project inherits whichever
working state the last one left behind.

Knowledge that is *meant* to cross sessions belongs in LTM, which is
project-scoped and has its own tools (`add_discovery`, `add_pattern`,
`add_solution`). Session memory is not a substitute for it, and nothing is
promoted out of a session automatically.

A call made with no session in context has no session memory and returns an
error. It does not fall back to a shared directory.

There is also no directory argument. The location is derived from the call's
session and nothing in the tool parameters can move it: an override would let
a model name another session's directory, or the config directory itself.

### How Agents Use It

Agents store working notes during complex investigations:

```text
# Store investigation findings
memory_store(key: "auth_bug_analysis",
    content: "Root cause: token refresh uses return inside eval, loses result")

# Retrieve later in the session
memory_retrieve(key: "auth_bug_analysis")

# Search across all stored memories
memory_search(query: "token refresh")

# List everything stored
memory_list()
```

### Operations

| Operation | Description |
|-----------|-------------|
| `store` | Write a key-value pair to the session's own memory directory |
| `retrieve` | Read a stored value by key |
| `search` | Find memories matching a keyword |
| `list` | List all stored memory keys |
| `delete` | Remove a stored memory |

The session-level store is also used for automatic checkpoints. Before context trimming events, CLIO writes a `session_progress.json` entry into the same per-session memory store, covering the current task state, recent tool calls, and iteration count. It is a normal memory entry, so `memory_retrieve(key: "session_progress")` and `memory_list()` reach it. After recovery, the agent retrieves that checkpoint to understand where it was. The checkpoint is per-session for the same reason the store is: concurrent sessions would otherwise overwrite each other's snapshot.

---

## Cross-Session Recall

**Operation:** `recall_sessions()`

Cross-session recall lets agents search through **all previous session transcripts** for relevant context. Knowledge isn't limited to what's in LTM - anything discussed in any previous session is searchable.

### How It Works

1. CLIO reads all session files from `~/.clio/projects/<uuid>/sessions/`, sorted newest-first
2. For each session (up to `max_sessions`), it loads the message history
3. Messages are scored against the search query using:
   - **Exact match boost** (+3) - Query appears verbatim in the message
   - **Keyword scoring** (+1 per keyword) - Individual words from the query found
   - **Density bonus** (+1.5) - High ratio of matching keywords to total content
   - **Title relevance** (+0.5) - Session name matches the query
4. Top results are returned with preview text

### Agent Usage

Agents use recall_sessions in several situations:

```text
# After context trimming - recover lost information
recall_sessions(query: "authentication refactor approach",
    max_sessions: 10,
    max_results: 5)

# Before starting work - check if similar work was done
recall_sessions(query: "worktree implementation")

# Understanding past decisions
recall_sessions(query: "why we chose atomic writes")
```

### After Context Recovery

When aggressive context trimming occurs, the recovery injection system tells agents to use `recall_sessions` to fill in gaps rather than re-reading handoff documentation. This is more efficient because recall_sessions returns targeted, relevant excerpts rather than entire documents.

---

## Context Management Pipeline

These memory components work together in a coordinated pipeline to keep the AI effective during long sessions.

### The Token Budget Challenge

AI models have a fixed context window (e.g., 128K tokens for Claude Sonnet, 200K for Claude Opus). A long session with many tool calls can easily exceed this. CLIO's context management prevents overflow without losing critical information.

### The Role-Based History Pipeline

The history the model sees is built by three layers:

```text
Layer 1: PromptBuilder
  Loads the active system prompt (default.md or chat.md), inserts the
  dynamic tools section, the installed-skills catalog, and the user
  profile section. Plugin instructions and the puppeteer topology are
  appended if present. This is the [0] cache-stable prefix anchor.

Layer 2: ContextBuilder (the projection)
  Walks the role-based history, picks the anchor turn (first
  substantive user message, >=50 chars) and the 1-2 most recent
  complete turns, scores LTM entries against the current request,
  collapses identical-tool-call continuation turns, and renders the
  structured fields (active task, active todos, unresolved state,
  relevant memory, environment, context files) into a projection
  hashref.

Layer 3: WorkflowOrchestrator
  Pushes system_prompt, then anchor+recent as role-based messages,
  then renders the projection's dynamic fields as one trailing
  system message (the dynamic userContext), then appends the
  current user_input. The result is the messages array sent to
  the API.
```

### Two Trim Layers (not three)

```text
Stage 1: Proactive Trim (before API call, every iteration after the first)
  WorkflowOrchestrator calls validate_and_truncate on @messages
  when iteration > 1.
  trim_with_noise_dropping strips reasoning_content (DeepSeek,
  Anthropic native, OpenAI o-series, MiniMax reasoning_details,
  Anthropic reasoning_blocks) from old assistant messages first -
  the model produced it once and doesn't need to see it again.
  Then _role_based_tail_walk drops oldest messages while protecting
  the system_prompt, dynamic userContext, current user_input,
  and tool_call/tool_result pairs.

Stage 2: Reactive Trim (after API token_limit_exceeded)
  validate_and_truncate on the oversized @messages, same code path
  as the proactive trim. Single-pass; the proactive trim keeps the
  array trim enough that reactive drops are small.

There is no third "validation" stage. The earlier design had a
separate stage that XML-parsed the messageHistory block, but the
role-based history refactor made that obsolete - the trim path is
generic over the messages array and works for any provider's wire
format.
```

### Compression (Compressed Tail)

When `ContextBuilder::_select_turns` drops turns that don't fit
the budget, the dropped turns are summarized into a `# Earlier
work` section that appears at the top of the dynamic userContext
system message.

The current implementation concatenates user/assistant text from
each dropped turn (`User: <200 chars>. Assistant: <200 chars>.`
joined with ` / `). It is NOT YaRN-compressed prose. For long
sessions dominated by short continuation turns this section can
be mostly noise - see `scratch/optimize.md` "What gets dropped"
for the design intent. A real compression pass (YaRN's
`_compress_dropped_for_recovery`) is planned.

### Anchor Recovery

When `state->{history}` has been trimmed past the original
substantive user message, `ContextBuilder::_select_turns` falls
back to `YaRN::recover_substantive_task`, which walks the durable
YaRN thread (never trimmed) and returns the oldest substantive
user message. The recovered text is sanitized and synthesized into
a one-message synthetic anchor turn so the model still sees the
original task even after extreme state trimming.

### Token Estimation

**Module:** `lib/CLIO/Memory/TokenEstimator.pm`

Token estimation uses a character-to-token ratio that starts at a conservative default and **learns from actual API responses**. Each streaming response with real usage data updates the ratio, making estimates more accurate over time.

Three properties of the learning path matter:

- **Coverage.** The ratio is measured against the whole prompt the provider counted: message text, tool-call JSON, and the tool definitions sent with the request. Tool definitions are not part of the message array, so leaving them out reads the ratio low by the tool share and inflates every later estimate.
- **Weighting.** An observation moves the ratio by `tokens / (tokens + TOKEN_RATIO_PRIOR_SAMPLE)`. A full prompt sets it; a short reply barely nudges it. A fixed step needed roughly fifteen requests to converge, which meant a session's first turns were estimated with another model's ratio.
- **Bounds.** The ratio is clamped to `TOKEN_RATIO_MIN..TOKEN_RATIO_MAX` (`CLIO::Core::Defaults`), wide enough to accept what a real model produces. A ceiling below the true ratio is not conservative protection: it over-estimates every prompt permanently, so the trim fires early and often.

The learned ratio is critical - an inaccurate ratio means proactive trimming either fires too aggressively (wasting context) or too late (causing API rejections).

### Trim Target

The proactive trim drops whole messages from the oldest end of the array. The provider's cached prefix therefore ends at the first dropped message, and the next request re-prefills every message that survived - so a trim costs one full prompt of prefill.

Trimming *until the array fits* reclaims almost nothing: on a measured 8.5-hour session, each trim reclaimed a median 0.5% of the context window, so a trim fired every 3 turns and 88% of all prefill time was re-reading the same prefix.

`CONTEXT_TRIM_TARGET` (`CLIO::Core::Defaults`, 0.75) makes a triggered trim land on a fraction of the prompt budget instead of on the limit. The conversation then grows for many turns before the next trim. On the same session's growth sequence, the change turns dozens of trims into two or three.

Two behaviours are deliberate:

- The target is a landing point, not a trigger. A conversation above the target but still inside the budget is not trimmed.
- When the pinned messages alone exceed the target (a system prompt larger than the reduced budget, or a very small context window), the walk falls back to trimming toward the hard limit so there is still something to drop.

The `<thread_summary>` of dropped messages is folded in after the cut, so the finished array can sit slightly above the target. The headroom the target buys absorbs it.

The cost is that each trim drops more at once, so a single event compresses more of the conversation into one summary. The summary is bounded - it keeps the original request, a bounded set of recent user requests, decisions and unresolved items, not the transcript - so the detail of any individual dropped turn is gone either way. Trimming rarely and deeply is the cheaper side of that trade because each summary pass is itself lossy: successive shallow trims re-summarize the carried summary every few turns, so frequent trimming accumulates loss faster than one deeper cut does.

The walk does not modify the array it is given. Messages it keeps retain their identity so the provider's cache stays warm for the unchanged prefix; only the message that receives the summary is copied. Without that, a second validation of the same array saw a summary that was not in its input and trimmed to a different point - two answers for one request, and a cache miss each time.

### What Gets Preserved During Trimming

When messages must be dropped, CLIO prioritizes keeping:

1. **System prompt** (`messages[0]`) — never dropped; protects the cache-stable prefix anchor.
2. **Anchor turn** — the first substantive user message, even if it pushes the budget over. If it does, the proactive trim yields and the reactive trim fires.
3. **Dynamic userContext system message** — never dropped. The model needs the active task, todos, and relevant memory references regardless of how aggressive the trim is. Without this protection, long sessions lose the model's current focus when budget pressure hits.
4. **Current turn's user input** — never dropped. The model has to know what the user just asked.
5. **Recent tool exchanges** — newest first within the recent-turn range.
6. **Tool call/result pairs** — kept together, never orphaned.

Note on task continuity: the **anchor turn** is the first substantive user message, kept verbatim so long-task history survives trimming. This is independent of the **active task label** above, which tracks the most recent active goal and is meant to be live. The anchor protects history; the active task label signals current focus. The two rules are intentionally different - long sessions with multiple task transitions keep the original task visible in the anchor while the active task label moves to whatever the user is working on right now.

---

## Data Layout

All memory data is stored in `~/.clio/projects/<uuid>/` (where `<uuid>` is read from `.clio/project_uuid` in your project root). User-authored files stay in the project's `.clio/` directory:

```text
~/.clio/projects/<uuid>/
  ltm.json                          # Long-Term Memory (project knowledge)
  memory/                           # Legacy shared store; no longer read or
                                    # written by memory_* tools and not
                                    # migrated - session memory lives under
                                    # each session (see below). Move a note you
                                    # still need by hand.
  sessions/
    <session-id>.json               # Full session state (history, STM, YaRN, billing)
    <session-id>/
      memory/
        session_progress.json       # Checkpoint written before trim events
        <key>.json                  # Session-level key-value pairs (private)
      tool_results/                 # Large tool results spilled to disk

<project>/.clio/                    # Project-local (user-authored, stays here)
  instructions.md                   # Custom instructions
  skills.json                       # Project-scoped skills
  skills/                           # Freeform skill files
  project_uuid                      # Stable project identifier
```

### Session File Format

Each session JSON file contains:

| Field | Content |
|-------|---------|
| `history` | Complete message array (all roles) |
| `stm` | Short-term memory state |
| `yarn` | YaRN thread archive |
| `billing` | Token usage records per request |
| `working_directory` | Where the session was started |
| `session_name` | Human-readable session name |
| `created_at` | Session creation timestamp |

### LTM File Format

The `~/.clio/projects/<uuid>/ltm.json` file contains:

```json
{
  "patterns": {
    "discoveries": [...],
    "problem_solutions": [...],
    "code_patterns": [...],
    "workflows": [...],
    "failures": [...],
    "context_rules": [...]
  },
  "metadata": {
    "created": "timestamp",
    "last_updated": "timestamp",
    "version": "1.0"
  }
}
```

---

## User Commands

### Memory Commands

| Command | What It Does |
|---------|-------------|
| `/memory list` | Show stored session memories |
| `/memory search <query>` | Search memory by keyword |
| `/memory stats` | LTM statistics (entry counts, ages) |
| `/memory prune` | Clean up old/low-confidence LTM entries |
| `/memory corroborate <search_text>` | Add corroboration to an LTM entry (auto-promotes to TRUSTED at 2+ distinct agent:session pairs) |
| `/memory promote <search_text>` | Manually promote an entry to TRUSTED tier (unconditional override; use after verified outcome) |
| `/memory tier <search_text>` | Show the trust tier, corroboration count, and recorded sources of an LTM entry |

### Session Commands

| Command | What It Does |
|---------|-------------|
| `/session show` | Current session info and usage |
| `/session list` | All saved sessions |
| `/session switch <id>` | Resume a previous session |
| `/session trim [days]` | Delete sessions older than N days in this project |
| `/session export <path>` | Export session to self-contained HTML |

Session memory lives inside its session's directory, so pruning a session
removes its memory with it. Anything that should outlive a session belongs in
LTM instead.

---

## Design Principles

### Preserved in Compressed Form

Messages trimmed from the active context are preserved in YaRN threads and session history. While the original detail is compressed into summaries, the compressed record remains available on disk and can be searched via recall_sessions.

### Accumulated Knowledge

When an agent discovers something about your codebase - a coding convention, a bug fix pattern, a module relationship - it stores it in LTM. Future sessions can benefit from that accumulated knowledge, reducing redundant investigation.

### Graceful Degradation

When context limits are hit, CLIO doesn't crash or lose track. It compresses what was lost into a summary, preserves the most important context, and injects recovery information. The AI continues working with reduced but coherent context.

### Atomic Writes

All persistent storage (LTM, sessions, memory) uses atomic write patterns (temp file + rename) to prevent corruption from process kills or concurrent access. LTM writes use PID-suffixed temp files to handle multiple agents working in the same project.

---

## How Agents Use Memory in Practice

The memory system isn't just infrastructure - it's actively used by agents throughout their work. Here's how the pieces come together in a typical session:

### Session Start

1. **LTM relevance scoring** - LTM entries are loaded and scored against the
   first user query using keyword overlap. Relevant entries (with tier
   badges) are injected into the dynamic userContext before the agent
   starts work. Uncorroborated [UNVERIFIED] entries get a 0.3x scoring
   penalty so they rank below [TRUSTED] entries.
2. If resuming a session, YaRN threads and STM are restored from the session file
3. Session goals are restored from the session file and injected as active todos

### During Work

1. **Tool calls** - Every file read, command executed, and search performed is recorded in STM, YaRN, and session history
2. **Investigation notes** - Agents store findings in the session-level store for reference later
3. **Learning** - When agents discover new patterns or solve novel problems, they add entries to LTM
4. **Todo tracking** - Task state is maintained through the todo_operations tool, providing structure that survives context trims

### When Context Gets Full

1. **Proactive trim** fires when the estimated prompt exceeds the model's prompt budget (context window minus the output reserve and an estimation buffer)
2. The walk drops oldest messages until the array reaches `CONTEXT_TRIM_TARGET` of that budget - see [Trim Target](#trim-target)
3. Dropped messages are compressed via YaRN into a summary
4. The summary is folded into the last user message so the AI knows what was dropped
5. A progress checkpoint is written to the session's own memory store (`sessions/<session-id>/memory/session_progress.json`)

### After Context Recovery

The recovery injection tells the agent:
1. Check LTM entries already in the dynamic userContext
2. Use `recall_sessions` to search past sessions for specific information
3. Retrieve the `session_progress` checkpoint with `memory_retrieve` for task state
4. Use git log and todo state to understand current progress
5. **Do NOT** read handoff documentation (which would waste the newly freed context space)

### Between Sessions

1. LTM persists with all accumulated knowledge
2. Session files contain the complete conversation archive
3. Session-level memories in `sessions/<session-id>/memory/` remain available to the session that wrote them; they are not shared with other sessions in the project
4. Next session: LTM relevance scoring runs on the first query and
    injects matching entries into the dynamic userContext

---

## Privacy and Control

### Incognito Mode

Running CLIO with `--incognito` gives a session that reads nothing from project
memory and writes no conversation data:

- No LTM relevance scoring - no entries are injected into the dynamic userContext
- No memory writes - the LTM file is not written, by the session, by the memory
  tools, or by consolidation
- No session saving - the session cannot be resumed afterwards
- No log files - tool operations and process stats are not recorded
- No user profile injection
- No project instructions (`.clio/instructions.md`, `AGENTS.md`)
- No puppeteer topology block

The session still has a working LTM object in memory, so the memory tools
report success; the writes are dropped rather than failing. This is what makes
`--incognito` the right flag for embedding CLIO inside another program: the host
owns persistence and CLIO leaves no conversation data behind.

Two project-identity files are still created on first run in a directory, and
are not suppressed, because they are how PathResolver maps a checkout to its
config namespace:

- `<project>/.clio/project_uuid` - a random UUID, no user content
- `~/.clio/projects/<uuid>/project_root` - the project's absolute path

Neither contains conversation, memory, or credential data. Everything that
records what you actually said or did is suppressed.

```bash
clio --incognito --new                                    # clean audit session
clio --chat --enable none --prompt pirate --incognito     # persona, nothing written
```

### No-LTM Mode

Running with `--no-ltm` skips LTM relevance scoring and injection
while keeping session persistence. No entries are scored or rendered
into the dynamic userContext. Useful when you want a fresh perspective
without accumulated assumptions.

`--no-ltm` is an injection switch, not a privacy switch. Memory tool calls still
write to the LTM file, and the session is still saved. Use `--incognito` when
the requirement is that nothing is written.

### Granular Persistence Flags

The stores are independent, so they have separate flags:

| Flag | Session file | LTM file | Log files |
|------|--------------|----------|-----------|
| (none) | written | written | written |
| `--no-session-save` | not written | written | written |
| `--no-log` | written | written | not written |
| `--incognito` | not written | not written | not written |

`--no-log` suppresses the two log writers only. `/stats` keeps working, because
process stats are tracked in memory and the flag suppresses the file write, not
the measurement.

A session started with `--no-session-save` or `--incognito` cannot be resumed,
since there is nothing to resume from.

### Data Location

All memory data lives in the project's `.clio/` directory (gitignored by default). Nothing is sent to external services - memory is purely local. The only data that leaves your machine is the conversation context sent to the AI provider for each API call.
