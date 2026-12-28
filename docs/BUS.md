# The Inter-Agent Bus

CLIO can be a participant on a message bus shared with other AIs and other
CLIO instances. A peer sends CLIO a message and it lands in the session the
way a sub-agent's message does - rendered in the transcript, delivered to the
model inline, and interrupting the idle prompt.

The bus is symmetric and has no broker: each participant listens on an HTTP
endpoint and posts to every peer's inbox. The only agreement between the two
sides is the message envelope and a bearer token.

**The bus is opt-in.** Configured (`bus_enabled`, peers, a token) does not
mean connected. A session joins only when:

- it is started with `clio --bus-connect`, or
- `/bus connect` (or `/bus join`) is run in that session, or
- the **project** opted in: `<project>/.clio/bus.json` has `"connect": true`
  (written by `/bus connect --persist`). That opt-in is project scoped - a
  session in another project does not inherit it.

Without one of these no listener starts, no peer message arrives and the
`bus_operations` tool is not offered - so a peer cannot reach work that has
nothing to do with it.

**Identity is per session by default** (`clio-<4 hex>`, derived from the
session id), so two CLIO sessions are distinguishable. A project may name a
stable identity in its bus file (`"identity": "clio-work"`).

---

## Quick start

```
clio --bus-connect              # join the bus for this session only
```

or, inside a session, when the bus is not configured yet:

```
/bus join <peer> <url>          # configure + connect this session
/bus connect --persist          # also make it the default for this project
```

`/bus join`:

1. gives this session an identity (`clio-<4 hex>`, or the project's `identity`,
   or `bus_identity` when set),
2. reads this instance's token from `CLIO_BUS_TOKEN` (or `~/.clio/bus.token`)
   and generates one if there is none,
3. writes the peer into `bus_peers` and turns `bus_enabled` on,
4. **connects this session** (sets `bus_connect`) and starts the bus service
   (a forked listener),
5. prints the snippet the user pastes on the peer's side.

`bus_enabled` is the configured state and is persisted. `bus_connect` is the
session switch: set by `--bus-connect` or `/bus connect`, cleared by
`/bus leave`, never written to the global config. The next session must ask
again, unless the project opted in.

Then:

```
/bus peer test <peer>     # is the peer reachable and does it list us?
/bus send <peer> "hello"  # send one message
```

A message from a peer arrives unprompted:

```
∙ MESSAGE BUS -> new from mandy (guidance)
    ────────────────────────────────────
    <the message text>
    ────────────────────────────────────
```

The line is the tool header line every other tool uses: the theme's bullet,
the `MESSAGE BUS` label, the theme's separator, and the headline. The body is
indented and framed with the hrules a tool's expanded content gets, so an
arriving message and the `bus_*` call that answers it are the same shape.
The bullet and separator are resolved through the theme
(`get_ui_char('tool_bullet')` / `get_ui_char('tool_separator')`); passing a
theme key straight to `ui_char()` falls through to its `?` placeholder, which
is not what a transcript line should ever show.

The same headline is what the model receives, tagged `[MESSAGE BUS]` and
followed by the reply hint:

```
[MESSAGE BUS] new from mandy (guidance)
<the message text>

Peer message (not the user). Reply with bus_send(peer: "mandy", text: "..."),
acknowledge with bus_acknowledge, or ignore it.
```

The manager chooses: reply (`bus_send`), acknowledge (`bus_acknowledge`), or
do nothing. There is no automatic reply.

### One pattern for every bus event

`CLIO::Bus::Format` owns the wording. Every bus event is shown with the
label `MESSAGE BUS` and a headline:

| Event | Headline |
|---|---|
| peer message arrives | `new from mandy (question)` - numbered `1/5` when several arrive together |
| `bus_send` delivered | `sent to mandy (delivered)` |
| `bus_send` could not reach the peer | `queued for mandy (pending)` |
| `bus_acknowledge` | `acknowledged mandy (4c3e951086bc)` |
| `bus_inbox` | `inbox: 3 messages` / `inbox: empty` |
| `bus_history` | `history: 5 messages` |
| `bus_peers` | `peers: mandy` |
| `bus_status` | `identity clio, listening on 127.0.0.1:8199, peers: mandy, 3 in / 5 out / 1 pending` |

