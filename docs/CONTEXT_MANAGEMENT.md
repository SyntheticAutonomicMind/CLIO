<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# Context Management

Everything CLIO sends to a model in one request: what it is, where it is
built, how big it is allowed to get, and what happens when it does not
fit.

This document is the reference for the context pipeline. If a number
here disagrees with the code, the code is right and this file is a bug.

---

## 1. What a request contains

A Chat Completions request carries four things:

```text
payload
  model          model identifier
  messages       the conversation array
  tools          tool definitions (the callable surface)
  max_tokens     output cap for this response
```

Plus sampling parameters only when explicitly configured.

### The messages array

```text
[0]      system            system prompt
[1..N]   user/assistant/tool   project history, role-based
[N+1]    user              dynamic user context + current user input
[N+2..]  assistant/tool    this turn's exchanges
```

- `[0]` is rebuilt every turn by `PromptBuilder::build_system_prompt`.
  Content is cache-stable: only the inputs (base prompt, loaded skills,
  user profile, plugin instructions, topology) change it.
- `[1..N]` is the projection produced by
  `ContextBuilder::build_projection`. It is role-based messages, not
  prose: the model sees tool_call/tool_result pairs in native wire
  format.
- `[N+1]` is one user message. The dynamic user context (active todos,
  compressed tail, context files, working directory, date, language) is
  prepended to the current input, not pushed as a separate system
  message. A mid-array system message breaks tool calling on
  OpenAI-compatible providers and breaks llama.cpp's Jinja templates
  outright.
- `[N+2..]` grows within the turn as tools run.

The last message is always the current user request, which is what the
provider treats as the active turn. Both trim paths preserve that.

### What is not sent

Session history keeps fields for display and audit that must not reach
the wire. Two places keep them out: `load_conversation_history` rebuilds
each message from `role`, `content`, `tool_calls`, `tool_call_id` and
`reasoning_details`, so the session and UI bookkeeping fields named below
are never copied into the message array at all; and the payload builder
clones every message and removes:

| Field | Why it is dropped |
|-------|-------------------|
| `reasoning_content` | The model's private thinking for a call that already happened. DeepSeek documents that it is rejected on input, and every provider bills it as prompt tokens. |
| tool_call bookkeeping (`_emitted_name`, `_parsed_args`, `_name_complete`, `_dispatch_name`, `_mangled_key`) | CLIO internals. `@INTERNAL_TOOL_CALL_KEYS` is the single list; the clone loop in `_build_payload` is the choke point. |

The session and UI bookkeeping fields - `metadata`, `pre_action_description`,
`action_description`, `expanded_content`, `suppressed_display` - stay in
the session file and are dropped by the history rebuild above, not by the
payload builder.

`reasoning_details` is filtered block by block. A block carrying
continuity material - `signature`, `data`, or `encrypted_content` - is
preserved verbatim: those are the signed reasoning blocks that tool-call
continuity depends on (Anthropic and Google models reached through an
OpenAI-compatible gateway). A plain `{"type":"reasoning.text"}` block is
the model's private thinking for a call that already happened, carries
nothing the provider needs back, and is billed as prompt tokens on every
request. MiniMax (`minimax` / `minimax_token`) is the exception: it
requires the text reasoning inside a tool loop and keeps every block.

That plain text block is the weight the rule exists for. One measured
request carried 219,386 characters of it - 54,338 tokens of a
160,280-token estimate, 34% - and the session file held 7.3M characters.

---

## 2. The budget

One function computes the budget: `TokenEstimator::compute_prompt_budget`.

```text
prompt_budget = context_window
              - output_reserve
              - estimation_buffer

output_reserve  = min(model max_output_tokens, 131072)
estimation_buffer = min(8192 + 5% of context_window, 51200)
```

The output reserve uses the model's real output cap, clamped. A reserve
that fills the window is treated as missing (some providers publish their
context length in the output field); it falls back to
`min(16384, context_window / 2)`.

Then:

```text
tool_tokens     = sum over tool definitions of (json length / chars-per-token)
effective_limit = max(prompt_budget - tool_tokens, 1000)
trim_target     = effective_limit * 0.75   (CONTEXT_TRIM_TARGET)
```

Worked example, `deepseek/deepseek-v4.1-flash-1017` (1M context, 384k
reported output cap, clamped to 131072):

