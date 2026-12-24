# The Inter-Agent Bus

CLIO can be a participant on a message bus shared with other AIs and other
CLIO instances. A peer sends CLIO a message and it lands in the session the
way a sub-agent's message does - rendered in the transcript, delivered to the
model inline, and interrupting the idle prompt.

The bus is symmetric and has no broker: each participant listens on an HTTP
endpoint and posts to every peer's inbox. The only agreement between the two
sides is the message envelope and a bearer token.

---

## Quick start

```
/bus join <peer> <url>
```

That one command:

1. gives this session an identity (`clio-<4 hex>`, or `bus_identity` when set),
2. reads this instance's token from `CLIO_BUS_TOKEN` (or `~/.clio/bus.token`)
   and generates one if there is none,
3. writes the peer into `bus_peers` and turns `bus_enabled` on,
4. starts the bus service (a forked listener) and reports it,
5. prints the snippet the user pastes on the peer's side.

Then:

```
/bus peer test <peer>     # is the peer reachable and does it list us?
/bus send <peer> "hello"  # send one message
```

A message from a peer arrives unprompted:

```
∙ MANDY (peer): <the message text>

[peer message from mandy] (kind: guidance)
<the message text>

Peer message. Reply with bus_send(peer: "mandy", text: "..."), acknowledge
with bus_acknowledge, or ignore it.
```

The manager chooses: reply (`bus_send`), acknowledge (`bus_acknowledge`), or
do nothing. There is no automatic reply.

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

| Key | Default | Meaning |
|---|---|---|
| `bus_enabled` | `0` | Join the bus when a session starts; expose `bus_operations` |
| `bus_identity` | `''` | Fixed identity. Empty = per-session `clio-<4 hex>` |
| `bus_identity_prefix` | `clio` | Prefix for a generated identity |
| `bus_listen` | `127.0.0.1:8199` | Listen address for the inbound endpoint |
| `bus_token_env` | `CLIO_BUS_TOKEN` | Env var holding the token this instance **accepts** |
| `bus_peers` | `{}` | Map: peer id -> `{ url, token_env, adapter, inbox_path, view_path }` |

`bus_peers` is edited for you by `/bus join` and `/bus peer add`. A peer entry
may be just a URL string (`"peer-a": "http://127.0.0.1:9100"`) or a hash.

### Tokens

- The token this instance accepts is read from the env var named by
  `bus_token_env`, then from `~/.clio/bus.token` (mode 0600, one line).
- The token a peer accepts is the value of that peer's `token_env` in CLIO's
  environment (e.g. `MANDY_BUS_TOKEN` = the token the peer accepts).
- A token is never stored in `config.json` and never printed in the
  transcript. `/bus token --show` prints it on explicit request;
  `/bus token --generate` writes a new token file.
- An instance with no token refuses every inbound message (fail closed).

### Durability

`CLIO::Bus::Store` writes an append-only JSONL record at
`~/.clio/bus/<identity>.jsonl`:

- an inbound message is stored before the 200 is returned, and marked
  delivered when relayed to the session;
- an outbound message is stored before the first delivery attempt and stays
  pending until the peer acknowledges it;
- delivery is idempotent by message id.

A message sent while this instance is offline stays pending on the peer and
arrives when a session listens again. A message queued outbound while a peer
is down is retried by the service (2s, doubling to 60s).

---

## Lifecycle

- **Session start.** When `bus_enabled` is set, the session starts the
  coordination broker (if it is not running) and forks `CLIO::Bus::Service`.
  The service binds `bus_listen`, records an owner lock at
  `~/.clio/bus/listen-<port>.lock`, and prints one line:

  ```
  bus: clio-7f3a listening on 127.0.0.1:8199 - peers: mandy
  ```

  If something is missing one line says what (`bus: not joined - no token`).
- **Session end.** The forked service exits with the session; the lock is
  removed. `/bus leave` stops it without leaving the session.
- **Multiple sessions.** Each session has its own identity. One session owns a
  listen port; a second session on the same port reports who owns it rather
  than taking it over. Give the second a different `bus_listen`, e.g.
  `127.0.0.1:8200`.
- **Sub-agents are not on the bus.** `bus_operations` is blocked for
  sub-agents, and nothing forwards sub-agent traffic to a peer. Only what the
  manager sends with `bus_send` goes on the wire, under this session's
  identity.

---

## The `/bus` command

| Command | What it does |
|---|---|
| `/bus` or `/bus status` | State: identity, listen, token status, per-peer traffic, service owner |
| `/bus join <peer> [url]` | Join the bus and add a peer; prints the peer-side snippet |
| `/bus leave` | Stop the service for this session |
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

The model calls each operation as its own callable (registered only when
`bus_enabled`):

| Callable | Required | What it does |
|---|---|---|
| `bus_send` | `peer`, `text` | Send a message (`kind`, `in_reply_to`, `thread` optional) |
| `bus_inbox` | - | Recent inbound peer messages |
| `bus_acknowledge` | `id` | Send a short threaded ack for one message |
| `bus_history` | - | Recent traffic, both directions |
| `bus_status` | - | Identity, listen, peers, traffic |
| `bus_peers` | - | Configured peers |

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
`ACME_BUS_TOKEN` in CLIO's environment to the token the peer accepts.

No plugin is needed. A plugin can add a named profile so `/bus join acme`
fills in the peer's default URL, token env, and the exact snippet to paste on
the other side (see `CLIO::Bus::Profile`).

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
- **Untrusted text is labelled.** A peer message is rendered as
  `PEER (peer)` with its kind, and the model is told who it came from. It is a
  peer's message, not the user's instruction.
- **Sandbox blocks the bus.** In `--sandbox`, `bus_operations` is refused like
  every other network tool, and the bus service is not started.
- **Secrets stay out of logs and transcripts.** The token value is not logged
  and not stored in `config.json`.

---

## Modules

| Module | Role |
|---|---|
| `CLIO::Bus::Wire` | Envelope: normalisation, validation, `from_wire` / `to_wire` / `new_message` |
| `CLIO::Bus::Store` | Durable inbox/outbox (append-only JSONL, idempotent by id) |
| `CLIO::Bus::Config` | `bus_*` keys, identity, token resolution, peers |
| `CLIO::Bus::Peer` | One configured peer (url, token_env, adapter, paths) |
| `CLIO::Bus::Adapter` | Adapter registry; `CLIO::Bus::Adapter::HttpInbox` is the default |
| `CLIO::Bus::Profile` | Named peer profiles (built-in `http-inbox`; plugins may add more) |
| `CLIO::Bus::Service` | HTTP listener + outbox retry loop |
| `CLIO::Bus::Launch` | Fork/stop the service, lock file |
| `CLIO::UI::Commands::Bus` | `/bus` |
| `CLIO::Tools::BusOperations` | `bus_send`, `bus_inbox`, ... |