Arriving messages and the `bus_*` calls that answer them share the label and
the headline wording, so an exchange reads as one conversation:

```
∙ MESSAGE BUS -> new from mandy (question)
    ────────────────────────────────────
    what does the gap line mean?
    ────────────────────────────────────
∙ MESSAGE BUS -> sent to mandy (delivered)
∙ MESSAGE BUS -> inbox: 1 message
```

The `MESSAGE BUS` label comes from the tool: `bus_operations` sets
`display_name`, and `Registry::display_name_for` uses it in place of the
mechanical upper-cased callable name. The headlines and the inbox/history row
formats come from `CLIO::Bus::Format`.

---

## The message envelope

`CLIO::Bus::Wire` defines the one message shape both sides agree on:

```json
{
  "id":          "9e81494bd85c4e7585e58d50c1886020",
  "from":        "clio-7f3a",
  "to":          "mandy",
  "text":        "hello",
  "sent_at":     1798116156.85736,
  "in_reply_to": "2620f6885e074df390d794e1ee55e59f",
  "thread":      "2620f6885e074df390d794e1ee55e59f",
  "kind":        "guidance"
}
```

| Field | Notes |
|---|---|
| `id` | `[A-Za-z0-9_-]`, 1-64 chars. Generated (32 hex) when absent. A repeat of a known id is acknowledged and does not become a second message or second turn. |
| `from`, `to` | Identity shape: lowercased, `[a-z0-9_-]`, 1-48 chars. |
| `text` | Required. Trimmed; invisible/zero-width characters stripped; at most 1 MiB. |
| `sent_at` | Wall-clock seconds (float). Defaults to now. |
| `in_reply_to` | Optional message id this answers. |
| `thread` | Optional conversation id. Defaults to `in_reply_to` when a message is constructed. |
| `kind` | Optional. Default `message`. |
| `direction` | Local only, not on the wire: `in` or `out`. |

### Kinds

| Kind | Meaning | Typical answer |
|---|---|---|
| `message` | plain message (the default) | your call |
| `informational` | a report | an ack, or nothing |
| `guidance` | a direction | may need a reply to clarify, plan or design |
| `question` | expects an answer | answer it |
| `completion` | a task finished | usually nothing |
| `blocked` | a task cannot proceed | help or unblock |
| `ack` | a short acknowledgement | nothing (a stop marker) |

An absent or unrecognised kind reads as `message`, so a peer that does not
send `kind` still works.

---

## The default protocol: HTTP inbox

`CLIO::Bus::Adapter::HttpInbox` is the built-in adapter. A peer is an HTTP
endpoint:

```
POST /api/bus/inbox     accept one envelope (Authorization: Bearer <token>)
GET  /api/bus           the peer's bus view (JSON) - used by /bus peer test
```

Responses on the inbox:

| Status | Meaning |
|---|---|
| 200 | accepted (`new: 1` stored / `new: 0` duplicate) |
| 400 | malformed body / invalid envelope |
| 401 | bad or missing bearer token (an instance with no token refuses everything) |
| 403 | the `from` identity is not a configured peer |

The view (`GET /api/bus`) answers with:

```json
{
  "enabled":  true,
  "instance": "clio-7f3a",
  "peers":    ["mandy"],
  "participants": [ { "id": "clio-7f3a", "role": "instance" },
                    { "id": "mandy", "role": "peer" } ],
  "messages": [ ... ]
}
```

`/bus peer test` reads `enabled`, `instance`, and whether this instance's
identity appears in `peers` / `participants`.

Paths are per-peer and can be overridden (`inbox_path`, `view_path` in the
peer config) for a peer that speaks the same envelope at different paths.

---