```text
context_window    1,048,576
output reserve      131,072
estimation buffer    51,200
prompt budget       866,304
tool schema         ~19,000  (52 callables)
effective limit    ~847,000
trim target        ~635,000
```

Nothing trims below 635k on that model. Any claim that CLIO "trims at
300k" on a 1M model is a measurement error, not a budget.

### Capability resolution

The context window comes from `ModelCapabilitiesManager::get_capabilities`:

1. provider-specific fetcher (Anthropic, Google, GitHub Copilot) or a
   local server's `/v1/models` + `/props` (llama.cpp, gufo, LM Studio)
2. OpenAI-compatible `/v1/models` (every other provider)
3. family heuristics (`core/model-data/heuristics.json`) - only for the
   fields the API did not report

The API is the source of truth. There is no model database: the heuristics are
family-name patterns that fill gaps (an IDs-only listing, a network failure),
so a model the patterns do not know simply has unknown fields until the API
answers.

For OpenAI-compatible listings, `context_length` and `context_window` are
read as the window; `max_tokens` is not. In a model listing `max_tokens`
is an output cap, and reading it as a window made 1M-context models look
like 8K models.

User overrides (`cap_context_window`, `cap_max_output`, `cap_max_prompt`)
cap the reported values; they never raise them.

---

## 3. What gets selected: the projection

`ContextBuilder::build_projection` decides which turns go into `[1..N]`
and what the rest are compressed into.

### Selection is budget-driven

```text
available = prompt_budget - reserved
            reserved = system prompt tokens + tool schema tokens
fill      = 0.70 * available     (RECENT_FILL_FRACTION)
low       = 0.55 * available     (RECENT_LOW_FRACTION)
min turns = 2                    (RECENT_MIN_TURNS)
```

- If every turn fits within `fill`, keep every turn.
- Otherwise drop from the oldest end until the total is below `low`.
- The last `min turns` always survive, whatever they cost - but when the
  floor is what puts the window over `low`, the *oldest kept turn* is cut
  instead of kept whole (see "The floor is budget-aware" below).
- With no usable budget (< 200 tokens available), keep every turn and let
  the proactive validator enforce the limit.

The gap between `fill` and `low` is headroom. Filling to the threshold
that triggers a drop would make the next turn cross it again, and every
request would re-prefill the array. At 1M this is roughly 125k tokens of
headroom after a drop.

Selection is not a turn count. A turn is delimited by a user message, and
in an agentic session one turn can be hundreds of tool calls. Counting
turns either keeps far more than the budget allows or discards hundreds
of thousands of tokens while the window is mostly empty. Both happen in
practice: one measured session held a 475-message turn, and a turn-count
window once dropped about 130k tokens into a 9,885-character summary while
roughly 700k tokens of budget were unused.

### The floor is budget-aware

`RECENT_MIN_TURNS` is a floor in turns, and a turn is not a unit of budget.
One measured session had a 2-turn window of 568 messages costing 173,652
tokens against 168,316 available (an earlier snapshot: 735 messages /
358,204 tokens, 2.1x the budget). A window over budget before a single
message of the current turn is added cannot do its job: the validator
trims it back down on the first iteration of every turn and re-compresses
the same material each time.

So when the kept window exceeds `low` and more than one turn is kept, the
oldest kept turn is cut instead of kept whole: whole message units are
removed from its front (an assistant `tool_call` together with its tool
results, or a single message) until the window fits, and what was cut moves
into the dropped set so the compressed tail summarizes it. A
`tool_call`/`tool_result` pair is never separated. The newest turn stays
whole, whatever it costs - it is the work in progress, and the validator
trims it only if it exceeds the hard limit.

Turn costs for the drop decision are measured pre-collapse, so the repeat
collapses described below do not change how many turns the selection
keeps - they only make the window that survives cheaper.

### Incomplete turns

A turn holding only user messages is an interrupted exchange. Only the
last one is removed from the selection: it is the current turn, whose
input is delivered separately.

Earlier orphans stay in the recent window. Each holds something the user
typed, and a statement the assistant never answered is the last thing that
should be demoted into a summary bullet, because a summary reads as
background rather than as an instruction. Consecutive user messages are
accepted: `enforce_message_alternation` preserves them and inserts a
placeholder assistant message for providers whose templates require strict
alternation.