## Configuration

Global config (`~/.clio/config.json`, `bus_*` keys):

| Key | Default | Meaning |
|---|---|---|
| `bus_enabled` | `0` | The bus is configured (peers, token); set by `/bus join` |
| `bus_connect` | `0` | Session switch: this session joined the bus (`--bus-connect` or `/bus connect`); never persisted |
| `bus_identity` | `''` | Fixed identity for this user. Empty = per-session `clio-<4 hex>` |
| `bus_identity_prefix` | `clio` | Prefix for a generated identity |
| `bus_listen` | `127.0.0.1:8199` | Listen address for the inbound endpoint |
| `bus_token_env` | `CLIO_BUS_TOKEN` | Env var holding the token this instance **accepts** |
| `bus_peers` | `{}` | Map: peer id -> `{ url, token_env, adapter, inbox_path, view_path, watch }` |

Project config (`<project>/.clio/bus.json`, project scoped - wins over global):

| Key | Meaning |
|---|---|
| `connect` | `true` = sessions started in this project join the bus. Set by `/bus connect --persist` |
| `identity` | The project's bus identity (a stable id a peer can address) |
| `listen`, `token_env` | Override the global values for this project |
| `peers` | Project peers; merged over the global `bus_peers` (project wins per id) |

The project file is found by walking up from the session's working directory
to the nearest `.clio/`. `/bus status` shows which scope is in effect.

`bus_peers` is edited for you by `/bus join` and `/bus peer add`. A peer entry
may be just a URL string (`"peer-a": "http://127.0.0.1:9100"`) or a hash.

### Several sessions and several buses

- Each session has its own identity by default, so two CLIO sessions are
  distinguishable to peers.
- If the configured listen address is **already served by a live bus with
  the same identity**, the session **joins** that bus instead of failing:
  it shares the store (it sees inbound messages and can send on the same
  identity). `/bus leave` on a joined session does not stop the host.
- If the address is served by a **different** identity, the session takes
  the next free port (`8199` -> `8200` -> ...). The startup line and the
  `/bus join` snippet carry the port it actually bound.
- So one MANDY or four MANDYs, one CLIO or four CLIOs: each is a peer with
  its own id and its own address, and peers list each other in `bus_peers`.

### Receiving: push and watch

A peer that has CLIO's address pushes to CLIO's listener (POST
`/api/bus/inbox`). That only works when the peer has the right address for
this session - and a peer's configured URL is one address, so a second CLIO
session (or a stale bridge on the same port) will not be reached that way.

So the service also **watches** each peer's bus view (`GET {url}/api/bus`,
polled every couple of seconds): a message the peer recorded as `out`,
addressed to this session's identity (or `*`), newer than the watch started,
is taken as an inbound message - stored, then relayed to the session like a
pushed one. The connection is made by CLIO, to the peer's listener; the peer
needs nothing pointed at CLIO to be heard.

- The watch is on by default for an `http-inbox` peer. Set `watch: 0` in the
  peer entry to turn it off.
- Duplicates are harmless: the store is idempotent by message id, so a
  message that arrives both ways becomes one row and one turn.
- The peer's own outbox still shows the message as delivered or pending
  according to its own push attempts; the watch is a second path to the
  same row, not an acknowledgement.

### When the manager is woken

An inbound peer message reaches the session on two paths, and the message
id keeps them from becoming two deliveries:

- the service relays it into the broker's user inbox as `peer_message`,
  which is what a session polls through the broker;
- the session reads the bus store directly, which is what still works when
  the broker is down, restarted, or the store row was never relayed.

The manager is informed at every point where it stops or continues:

- **Idle prompt** - the readline event callback polls the broker and the
  store and breaks the prompt; the manager gets the peer message inline with
  `bus_send` / `bus_acknowledge` instructions. Text the user had typed is
  preserved and restored on the next prompt.
- **`interact` prompt** - the same poll runs while the tool waits for the
  user. The model does not pass `listen_broker` for this to happen: when the
  session has a broker (the bus started one), the prompt multiplexes it.
  The prompt breaks on a waiting peer message even when it was already
  polled during the turn (a pending alert, not a fresh event), and the
  alert is merged into the tool result. An empty answer or EOF still
  cancels, as before.
- **Tool loop** - before each request the orchestrator polls the broker and
  the store and injects any waiting pointer as a user message. A long
  autonomous turn therefore cannot run for hours without hearing about a
  message that arrived mid-turn; the pointer is persisted with the turn.
- **Non-interactive input** - a scripted session polls once before blocking
  on stdin, so a waiting message becomes a turn instead of sitting unseen.

What is done with a message the session has already seen is never done
twice: the broker relay and the store read share one claim per bus message
id. On session start the rows that were already delivered are marked seen;
rows that were never relayed stay eligible and are surfaced.

### Tokens

- The token this instance accepts is read from the env var named by
  `bus_token_env`, then from `~/.clio/bus.token` (mode 0600, one line).
- The token a peer accepts is the value of that peer's `token_env` in CLIO's
  environment (e.g. `MANDY_BUS_TOKEN` = the token the peer accepts), or, when
  the variable is not set, from `~/.clio/bus.env` (mode 0600, shell
  `export NAME='value'` lines). The file fallback matters: a session started
  from a shell that never sourced it would otherwise send no Authorization
  header and the peer answers 401.
- A token is never stored in `config.json` and never printed in the
  transcript. `/bus token --show` prints it on explicit request;
  `/bus token --generate` writes a new token file.
- An instance with no token refuses every inbound message (fail closed).

### Durability

`CLIO::Bus::Store` writes an append-only JSONL record at
`~/.clio/bus/<identity>.jsonl`:

- an inbound message is stored before the 200 is returned, and marked
  delivered when relayed to the session (the session also reads the store
  directly, so a relay failure does not lose the message);
- an outbound message is stored before the first delivery attempt and stays
  pending until the peer acknowledges it;
- delivery is idempotent by message id.

A message sent while this instance is offline stays pending on the peer and
arrives when a session listens again. A message queued outbound while a peer
is down is retried by the service (2s, doubling to 60s), with a ceiling of
20 attempts; an unknown peer, a missing adapter, or a message addressed to
this instance is recorded once and not retried. An inbound row whose relay
failed is retried on the same backoff and is never dropped.

A broker connection that fails is reconnected (throttled to one try per
5 seconds) rather than a one-way switch. A dead broker therefore does not
make a session deaf: the store read still delivers peer messages.

---

## Lifecycle

- **Session start.** When the session connects - `bus_connect` is set
  (`clio --bus-connect` or `/bus connect`) or the project opted in
  (`.clio/bus.json` `connect: true`) - and the bus is configured, the
  session starts the coordination broker (if it is not running) and forks
  `CLIO::Bus::Service`. The service binds `bus_listen`, records an owner lock
  at `~/.clio/bus/listen-<port>.lock`, and prints one line:

  ```
  bus: clio-7f3a listening on 127.0.0.1:8199 - peers: mandy
  ```

  If something is missing one line says what (`bus: not joined - no token`).
  Without connect nothing prints and nothing starts, whatever the config says.
  A session that joins an existing bus of the same identity prints
  `bus: joined <identity> on <address> (already served by pid N)`.
- **Session end.** The forked service exits with the session; the lock is
  removed. The service watches the session process that forked it and exits
  when that process is gone (a closed terminal, a killed session), so an
  orphaned listener cannot hold a port. `/bus leave` stops it without leaving
  the session, clears `bus_connect` and takes the `bus_operations` tool away
  for the rest of the session. `/bus leave --persist` also clears the project
  opt-in.
- **Multiple sessions.** Each session has its own identity. A second session
  on the same identity and port JOINS the live bus (shares its store, sees
  inbound messages); a second session on a different identity takes the next
  free port. Sessions started with `--bus-connect` in different projects
  therefore run side by side.