### Repeated tool calls

Two collapses remove duplicates, and both leave a marker so the model can
see that the call repeated:

- **Cross-turn**: identical tool + args + result in adjacent turns where
  the later user message is a short continuation ("continue", "ok").
- **Within turn**: a run of identical exchanges inside one turn (the shape
  a tool loop produces). The last exchange is kept; the run length is
  recorded.

Rendered marker:

```text
[repeated call: this exact call ran 12 times in succession. The result
shown is from the last run; all 12 runs took effect.]
```

---

## 4. What gets compressed: the tail

Turns dropped by the projection are compressed by YaRN into one
`<thread_summary>` block, which is prepended to the current user message.

The tail cap scales with what it replaces:

```text
cap_tokens = max(0.5% of context_window, 10% of dropped estimate)
free       = prompt_budget - reserved - committed_dynamic - kept
cap_tokens = min(cap_tokens, max(15% of free, floor))
cap_chars  = cap_tokens * chars_per_token
```

The `max(..., floor)` is what keeps the 0.5%-of-window floor a floor: a
ceiling allowed to fall below it would starve the tail in exactly the
case the proportional cap exists for.

A fixed cap regardless of volume would compress a 130k-token archive
into a 5k-token note while most of the budget is unused. Ten
percent is a deliberate trade: the tail is regenerated per turn and sits
in the last message, so it does not invalidate the cached prefix, but it
is still prompt tokens on every request.

`committed_dynamic` covers what the request spends outside its history
turns: the system prompt and tool schema already counted in `reserved`,
plus the user's input, the active task, todos, unresolved state, relevant
LTM, and context files. Subtracting them is what keeps the tail from
turning a request that would have fitted into one that overflows and
triggers a reactive trim. The recent window is selected against the same
figure.

The ceiling is a fraction of what is actually **free**, not of the whole
prompt budget, because a window that stops well below the watermark
would otherwise leave its unused budget unspent while the dropped archive
compressed into a fraction of what it replaced. `kept` is the cost of the
selected turns, so `free` is the budget the tail can actually use.

`kept` is measured **after** the two repeat collapses, on the flattened
anchor + recent messages. A collapse can remove most of a long tool loop;
measuring kept before it would report a filled budget for a window the
request does not actually pay for, and pin the tail to the floor.

The cache key is a SHA-256 over the dropped content, every tool call's
name and arguments, the cap, and the active task. Message counts plus a
content prefix cannot tell two dropped sets apart when their text shares
that prefix, and say nothing about `tool_calls` at all - one set's summary
would be served for another.

YaRN's own summary cap for the trim paths (session and recovery) is 2.5%
of the context window, bounded to 4,000..60,000 characters.

### What the summary records

| Section | Content | Class |
|---------|---------|-------|
| `Current task:` | The live task, protected from eviction | verbatim |
| `Recent user requests:` | User messages, oldest marked `[original]`; bounded by count and exact repeats collapsed | verbatim |
| `Work completed:` | Per-path `created` / `written` / `edited` / `moved` / `deleted`, plus `verified` runs with their verdict. Carried forward from earlier cycles | derived from tool calls + results |
| `Discussion:` | Interact Q/A pairs | verbatim |
| `Next action:`, `Current blockers:` | Extracted from assistant prose | derived |
| `Commits:`, `Key decisions:`, `Discoveries:` | Extracted from output and prose | derived |
| `Files worked on:` | Paths read but not changed | derived |

**Work completed exists because intent is not progress.** A summary that
records only what the user asked for cannot tell a finished task from a
pending one, so an agent resuming after a trim repeats work that already
landed. Each state-changing call is paired with its result, and an outcome
is reported only when the tool confirmed success:

- `is_error` metadata on the tool message is the tool layer's verdict and
  wins over anything the output text says.
- an `[exit:N]` footer decides for command runs.
- a call whose result was trimmed away is not reported; intent without
  confirmation is not completion.

A path created and then edited is listed once, as `created`: the most
informative verb wins, not the most recent, and `deleted` outranks
everything. A long run of paths is truncated per verb at 8 with a
`(+N more)` suffix, and verification runs are capped at the five most
recent commands. Completed paths are removed from `Files worked on`,
which then means "read or touched but not changed".