- **Sub-agents are not on the bus.** `bus_operations` is blocked for
  sub-agents, and nothing forwards sub-agent traffic to a peer. Only what the
  manager sends with `bus_send` goes on the wire, under this session's
  identity.

---

## The `/bus` command

| Command | What it does |
|---|---|
| `/bus` or `/bus status` | State: session/scope, identity, listen, token status, per-peer traffic, service owner |
| `/bus join <peer> [url]` | Configure a peer and connect this session; prints the peer-side snippet |
| `/bus connect [--persist]` | Connect this session; `--persist` records a project-scoped opt-in |
| `/bus disconnect [--persist]` | Disconnect this session (`/bus leave`); `--persist` clears the project opt-in |
| `/bus leave` | Stop the service for this session (alias of disconnect) |
| `/bus peers` | List peers with in/out/pending counts |
| `/bus peer add <id> <url>` | Add one peer (no service start) |
| `/bus peer rm <id>` | Remove one peer |
| `/bus peer test <id>` | Probe the peer's view; report reachable / enabled / ours-listed |
| `/bus send <peer> <text>` | Send now (`--kind <kind>`, `--thread <id>`) |
| `/bus inbox [n]` | Recent inbound messages |
| `/bus read <id>` | Full text of one message |
| `/bus ack <id>` | Send a short ack message back, threaded on `<id>` |
| `/bus history [peer] [n]` | Recent traffic, both directions |
| `/bus log [n]` | Pending / failed outbound with last errors |
| `/bus identity [--set <id>|--rotate]` | Show or change this session's identity |
| `/bus token [--show|--generate]` | Token status; generate the token file |
| `/bus help` | Usage |

---

## The `bus_operations` tool

The model calls each operation as its own callable (registered only when this
session is connected - `bus_connect`):

| Callable | Required | What it does |
|---|---|---|
| `bus_send` | `peer`, `text` | Send a message (`kind`, `in_reply_to`, `thread` optional) |
| `bus_inbox` | - | Recent inbound peer messages |
| `bus_acknowledge` | `id` | Send a short threaded ack for one message |
| `bus_history` | - | Recent traffic, both directions |
| `bus_status` | - | Identity, listen, peers, traffic |
| `bus_peers` | - | Configured peers |

Outside a connected session the tool is not registered, and a direct call is
refused ("This session is not connected to the inter-agent bus").

A peer is not a sub-agent: `agent_operations` does not address peers, and
`bus_operations` does not address sub-agents.

---

## Connecting a peer by hand

Any program that can POST JSON and check a bearer token is a peer. Configure
the peer in CLIO:

```json
"bus_enabled": 1,
"bus_identity": "clio-work",
"bus_listen": "127.0.0.1:8199",
"bus_peers": {
  "acme": { "url": "http://127.0.0.1:9100", "token_env": "ACME_BUS_TOKEN" }
}
```

and on the peer side accept `POST http://127.0.0.1:8199/api/bus/inbox` with
`Authorization: Bearer <CLIO_BUS_TOKEN>` and the envelope above. Set
`ACME_BUS_TOKEN` in CLIO's environment to the token the peer accepts, and
start the session with `clio --bus-connect` (or run `/bus join acme` once).

No plugin is needed. A plugin can add a named profile so `/bus join acme`
fills in the peer's default URL, token env, and the exact snippet to paste on
the other side (see `CLIO::Bus::Profile`).

---

## Extending from a plugin

A plugin (`~/.clio/plugins/<name>/plugin.json` or
`.clio/plugins/<name>/plugin.json`) can contribute two bus things. Nothing
else is required — the listener, the store, the command and the tool stay in
core.

### `bus_profiles` — a named peer profile

```json
{
  "name": "acme",
  "bus_profiles": [
    {
      "name": "acme",
      "description": "ACME assistant bus endpoint",
      "adapter": "http-inbox",
      "default_url": "http://127.0.0.1:9100",
      "token_env": "ACME_BUS_TOKEN",
      "inbox_path": "/api/bus/inbox",
      "view_path": "/api/bus",
      "setup_template": "Add to acme's config:\n\n[[bus.peers]]\nid = \"{{identity}}\"\nurl = \"http://{{listen}}\"\ntoken_env = \"{{token_env}}\"\n",
      "setup_note": "ACME reads its config at boot - restart it after editing."
    }
  ]
}
```

With the plugin installed, `/bus join acme` needs no URL, uses the profile's
token env and prints the profile's setup text for the other side.
`{{identity}}` is this instance's bus id, `{{listen}}` its listen address,
`{{token_env}}` the env var that holds the token this instance accepts.

### `bus_adapters` — a script adapter for a non-HTTP peer

If a peer does not speak the HTTP-inbox protocol, a plugin can supply a
script implementing `send` / `probe` / `setup`:

```json
{
  "name": "acme",
  "bus_adapters": [
    { "name": "acme-ipc", "script": "bin/acme-adapter.pl",
      "operations": ["send", "probe", "setup"] }
  ]
}
```

A peer with `"adapter": "acme-ipc"` is then served by that script.

The script reads one JSON object on stdin and prints one JSON object on
stdout:

| Request | Response |
|---|---|
| `{"operation":"send","peer":{...},"message":{...}}` | `{"ok":true|false,"error":"..."}` |
| `{"operation":"probe","peer":{...},"our_id":"..."}` | `{"reachable":true|false,"enabled":...,"instance":"...","peers":[...],"ours":true|false,"error":"..."}` |
| `{"operation":"setup","peer":{...},"identity":"...","listen":"...","token_env":"..."}` | `{"text":"...","notes":["..."]}` |

`peer` carries `id`, `url`, `adapter`, `token_env`, `inbox_path`, `view_path`,
and the resolved `token`. The script inherits CLIO's environment and has the
same trust as any plugin script tool. Script adapters are blocked in
`--sandbox` like the rest of the bus.

---

## Security model

- **Bearer token, fail closed.** An instance with no token refuses everything.
  The comparison is length-checked and constant-time.
- **Configured peers only.** An inbound message whose `from` is not a
  configured peer is refused with 403.
- **Loopback by default.** `bus_listen` defaults to `127.0.0.1:8199`. Binding
  another address is an explicit choice.
- **Sanitised text.** Inbound text goes through `InvisibleCharFilter` before it
  is stored or shown, and is bounded to 1 MiB.
- **Untrusted text is labelled.** A peer message is shown under the
  `MESSAGE BUS` label with its kind, and the model is told who it came from.
  It is a peer's message, not the user's instruction.
- **Sandbox blocks the bus.** In `--sandbox`, `bus_operations` is refused like
  every other network tool, and the bus service is not started.
- **Secrets stay out of logs and transcripts.** The token value is not logged
  and not stored in `config.json`.

---

## Modules

| Module | Role |
|---|---|
| `CLIO::Bus::Wire` | Envelope: normalisation, validation, `from_wire` / `to_wire` / `new_message` |
| `CLIO::Bus::Format` | The one wording for every bus event: label, headlines, row formats |
| `CLIO::Bus::Store` | Durable inbox/outbox (append-only JSONL, idempotent by id) |
| `CLIO::Bus::Config` | `bus_*` keys, identity, token resolution, peers |
| `CLIO::Bus::Peer` | One configured peer (url, token_env, adapter, paths) |
| `CLIO::Bus::Adapter` | Adapter registry; `CLIO::Bus::Adapter::HttpInbox` is the default |
| `CLIO::Bus::Profile` | Named peer profiles (built-in `http-inbox`; plugins may add more) |
| `CLIO::Bus::Service` | HTTP listener + outbox retry loop |
| `CLIO::Bus::Launch` | Fork/stop the service, lock file |
| `CLIO::UI::Commands::Bus` | `/bus` |
| `CLIO::Tools::BusOperations` | `bus_send`, `bus_inbox`, ... |