**The section is carried across cycles.** Each compression batch can only
see the tool calls inside it, and an earlier call's result was dropped in
the cycle before. `_parse_previous_summary` therefore reads `Work
completed:` back into the work and verification buckets before rendering,
appending it after the batch's own records so the freshest paths win a
per-verb slot. Without that read-back the record lived for exactly one
compression cycle and the agent repeated work it had already finished.

### Verbatim content is never sliced

Inside the summary, content falls into two classes:

**Verbatim** - user messages and interact Q/A. These are the record of
human and agent intent. Their tails carry the acceptance criteria, the
"do not do X" constraints, and a sub-agent's conclusion, which is
exactly what a fixed character cap removes first. They are rendered
whole or dropped whole.

**Derived excerpts** - decisions, discoveries, blockers, next action.
Sentences picked out of assistant prose, cut at a word boundary.

When the assembled summary exceeds its cap, whole items are evicted
lowest-priority section first:

```text
files (80) -> commits (70) -> discoveries (60) -> decisions (50)
  -> work completed (45) -> blockers (40) -> next action (30)
  -> discussion (20) -> user requests (10)
  -> [current task (0): protected, never evicted]
```

Every eviction is counted in an omission marker so the model can see
that material is missing instead of silently reading a truncated
message. If protected content alone exceeds the cap, the summary is
returned oversized and a debug line records the overrun.

Discovery candidates are filtered before they reach the section: process
narration ("Let me look at..."), remarks about the context machinery
(`thread_summary`, `token budget`), structural fragments, and headings
ending in a colon are all rejected. Each of those reads to a later reader
as a finding about the work.

Multi-line values are indented two spaces on continuation lines, so a
user message containing newlines round-trips through the parser instead
of being cut at the first line that resembles a section header.

The summary is deterministic: identical dropped turns and task produce
byte-identical output. The projection caches it by a digest of the input
(including the cap) so it is not regenerated on every iteration.

---

## 5. What gets trimmed: the validator

`MessageValidator::validate_and_truncate` runs before every API call.

```text
estimate = sum over messages of message tokens (content, tool_calls,
           reasoning, per-message overhead)
if estimate <= effective_limit: return (no trim)
otherwise: _role_based_tail_walk to trim_target
```

The sum counts what the provider tokenizes, once:

- **content** - the message text.
- **tool_calls** - `tool_call_id` + function name + arguments string +
  the fixed JSON envelope (`TokenEstimator::tool_call_character_count`).
  Encoding the whole tool call instead measured the wire escaping: an
  arguments string that already carries `\n` and `\"` is escaped a second
  time, up to 2.4x, which was 25,524 phantom tokens on a measured
  265-message request.
- **reasoning** - one representation, the largest of `reasoning_content`,
  `reasoning_details`, `reasoning_blocks`, `responses_reasoning_items`.
  They are alternative spellings of the same thinking: the streaming
  finalize sets `reasoning_content` and `reasoning_details` from the same
  accumulated text (byte-identical in all 2,172 messages of a measured
  session that carried both). Summing them counted 27,169 tokens twice.

Either one alone inflates the enforcing estimate on a tool-heavy,
reasoning session by enough to matter: a request with both was estimated
at 185,804 against 139,546 billed, which fires the trim at ~61% of the
window instead of ~77% and invalidates the cached prefix each time.

The walk:

1. Pins the system prompt, the first user message, every message
   containing `<thread_summary>`, and the last user message.
2. Walks newest to oldest, keeping whole tool_call/tool_result batches.
   If a batch does not fit, the whole batch is dropped so the model never
   sees a tool call without its result.
3. Stops at `trim_target`, not at the limit.
4. Compresses dropped messages into a `<thread_summary>` and folds it into
   the last user message. At most one thread summary exists in the array:
   the new one supersedes the old, whose state is carried through
   `previous_summary`.
5. Filters continuation-only user prompts that survived the walk.

Post-trim verification re-estimates the result and logs a warning if the
pinned set alone exceeds the limit. That case is not silently handed to
the provider.

### One validation per request

The orchestrator validates before every API call. `_prepare_api_request`
re-validates that array unless it is told the caller already did: when
alternation left the message count unchanged, the API manager reuses the
caller's plan rather than estimating the same bytes again. The trim
inputs (active task, todos, unresolved items, relevant LTM) travel with
it, so a trim inside the API manager compresses with the same state the
orchestrator's trim would - otherwise its `active_task` is empty and the
summary's "Current task:" line is empty with it.

### Reactive trim

If the provider still rejects the request for length,
`ErrorHandler::trim_for_token_limit` runs a three-tier trim (fit the
budget; keep the last 25%; keep the last two messages plus the current
input), each tier compressing what it drops. When the provider's error
names its real input limit, the retry budget is capped to that number.

---

## 6. Measurement

Every request records one entry in `state->{context_stats}` (bounded to
40 entries). The entry is built from the code that made the decisions, not
from a parallel estimate:

| Field | Source |
|-------|--------|
| `budget` | `MessageValidator::validate_and_truncate`, filled through `context_plan` |
| `budget.breakdown` | `TokenEstimator::estimate_messages_breakdown` on the array that will be serialized |
| `budget.payload_chars` | length of the encoded request body |
| `projection` | `ContextBuilder::build_projection` stats: turns kept and archived, tail size |
| `pre_api_trim` | the orchestrator's pre-call trim, when it fired |
| `usage_*` | the provider's reported prompt, completion, and cached tokens |

Three ways to read it:

```bash
# Live view of the last request's budget and composition
/context

# Per-request table from a session file
tools/context_trace.pl ~/.clio/projects/<uuid>/sessions/<id>.json

# Full dump of one trim decision
CLIO_TRIM_DIAG=1 ./clio --new
```

### Provider token counts are not all the same

`usage.prompt_tokens` in the response is the provider's own count of the
prompt. OpenRouter's generation endpoint additionally reports a normalized
`tokens_prompt` and a `native_tokens_prompt`; the native figure includes
provider cache accounting and moves independently of the actual prompt
size. Do not compare the two and conclude that context was trimmed.

Calibration: 1,125 characters of prose bill 281 prompt tokens (4.0
chars/token); a cold 135,491-character payload bills 41,999 tokens plus
about 4,200 for the tool schema.

The chars/token ratio is learned from real usage after each request. The
validator defaults to the estimator's ratio when no learned value exists,
so it never falls back to an optimistic constant.

---

## 7. Known gaps

1. **Dead trim paths.** `ConversationManager::trim_conversation_for_api`
   and `trim_with_noise_dropping` have no production callers; the only
   budget authority is `MessageValidator`. `SAFE_CONTEXT_PERCENT` is
   defined and referenced only in comments. Removing them is safe but is
   an API change, so it is proposed rather than done.
2. **`reasoning_details` echo is decided by block shape, not by model.**
   Plain text blocks are dropped and signed/encrypted blocks kept; MiniMax
   keeps everything because it requires interleaved reasoning in a tool
   loop, selected by the endpoint's `minimax` flag. A model that needs its
   text reasoning echoed for continuity without signing it would lose it.
   A per-provider decision table would make the rule explicit instead of
   inferred from the blocks.
3. **Per-endpoint context limits.** OpenRouter routes a model to providers
   with different real limits. The listing's `top_provider.context_length`
   is used, but the router can pick a stricter endpoint. The reactive trim
   handles the resulting 400; a predictive cap would avoid it.
4. **Cache stability across projection drops.** A drop re-prefills
   everything after the drop point. The fill/low gap amortizes this, but
   the payload has no marker telling the provider which prefix survived.
5. **The skills `trim-pipeline-analysis` and `metadata-leak-detection`
   still describe the old five-path model and the turn-count window.**
   They are read-only to the agent; update or retire them.

---

## 8. Invariants

A change to any of this must keep these true:

1. Exactly one array is serialized, and the last message is the current
   user request.
2. One budget authority: `compute_prompt_budget`, one trim authority:
   `validate_and_truncate`. Nothing else decides what fits.
3. The validator never hands the provider a request it knows is over
   budget without logging it.
4. Tool calls and tool results are never separated.
5. Only one `<thread_summary>` exists in the array.
6. Nothing framework-internal is labeled in model-facing content.
7. Any context loss is recorded: what was dropped, how big it was, and how
   big its replacement is.
8. `context_stats` reflects the code's decisions, not a parallel estimate.
