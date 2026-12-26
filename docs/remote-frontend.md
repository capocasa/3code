# Remote frontend contract (versioned, additive)

Audience: the native Android 3code client (`~/p/3droid`) and any other remote
frontend of the same sessions the terminal drives. This document fixes the
*names* and *shapes* used by the remaining tasks of the orchestration run: later
tasks implement against this contract without renaming routes, query keys,
columns, event kinds or error codes.

Precedence: this document wins for the HTTP/TSV wire contract. The source code
wins for what is *implemented right now*; every section below marks each item
as **[today]** (verified in this worktree at HEAD `6d742014`) or **[proposed]**
(planned by a later task, capability-gated and additive). `docs/capability-matrix.md`
states what works today per operation; `docs/orchestrator-design.md` is the
design narrative.

## 0. Non-negotiable rules

1. **HTTP + escaped TSV only.** No second framing protocol, no JSON envelope,
   no SSE, no WebSocket. One request = one response; bodies are plain UTF-8
   text, rows are `\n`-terminated, cells are `\t`-separated.
2. **Additive or gated.** A request that does not opt in (see §2) gets exactly
   today's status code and body bytes on every existing route. New behaviour
   lives on new routes, new event kinds, or fields appended only when the
   request carries the v2 opt-in (`ext=2`).
3. **No metadata in response headers.** `proxyToTarget` (`orchestrator.nim:317-343`)
   forwards only the upstream status code and body; response headers are dropped.
   Anything a remote client must read is in the body.
4. **Capability negotiation travels in the query string.** `proxyToTarget`
   reconstructs the outbound request from method, body, query string and a
   fresh `Authorization` header only; client headers are not forwarded. So the
   opt-in is a query parameter, never a header.
5. **A client disconnect never kills work.** Losing a viewer, a dropped long
   poll, an expired client TTL, or a cancelled turn are all distinct from
   intentional termination (§12).
6. **No secrets in copyable places.** Tokens never appear in logs, error
   bodies, argv, fixtures or this document. Loopback-only defaults stay
   loopback-only; remote exposure is the user's tunnel/reverse proxy with TLS.

## 1. Ground truth: today's wire and the parsers that read it

All line references are HEAD `6d742014`. Read them before changing any row.

### 1.1 Escaping

Single, uniform rule for every TSV cell (`rpc.esc` `rpc.nim:227`, `escTsv`
`rpcclient.nim:66`):

| Raw byte | On the wire |
|---|---|
| `\` | `\\` |
| TAB (0x09) | `\t` |
| CR (0x0D) | `\r` |
| LF (0x0A) | `\n` |

Decoding (`unescTsv` `rpcclient.nim:70-86`) mirrors this; an unrecognised
`\x` sequence decodes to the two characters `\` and `x`. **Encoders must not
invent other escapes** (e.g. `\uXXXX`, `\"`), because an old decoder would
keep the backslash. Order matters on encode: backslash first, then
tab/CR/LF.

### 1.2 Routes implemented today

Session-level (a 3code process's RPC server, `rpc.nim`; loopback only,
`127.0.0.1:<ephemeral>`):

| Route | Handler | Response today |
|---|---|---|
| `GET /id` | `rpc.nim:502-517` | one row, 10 columns (§1.3) |
| `GET /events?after=N[&cid=CID]` | `rpc.nim` `handleBridgeCommon` | long-poll ≤25 s, 3-column rows; `?ext=2&after=&inc=&cid=` adds cursor_v2 (§5.3, task 7) |
| `GET /events?seq=1` | same | `bridgeLatestSeq` + `\n` (with `ext=2` the `inc` check runs first) |
| `GET /events?after=now` | same | starts at the current watermark |
| `GET /scrollback` | `rpc.nim:616-620, 966-973` | `role \t text` rows |
| `POST /prompt` | `rpc.nim:625-634, 978-993` | `started\n` / errors |
| `POST /cancel` | `rpc.nim:635-641, 994-1000` | `ok\n` / `idle\n` |
| `POST /reply` | `handleBridgeCommon` | `ok\n` / `no_pending_ask\n` (v1); `?ext=2` adds identity-checked `answered` and structured errors (§11, task 8) |
| `POST /clients/register` | `rpc.nim:543-547` | `<client_id>\n` |
| `DELETE /clients/<cid>` | `rpc.nim:579-585` | `ok\n` |
| `POST /handoff[?force=1&mode=headless\|promote]` | `rpc.nim:564-577` | `ok\n` |
| `POST /session/new?dir=DIR` | `rpc.nim:642, 1000-1019` | headless: `<session_id>\n`; interactive: 409 |

Orchestrator-level (`orchestrator.nim`, default bind `127.0.0.1:7337`,
`DefaultOrchBind` line 25):

| Route | Handler | Response today |
|---|---|---|
| `POST /pair/exchange` | `orchestrator.nim:360-416` | pairing bundle |
| `GET /health` | `:425-431` | 5 columns |
| `GET /events?after=N` | `orchestrator.nim` `handleOrchRequest` | non-blocking, 3-column rows, 200-row log; `?ext=2&after=&wait=&inc=` adds cursor_v2 + the long poll (§5.3, §6.4, task 7); kinds: `peers_changed` + `ask_resolved` (session mirror, task 8) |
| `GET /peers`, `GET /revoked` | `:471-478` | fleet TSV |
| `POST /peers/sync` | `:479-494` | `merged=N\n` |
| `POST /peers/remove` (admin) | `:495-513` | `removed\n` |
| `GET /sessions[?all=1]` | `:514-536` | 9-column rows (§1.4) |
| `POST /sessions/new[?dir=&model=&auto_resume=]` | `:538-553` | `<session_id>\n` |
| `POST /sessions/<sid>/adopt` | `:578-590` | `adopted\n` |
| `POST /sessions/<sid>/stop` | `:591-600` | `stopped\n` |
| `/sessions/<sid>/<subpath>` | `:571-607` | proxied to session |
| `/peers/<machine>/sessions/<sid>/<subpath>` | `:556-568` | proxied to peer orchestrator |
| `POST /admin/stop`, `/admin/pair`, `/admin/reload-fleet` | `:432-455` | admin-only |

### 1.3 `GET /id` — today's 10 columns

Emitter `rpc.nim:513-516`; parser `rpcclient.parseIdRow` `rpcclient.nim:141-176`.

```
0 pid
1 cwd          (escaped)
2 model        (escaped)
3 busy         "0" | "1"
4 version      (escaped)
5 sessionid    (escaped)
6 error        (escaped init error, may be empty)
7 state        idle | running | waiting_ask | retrying | error
8 mode         headless | interactive
9 clients      integer
```

Parser behaviour: fewer than 7 cells → `none`; column 7 used if present and
non-empty (else derived from `error`/`busy`); column 8 if present (default
`headless`); column 9 parsed if present; **columns ≥ 10 are ignored**.

### 1.4 `GET /sessions` — today's 9 columns

Emitter `formatLocalSessionRows` `orchestrator.nim:308-316`; peer re-emit
`:521-535`; parser `attach.probeOrchestratorRemoteSessions`
`attach.nim:69-111`; CLI `3code o sessions` `orchestrator.nim:884-895`.

```
0 machine      "" for local, peer name for peer rows (escaped)
1 session_id   (escaped)
2 pid
3 cwd          (escaped)
4 model        (escaped)
5 state
6 mode
7 clients
8 proxy_path   /sessions/<sid> or /peers/<machine>/sessions/<sid>
```

Parser behaviour: `if c.len < 9: continue`; columns 0–8 read, **extra columns
ignored**. Note: peer aggregation re-emits `c[1]..c[7]` plus a rewritten
`proxy_path` — it would *drop* appended columns until task 4 updates it (not a
break, a pass-through gap).

### 1.5 `GET /scrollback` — today's 2 columns

Emitter `formatScrollbackTsv` `rpc.nim:447-456`; parser `rpcclient.nim:200-213`,
`attach.renderScrollback` `attach.nim:229-237`.

```
role \t text
```

`role` ∈ `user | assistant`; `text` is escaped. Both parsers split at the
**first tab** and take the rest of the line as `text`: **appending any column
to this row corrupts the text.** Injected context (`<session_context>`,
`<project_notes>`) is stripped by `replayUserText` for user rows — the
remote frontend must preserve that exclusion.

### 1.6 `GET /events` — today's 3 columns and kinds

Emitter `bridgeRowsAfter` `rpc.nim:270-278`; parser `rpcPollEvents`
`rpcclient.nim:216-239`; test helper `test_rpc.nim:105-122`.

```
seq \t kind \t text        (text escaped as one cell)
```

`rpcPollEvents` splits at the first tab → `seq`, second tab → `kind`, and takes
**the remainder as `text`** (then `unescTsv`). Therefore **event rows can never
gain a 4th column**; structured payloads live inside `text` as sub-fields,
which is already how `ask`, `ask_resolved`, `promote` and `usage` work.
`attach.pollThreadProc` (`attach.nim:278-414`) dispatches on `kind` with a
final `else: discard`, so **new kinds are ignored by old clients**.

Kinds and `text` grammars emitted today (session level):

| kind | emitter | `text` today |
|---|---|---|
| `user` | `rpc.nim:873` | raw user prompt text (headless); raw line (interactive, `threecode.nim:2007`) |
| `delta` | `rpc.nim:879`, `threecode.nim:1722` | visible answer chunk |
| `reasoning` | `rpc.nim:881`, `threecode.nim:1724` | visible reasoning chunk |
| `tool` | `rpc.nim:889`, `threecode.nim:1720` | rendered tool/status line |
| `notice` | `rpc.nim:887, 900`, `threecode.nim:1718` | notice line |
| `usage` | `rpc.nim:893`, `threecode.nim:1729` | `prompt=N completion=N window=W elapsed=...` |
| `retry` | `rpc.nim:898`, `threecode.nim:1726` | retry message |
| `error` | `rpc.nim:902, 911, 913` | error message |
| `end` | `rpc.nim:905, 908, 911, 914`; `threecode.nim:1471` | `end_turn` \| `cancelled` \| `error` |
| `ask` | `interactiveRpcAskArmed` (task 8) | `<iid> \t <prompt>` (e.g. `7a1b2c3d4e5f6071 \t allow ./vault/out.txt?`) |
| `ask_resolved` | `interactiveRpcAskResolved` (task 8) | structured `key=value` record: `iid` (the request id), `outcome`, `answer`, `by`, `operation`, `target`, `scope`, `actual_scope`, `wide_scope`, `gen` (§11.3) |
| `promote` | `rpc.nim:818-819` | `<target_client_id> \t <session_id>` |
| `handoff` | `rpc.nim:820, 1156` | `<session_id>` |

Ask identity (task 8): the first sub-field of `ask` and `ask_resolved` is the
opaque 16-hex interaction `iid` (§10.1), which is what `POST /reply` matches;
the terminal ask-gate generation is now only the descriptor's `gen` cell. A
resolution is published exactly once, by the waiting owner of the ask gate
(`mirrorAskResolved` → `interactiveRpcAskResolved`) with the outcome, the
canonical answer token and the side that answered (`terminal` | `remote`) —
`/reply` itself publishes nothing, so a terminal/remote race has one
effect and one event. `ask` and `ask_resolved` sub-fields do not escape their
own separator (a prompt is rendered text; `iid`, outcome, answer and by are
safe-charset tokens); the v2 `row`/`interaction` payloads around them use the
nested escaping rule of §9.

Before task 8 there were two `ask_resolved` payload shapes (answer path vs
terminal path); both are replaced by the single structured record above
(inner-escaped `key=value` cells, wire-escaped once more as column 3),
which the orchestrator-wide feed also carries (§6.4). v2 clients should read
the `row`/`interaction` payloads around it (§9).

Orchestrator feed (`emitOrchEvent` `orchestrator.nim`): same
`seq \t kind \t text` shape, retained in a 200-row slice. Kinds:
`peers_changed` (fleet changes) and, since task 8, `ask_resolved` — every
live local session's permission resolution mirrored into the wide feed with
`session=<sid>` plus the session's structured resolution record (`iid` as the
request id, `outcome`, `answer`, `by`, `operation`, `target`, `scope`,
`actual_scope`, `wide_scope`, `gen`; §6.4, §11.3). The long poll arrived in
task 7 and the lifecycle, attention, activity, resolution and turn-finished kinds in task 9, plus the authoritative `GET /attention` document.

### 1.7 Authentication and endpoint binding today

Session RPC (`checkLocalAuth` `rpc.nim:206-225`):

- `Origin` present → `403 forbidden: origin header`.
- `Host` present and not loopback (`isAllowedLoopbackHost` `rpc.nim:179-198`:
  empty, `127.0.0.1[:port]`, `localhost[:port]`, `[::1][:port]`) →
  `403 forbidden: host`.
- `Authorization: Bearer <token>`, constant-time (`constTimeEq`
  `rpc.nim:162-170`), per-process 256-bit random hex token written to
  `~/.local/share/3code/rpc/<pid>` (dir `0700`, file `0600`,
  `writeRegistry` `rpc.nim:392-401`) → otherwise `401 unauthorized`.
- Listens on `127.0.0.1:0` only (`rpc.nim:594`, `:1132`).

Registry row (`~/.local/share/3code/rpc/<pid>`):

```
port \t pid \t cwd \t epoch \t session_id \t mode \t token
```

`epoch` is the row's write time (`toUnix(getTime())`), updated on rewrite; it
is **not** an incarnation.

Orchestrator (`authOrchestrator` `orchestrator.nim:279-311`):

- `Origin` present → `403 forbidden: origin header` unless the browser attaches
  it; non-browser clients must omit it.
- **No `Host` loopback check today.** Adding one would break legitimate
  remote access through a tunnel/reverse proxy whose `Host` is not loopback;
  the boundary is the bearer token + binding. This asymmetry is intentional in
  the contract (§3).
- Bearer token, constant-time: `localToken` → `local` scope; otherwise
  `verifyDeviceToken` (`peers.nim`) → `device` scope; else `401 unauthorized`.
  The configured `[orchestrator] client-token` sits between the two (§3.2):
  `clientToken` → `client` scope, refused on the admin routes.
- Admin-only routes (`isAdminRoute` `:436-437`: `/admin/stop`, `/admin/pair`,
  `/admin/reload-fleet`, `/peers/remove`) pass `localOnly = true`; a client or
  device token gets `403 forbidden: local admin token required`.
- `/peers/sync` is inter-orchestrator traffic: reachable with the local admin
  token or a fleet device token, `403 forbidden: not permitted for client
  scope` for the client credential.
- Auth runs **before** route dispatch after `/pair/exchange`; an
  unauthenticated request to an unknown path still gets `401`/`403`.
- `POST /pair/exchange` checks `Origin` only and authenticates by one-time
  nonce (TTL 120 s, `PairNonceTtlSecs`).

## 2. Version and capability discovery [proposed]

### 2.1 Contract version

- Contract version integer: **`2`** (this document). Version `1` is today's
  wire described in §1.
- `GET /capabilities` (new, session level; reachable through the orchestrator
  as `GET /sessions/<sid>/capabilities` and
  `GET /peers/<machine>/sessions/<sid>/capabilities`) and `GET /capabilities`
  on the orchestrator. Authenticated like any other route; `Origin`/token
  rules of §1.7 apply. Response 200, `key \t value` rows, values escaped:

```
contract	2
min_contract	1
server	0.10.0-orchestrator-6d742014
orch_version	1
scope	session
incarnation	<32 hex>
mode	headless
ask_remote	0
caps	capabilities,id_ext,sessions_ext,snapshot,cursor_v2,prompt_ack,semantic_rows,interactions,ask_identity,lifecycle_v2,orch_feed
limits	event_keep=2000,poll_budget_ms=25000,proxy_events_timeout_ms=29000,proxy_default_timeout_ms=10000,prompt_queue_cap=16,max_clients=64,client_ttl_s=60,ask_timeout_ms=60000,op_dedup_cap=128,op_dedup_window_s=300,orch_event_keep=200,snapshot_rows=2000
```

Rules: unknown keys are ignored by clients; unknown capability tokens are
ignored; a client uses a feature only when its token is listed and
`contract >= 2`. `server` is informational. `orch_version` is an integer
the phone compares with its own minimum: the current servers report `1`,
and a document or session row that omits the field is version `0` (every
binary from before the orchestrator release). A client greys out a session
below its minimum instead of opening it. `limits` is a comma-separated
`key=value` list with no escaping inside values. `scope` is `session` on a
session RPC server and `orchestrator` on the orchestrator; the `mode` and
`ask_remote` rows appear only in session scope (`ask_remote=1` only when the
permission gate can be armed, which today requires an interactive session with
a tty).

`caps` lists only what is implemented, so it grows task by task: as of task 14
session scope reports `capabilities,id_ext,snapshot,cursor_v2,prompt_ack,
semantic_rows,interactions,ask_identity,lifecycle_v2` and orchestrator scope
`capabilities,sessions_ext,cursor_v2,lifecycle_v2,orch_feed`; session
`GET /session/summary` also carries `turn`, `last_turn_elapsed_ms` and
`clients` (§16).
Session-scope `limits` carries `snapshot_rows=2000`, `op_dedup_cap=128` and
`op_dedup_window_s=300`. The example above is the full contract target, not any
single server's current answer.

### 2.2 Opt-in parameter `ext`

- Absent or `ext=1`: **v1 mode**, today's bytes exactly, on every existing
  route.
- `ext=2`: **v2 mode** on a route that supports it: documented additive
  columns/fields/verbs/error bodies become active. The parameter is carried in
  the query string on every request that needs v2 semantics (never sticky, no
  session state).
- Any other value: if it parses as an integer `> 2`, answer
  `400` (`ext` unsupported). If it is unparseable, treat as absent (v1) so a
  typo cannot break a legacy client. In v2 mode the body is the structured
  error of §13; in v1 mode it is the legacy plain-text body.
- A client that needs v2 MUST fetch `/capabilities` first and refuse to
  proceed when `contract < 2`, rather than discovering features by 404s.
- Query decoding: both `orchestrator.parseQuery` (`:299-306`) and
  `rpc.parseQueryParams` (`:486-493`) percent-decode **without** plus-to-space
  mapping, and the orchestrator's `decodeUrl` leaves an incomplete `%`-escape
  literal. Clients percent-encode `%`, `&`, `=`, `#`, `?`, `/` inside values;
  `+` stays a literal `+`. Each key appears at most once (last value wins
  today).

### 2.3 Capability tokens fixed by this contract

| Token | Meaning |
|---|---|
| `capabilities` | `GET /capabilities` exists |
| `id_ext` | `/id?ext=2` appended columns |
| `sessions_ext` | `/sessions?ext=2` appended columns and pass-through through peer aggregation |
| `snapshot` | `GET /snapshot?ext=2` and record grammar |
| `cursor_v2` | watermark/`expired_cursor`/`after=now` semantics (§5.3) — implemented (task 7) on both scopes |
| `prompt_ack` | `op` id, queue position, dedup (§8) |
| `semantic_rows` | `row` and `row_delta` event kinds and row families (§9) |
| `interactions` | `interaction` descriptors, `GET /interactions`, `POST /interactions/<iid>` (§10) — session scope implemented (task 12) |
| `ask_identity` | identity-checked `/reply` with `inc`, canonical answers, scope fields (§11) — session scope implemented (task 8) |
| `lifecycle_v2` | `POST /session/terminate?ext=2`, incarnation-checked cancel/stop (§12) |
| `orch_feed` | orchestrator `GET /events?ext=2` long-poll and lifecycle kinds (§6.4) — **implemented** (tasks 7 and 9): the long poll, the lifecycle/attention/activity/resolution/turn-finished kinds and the authoritative `GET /attention` document |

## 3. Authentication, origin/loopback rules and endpoint binding

### 3.1 Request checks [today]

Every session-level and orchestrator-level route performs, in order:

1. `Origin` header present → `403` (`forbidden: origin header\n`). No browser
   `fetch`/form flow works against the RPC. Native clients must not send
   `Origin` (some HTTP stacks add it; the client must strip it).
2. Session only: non-loopback `Host` header → `403 forbidden: host`.
3. `Authorization: Bearer <token>`; missing/malformed/wrong → `401 unauthorized`.
   Comparison is constant-time.

### 3.2 Scopes (client credential implemented)

Three credential classes, never interchangeable:

| Credential | Header value | Grants |
|---|---|---|
| session token | the per-process token from `~/.local/share/3code/rpc/<pid>` | that one session, all session routes |
| orchestrator local/admin token | `orchestrator/local` field 2 | all orchestrator routes incl. `/admin/*`, `/peers/remove`; local machine only |
| client token | configured `[orchestrator] client-token` | fleet client scope: discovery, session proxy (`/sessions/<sid>/...`), `/peers/<machine>/sessions/<sid>/...`, `/capabilities`, `/health`, `/events`; **never** `/admin/*`, `/peers/remove`, `/pair/exchange`, `/peers/sync` |
| fleet device token | derived (`deriveDeviceToken`, `peers.nim`) | inter-orchestrator sync/proxy; not for clients |

Client-scope refusal on an admin/local-only route is `403`; with `ext=2` the
body is `error \t forbidden \t reason=scope`; without `ext=2` it is today's
`forbidden: local admin token required\n` (that legacy text stays, even though
a client token is not a "device token"). A client token must be accepted only
where a device token is accepted minus the admin routes, and must be a distinct
secret from `localToken`, the fleet key and every device token.

Proxy hops never widen a credential: `/sessions/<sid>/...` replaces the
client's `Authorization` with the target session's own token (so a client
credential never authenticates a session directly), and
`/peers/<machine>/sessions/<sid>/...` presents this machine's fleet device
token on the peer. The peer hop accepts session routes only, so a client-scope
credential cannot reach the peer's `/peers/sync`, `/admin/*` or `/pair/exchange`
by prefixing the path with `/peers/<machine>` (task 15).

**Where it is configured (implemented, `config.nim`).**

```ini
[orchestrator]
client-token = "<16-512 printable ASCII chars>"   # alias: client_token
```

- Schema (`validateConfig` `config.nim:802-819`): 16-512 characters, every
  character printable ASCII (`0x21`-`0x7E`, so no whitespace, no control
  characters, no non-ASCII). A rejected value is reported as
  `path:line: bad value for 'client-token' in [orchestrator] (expected 16-512
  printable non-space ASCII characters)` - the value itself is never echoed,
  and `parseConfigFile` scrubs it out of parsecfg's own `invalid token: ...`
  messages too (`scrubOrchestratorSecret` `config.nim:821-845`).
- Authority: only the user's own layers may set it. A repository-controlled
  `.3code/config` project layer is ignored, the same rule `allow_root` and the
  security switches follow.
- Unset is the default and means *no* client credential exists: a request that
  presents a random string still gets `401 unauthorized`, which is exactly
  today's behaviour.
- The daemon reads it through `loadOrchestratorSettings()` (`config.nim`) at
  `runOrchStart` (`orchestrator.nim:698-705`), honouring the `-c` / `-C` layer
  stack already applied before the `orchestrator` subcommand dispatches. A
  layer that fails validation contributes no credential (fail closed for the
  credential, not for the daemon): the error is printed to stderr, already
  scrubbed, and the orchestrator still starts.
- It is never written to `orchestrator/local`, never logged, and never
  included in an error body. A value that collides with the generated local
  token or the machine's own fleet device token is dropped at startup with a
  notice, so it can never inherit a stronger scope.
- `writeConfigFile` round-trips the line verbatim through `activeExtraConf`
  (`config.nim`), and `mergeForeignEdits` restores the in-memory credential
  after its disk re-parse, so a mid-session config write neither drops nor
  rewrites it.

**Provisioning (private development only).** The token is user-supplied
out-of-band and never built into a client. Generate it locally, e.g.

```sh
head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; echo
```

then pass it at startup with `3code orchestrator start --token <value>`, or
put it in the host's user config under `[orchestrator] client-token` and
restart (`--token` wins). The Android client enters that same value in
Settings next to host and port and sends `Authorization: Bearer`. Never put
the value in an APK resource, a build flag, a checked-in fixture or a log
line. Rotating means a new `--token` or a config edit plus an orchestrator
restart; the local admin token and the fleet key are untouched by it.

The endpoint the client talks to is the same `endpoint` value the admin reads
from `orchestrator/local` (see §3.3); a client-scope token must not be sent to
any other host, and non-loopback binds need TLS in front (§3.3).

### 3.3 Endpoint binding

- Session RPC: `127.0.0.1` only, ephemeral port, registry file mode `0600` in a
  `0700` directory. This must not change.
- Orchestrator: default `127.0.0.1:7337`; `--bind` may widen it, but the
  contract requires the user to place TLS (reverse proxy, Tailscale, WireGuard,
  SSH tunnel) in front of any non-loopback bind. The server never enables TLS
  itself and never logs bearer tokens or pairing nonces.
- Endpoints advertised to clients: `orchestrator/local` row
  `endpoint \t token \t pid` (`orchestrator.nim:115-124`, escaped). A client
  holding a client token uses the same `endpoint` value with its own token; it
  never reads `orchestrator/local` (that file belongs to the local admin).
- URLs in fleet rows are already percent-encoded path fragments
  (`formatLocalSessionRows` uses `encodeUrl(..., usePlus = false)`); clients
  append query strings verbatim.

## 4. Identity: incarnation, session, proxy path, ids

### 4.1 Today

- **Session id**: opaque non-empty string assigned by 3code (`sessionid` in
  `/id`, column 1 of `/sessions`). It is *not* unique per process: a resumed
  session keeps its id across restarts, and a handoff keeps it across process
  replacement. Recommended charset `[A-Za-z0-9_.-]`; clients must treat it as
  opaque and URL-encode it.
- **No incarnation exists today.** `epoch` in the registry file is a write
  timestamp, not a stable instance identity. There is no turn id, row id,
  interaction id beyond the ask gate generation number (`$gen`), or operation
  id.
- **Proxy paths**: local `/sessions/<sid>`, peer
  `/peers/<machine>/sessions/<sid>`; every session subpath is appended
  (`.../events`, `.../prompt`, ...). The orchestrator splits
  `/sessions/<sid>/<subpath>` at the **first** `/` after `/sessions/`
  (`orchestrator.nim:571-575`), URL-decoding `sid` without plus mapping; the
  rest (including its leading `/`) is forwarded. Nested paths such as
  `/sessions/<sid>/interactions/<iid>` therefore work unchanged through both
  proxy layers. Top-level route matching lowercases the path, but the
  `/sessions/` and `/peers/` proxy branches match `rawPath` case-sensitively:
  **send lowercase route names**.
  The peer hop forwards **only** session routes: `/peers/<machine>/sessions/<sid>/<subpath>`
  is the one accepted shape and anything else under `/peers/` answers
  `404 no such endpoint` (task 15 — the hop presents this machine's fleet
  device token, so a wider pass-through would let a client credential borrow
  device authority on the peer). Ambiguous fragments are forwarded unaltered:
  a nested `/../...`, `/./...` or `//...` subpath reaches the session exactly
  as sent and is refused there (`404 no such endpoint`), never normalised in
  the proxy.

### 4.2 Proposed

| Id | Format | Stability |
|---|---|---|
| incarnation | 32 lowercase hex (128 random bits), new per process start | changes on every restart/handoff/respawn; identifies one running server instance for one session id (or one orchestrator process) |
| row_id | `r<n>`, `n` monotonic from 1 per incarnation | same row keeps its id across snapshots, events and reconnects within one incarnation; never reused; ids from another incarnation are ignored |
| turn_id | integer, monotonic from 1 per incarnation | identifies one agent turn; `0` before any turn |
| call_id | `t<n>`, monotonic per incarnation | pairs a `tool_call` row with its `tool_result` row |
| interaction id (`iid`) | 16 lowercase hex (64 random bits), new per armed ask/interaction | unique within and across incarnations; replaces the reusable ask-gate generation as the remote identity |
| op id | client-supplied `[A-Za-z0-9_.-]{1,64}` or server `op-<16 hex>` | request idempotency (§8) |
| client id | opaque hex from `POST /clients/register` | viewer liveness only; not an identity for work |

`incarnation` is discoverable from `/capabilities` and appears in
`/id?ext=2` (column 10), `/sessions?ext=2` (column 9), snapshot (`incarnation`
and `end_snapshot` records), and v2 error details where a stale target is
reported. Requests that target a specific instance carry `&inc=<incarnation>`;
mismatch is `409 stale_target` (§13).

`ask_id`: before task 8 this was `$gen` (a small integer reused across asks
and reset on restart) — never safe as a remote identity. As implemented in
task 8, the authoritative identity is the opaque 16-hex `iid` (§10.1) and
`/reply` matches on it with or without `ext=2` (`attach.nim` gets the `iid`
from the `ask` event and sends it back unchanged). A `gen` field remains in
the descriptor and the `ask_resolved` correlation for the terminal card but
is never the remote matching key; a generation reused after a restart cannot
resurrect an old `iid` (§9.3).

## 5. Cursor, watermark and retention semantics

### 5.1 Terms

- **seq**: 64-bit integer assigned by `bridgePushEvent` (`rpc.nim:250-264`) at
  append time; starts at 1 for a fresh bridge, never reused within an
  incarnation. Orchestrator feed has its own independent `nextEventSeq`
  (`orchestrator.nim:193-197`).
- **watermark**: the highest `seq` assigned so far in this incarnation
  (`bridgeLatestSeq`, `rpc.nim:266-268`; `GET /events?seq=1` returns it as
  `"<N>\n"` today).
- **cursor**: the `after` value a client last applied; a poll with
  `after=N` returns rows with `seq > N`, in ascending `seq` order.

### 5.2 Today (v1 wire)

- Ring retention: `EventKeep = 2000` rows per session (`rpc.nim:39`);
  orchestrator `emitOrchEvent` keeps the last 200 (`orchestrator.nim:196-197`).
- `after` parse failures silently fall back to `0` (`rpc.nim` v1 branch), which
  silently replays the whole retained ring. `after=now` snapshots the watermark.
- If a cursor is older than the retained ring there is **no signal**: the
  client silently misses the evicted rows. A restarted session (new process)
  starts `seq` again from 1, so a client's old `after` silently resumes in the
  new incarnation.
- `GET /events` has no explicit error body for a bad cursor.
- All of the above is **unchanged for v1** (no `ext=2`). `ext=2` selects the
  rules of §5.3, which are implemented (task 7) on both scopes.

### 5.3 v2 cursor rules (`cursor_v2`, implemented)

Applies to `GET /events?after=<N>&ext=2[&inc=<hex>][&cid=<hex>]` on sessions
and `GET /events?after=<N>&ext=2&wait=<ms>[&inc=<hex>]` on the orchestrator.

1. `after` defaults to `0` when absent (first poll); `after=now` is
   equivalent to `after=<current watermark>`. A non-integer, negative or
   syntactically invalid `after` → `400 invalid_input` with `reason=cursor`.
2. Carry `inc` once known. If `inc` is present and differs from the server's
   incarnation → `409 stale_target` with `current_inc=<hex>`; the client MUST
   discard its cursor and re-snapshot (§7).
3. Gap detection before sending rows: let `oldest = watermark - count + 1`
   (smallest seq still in the ring; `oldest = watermark + 1` when empty).
   If `after + 1 < oldest` **and** `after < watermark`, one or more rows between
   `after` and `oldest` were evicted → `409 expired_cursor` with detail
   `oldest_seq=<oldest> latest_seq=<watermark>`. The client MUST re-snapshot.
   (If `after >= watermark` the stream is merely empty; long-poll.)
4. `after` far in the future (`after > watermark`) is `409 stale_target` with
   `reason=cursor_ahead current_watermark=<W>` (client bug or wrong instance).
5. Replay of already-delivered rows is determined solely by `seq > after`; the
   client may be handed overlapping rows if it retries the same cursor, and
   must apply rows idempotently by (`seq`, and for rows by `row_id`).
6. Reconnect after a session restart, respawn, handoff or promotion: the new
   incarnation may keep the same `session_id`; its `seq` starts over and its
   `inc` differs, so `inc` mismatch yields `stale_target` (rule 2) and the
   client re-snapshots. If a client omits `inc`, its old `after` is judged
   against the new ring and may yield `expired_cursor` or wrong (replayed)
   rows — hence v2 clients MUST send `inc` after the first discovery.
7. The long poll wakes on: a new row, budget expiry, shutdown, or `after` no
   longer valid. It is interruptible on shutdown and must not delay control
   routes (`/id`, `/prompt`, `/cancel`, `/reply`, `/handoff`, orchestrator
   routes): the session handler runs on the async event loop, the
   orchestrator proxies via async client with a 29 s timeout for `/events`
   and 10 s otherwise (`orchestrator.nim:324-326`).
8. Implementation notes (task 7, observed):
   - Rules 3 and 4 are evaluated under one `withLock b[].gate` hold
     (`bridgeCursorCheck`), and re-evaluated on every poll slice, so a poll
     that waits while more than a ring's worth of rows goes by answers
     `expired_cursor` instead of skipping rows.
   - The session `?seq=1` watermark query keeps its v1 body (`<N>\n`) under
     `ext=2`, but the `inc` check (rule 2) runs **before** it.
   - The orchestrator's `wait` is `0..25000`; a larger value is clamped (not
     rejected), a non-integer is `400 invalid_input reason=wait`. `wait`
     absent/`0` is the non-blocking v1 behaviour (see §6.4).
   - A blocked poll is answered on shutdown: the interactive server waits up
     to 3 slices after `shutdown` before closing the listener, and the
     headless handoff pushes its `handoff` event first so the poll returns a
     clean `200` with that row. A `SIGKILL`/crash closes the connection (the
     client sees a transport error, never a 25 s hang).
   - Verified isolation: three concurrent blocked session polls leave
     `/id`, `/capabilities`, `/snapshot`, `/prompt`, `/cancel`, `/reply`
     under 2 s (measured ~ms), and two blocked orchestrator feed polls leave
     `/health`, `/capabilities`, `/sessions`, `/events` and `/admin/pair`
     equally unaffected (`tests/core/test_events_cursor.nim`,
     `tests/core/test_orch_events_cursor.nim`).
   - Cross-subscription cursors are rejected, not reinterpreted: a session
     `inc` on the orchestrator feed (and vice versa) is `409 stale_target`,
     because the two have independent `seq` and incarnation spaces.

### 5.4 Bounds [today + fixed by contract]

| Bound | Value | Where |
|---|---|---|
| session event retention | 2000 rows (`EventKeep`) | `rpc.nim:39` |
| orchestration feed retention | 200 rows | `orchestrator.nim:196` |
| session long-poll budget | 25 000 ms (`PollBudgetMs`), slice 60 ms | `rpc.nim:40-41` |
| orchestrator `/events?ext=2&wait=` budget | 0..25 000 ms, clamped; `wait` absent/`0` = non-blocking | `orchestrator.nim` (task 7) |
| orchestrator proxy timeout | 29 000 ms when the forwarded path is `/events` or ends with `/events` (the session long poll through the peer hop), 10 000 ms otherwise | `proxyToTarget` in `orchestrator.nim` |
| client poll timeout (`attach`) | 28 000 ms | `attach.nim:289` |
| session client table | 64 slots (`MaxClients`), TTL 60 s (`ClientTtlSecs`), refreshed by `/events?cid=` | `rpc.nim:42-43`, `bridgePruneClientsLocked` `:280-285` |
| prompt queue | 16 entries (`PromptQueueCap`) | `rpc.nim:44` |
| permission ask timeout | 60 000 ms default, `[settings] ask_timeout_ms` | `fatprompt/runtime.nim:361-367` |
| pairing nonce TTL | 120 s | `orchestrator.nim:26` |
| spawned-session wait | 4000 ms polling every 60 ms | `orchestrator.nim:344-352` |
| local probe timeouts | `/id` 1500 ms, register 2000 ms, sessions 2500 ms, peer proxy sync 2500 ms, attach discovery 3000 ms | `rpcclient.nim` / `orchestrator.nim` |
| op dedup | 128 ids, 300 s window (`OpDedupCap`, `OpDedupWindowSecs`, reported as `limits.op_dedup_cap`/`op_dedup_window_s`), reset per incarnation | `rpc.nim` (task 10) |
| snapshot history bound | 2000 rows (`SnapshotRowKeep`, reported as `limits.snapshot_rows`) | `rpc.nim` |

A client must tolerate any of these bounds being *lower* by reading `limits`
from `/capabilities`, and must never assume a long poll returns within its
budget if the network stalls (use its own HTTP timeout > proxy timeout).

## 6. Event families and fields

### 6.1 Session event row shape

Always 3 columns: `seq \t kind \t payload`. `payload` is escaped once at the
wire level. For v2 structured kinds, the decoded payload is a **nested TSV
payload**: `key=value` fields separated by literal TAB, with each value escaped
by the §1.1 rule (`inner escape`); the whole payload is then escaped again for
column 3 (`wire escape`). Decoding: wire-unescape column 3 → split on TAB →
split each field at the first `=` → inner-unescape the value. Repeated keys
(`opt_id`, `opt_label`) are ordered and paired. Integer/boolean values
(`seq`, `gen`, `open`, `wide_offered`) are unescaped digits.

### 6.2 Today's kinds (v1, frozen)

The 13 kinds in §1.6 with their existing `text` grammars. They remain emitted
for v1 clients and `attach.nim`. In v2 mode they remain present *alongside*
`row`/`row_delta` so v1 and v2 consumers see the same turn; clients must
deduplicate, not add, when consuming both (see §7.4).

### 6.3 Proposed kinds (v2, additive)

| kind | when | payload fields |
|---|---|---|
| `row` | a semantic row is opened, updated authoritatively, or finalized | `row_id=<rN> family=<family> state=open\|final text=<esc>` plus family fields (§9.2); the row's update sequence is the event's column-1 `seq` |
| `row_delta` | appended visible text for an open row | `row_id=<rN> text=<esc>` |
| `input_accepted` | input was accepted (§8) — implemented (task 10, v2 only) | `op=<id> queue_pos=<n> kind=prompt\|command turn=<n>` |
| `input_rejected` | input was rejected after acceptance or before — implemented (task 10, v2 only) | `op=<id> reason=<token> detail=<esc>` |
| `session_state` | state/incarnation change worth pushing — implemented (task 14, session scope; the orchestrator feed kind is §6.4) | `state=<state> turn=<n> inc=<hex>` |
| `interaction` | an interaction descriptor is published or re-published after a rejected answer — implemented (tasks 8/12) | the §10.1 positional cells (20 fixed cells, then `opt_id`/`opt_label` pairs for `choice`) joined by literal TAB, inner-escaped, then wire-escaped once more |

`ask`, `ask_resolved`, `promote`, `handoff`, `end`, `usage`, `error`, `notice`,
`retry`, `delta`, `reasoning`, `tool`, `user` are **not** redefined in v2; the
`row` stream is the semantic authority and §11 adds the identity-checked
permission descriptor via a `row` of family `interaction`.

### 6.4 Orchestrator feed (v2, `orch_feed`)

`GET /events?after=<N>&ext=2[&wait=<ms>][&inc=<orchestrator incarnation>]`:
rows stay `seq \t kind \t payload`; `wait` makes it a long poll (bounded as
§5.4), `wait` absent/0 is today's non-blocking behaviour. Cursor rules of §5.3
apply with the orchestrator's own 200-row retention. The cursor rules, the
long poll and every kind below are **implemented** (tasks 7 and 9,
`orch_feed`). Kinds:

| kind | payload fields |
|---|---|
| `peers_changed` | `text=<esc>` (today's payload, kept verbatim: `peers_changed \t <esc(text)>`) |
| `session_created` | `sid=<esc> inc=<hex> mode=<mode> cwd=<esc> source=local\|peer` |
| `session_removed` | `sid=<esc> inc=<hex> reason=exit\|terminated\|gone` |
| `session_state` | `sid=<esc> inc=<hex> state=<state> turn=<n> clients=<n>` |
| `session_activity` | `sid=<esc> inc=<hex> seq=<session event seq> summary=<esc>` (bounded summarised activity, never full text) |
| `attention` | `sid=<esc> inc=<hex> iid=<id> kind=<interaction kind> prompt=<esc>` (one per outstanding interaction; re-emitted on change, recoverable from snapshot not from history) |
| `attention_resolved` | `sid=<esc> inc=<hex> iid=<id> outcome=answered\|cancelled\|expired by=terminal\|remote\|session\|unknown` (`by=session`: the session went away with the ask still open — a `session_removed` row follows; `by=unknown`: the resolution was lost with an event-ring gap and the snapshot no longer carries the final row) |
| `turn_finished` | `sid=<esc> inc=<hex> turn=<n> outcome=end_turn\|cancelled\|error elapsed_ms=<n>` |

Source of every kind (task 9): `session_created`, `session_removed` and
`session_state` come from the reconciler's live set plus each session's
`GET /session/summary`; `session_activity`, `attention`, `attention_resolved`,
`ask_resolved` and `turn_finished` come from that session's own event ring
(one coalesced `session_activity` per poll tick, summarised as
`events=<n> last=<kind>`, never full text). When the ring has a gap
(`expired_cursor`/`stale_target`) or the summary's pending flag disagrees with
what the feed has seen, outstanding attention is re-read from the session's
`GET /snapshot`, so an ask that opened during a gap still appears and a stale
one is resolved instead of lingering. `reason=terminated` marks a session the
orchestrator was asked to stop; any other disappearance is `reason=gone`.
`source` is `local` today; a peer orchestrator's sessions are reached through
its own `GET /attention` and `/peers/<machine>/...` paths.

`ask_resolved` is **[implemented, task 8]**: the daemon mirrors every live
local session's permission resolutions by tailing that session's own event
stream (non-blocking: a watermark probe per tick, the row fetch only when the
ring moved), so a resolution produced by a terminal answer and one produced by
a remote client reach the feed alike. Payload: `session=<esc sid>` followed by
the session's structured resolution record (§11.3): `iid` (the request id),
`outcome`, `answer`, `by`, `operation`, `target`, `scope` (the grant target
`allow` asks about), `actual_scope` (the scope this resolution actually
granted), `wide_scope`, `gen`. A session that cannot be reached is skipped
without stalling the others (every probe is bounded), and a session the
daemon has not seen before starts at its current watermark (history is the
snapshot's job).

The feed is advisory: authoritative outstanding interactions come from each
session's snapshot/`interaction` records, not from replaying feed history
(one session's pending ask appears even when another session is selected; a
session removed during a wait is reported as `session_removed`).

### 6.5 Authoritative attention document: `GET /attention?ext=2`

**[implemented, task 9]** `GET /attention?ext=2[&inc=<orchestrator
incarnation>]` is the orchestrator-wide answer to "what needs an answer right
now". It is read from each visible live session itself — its
`GET /session/summary`, and its `GET /snapshot` when it reports a pending
interaction — never from feed history, so a client that missed (or was
evicted from) the `attention` row still sees the ask, and a pending ask in one
session appears even when another session is selected. Flat record document,
cells escaped once:

```
attention	2
incarnation	<32 hex orchestrator incarnation>
watermark	<orchestrator feed nextEventSeq — use as /events?after= to continue>
session	<esc sid>	<esc session incarnation>	<state>	<mode>
interaction	<esc sid>	<esc session incarnation>	<iid>	<kind>	<prompt>	<operation>	<target>	<scope>	<wide_offered>	<read_only>	<expires_ms>
unreachable	<esc sid>	<reason>
end_attention	<sessions>	<interactions>
```

- `session` lines name every visible live session, one `interaction` line per
  outstanding descriptor (same fields as the snapshot `interaction` record's
  identity, kind, prompt, operation, target, scope, `wide_offered`,
  `read_only` and remaining lifetime), and `end_attention` closes the
  document with the session and interaction counts.
- `unreachable` lines (`reason=probe_failed|snapshot_failed`) name a session
  that is still considered live but did not answer inside its bounded probe.
  One unreachable session never hides another session's ask: every probe is
  awaited and bounded (1000 ms summary, 2000 ms snapshot), so the answer stays
  prompt and unrelated sessions are unaffected.
- `ext` follows the `/snapshot` rule (absent/1/2 = the same document, larger
  values are `400 not_supported reason=ext`); `inc`, when present, follows
  cursor_v2 (`409 stale_target` with `current_inc`).
- The feed is advisory, this document is authoritative: a session removed
  while a wait is open is reported on the feed as `attention_resolved
  outcome=cancelled by=session` followed by `session_removed
  reason=terminated|gone`, and disappears from `/attention`.
- Peer sessions are not probed here (a peer orchestrator may be unreachable);
  its own `GET /attention` is the authority for its sessions.

## 7. Session snapshot and continuation

### 7.1 `GET /snapshot?ext=2` [implemented, task 6]

Replaces nothing: `GET /scrollback` stays byte-identical for `attach.nim`
(frozen `role \t text` rows, never extended). Snapshot is a flat record
document (one row per line, cells escaped once, never a nested payload):

```
snapshot	2
incarnation	<32 hex>
session_id	<esc>
cwd	<esc>
model	<esc>
mode	headless|interactive
state	idle|running|waiting_ask|retrying|error
turn	<n>
watermark	<seq at which this snapshot is consistent>
client_count	<n>
rows_truncated	0|1
omitted_before	<row_id|->
row	<row_id>	<family>	<state>	<last_update_seq>	<text>	<turn>	<call_id>	<name>	<args>	<ok>	<code>	<command>	<iid>	<kind>	<outcome>	<answer>	<by>	<last_error>	<operation>	<target>	<scope>
interaction	<pos-1>	<pos-2>	...	<pos-20>[	<opt_id>	<opt_label>]*
end_snapshot	<watermark>
```

`row` is a fixed 22-column record (tag plus 21 fields): `row_id`, `family`,
`state`, `last_update_seq`, `text`, then the optional fields in fixed order
`turn`, `call_id`, `name`, `args`, `ok`, `code`, `command`, `iid`, `kind`,
`outcome`, `answer`, `by`, `last_error`, `operation`, `target`, `scope`
(task 8 appended the last three); cells for inapplicable fields are
empty. `interaction` is the positional descriptor of §10.1 (tag plus 20 fixed
cells, then `opt_id`/`opt_label` pairs for `choice`). Every snapshot cell is
single-level escaped: there is no nested payload inside a snapshot cell.
`omitted_before` is the oldest row id present in the snapshot when
`rows_truncated=1` (`-` otherwise): every row created before it was dropped
from the retained history. `interaction` records appear only for outstanding
interactions; `row` records appear in creation order.

- All fields are computed and the watermark captured under one hold of the
  bridge lock (`b[].gate`), so the snapshot is one consistent point: every
  `row` record has `last_update_seq <= watermark`, every event with
  `seq > watermark` applies cleanly after it, and no event with `seq <=
  watermark` carries information missing from the snapshot. No separate
  flush is needed at a snapshot boundary: a row record is committed inside
  the same critical section as the `row` / `row_delta` event that carries it
  (`emitRowLocked` / `emitRowDeltaLocked` in `rpc.nim`), so a snapshot taken
  during streaming, during tool execution, while idle or while a permission
  ask waits already publishes the in-flight partial text, the open rows and
  the outstanding ask at exactly the watermark.
- History is bounded: the snapshot emits at most the retained visible history
  — `SnapshotRowKeep = 2000` rows (`rpc.nim`), reported as
  `limits.snapshot_rows`. The bound counts *visible rows* (one per user or
  assistant message, reasoning trace, tool call/result, notice, error,
  command output or interaction), not events, so it is independent of
  `event_keep`. Past the bound the oldest rows are dropped, `rows_truncated=1`
  and `omitted_before=<oldest retained row id>`: the client shows a "history
  truncated" marker and never assumes the first row is the conversation
  start. A `tool_call` whose `tool_result` was retained keeps the row; if the
  bound falls between a pair, the older half is dropped and the retained
  `tool_result` stays an unmatched result (§9.2), never merged into an
  unrelated call.
- `ext`: `/snapshot` has one shape. Absent, `ext=1` and `ext=2` all return
  the document above; an `ext` that parses as an integer above `contract`
  (2) answers `400` with the §13 body
  `error \t not_supported \t message=ext unsupported \t reason=ext`; an
  unparseable `ext` is treated as absent, as in v1 (§2.2).
- Current descriptor coverage (task 6): an outstanding permission ask is
  published as an `interaction` record whose `iid` and `gen` cells both carry
  the ask-gate generation, with `kind=permission`, the ask text as `prompt`,
  `default=deny` and `required=0`; the remaining cells are empty until task 8
  replaces the generation with the 16-hex `iid` and fills
  operation/target/scope/wide_scope/wide_offered/read_only/expires_ms.
- In-flight partial text: an open assistant row appears as a `row` record
  with `family=assistant state=open` and `text` accumulated up to the
  watermark (no separate `partial` record; `state=open` is the in-flight
  signal).
- Outstanding interactions appear as a `row` record with
  `family=interaction state=open` (chronology and stable identity) **and** as
  an `interaction` record carrying the actionable descriptor (§10.1); once
  resolved, the `row` updates to `state=final` and the `interaction` record is
  absent from later snapshots.

### 7.2 Continuation rules

1. Fetch `/capabilities` (learn `inc`, `contract`).
2. Fetch `/snapshot?ext=2`; note `W = end_snapshot`.
3. Apply snapshot records in order. Rows with `state=open` are live tails.
4. Poll `/events?after=W&ext=2&inc=<inc>` indefinitely (reconnect with the
   last applied seq). Apply only rows with `seq > last_applied`.
5. Rows arrive by `row_id`: `row` with an unseen `row_id` appends a new row at
   the end of the conversation in `seq` order; `row_delta` appends text to the
   identified open row; `row` with an existing `row_id` replaces that row's
   content/state with the new authoritative content (`state=final` carries the
   full final `text`); `interaction` event rows replace the outstanding
   descriptor for their `iid` (a final `row` for the same `row_id`/`iid`
   removes it).
6. Idempotency: applying the same event twice (same `seq`) or a `row` update
   with `seq <= last_applied_seq_for_row` is a no-op. A `row` for a `row_id`
   already present with higher or equal `seq` replaces; never appends a
   duplicate.
7. On `409 stale_target` (incarnation changed) or `409 expired_cursor`: discard
   the local conversation, reset the cursor to 0 and repeat from step 2.
8. Snapshot + continuation must reconstruct the conversation **exactly once**
   across streaming, tool execution, idle and permission-wait boundaries.

### 7.3 Interaction recovery

Snapshot (`interaction` records) is the authoritative list of answerable
descriptors. A client reconnecting mid-ask answers from the snapshot even if
the `attention`/`row` event that opened the ask was missed. Resolution arrives
as a `row` final update for the same `row_id`/`iid` (or `attention_resolved`
on the orchestrator feed). At orchestrator scope the same recovery is served
by `GET /attention?ext=2` (§6.5), which reads every visible live session's
snapshot rather than any feed history.

### 7.4 v1 duplication rule

Because §6.2 legacy kinds continue beside §6.3 rows, a v2 client renders only
`row`/`row_delta` (and `interaction` descriptors) for conversation content and
treats `user`/`delta`/`reasoning`/`tool`/`notice`/`error`/`usage`/`end` as
control signals for state and attention only (`end` still marks turn end;
`ask`/`ask_resolved` are legacy permission signals superseded by the
interaction row).

## 8. Input submission and acknowledgement

### 8.1 Today

- `POST /prompt` body is the prompt text; the server **strips leading and
  trailing whitespace** (`req.body.strip`, `rpc.nim:626` and `:979`). That
  loses deliberate leading/trailing whitespace and blank-line structure.
- Responses: `200 started\n`; `409 busy\n` (headless while a turn runs; also
  interactive while busy); `409 queue full\n` (interactive queue at 16);
  `400 error: empty prompt\n` (unless `allowEmptyPromptEnabled`, default true
  in `types.nim:150`, configurable `[settings] allow-empty-prompt`); headless
  with no session: `500 error: <initError>`.
- Interactive pushes to the hand-off queue (`bridgePushPrompt`), headless
  starts a turn immediately (`startTurn`) and rejects busy with 409. There is
  no operation id, no queue position, no dedup.
- Multiline works in the body but the wire cannot echo an acknowledgement.
- Unknown `:commands` reached the model on the headless path before task 10;
  both v1 and v2 now reject unknown colon input, and recognised headless
  commands execute through the shared dispatcher instead of starting a turn
  (implemented tasks 10/11, §8.2).

### 8.2 v2 acknowledgement (`prompt_ack`, implemented task 10)

Request: `POST /prompt?ext=2[&op=<opid>]`, body = UTF-8 prompt text **verbatim**
(no strip; v2 empty check is `body.len == 0`). `op` must match
`[A-Za-z0-9_.-]{1,64}` or the request is `400 invalid_input reason=op_id`. If
`op` is omitted the server generates `op-<16 hex>`.

Responses (v2 body is a TSV row, status 200 unless noted):

| Outcome | Status | Body |
|---|---|---|
| accepted | 200 | `accepted \t op=<id> \t queue_pos=<n> \t turn=<n> \t seq=<watermark>` |
| duplicate of an accepted op | 200 | `duplicate \t op=<id> \t queue_pos=<n> \t turn=<n> \t seq=<watermark>` |
| duplicate of a rejected op | same status/code as the original rejection | `error \t <code> \t ...` with `op=<id>` |
| busy (headless running, or session not accepting) | 409 | `error \t busy \t reason=running op=<id>` |
| queue full | 409 | `error \t busy \t reason=queue_full queue_cap=16 op=<id>` |
| empty input | 400 | `error \t invalid_input \t reason=empty op=<id>` |
| unknown command | 400 | `error \t invalid_input \t reason=unknown_command command=<esc> op=<id>` |
| terminal-only/build-gated command | 501 | `error \t not_supported \t reason=<esc> command=<esc> op=<id>` |

Semantics:

- `queue_pos=0` means the input started (or will start immediately as the
  active turn); `queue_pos>=1` is its 1-based position in the session's
  hand-off queue. Headless never queues: accepted implies `queue_pos=0`.
- Submission is recorded under `op` **before** any side effect; dedup keeps
  128 ids for 300 s. A retry with the same `op` returns `duplicate` and is
  never applied twice. After the window a retry may apply again: a client must
  not retry a request whose outcome it already knows, and must treat a
  non-duplicate answer for an op it believes it already submitted as possible
  double delivery (surface a warning; do not silently duplicate the prompt).
- Delivery is uncertain when the HTTP call fails or times out before any
  response: the client retries once with the same `op`. If the server is
  unreachable, the input may or may not exist; the client reconciles from
  snapshot/rows (a `user` row with the same text does not prove ownership —
  only the `op` outcome does; until then show the input as pending/uncertain).
- Accepted input is also published as an `input_accepted` event row (with the
  same fields) so other viewers and a reconnecting client see the ordering;
  a rejection discovered after acceptance (e.g. queue drain policy) emits
  `input_rejected`.
- Input interpretation is the server's, identical to a terminal: commands are
  detected with `ui.classifyCommand` (`ui.nim:98`), ordinary prompts go to the
  shared prompt/queue path (`bridgePushPrompt`/`bridgePopPrompt`,
  `interactiveRpcPopPrompt`, headless `startTurn`), and commands execute via
  `ui.handleCommandResult` (`ui.nim:3083`) as `library.AgentSession.command`
  does — never by a client-side command table. **Unknown colon commands are
  rejected and never forwarded to the model.** To submit literal text that
  starts with `:`, prefix it with one backslash (`\:text`); the server removes
  that single leading backslash and submits `:text` as a prompt. Multiline
  text is preserved byte-for-byte (including CR and tabs) and appears escaped
  in TSV rows.
- Acknowledgement of a *command* uses the same envelope; its output/errors are
  published as `command_output` rows (§9), not in the HTTP response.

Implementation notes (task 10):

- `turn` in the ack and in `input_accepted` is the **target turn** the input
  will run as: the session turn counter plus `max(1, queue_pos)` (so an
  immediate prompt reports the next turn, and a queued follow-up its eventual
  turn). `seq` is the `seq` of the `input_accepted` event published in the
  same bridge-lock hold as the acceptance/dedup record.
- Interactive v2 accepts while a turn is running: `queue_pos=0` when the
  prompt queue is empty and the session is idle (it will start immediately),
  otherwise the 1-based position behind the active turn and earlier queued
  entries. Legacy v1 interactive `POST /prompt` still rejects busy with
  `409 busy\n`. Headless never queues: accepted implies `queue_pos=0`, busy
  is `409 busy reason=running`.
- Dedup is per session incarnation and bounded: 128 records / 300 s
  (`OpDedupCap`, `OpDedupWindowSecs`). Both accepted and rejected outcomes are
  recorded (a rejection replays its exact status/body, with `op=<id>`); when
  the table is full the oldest record is evicted, and a retry for an evicted
  or expired op is applied as a fresh submission (clients must not retry an op
  whose outcome they know, see §8.2 above). A duplicate never publishes a
  second `input_accepted` / `input_rejected` event and never applies a second
  prompt.
- `input_accepted` (`op`, `queue_pos`, `kind=prompt|command`, `turn`) and
  `input_rejected` (`op`, `reason`, `detail`) are published only for v2; the
  v1 event stream is unchanged. Malformed `op` ids and unsupported `ext` are
  rejected before any record/event.
- Cancellation (`POST /cancel`) never drops accepted queue entries: the
  interrupted turn ends `cancelled` and the queued prompt/command runs next
  with its original `op`. Deliberate termination (`POST /session/terminate`,
  or the orchestrator `/sessions/<sid>/stop` that calls it) drains the queue
  before exit and publishes one `input_rejected` per dropped v2 entry with
  `op=<id> reason=cancelled detail=terminated` (task 14).
- Command detection (shared with the terminal, `ui.classifyCommand`): a
  leading colon after the stripped/prefix-rewritten form is a command.
  Unknown commands are `400 invalid_input reason=unknown_command
  command=<esc>` in v2 and `400 error: unknown command: ...` in v1, never
  forwarded to the model. `ckQuit`, `ckModal` (wizards), `:!` shell commands
  and `:computer` when not compiled with `-d:computerUse` are `501
  not_supported` with `reason=terminal_only|shell|build_gated`. On an
  interactive session a recognised command is accepted and queued with
  `kind=command`; the REPL dispatches it through `ui.handleCommandResult` and
  publishes `command_output` rows (never a model prompt). On a headless
  session a recognised command is executed synchronously through the same
  dispatcher (`library.AgentSession.commandStatus`, i.e. `ui.handleCommandResult`
  with the same modal/quit gates) while the session is idle: v2 answers the
  normal acceptance envelope (`kind=command`, `queue_pos=0`, `turn` = target
  turn, `seq` = the `input_accepted` event) and v1 answers `200 started`; the
  command body and its `ok` flag (including dispatcher errors) are published
  as a `command_output` row, never a model prompt. `:status` is not a built-in
  command in this tree (it is rejected as `unknown_command` like any other
  unknown name). Command forms whose terminal dispatch needs the interactive
  controller split by what a remote frontend can honestly do:
  - **Runs on the RPC worker thread (task 13, supported).** A headless command
    that runs a turn or a model call of its own — `:goal`/`:cyber` mutating
    forms (arm, `!`, `cancel`/`abort`, `new`, `rename`), `:clear <text>`, `:btw
    <question>`, `:summarize`, bare `:retry` and `:resume <id>` — is accepted
    like any command (same ack envelope, `kind=command`, `queue_pos=0`) and
    executed on the RPC worker thread, so the HTTP loop keeps serving control
    routes, `/snapshot` and interaction answers while the kickoff/side turn
    streams. Its events and rows (`user`, `delta`, `row`, `notice`, `end`) are
    published exactly like an ordinary turn's; a goal/cyber arm's `⚑`/`◈`
    kickoff item travels as a `notice` row. `:resume <id>` swaps the session
    transcript in place: `GET /id` field 6, the registry row and the snapshot
    `session_id` follow the new session id, `first_prompt` is replaced, and the
    resumed conversation is replayed into the row stream (the twin of the
    terminal's scrollback replay).
  - **Explicit `terminal_only` error (task 13).** The verbs that hand the
    screen to `$VISUAL`/`$EDITOR` — `:sandbox edit`, `:goal edit`, `:cyber
    edit`, `:cmd N edit` — answer `501 not_supported reason=terminal_only`.
    No remote equivalent exists; a client must surface it, never retry it.
  - **Explicit `controller_required` error (still open).** A typed `:detach`
    answers `501 not_supported reason=controller_required`: its remote
    equivalent is `POST /handoff`, and the lifecycle task (14) owns making the
    two agree.
- Escaped command-like text (`\:text`) is `kind=prompt` in both hosts: the
  server strips the single leading backslash and delivers `:text` as literal
  prompt text (the interactive hand-off queue carries a literal flag so the
  REPL bypasses command dispatch for it). v2 bodies are verbatim — no strip —
  and empty means `body.len == 0` (`400 invalid_input reason=empty`,
  independent of `[settings] allow-empty-prompt`); v1 keeps the stripped body
  and its `allow-empty-prompt` behaviour. Multiline bodies (tabs, CR, blank
  lines, surrounding whitespace) are preserved byte-for-byte through the
  queue, the `user` event and the turn input; the visible `user` row applies
  the usual `replayUserText` end-strip.

## 9. Semantic row schema (`semantic_rows`)

Rows are derived from authoritative visible data (the same source
`formatScrollbackTsv` and the renderer use), never from terminal layout and
never including hidden context (`<session_context>`, `<project_notes>`,
system/instruction text).

### 9.1 Fields

A `row` event payload (inner-escaped `key=value` cells, §6.1) and a snapshot
`row` record (§7.1, fixed column order) use the same field names; `row_delta`
carries only `row_id` and `text`.

| field | families | meaning |
|---|---|---|
| `row_id` | all | `r<n>`, stable within the incarnation |
| `family` | all | one of the families in §9.2 |
| `state` | all | `open` (still streaming/being updated) or `final` |
| `text` | all | visible content (escaped) |
| `turn` | all (optional) | turn id when known |
| `call_id` | tool_call, tool_result | `t<n>` pairing key |
| `name` | tool_call | tool name |
| `args` | tool_call | invocation arguments (visible form) |
| `ok` | tool_result, command_output | `0` or `1` |
| `code` | error | error class token |
| `command` | command_output | the colon command that produced the row |
| `iid` | interaction | the interaction id (§10) |
| `kind` | interaction | `permission` \| `choice` \| `confirm` \| `text` |
| `outcome` | interaction (final) | `answered` \| `cancelled` \| `expired` |
| `answer` | interaction (final) | canonical answer token or answer text |
| `by` | interaction (final) | `terminal` \| `remote` |
| `last_error` | interaction | validation error token from the last rejected answer |
| `operation` | interaction | the operation the ask is about: `sandbox-allow` \| `sandbox-readonly` (task 8) |
| `target` | interaction | the exact target asked about (canonical path or `host[:port]`) |
| `scope` | interaction | open row: the grant target `allow` writes (the ask root when the ask rule names a directory); final row: the scope this resolution actually granted (`allow` → that scope, `allow-dir` → its wide scope, any denial/cancel/expiry → empty) |

### 9.2 Families

| family | notes |
|---|---|
| `user` | the actual user prompt (`replayUserText` applied: injected context stripped) |
| `assistant` | visible answer; streamed via `row_delta` while `open`, finalized with full `text` and `state=final` |
| `reasoning` | visible reasoning only (never hidden thinking) |
| `tool_call` | invocation (`call_id`, `name`, `args`, `text` = renderer-visible invocation line) |
| `tool_result` | paired to its `tool_call` by `call_id` (`call_id`, `ok`, `text`), never by adjacency; interleaving of other rows preserves both ids |
| `notice` | notices/warnings (`»`/`⚑` style today) |
| `error` | error text plus `code` |
| `command_output` | output of an executed colon command (`command`, `ok`, `text`) |
| `interaction` | one row per permission ask or generic interaction; while open, the actionable descriptor is in the `interaction` record (§10); when final: `outcome`, `answer`, `by` |

Row ordering: rows appear in creation order; an open row keeps its position
while deltas append to its text. Tool pairing is by `call_id`; a `tool_result`
whose `tool_call` is absent (e.g. truncated by snapshot bounds) is still shown
as an unmatched result, never merged into an unrelated call. `usage` and
`retry` remain event kinds, not rows. Snapshot truncation never cuts a
`tool_call` from its `tool_result` if both fit in the retained history bound;
if it must, the retained part starts at a `row` boundary and signals
truncation (§7.1).

### 9.3 Implemented row publication (task 5)

The `row` / `row_delta` kinds and the families below are live now on both
hosts (`runRpcTurn` in the headless frontend and the interactive mirror that
feeds `interactiveRpcPushEvent`); `/capabilities` lists `semantic_rows` in
`caps` for session scope. Both hosts publish identical rows for the same
turn: the row stream is a property of the session, not of the host.

| family | source (authoritative data) | fields published |
|---|---|---|
| `user` | the submitted prompt text, `replayUserText` applied (injected `<session_context>` / `<project_notes>` stripped) | `text`, `turn`; `state=final` |
| `assistant` | the streamed visible answer: `row` with `state=open` on the first chunk, `row_delta` per further chunk, `row` with `state=final` and the full text when the model call finishes (`usage`/`end`) | `text`, `turn` |
| `reasoning` | the visible reasoning trace the provider streams (never hidden thinking); each update re-publishes the accumulated text with `state=open`, finalized with `state=final` | `text`, `turn` |
| `tool_call` | the turn loop's structured tool mirror, before the tool runs: tool name, JSON arguments as the model sent them, model tool_call id | `text` (`"<name> <args>"`, or `name` with no args), `call_id`, `name`, `args`, `turn`; `state=final` |
| `tool_result` | the same structured mirror, at the tool commit: the tool's own visible output and exit verdict | `text`, `call_id`, `ok` (`1` \| `0`), `turn`; `state=final` |
| `notice` | the harness notice text (`notice` event) | `text`, `turn`; `state=final` |
| `error` | the host's error report; `code` is the classification the host owns | `text`, `code`, `turn`; `state=final` |
| `command_output` | an executed colon command on either host (interactive REPL, headless dispatcher): the command line, its exit status and its visible body with ANSI stripped | `text`, `command`, `ok`; no `turn` (a command is not part of a model turn); `state=final` |
| `interaction` | a permission ask: `row` with `state=open` when the ask arms, `row` with `state=final` when it resolves (task 8) | open: `iid` (16 hex), `kind=permission`, `operation`, `target`, `scope` (what `allow` grants), `text` = the prompt; final: `outcome` (`answered` \| `cancelled` \| `expired`), `answer` (canonical token or `policy`), `by` (`terminal` \| `remote`), `operation`, `target`, `scope` (the scope actually granted) |

Identity rules as implemented:

- `row_id` is `r<n>` allocated in creation order per incarnation; the
  counters, open-row state, `call_id` counter and `turn` reset when a host
  starts a new bridge (new incarnation). A resumed session therefore starts
  its row numbering at `r1` again: clients must key rows by
  `incarnation` + `row_id` (§4.2).
- `turn` starts at `1` on the first `user` row and increments on every later
  `user` row. Rows published before any user row carry no `turn` field.
- `call_id` is `t<n>` allocated per tool call by the bridge. The model's own
  tool_call id is never exposed; the pair is formed by the bridge mapping it,
  so a `tool_result` whose invocation is unknown is emitted with its own
  fresh id (an unmatched result), never merged into an unrelated call.
- Tool pairing comes from the structured turn-loop mirror, **not** from the
  rendered `tool` transcript lines the v1 `tool` kind still carries: the
  legacy `tool` event publishes no row. A tool call that never reaches its
  commit (interrupted turn, unexecuted remainder of an aborted batch)
  publishes neither row.

Implemented in task 8 (permission interaction): the interaction `iid` is a
16-hex id minted per ask from a per-incarnation random seed plus a
per-incarnation counter, so a new ask always has a new id and a process
restart never reproduces an id from before it — even though the terminal
ask gate restarts its generation count at 1. The `interaction` row carries
`operation`, `target` and `scope` (open row: the allow grant target; final
row: the scope actually granted), plus `outcome`/`answer`/`by` on the final
row. The ask-gate generation is not row identity; it is only the descriptor's
`gen` cell (§10.1).

A cancelled or interrupted wait resolves as `outcome=cancelled` with an empty
`answer` (or `answer=cancel` for an explicit `cancel` answer token) and
`by=terminal`; a countdown timeout resolves as `outcome=expired` with an
empty `answer`. A terminal-only policy operation typed at the card resolves as
`outcome=answered`, `answer=policy`, `by=terminal`.

Implemented in task 12: non-permission interaction kinds (`choice`/`confirm`/
`text`) through the provider modal commands, with the descriptor published on
`GET /interactions`, in snapshot `interaction` records, as the `interaction`
event kind and as `row` family `interaction`. The session-level
`session_state` event kind (§6.3) is implemented in task 14 (emitted on an
actual state change, with the current turn and incarnation). Controller-only
headless commands are reduced to the explicit `controller_required` error
(`POST /handoff` is the wire equivalent of `:detach`; task 14).
`command_output` is implemented on both hosts (tasks 5 and 11, §8.2);
`input_accepted` and `input_rejected` are implemented (task 10, §8.2; task 14
adds the queue-drain `reason=cancelled` rejection on termination).

`ok` on a `command_output` row is the dispatcher's own verdict, not a
transport result: an informational command whose dispatcher branch reports a
refusal carries `ok=0` together with its full human text. Observed in the
task-17 acceptance pass: bare `:goal` with nothing armed yields `ok=0` and
`text="no goal active; arm one with :goal <text>"` (the terminal renders the
same body); `:a` with no outstanding ask and `:sandbox bogus` behave the same
way. A client must render `text` and read `ok=0` as “the command declined”,
never as a failed request: the `POST /prompt` acknowledgement for the same
submission was `200 accepted`.

## 10. Generic interaction descriptors

### 10.1 Descriptor

The descriptor is a **positional** record: 20 fixed cells followed, for
`kind=choice` only, by an even number of `opt_id`/`opt_label` cells (at most
32 option pairs). Cells:

| # | cell | applies to | meaning |
|---|---|---|---|
| 1 | `iid` | all | 16 lowercase hex, authoritative identity (`[0-9a-f]{16}`) |
| 2 | `kind` | all | `choice` \| `confirm` \| `text` \| `permission` |
| 3 | `prompt` | all | human-readable question/label |
| 4 | `default` | all | `choice`: option id or `-`; `confirm`: `yes`\|`no`\|`-`; `text`: default text or `-`; `permission`: `deny` (never an allow default) |
| 5 | `required` | all | `0`\|`1` — whether dismissal without an answer is allowed |
| 6 | `command` | all | optional colon-command context (empty when none) |
| 7 | `operation` | permission | e.g. `sandbox-allow`, `command-run` |
| 8 | `target` | permission | exact path/host/command asked about |
| 9 | `scope` | permission | exact grant target for `allow` |
| 10 | `wide_scope` | permission | exact grant target for `allow-dir` |
| 11 | `wide_offered` | permission | `1` only when the terminal card would offer the directory/domain choice today |
| 12 | `read_only` | permission | `0`\|`1` |
| 13 | `gen` | permission | terminal ask-gate generation for display/diagnostics only — never identity |
| 14 | `expires_ms` | all | remaining lifetime in ms (`0` = no timeout) |
| 15 | `max_len` | text | maximum answer length in characters (`0` = unlimited) |
| 16 | `multiline` | text | `0`\|`1` |
| 17 | `yes_label` | confirm | label for `yes` |
| 18 | `no_label` | confirm | label for `no` |
| 19 | `validate` | text | empty, `nonempty`, or `regex:<pattern>` (anchored, evaluated server-side) |
| 20 | `last_error` | all | error token from the last rejected answer (empty when none) |
| 21+ | `opt_id`, `opt_label` pairs | choice | ordered options; ids match `[A-Za-z0-9_.-]{1,64}` |

Cells inapplicable to a kind are empty in snapshot records; a live event
payload always carries all 20 fixed cells (then option pairs) in this order.

A `permission` descriptor as implemented in task 8 fills: cell 1 `iid` (16
hex); cell 2 `permission`; cell 3 the card prompt (`allow <shown>?` /
`readonly <shown>?`); cell 4 `deny`; cell 5 `0`; cell 6 empty; cell 7
`operation` — `sandbox-allow`, or `sandbox-readonly` for a read-only ask;
cell 8 `target` — the canonical path or `host[:port]` asked about; cell 9
`scope` — the path an `allow` answer actually grants (`sandbox.allowGrantTarget`:
under a directory ask rule the gate widens the grant to the ask root, so the
descriptor names that root instead of promising a narrower scope); cell 10
`wide_scope` — the grant target of `allow-dir` (the parent directory, or the
entire `*.domain` for a subdomain); cell 11 `wide_offered` — `1` only when
the terminal card offers that option today; cell 12 `read_only`; cell 13
`gen` — the terminal ask-gate generation, diagnostics only; cell 14
`expires_ms` — the remaining countdown at the moment the snapshot was taken
(`fatprompt.askGateDeadlineMs`, so a terminal key press that restarts the
countdown is reflected; `0` when the wait is not armed); cells 15–20 empty.

Where the descriptor appears:

- Snapshot: an `interaction` record is the literal tag plus cells 1–20 plus
  option pairs as its columns, each cell single-level escaped (§7.1).
- Live stream: event kind `interaction`, payload = cells 1–20 plus option
  pairs joined by literal TAB and inner-escaped, then wire-escaped as column 3
  (double escaping for values). A `row` event with
  `family=interaction state=open` is emitted immediately before it so
  chronology and identity are present in the row stream.
- `GET /interactions` [implemented, task 12]: returns the same `interaction`
  rows as the snapshot for all outstanding interactions (empty body when
  none); snapshot recovery does not depend on it.

Permission target paths may be redacted by the server when a configured
secret would be shown; descriptors never contain credentials, tokens or
secrets.

Kind answer grammars:

- **choice**: answer text = exactly one `opt_id`.
- **confirm**: answer text = `yes` or `no`.
- **text**: raw UTF-8 value, not trimmed; validated by cell 19 and capped by
  cell 15.
- **permission**: answer token per §11 (`allow`, `allow-dir`, `deny`,
  `cancel`), normally submitted via `POST /reply`.

### 10.2 Answering

`POST /interactions/<iid>?ext=2&inc=<incarnation>` body = raw answer text
(UTF-8; for `choice` an option id, `confirm` `yes`|`no`, `text` the value;
permission uses §11 tokens and is normally answered via `/reply`). Response:

- `200 answered \t iid=<iid> \t answer=<esc> \t outcome=answered` — first valid answer wins.
- `400 error \t invalid_input \t reason=<out_of_range|validation_failed|empty|too_long> iid=<iid> ...`
  — the interaction stays outstanding with the same `iid`; the descriptor is
  re-published with cell 20 (`last_error`) set so a retry is possible.
- `501 error \t not_supported \t reason=terminal_only iid=<iid>` for
  interactions with no remote equivalent (task 12/13 classification).
- `409 error \t stale_target \t reason=<unknown|resolved|expired|incarnation> iid=<iid>`
  when the id is not outstanding (unknown, already answered, cancelled, timed
  out, or server restarted). `current_inc=<hex>` accompanies incarnation
  mismatch; `current=<iid>` accompanies a stale id while another interaction
  is outstanding.
- `409 error \t busy ...` is not used for interaction answers; answering is
  never gated on the turn's running state (that is the point of an ask).

Identity matching is exact: `iid` must equal the currently outstanding id and,
when `inc` is supplied, match the incarnation. Competing terminal and remote
answers are resolved at the authoritative gate: the first valid answer for the
outstanding `iid` is applied atomically; every later answer (from either side,
including a duplicate) gets `stale_target`. A terminal answer publishes
resolution to all clients (row final + `attention_resolved` where present). A
cancelled turn cancels its outstanding interaction with outcome `cancelled`
(does not count as an answer and grants nothing). An interaction re-published
after a failed validation keeps its identity; a new interaction always gets a
new `iid` (the same `gen` may be reused after a restart but never resurrects an
old `iid`).

Implemented in task 12: `choice`, `confirm` and `text` descriptors are live on
both hosts (`GET /interactions`, snapshot `interaction` records and the
`interaction` event kind; a `row` of family `interaction` opens and finalizes
with the resolution). The RPC host drives the provider wizards
(`:provider add|edit|update|new|pull`) through the structured transport —
`wizardInteractionHook` publishes one descriptor per wizard field, with
defaults, `nonempty`/`regex:` server-side validation, choice/confirm options
and cancellation. Terminal-typed `:provider` commands keep the original
terminal wizard path byte-for-byte. A remote modal command on an interactive
session runs on the REPL controller with the terminal input queue as a live
answer path, so terminal and remote answers race at the same first-wins gate.
Cancellation is `POST /interactions/<iid>?ext=2&cancel=1` (or
`POST /interactions/<iid>/cancel`, or `POST /cancel`), resolving with
`outcome=cancelled` and `answer=cancel`; a canceled turn/wizard resolves
`outcome=cancelled` too. Subscription browser logins remain an explicit
terminal-only error (`subscription login requires an interactive terminal`).

## 11. Permission answer semantics

### 11.1 Mapping

`POST /reply?ext=2[&inc=<incarnation>]` body: `<ask_id>\t<answer>` where
`ask_id` is the interaction `iid` (raw, no escaping needed; `[0-9a-f]{16}`).
`inc`, when present, must equal the session incarnation or the answer is
refused with `409 stale_target reason=incarnation current_inc=<hex>`.

Processing order as implemented in task 8 (the whole check runs before any
decision reaches the gate):

1. Body is split at the first TAB (`ask_id`, answer); both cells are
   unescaped once, so an escaped or raw safe-charset id is the same value.
   Missing body → `400 invalid_input reason=empty`; missing TAB or empty
   `ask_id` → `400 invalid_input reason=missing_id`; empty answer →
   `400 invalid_input reason=empty`; an answer that is not a known token →
   `400 invalid_input reason=invalid_answer`.
2. The submitted `ask_id` is compared with the currently outstanding `iid`
   under the bridge lock. No outstanding ask → `409 stale_target
   message=no pending ask reason=<unknown|resolved|expired> ask=<id>` (the
   reason names the last resolved ask's outcome when the id matches it,
   otherwise `unknown`). A different outstanding ask → `409 stale_target
   message=stale ask reason=unknown ask=<id> current=<outstanding iid>` — the
   outstanding ask is untouched. v1 (no `ext=2`) answers `404 no_pending_ask`
   for both.
3. `allow-dir` with `wide_offered=0` → `400 invalid_input
   reason=no_wide_scope iid=<iid>` (nothing posted, the ask stays armed).
4. Only then is the decision posted to the gate, stamped with the generation
   of the ask it was validated against (`postAskAnswer(answer, gen)` /
   `postAskCancel(gen)`). The gate applies a submission only if its
   generation is still the armed one, so a decision validated against an ask
   that has just resolved cannot land on the next ask; and the gate's single
   submission slot is first-wins, so a duplicate or a terminal/remote race
   applies exactly one answer.

Success response: `200 ok` on v1; on `ext=2`:
`200 answered \t iid=<iid> \t answer=<canonical token> \t outcome=answered`.
A `200` means the decision was validated and posted for the outstanding ask;
the resolution itself arrives on the session event stream (§11.3) once the
waiting owner applies (or times out) the ask.

Canonical answer tokens and their exact meaning (matching the terminal card at
`turns.nim:652-800`, `fatprompt/runtime.nim:447-452`):

| Answer | Gate action | Effect |
|---|---|---|
| `allow` | `saAllow` | grant the operation for exactly the descriptor's `scope` target, then retry/continue |
| `allow-dir` | `saAllowDir` | grant for exactly the descriptor's `wide_scope` (directory component or entire domain), **only when `wide_offered=1`** |
| `deny` | `saDeny` | decline this attempt once; no policy rule is written (the next attempt asks again) |
| `cancel` | `postAskCancel(gen)` | end the wait without granting or denying anything |

Accepted spellings (case-insensitive): `allow|a|yes|y|Allow`, `allow-dir|
allowdir|dir|ad|Folder`, `deny|d|no|n|Disallow`, `cancel|c|esc`. The
canonical tokens above are what the resolution row and `ask_resolved` carry,
whatever spelling the client sent; v2 clients SHOULD send the canonical
tokens, and the legacy aliases (including `Allow`/`Folder`/`Disallow`) stay
accepted without `ext=2` too.

### 11.2 Never broaden `allow-dir`

- The client never sends a path, directory, host or rule: only the four
  tokens. The scope is computed server-side (`scope`, `wide_scope` in the
  descriptor) from the request that raised the ask — a remote answer cannot
  name a wider directory, a different host or a policy rule.
- `allow-dir` when `wide_offered=0` MUST be rejected with
  `400 error\tinvalid_input\treason=no_wide_scope iid=<iid>` and change
  nothing; it must never be coerced into `allow`, into a broader grant, or into
  a rule added for the parent directory/domain.
- `allow-dir` grants exactly `wide_scope`, which is the same target the
  terminal's `:f`/`:ad` card option grants today (`dirComponent(target)` or the
  entire domain for host asks) — never the filesystem root, home, `/`, or a
  user-supplied prefix.
- Terminal-only card actions (`askRule`: typing an arbitrary `:sandbox` policy
  command at the card, `sandboxcmd.nim` `CommandProcs`) are **not** accepted
  over `/reply` or `/interactions/<iid>`; the body is a fixed token and
  any other input is `400 invalid_input` (or `not_supported`), never forwarded
  to the model or executed as a command. A client must not emulate policy
  editing by composing tokens.
- A permission ask is answerable only while it is the outstanding ask for the
  session and (for `allow-dir`) only when the descriptor offered that scope.
  First valid answer wins at the gate (`fatprompt/runtime.nim` single
  submission slot, first-wins, generation-checked); a delayed answer for an
  earlier ask is `409 stale_target` (`message=stale ask`) and leaves the
  currently armed ask untouched. When the terminal and a remote answer race,
  exactly one is applied and exactly one resolution is published.
- Headless/ttyless sessions cannot arm the gate (`askGateAvailable()`
  false): they emit no `ask`/`interaction` permission rows and `/reply`
  returns `404 no_pending_ask` today (v2: `409 stale_target reason=unknown`
  `ask_remote=0` from `/capabilities`). A remote client must not assume an
  ask can be raised until `ask_remote=1`.

### 11.3 Resolution [implemented, task 8]

When the waiting owner of the ask gate finishes — an answer it accepted, a
cancel, or the countdown — it reports one `AskResolution` (outcome, canonical
answer token, and `by` = the side the accepted submission came from, else
`terminal`) and the session publishes:

- the `interaction` row final update (`state=final`, `outcome`,
  `answer`, `by`, `operation`, `target`, and `scope` = the scope the
  resolution actually granted: `allow` → the descriptor's `scope`,
  `allow-dir` → `wide_scope`, anything else → empty);
- the `ask_resolved` event, a structured inner-escaped `key=value` record
  (wire-escaped once more as column 3), to every client of the session:
  `iid` (the request id), `outcome`, `answer`, `by`, `operation`, `target`,
  `scope` (the descriptor's allow grant target), `actual_scope` (the scope
  this resolution actually granted), `wide_scope`, `gen`;
- the same record on the **orchestrator-wide feed** as a `kind=ask_resolved`
  row (§6.4): the orchestrator mirrors it from the session's event stream
  with `session=<sid>` prepended, so a client watching only the wide feed
  sees the resolution with the operation, target, requested scope, actual
  scope, answering side and request id — whether the answer came from a
  terminal, a remote client, or the countdown.

Because the gate owns the single applied decision, the `row` final update,
the session `ask_resolved` event and its wide-feed mirror each appear exactly
once per ask, whether the answer came from the terminal, a remote client, a
duplicate, or a lost race; a denial, cancel or expiry carries an empty
`actual_scope` (nothing was granted).

## 12. Session lifecycle: detach vs cancellation vs termination

| Action | Route | Effect on work | Effect on process | Respawn eligible |
|---|---|---|---|---|
| Detach client (viewer leaves, poll dropped, TTL expires) | `DELETE /clients/<cid>`, dropped poll, 60 s TTL | none — turn, queue, ask stay | none | n/a |
| Handoff / detach session (move ownership) | `POST /handoff[?force=1&mode=headless\|promote]` | none — session continues in the new owner; forced interrupts the running turn only to unwind | old process exits/reloads; new incarnation | yes (`autoResume`) |
| Cancel active turn | `POST /cancel[?ext=2&inc=&turn=]` — implemented (task 14) | active turn interrupted, ends with `end cancelled`; session and conversation survive; accepted queue entries stay and run next | none | n/a |
| Deliberate fleet termination | `POST /sessions/<sid>/stop[?inc=]` — implemented (task 14) | ends the session: clears `autoResume`, records the stopped sid and terminates the live process through its `/session/terminate` (fallback forced handoff for an older session); stale `inc` → 409 and no effect | live process exits; no respawn (`reconcileOnce` skips `autoResume=false`) | **no** |
| Deliberate session termination | `POST /session/terminate?ext=2&inc=<hex>` — implemented (task 14), `200 terminated\n` | same as stop, session-local; cancels outstanding interactions, drains queued input with `input_rejected`, interrupts a running turn and ends the process (interactive does not detach into a headless successor); without a reachable orchestrator it still ends the process | process exits | no (and orchestrator, if present, must be told to clear `autoResume` or the session id must be stopped through the orchestrator route) |
| Crash / killed process | n/a | work lost in flight | gone | yes if `autoResume` is set: `reconcileOnce` respawns a detached headless session |
| Session swap (`/session/new`) | `POST /session/new?dir=DIR` | headless reopens in DIR (busy → `409 busy`); interactive refuses `409 error: interactive session cannot switch dir` | same process, new session id | n/a |

A deliberate stop reports its own lifecycle on the orchestrator feed (task 9):
the stopped session's incarnation is announced as `session_removed` with
`reason=terminated` (an unintentional disappearance is `reason=gone`), and any
interaction it still had outstanding is resolved first as
`attention_resolved outcome=cancelled by=session`, so a client waiting on that
ask clears it instead of hanging. The same in-flight ask disappears from
`GET /attention` (§6.5).

Lifecycle rules fixed here for later tasks:

1. Client loss is never a termination signal: a dropped long poll or `DELETE
   /clients/<cid>` leaves a turn, queue and pending interaction intact.
2. Cancellation never terminates the session and never drops accepted queue
   entries silently: an accepted prompt either runs (after the cancelled turn
   unwinds) or is explicitly rejected with an `input_rejected` row carrying
   its `op`.
3. Deliberate termination is idempotent `200` at the orchestrator today even
   when the session is already gone (`POST /sessions/<sid>/stop` returns
   `stopped\n` after clearing any desired row; v2 adds `inc` validation where
   an incarnation is supplied: mismatch → `409 stale_target` and **no effect**
   on the current session). Terminating the wrong incarnation must never kill
   a newer session that reused the same `session_id`.
4. A stale cancel (`inc` or `turn` mismatch when supplied) is `409 stale_target`
   and must not interrupt a newer turn.
5. Handoff/promotion changes the incarnation (new process). Clients detect it
   via `inc` mismatch on `/events` and re-snapshot; the session id is unchanged
   so reconnect is by session id.
6. `POST /session/terminate?ext=2` is only honoured with a matching `inc`;
   without `inc` it is rejected `400 invalid_input reason=missing_inc`
   (deliberate destruction requires identity).

Implementation notes (task 14):

- `POST /cancel?ext=2&inc=<hex>&turn=<n>` validates identity before touching
  anything: wrong `inc` → `409 stale_target reason=incarnation current_inc=…`,
  wrong `turn` → `409 stale_target reason=turn turn=<current>` (the current
  turn; while a turn has been accepted but its `user` event is not published
  yet, `turn = b.turn + 1` is accepted). A stale cancel has no effect: it does
  not cancel a pending interaction and does not interrupt a newer turn. The
  success bodies stay the legacy `ok\n` (cancelled) and `idle\n` (nothing to
  cancel).
- `POST /session/terminate?ext=2&inc=<hex>`: missing `inc` →
  `400 invalid_input reason=missing_inc`; wrong `inc` →
  `409 stale_target reason=incarnation current_inc=…`; matching `inc` →
  `200 terminated\n` after cancelling a pending generic interaction/ask,
  draining queued v2 entries (each an `input_rejected` with its `op`), setting
  the terminate flag and forcing handoff/interrupt. A headless process exits
  through its normal announce-then-shutdown handoff path; an interactive
  process prints `terminated` and exits instead of detaching/promoting.
- Orchestrator `POST /sessions/<sid>/stop?inc=<hex>` validates the supplied
  `inc` against the live session's `/session/summary` incarnation when one is
  running; a mismatch answers `409 stale_target reason=incarnation
  current_inc=<live>` and changes nothing (neither `autoResume` nor the
  process), so an old incarnation can never terminate a newer process that
  reused the session id. Without a live session it is the idempotent
  `stopped\n` cleanup. A matching stop clears `autoResume`, records
  `stoppedSids[sid]` (for `session_removed reason=terminated`), then calls the
  session's `/session/terminate` (falling back to a forced `/handoff`).
- The orchestrator reconciler now reaps its dead forked children
  (`waitpid(WNOHANG)`) before probing: a killed session no longer sits as a
  zombie that `pidAlive` reports as live (which had blocked the auto-resume's
  directory lock with `already open (pid N)`). The daemon loop also runs the
  reconciler and feed mirror while it is waiting for the next connection, so
  crash auto-resume and feed lifecycle events do not depend on HTTP traffic.
- `GET /id?ext=2` appends column 10 `incarnation`, 11 `contract`, 12
  `watermark` (`id_ext` capability); v1 stays 10 columns. Session
  `/capabilities` advertises `id_ext` and `lifecycle_v2`, orchestrator
  `/capabilities` advertises `lifecycle_v2`.
- Client loss is unchanged and never a termination signal: a dropped long
  poll, `DELETE /clients/<cid>` (`bridgeUnregisterClient`) or the 60 s TTL
  prune only updates the client table (`bridgeActiveClientCount`,
  `bridgePickLocalTtyClient`); a turn, queue entry and pending interaction
  survive, and a fresh client replays from `/events?ext=2&after=0&inc=` or
  `/snapshot`. `attach.nim`'s `tryReconnect` keeps reconnecting by session id
  after a handoff (new incarnation).

## 13. Error catalogue

### 13.1 v2 structured error body (`ext=2` or new routes)

One TSV row: cell 1 is `error`, cell 2 the code, cell 3+ escaped `key=value`
detail cells separated by real TABs:

```
error<TAB><code><TAB>message=<esc>[<TAB>key=value ...]
```

Detail fields always include `message=<esc>`; additional fields are
code-specific. Each cell value is escaped once (§1.1).

### 13.2 Legacy bodies (no `ext=2`)

Unchanged. The table lists them so clients and tests can assert both.

| Condition | HTTP | v2 code | Detail fields | Legacy body today |
|---|---|---|---|---|
| missing/malformed/wrong bearer | 401 | `unauthorized` | `message` | `unauthorized\n` |
| `Origin` header present | 403 | `forbidden` | `reason=origin` | `forbidden: origin header\n` |
| non-loopback `Host` (session only) | 403 | `forbidden` | `reason=host` | `forbidden: host\n` |
| admin/local-only route with lower scope | 403 | `forbidden` | `reason=scope` | `forbidden: local admin token required\n` |
| `/peers/sync` fleet mismatch | 403 | `forbidden` | `reason=fleet` | `forbidden: fleet mismatch\n` |
| bad/expired pair nonce | 401 | `unauthorized` | `reason=pair_nonce` | `error: invalid or expired pair nonce\n` |
| malformed input (bad `ext`, bad `op`, bad cursor, empty prompt, empty reply, missing ask id, empty/invalid answer token, unsupported charset) | 400 | `invalid_input` | `reason=...` (`empty`, `missing_id`, `invalid_answer`), `iid`/`ask`/`op` when relevant | `error: empty prompt\n`, `error: empty reply\n`, `error: missing ask id\n`, `error: invalid answer\n`, or `no such endpoint\n` for bad `ext` (v1) |
| out-of-range choice, failed validation, `allow-dir` without `wide_offered` | 400 | `invalid_input` | `reason=out_of_range\|validation_failed\|no_wide_scope`, `iid` | `error: no_wide_scope\n` for `/reply` (v1); n/a for new routes |
| session busy / turn active | 409 | `busy` | `reason=running` | `busy\n` |
| prompt queue full | 409 | `busy` | `reason=queue_full`, `queue_cap=16` | `queue full\n` |
| no pending ask / wrong ask id / wrong interaction id / resolved / expired | 404 today (`404 no_pending_ask`) | `stale_target` (409) | `reason=unknown\|resolved\|expired`, `ask` (and `current` for a stale ask while another is armed) | `no_pending_ask\n` (v2 always structured); `/reply` done (task 8) |
| wrong incarnation, cursor ahead, wrong turn | 409 | `stale_target` | `reason=incarnation\|cursor_ahead\|turn`, `current_inc` (cursor-ahead carries `current_watermark`), `turn` = current turn | n/a (new); `/events` part done (task 7); `/cancel` and `/session/terminate` done (task 14) |
| cursor older than retained ring | 409 | `expired_cursor` | `oldest_seq`, `latest_seq` | n/a (silent gap today); `/events?ext=2` done (task 7) |
| legal route in wrong state (interactive `/session/new`, terminate without inc) | 409/400 | `invalid_state` | `reason=...` | `error: interactive session cannot switch dir\n` |
| upstream timeout | 502 | `upstream_lost` | `reason=timeout`, `upstream=<esc>` | `error: upstream timeout\n` |
| upstream unreachable | 502 | `upstream_lost` | `reason=unreachable`, `detail=<esc>` | `error: upstream unreachable: <msg>\n` |
| missing session | 404 | `missing_session` | `session=<sid>` | `error: session not running: <sid>\n` |
| unknown peer / unknown session route | 404 | `missing_session` | `reason=peer\|route`, `peer=<esc>`/`path=<esc>` | `error: unknown peer: <name>\n`, `no such endpoint\n` |
| feature/route not supported (terminal-only interaction, compiled-out capability, headless command needing the interactive controller, `/interactions/<iid>` on a server without `interactions`, unsupported `ext` > 2) | 501 (or 400 for `ext`) | `not_supported` | `reason=<esc>` (`terminal_only\|shell\|build_gated\|controller_required`) | `no such endpoint\n` today |
| wrong method | 405 | `method_not_allowed` | `method=<esc>` | `method not allowed\n` |
| spawn failure / spawned session did not register | 500 | `internal_error` | `reason=spawn_failed\|not_registered` | `error: failed to spawn session\n` / `error: spawned session did not register\n` |
| headless session has no model session (init error) | 500 | `internal_error` | `reason=init_error`, `detail=<esc>` | `error: <initError>\n` |

`internal_error` is the one code beyond the requested catalogue, used only for
today's 500 spawn/init failures. `expired_cursor` is 409 (state conflict, same
as `stale_target`) so clients handle exactly two conflict codes with distinct
codes in the body.

## 14. Escaped-TSV examples for every row family

Legend: in the code blocks, `\t`, `\r`, `\n`, `\\` are the two-character wire
sequences (backslash + letter), not literal control bytes. A newline not
written as `\n` inside a block is a row terminator. The canonical tricky value
used throughout is the raw text

```
C:\tmp\a<TAB>b<CR><LF>c
```

whose single-level escaped form is `C:\\tmp\\a\tb\rc\nc`.

### 14.1 `GET /id` (v1, and v2 appended columns)

Raw values: cwd `/home/u/C:\dev`, model `stub/model`, session `s1`, state
`waiting_ask`, mode `interactive`, clients `1`.

```
# v1 (10 columns) — wire
4242	/home/u/C:\\dev	stub/model	1	0.10.0-orchestrator-6d742014	s1		waiting_ask	interactive	1

# v2 (?ext=2) appends: 10 incarnation, 11 contract, 12 watermark
4242	/home/u/C:\\dev	stub/model	1	0.10.0-orchestrator-6d742014	s1		waiting_ask	interactive	1	9f2c41d0a7b34e65b1c2d3e4f5061728	2	418
```

Raw `cwd` had no tab/CR/LF; if cwd were `/tmp/a<TAB>b` it would appear as
`/tmp/a\tb`. `parseIdRow` reads 0–6 and optional 7–9 only; columns 10–12 are
ignored by old clients.

### 14.2 `GET /sessions` (v1, and v2 appended columns)

Local row with machine empty, proxy path `/sessions/s1`:

```
# v1 (9 columns) — wire
	s1	4242	/home/u/C:\\dev	stub/model	idle	headless	1	/sessions/s1

# peer row (v1)
laptop	s1	4242	/home/u/C:\\dev	stub/model	running	interactive	2	/peers/laptop/sessions/s1

# v2 (?ext=2&all=1) appends 9 incarnation, 10 contract, 11 first_prompt,
# 12 first_prompt_truncated, 13 last_activity_seq, 14 last_activity_ts,
# 15 pending_interactions, 16 pending_count, 17 orch_version
# A row that stops at column 16 is orch_version 0.
laptop	s1	4242	/home/u/C:\\dev	stub/model	running	interactive	2	/peers/laptop/sessions/s1	9f2c41d0a7b34e65b1c2d3e4f5061728	2	C:\\tmp\\a\tb\rc\nc	1	418	1789123456	interaction:7a1b2c3d4e5f6071	1	1
```

The `first_prompt` cell has the raw prompt with tab/CR/LF escaped once (as
shown); injected `<session_context>`/`<project_notes>` are excluded via
`replayUserText`, and long prompts are truncated to a bounded length with
`first_prompt_truncated=1`. `pending_interactions` is a `;`-separated list of
`kind:iid` tokens (safe charset only). Old parsers require ≥9 cells and ignore
the rest.

[Implemented in task 4] The orchestrator fills columns 9–16 from the
session's own `GET /session/summary` (see §16, session-level routes): the
cells that route returns are escaped once and re-emitted verbatim. A session
that predates the route yields empty/`0` cells for columns 9–16 (its row is
never dropped). Column 17 is `orch_version`: `0` when the summary does not
report it, which is every long-running binary from before the orchestrator
release. The phone greys those chats out instead of opening them.
`first_prompt` is bounded to 512 UTF-8 bytes
(`FirstPromptMaxBytes`); the session's own `GET /capabilities` advertises
`caps=capabilities` and the orchestrator's advertises
`caps=capabilities,sessions_ext`. `first_prompt` appears once the transcript
holds the first user message: at session start for a resumed session,
otherwise after the first turn commits it.

### 14.3 `GET /scrollback` (frozen, no v2 columns)

```
user	C:\\tmp\\a\tb\rc\nc
assistant	Done.\tnext
```

Decoded row 2 text is `Done.\tnext` (a real tab inside the text, escaped as
`\t`). Appending any column after the text would change `Done.\tnext` to
include the separator — hence never extended.

### 14.4 `GET /capabilities`

```
contract	2
min_contract	1
server	0.10.0-orchestrator-6d742014
scope	session
incarnation	9f2c41d0a7b34e65b1c2d3e4f5061728
mode	interactive
ask_remote	1
caps	capabilities,id_ext,snapshot,cursor_v2,prompt_ack,semantic_rows,interactions,ask_identity,lifecycle_v2
limits	event_keep=2000,poll_budget_ms=25000,prompt_queue_cap=16
```

### 14.5 Session event rows, v1 kinds

```
12	user	C:\\tmp\\a\tb\rc\nc
13	delta	Hello\tworld\r\n
14	reasoning	Checked C:\\tmp
15	tool	    read_file\tC:\\tmp\\a
16	notice	» retrying in 2s
17	usage	prompt=120 completion=45 window=128000 elapsed=3.2s
18	retry	rate limited; retrying
19	error	provider failed: C:\\tmp\\x
20	end	end_turn
21	ask	7a1b2c3d4e5f6071\tallow ./vault/out.txt?
22	ask_resolved	iid=7a1b2c3d4e5f6071\toutcome=answered\tanswer=allow-dir\tby=remote\toperation=sandbox-allow\ttarget=C:\\\\tmp\\\\a\tscope=C:\\\\tmp\\\\a\tactual_scope=C:\\\\tmp\twide_scope=C:\\\\tmp\tgen=17
23	promote	cid-7f3a\ts1
24	handoff	s1
```

Row 12's decoded `text` is the raw prompt with a real TAB, CR and LF. Row 21's
subfields are split on TAB without inner escaping: `iid` (16 hex) and the
rendered ask prompt (no tabs). Row 22 is the structured resolution record:
unescape column 3 once, split on TAB, split each cell at the first `=`, then
unescape each value once (so `target` decodes to `C:\tmp\a`; `scope` — what
`allow` would grant — is that same file, `actual_scope` — what `allow-dir`
granted — is the directory `C:\tmp`, and `wide_scope` is `C:\tmp`).

### 14.6 Session event rows, v2 `row` family, every family

A `row` event payload is `key=value` cells joined by literal TAB; each value is
inner-escaped once and the whole payload is wire-escaped again for column 3.
Example raw assistant text `C:\tmp\a<TAB>b<CR><LF>c`: inner
`C:\\tmp\\a\tb\rc\nc`, wire `C:\\\\tmp\\\\a\\tb\\r\\nc`.

```
# wire rows: every row below has exactly 3 columns (real TAB separators).
# Column 3 is decoded here in comments so the escaping is checkable.
31	row	row_id=r1\tfamily=assistant\tstate=open\ttext=C:\\\\tmp\\\\a\\tb\\r\\nc
# decoded col 3: row_id=r1<TAB>family=assistant<TAB>state=open<TAB>text=C:\\tmp\\a\tb\rc\nc
32	row_delta	row_id=r1\ttext= more text\\twith\\ttab
33	row	row_id=r2\tfamily=user\tstate=final\ttext=C:\\\\tmp\\\\a\\tb\\r\\nc\tturn=3
34	row	row_id=r3\tfamily=reasoning\tstate=final\ttext=considering C:\\\\tmp
35	row	row_id=r4\tfamily=tool_call\tstate=final\ttext=read file C:\\\\tmp\\\\a\tcall_id=t1\tname=read_file\targs=C:\\\\tmp\\\\a
36	row	row_id=r5\tfamily=tool_result\tstate=final\ttext=line1\\nline2\\r\\nline3\\treturn\\nC:\\\\tmp\tcall_id=t1\tok=1
37	row	row_id=r6\tfamily=notice\tstate=final\ttext=retrying in 2s
38	row	row_id=r7\tfamily=error\tstate=final\ttext=C:\\\\tmp\\\\x\tcode=provider
39	row	row_id=r8\tfamily=command_output\tstate=final\ttext=mode\\tnormal\\nmodel\\tstub/model\tok=1\tcommand=:Status
40	row	row_id=r9\tfamily=interaction\tstate=final\ttext=\tiid=7a1b2c3d4e5f6071\tkind=permission\toutcome=answered\tanswer=allow\tby=terminal\toperation=sandbox-allow\ttarget=C:\\\\tmp\\\\a\tscope=C:\\\\tmp\\\\a
```

Decoded values: row 32 appends ` more text<TAB>with<TAB>tab`; row 36 yields
`line1<LF>line2<CR><LF>line3<TAB>return<LF>C:\tmp`; row 39 yields
`mode<TAB>normal<LF>model<TAB>stub/model`; row 40 has an empty `text` value,
`target` and `scope` both `C:\tmp\a` (the file the ask rule names, so
`allow` grants exactly it) and `operation=sandbox-allow`.
Pairing: rows 35 (`tool_call`, `call_id=t1`) and 36 (`tool_result`,
`call_id=t1`) stay paired even when rows 37/38 interleave between them.

### 14.7 Interaction descriptors and answers

Descriptors are positional (20 fixed inner cells, then `opt_id`/`opt_label`
pairs for `choice`, §10.1). Snapshot `interaction` records carry those cells
as columns, single-level escaped; a live `interaction` event carries the same
cells joined by literal TAB inside column 3, inner-escaped and then
wire-escaped (double escaping).

```
# permission descriptor, live event (wire row, 3 columns):
48	interaction	7a1b2c3d4e5f6071\tpermission\tallow C:\\\\tmp\\\\a?\tdeny\t0\t\tsandbox-allow\tC:\\\\tmp\\\\a\tC:\\\\tmp\\\\a\tC:\\\\tmp\t1\t0\t17\t59200\t0\t0\t\t\t\t
# permission descriptor, snapshot record (21 columns = tag + 20 cells):
interaction	7a1b2c3d4e5f6071	permission	allow C:\\tmp\\a?	deny	0		sandbox-allow	C:\\tmp\\a	C:\\tmp\\a	C:\\tmp	1	0	17	59200	0	0				

# choice descriptor with two options (label 1 contains TAB, label 2 contains LF):
49	interaction	8b2c3d4e5f607182\tchoice\tPick one:\t-\t1\t\t\t\t\t\t0\t0\t0\t0\t0\t0\t\t\t\t\tfoo-1\tFoo (a\\tb)\tbar-2\tBar\\nsecond
interaction	8b2c3d4e5f607182	choice	Pick one:	-	1						0	0	0	0	0	0					foo-1	Foo (a\tb)	bar-2	Bar\nsecond

# confirm descriptor:
50	interaction	9c3d4e5f60718293\tconfirm\tRun command?\tno\t1\t\t\t\t\t\t0\t0\t0\t0\t0\t0\tYes\tNo\t\t

# text descriptor (max_len=200, multiline=1, nonempty):
51	interaction	ad4e5f60718293a4\ttext\tEnter a value:\t\t1\t\t\t\t\t\t0\t0\t0\t0\t200\t1\t\t\tnonempty\t
```

Permission answer request (`POST /reply?ext=2` raw body, not TSV):
`7a1b2c3d4e5f6071<TAB>allow-dir`.

```
answered	iid=7a1b2c3d4e5f6071	answer=allow-dir	outcome=answered
error	stale_target	message=no pending ask	reason=resolved	ask=7a1b2c3d4e5f6071
error	stale_target	message=stale ask	reason=unknown	ask=7a1b2c3d4e5f6071	current=8b2c3d4e5f607182
error	invalid_input	message=wide scope not offered	reason=no_wide_scope	iid=7a1b2c3d4e5f6071
error	invalid_input	message=missing ask id	reason=missing_id
error	invalid_input	message=invalid answer	reason=invalid_answer	ask=7a1b2c3d4e5f6071
```

### 14.8 Snapshot records

```
snapshot	2
incarnation	9f2c41d0a7b34e65b1c2d3e4f5061728
session_id	s1
cwd	/home/u/C:\\dev
model	stub/model
mode	headless
state	waiting_ask
turn	3
watermark	47
client_count	1
rows_truncated	0
omitted_before	-
row	r1	assistant	open	40	partial C:\\tmp	3															
row	r2	user	final	33	C:\\tmp\\a\tb\rc\nc	3															
row	r5	tool_result	final	36	line1\nline2\r\nline3\treturn\nC:\\tmp	2	t1			1											
row	r9	interaction	open	47		3							7a1b2c3d4e5f6071	permission					sandbox-allow	C:\\tmp\\a	C:\\tmp\\a
interaction	7a1b2c3d4e5f6071	permission	allow C:\\tmp\\a?	deny	0		sandbox-allow	C:\\tmp\\a	C:\\tmp\\a	C:\\tmp	1	0	17	59200	0	0				
end_snapshot	47
```

Every `row` line has exactly 22 columns (tag + 21 fields); every partial
`interaction` line has 21 columns (tag + 20 cells) plus 2 columns per option.
Values are single-level escaped: the `user` row's `text` cell is literally
`C:\\tmp\\a\tb\rc\nc` (two characters `\\` per raw backslash, `\t` for TAB,
`\r` for CR, `\n` for LF). `row` records are emitted in creation order and
`last_update_seq` is the `seq` of the last event that touched the row, so an
older row can carry a higher `last_update_seq` than a newer one (here the open
assistant row `r1` was last updated at 40, after the user row `r2` was
created at 33).

### 14.9 Input acknowledgement rows and events

HTTP response bodies use real TAB-separated `key=value` cells, escaped once:

```
accepted	op=client-123	queue_pos=0	turn=3	seq=52
duplicate	op=client-123	queue_pos=0	turn=3	seq=52
error	busy	message=session is busy	reason=running	op=client-123
```

Event rows for the same submission (payload inner-escaped, then wire-escaped):

```
52	input_accepted	op=client-123\tqueue_pos=0\tkind=command\tturn=3
53	input_rejected	op=client-123\treason=cancelled\tdetail=queue\\tdiscarded\\r\\non terminate
54	input_rejected	op=client-124\treason=unknown_command\tdetail=unknown command: :frobnicate
```

Implemented (task 10): the response bodies are real-TAB `key=value` rows with
each value escaped once; `input_accepted`/`input_rejected` are the nested
payload form above (values inner-escaped once, payload wire-escaped again).

### 14.10 Error rows

```
error	expired_cursor	message=cursor expired	oldest_seq=3	latest_seq=418
error	stale_target	message=incarnation mismatch	current_inc=ab12cd34ef567890ab12cd34ef567890
error	invalid_input	message=C:\\tmp\\a\tb\rc\nc	reason=empty	op=client-123
error	upstream_lost	message=upstream unreachable	reason=unreachable	detail=Connection refused
```

### 14.11 Orchestrator rows: `/health`, feed

```
# GET /health: v1 = 5 columns; ?ext=2 appends orch_incarnation, contract
fleet-a	workstation	0.10.0-orchestrator-6d742014	3600	7
fleet-a	workstation	0.10.0-orchestrator-6d742014	3600	7	0f1e2d3c4b5a69788796a5b4c3d2e1f0	2

# GET /events (3 columns; peers_changed keeps today's single escaped text,
# new kinds use inner key=value payloads wire-escaped once more)
5	session_created	sid=s1\tinc=9f2c41d0a7b34e65b1c2d3e4f5061728\tmode=interactive\tcwd=C:\\\\work\\tproj\tsource=local
6	session_state	sid=s1\tinc=9f2c41d0a7b34e65b1c2d3e4f5061728\tstate=waiting_ask\tturn=3\tclients=1
7	session_activity	sid=s1\tinc=9f2c41d0a7b34e65b1c2d3e4f5061728\tseq=418\tsummary=events=6 last=ask
8	peers_changed	added laptop
9	attention	sid=s1\tinc=9f2c41d0a7b34e65b1c2d3e4f5061728\tiid=7a1b2c3d4e5f6071\tkind=permission\tprompt=allow C:\\\\tmp\\\\a?
10	attention_resolved	sid=s1\tinc=9f2c41d0a7b34e65b1c2d3e4f5061728\tiid=7a1b2c3d4e5f6071\toutcome=answered\tby=remote
11	turn_finished	sid=s1\tinc=9f2c41d0a7b34e65b1c2d3e4f5061728\tturn=3\toutcome=end_turn\telapsed_ms=1200

# a session that went away with an ask still open: resolved, then removed
13	attention_resolved	sid=s1\tinc=9f2c41d0a7b34e65b1c2d3e4f5061728\tiid=7a1b2c3d4e5f6071\toutcome=cancelled\tby=session
14	session_removed	sid=s1\tinc=9f2c41d0a7b34e65b1c2d3e4f5061728\treason=terminated

# ask_resolved (implemented, task 8): the session's resolution record with
# session prepended — a terminal answer and a remote one mirror alike
12	ask_resolved	session=s1\tiid=7a1b2c3d4e5f6071\toutcome=answered\tanswer=allow-dir\tby=remote\toperation=sandbox-allow\ttarget=C:\\\\tmp\\\\a\tscope=C:\\\\tmp\\\\a\tactual_scope=C:\\\\tmp\twide_scope=C:\\\\tmp\tgen=17

# GET /attention?ext=2 (authoritative outstanding interactions)
attention	2
incarnation	0f1e2d3c4b5a69788796a5b4c3d2e1f0
watermark	12
session	s1	9f2c41d0a7b34e65b1c2d3e4f5061728	waiting_ask	interactive
interaction	s1	9f2c41d0a7b34e65b1c2d3e4f5061728	7a1b2c3d4e5f6071	permission	allow C:\\\\tmp\\\\a?	sandbox-allow	C:\\\\tmp\\\\a	C:\\\\tmp\\\\a	1	0	42000
unreachable	s2	probe_failed
end_attention	2	1
```

### 14.12 `POST /prompt` and `POST /reply` bodies (not TSV rows)

The prompt body is raw HTTP bytes, so tabs/CR/LF stay literal on the wire
(the placeholders `<TAB>`, `<CR>`, `<LF>` below stand for the control bytes):

```
POST /prompt?ext=2&op=client-123
Content-Type: text/plain; charset=utf-8
Authorization: Bearer <token>

C:\tmp\a<TAB>b<CR><LF>c
```

The server stores that exact text; the `user` row event surfaces it as
`C:\\\\tmp\\\\a\\tb\\r\\nc` (row payload double-escaped) or
`C:\\tmp\\a\tb\rc\nc` (single-level cells in `/scrollback`/snapshot `text`).

`POST /reply` body is two fields separated by a literal tab: the 16-hex `iid`
and the answer token. Safe-charset values make escaping an identity, and the
server unescapes both cells once so an `escTsv`-escaped body from
`rpcclient.rpcPostReply` and a raw body behave the same:
`7a1b2c3d4e5f6071<TAB>allow` (a body without a tab, or with an empty id,
is `400 invalid_input reason=missing_id`).

## 15. Compatibility expectations for existing clients

The contract guarantees **v1 byte-for-byte stability** on every route in §1.2
when `ext` is absent or `1`. Specifically:

- `attach.nim`: `probeOrchestratorRemoteSessions` requires `/sessions` rows with
  ≥9 cells (extra ignored); `rpcGetId`/`parseIdRow` accepts 7–10 cells (extra
  ignored); `renderScrollback` expects `/scrollback` `role\ttext` and only
  renders `user`/`assistant`; `pollThreadProc` expects `/events` 3-column rows
  and ignores unknown kinds (`else: discard`); `/prompt` success is
  `code == 200` with body printed only on failure; `/cancel` result ignored;
  `/reply` result ignored; `/handoff` triggers reconnect by session id and
  accepts today's `handoff`/`promote` payloads. All remain unchanged; v2 adds
  kinds it already ignores.
- `rpcclient.nim`: `parseIdRow`, `rpcGetScrollback` (split at first tab),
  `rpcPollEvents` (split at first two tabs; no extra columns), `rpcRequest`
  (no headers added beyond Authorization/Content-Type), `probeLocalSessions`
  (registry 7-column row), `findLocalBySessionId`, `matchSession` all keep
  working. `rpcPostReply` sends `escTsv(askId)\t escTsv(answer)` and the server
  does not unescape the body: v2 ids/answers are restricted to a safe charset
  so escaping is the identity function; the server keeps accepting the raw
  legacy form.
- CLI `3code o status` reads `/health` with `c.len >= 5` and ignores extra
  columns; `3code o sessions` requires `/sessions` ≥9 cells and reads 0–8;
  `3code o new/adopt/stop` rely on the today bodies (`<sid>\n`, `adopted\n`,
  `stopped\n`) which do not change in v1 or v2 (v2 only adds `inc` validation
  when the parameter is present, returning `409 stale_target` otherwise not).
- Tests: `test_rpc.nim` asserts `/id` column positions (`idRow` splits all
  cells; assertions index 0,1,...), `/events` rows have ≥3 cells and `kind` at
  index 1, `/prompt` status codes, `/reply` codes; `test_orchestrator.nim`
  asserts `orchestrator/local` 3 columns and pair URIs. None of the v2 changes
  alter these indexes.
- Do not "fix" `docs/orchestrator-design.md`'s `/id` description to match the
  wire or vice versa: the wire (10 columns, §1.3) is authoritative.

## 16. Route and query-name freeze

These names are fixed for all later tasks. Later tasks implement them; do not
rename.

Session-level (`rpc.nim`):

| Route | Status |
|---|---|
| `GET /id` | today; `?ext=2` appends columns 10–12 (`incarnation`, `contract`, `watermark`) — implemented (task 14) |
| `GET /capabilities` | proposed new |
| `GET /events` | today; `?ext=2&after=&inc=&cid=` adds cursor_v2 (§5.3, task 7 done) + `row` kinds (§9.3 done) |
| `GET /snapshot` | implemented (task 6); single shape, `?ext=2` documented form |
| `GET /scrollback` | frozen |
| `GET /interactions` | implemented (task 12): outstanding `interaction` descriptor rows, same shape as snapshot records |
| `POST /prompt` | implemented (tasks 10/11): legacy v1 body unchanged (minus unknown-command forwarding); `?ext=2&op=` adds verbatim body, command detection, queued follow-ups, structured ack and bounded dedup (§8.2); recognised headless commands execute through `ui.handleCommandResult` and publish `command_output` rows |
| `POST /cancel` | implemented (task 14): legacy `ok`/`idle` bodies; `?ext=2&inc=&turn=` adds incarnation/turn identity checks (`409 stale_target`, no effect on a stale target) |
| `POST /reply` | today; identity-checked permission answers implemented (task 8): `?ext=2&inc=` adds structured answers/errors, `iid` matching and descriptor scope fields (§11) |
| `POST /interactions/<iid>` | implemented (task 12): raw answer body, `?ext=2&inc=&cancel=` (`/cancel` suffix accepted); permission ids also answerable (generation-checked gate) |
| `POST /clients/register`, `DELETE /clients/<cid>` | today, unchanged |
| `POST /handoff` | today, unchanged |
| `POST /session/new` | today, unchanged |
| `GET /session/summary` | implemented (task 4, extended task 9): `key \t value` live summary (`incarnation`, `contract`, `orch_version`, `state`, `mode`, `first_prompt`, `first_prompt_truncated`, `last_activity_seq`, `last_activity_ts`, `turn`, `last_turn_elapsed_ms`, `clients`, `pending_interactions`, `pending_count`) — the orchestrator's source for `/sessions?ext=2` columns 9–17 (`orch_version` absent means 0) and for the session lifecycle feed rows |
| `POST /session/terminate` | implemented (task 14): `?ext=2&inc=` required (missing `400 invalid_input reason=missing_inc`, mismatch `409 stale_target`), `200 terminated\n`, drains queue with `input_rejected`, ends the process |

Orchestrator (`orchestrator.nim`):

| Route | Status |
|---|---|
| `GET /capabilities` | proposed new |
| `GET /health` | today; `?ext=2` appends columns 5–6 (`orch_incarnation`, `contract`) |
| `GET /events` | today non-blocking; `?ext=2&after=&wait=&inc=` adds the long poll + cursor_v2 (§5.3/§6.4) — long poll and lifecycle kinds implemented (tasks 7, 9) |
| `GET /attention` | implemented (task 9): authoritative outstanding interactions for every visible live session (§6.5), `?ext=2&inc=` |
| `GET /sessions` | today; `?ext=2` appends columns 9–17 (`orch_version`; absence is 0) |
| `GET /peers`, `GET /revoked` | today, unchanged |
| `POST /pair/exchange`, `/peers/sync`, `/peers/remove` | today, unchanged |
| `POST /sessions/new` | today, unchanged |
| `/sessions/<sid>/<subpath>` | today; forwards every session route incl. new nested ones; `adopt`/`stop` handled locally before proxy |
| `POST /sessions/<sid>/adopt` | today, unchanged |
| `POST /sessions/<sid>/stop` | implemented (task 14): clears `autoResume`, terminates the live process, `?inc=` rejects a stale incarnation with `409 stale_target` and no effect |
| `/peers/<machine>/sessions/<sid>/<subpath>` | today; the only shape the peer hop accepts (task 15) — anything else under `/peers/<machine>/` is `404 no such endpoint`; forwards to the peer orchestrator with this machine's fleet device token |
| `POST /admin/stop`, `/admin/pair`, `/admin/reload-fleet` | today, admin scope only |

Opt-in key: `ext`. Capability keys: `contract`, `min_contract`, `server`,
`scope`, `incarnation`, `mode`, `ask_remote`, `caps`, `limits`. Snapshot record
tags: `snapshot`, `incarnation`, `session_id`, `cwd`, `model`, `mode`, `state`,
`turn`, `watermark`, `client_count`, `rows_truncated`, `omitted_before`, `row`,
`interaction`, `end_snapshot` (there is no `opt` record: choice options are
trailing `opt_id`/`opt_label` columns of the `interaction` record).

## 17. Parser validation and redesign log

Each proposed extension was checked against the four parsers named in the task
(`handleOrchRequest`/`formatLocalSessionRows`/`proxyToTarget`,
`parseIdRow`/`bridgeRowsAfter`/`formatScrollbackTsv`, `rpcPollEvents`/
`rpcRequest`, `pollThreadProc`/`renderScrollback`). Places where the obvious
design would have broken a parser, and the redesign taken:

1. **Extra columns on `GET /events` rows — would break.** `rpcPollEvents`
   (`rpcclient.nim:216-239`) reads `line[t2+1 .. ^1]` as the text; `test_rpc`
   indexes cells 0–2; `attach` relies on `ev.text`. Appending a 4th column
   would fold it into `text`. Redesign: keep 3 columns forever; structured data
   goes in column 3 as a newly defined kind (`row`, `interaction`,
   `input_accepted`, ...) using the nested `key=value` payload with a second
   escaping layer, and old clients drop unknown kinds via `else: discard`.
2. **Extra columns on `GET /scrollback` — would break.** Both parsers split at
   the first tab and take the rest as text (`rpcclient.nim:200-213`;
   `attach.renderScrollback` `attach.nim:229-237` consumes only those rows).
   Redesign: `/scrollback` frozen; snapshot lives on the new
   `GET /snapshot?ext=2` route with a record-tag grammar.
3. **Extra columns on `GET /id` — additive but risky without gating.** The
   parser ignores cells ≥10, but `parseIdRow` derives `state`/`mode` from
   presence of cells 7–9; any future reorder would misparse. Redesign:
   appended columns 10–12 appear only under `ext=2`, in fixed order
   (`incarnation`, `contract`, `watermark`), never inserted before existing
   columns.
4. **Extra columns on `GET /sessions` — additive for consumers, but dropped by
   peer aggregation.** `attach.nim` skips rows with `<9` cells and ignores
   extras; `orchestrator.nim:521-535` re-emits peer rows from cells 1–7 plus a
   recomputed `proxy_path`, silently dropping appended cells. Not a parser
   break, but a functional gap: task 4 must forward columns 9–16 in the peer
   merge (and compute them locally in `formatLocalSessionRows`), gated by
   `ext=2` so v1 rows stay 9 columns. If peer pass-through cannot be added
   without touching existing rows, the fallback is a separate
   `GET /sessions?ext=2&detail=1` — but the chosen design keeps one route and
   appended columns.
5. **Headers for capability negotiation / cursor metadata — would break.**
   `proxyToTarget` strips all request headers except the rebuilt
   `Content-Type`/`Authorization` and drops response headers entirely
   (`textAns(req, resp.code, await resp.body)`). Redesign: opt-in via query
   parameter `ext`, all metadata/curser errors in response bodies, error
   details as body fields, never headers.
6. **Broadening `GET /sessions/<sid>/<subpath>` to nested routes — works.**
   The orchestrator splits at the first `/` after `/sessions/`
   (`orchestrator.nim:571-575`) and passes the whole remainder as `subPath`, so
   `/sessions/<sid>/interactions/<iid>`, `/sessions/<sid>/snapshot`,
   `/sessions/<sid>/capabilities` forward intact and remain usable through the
   peer layer (`/peers/<machine>/sessions/<sid>/...` passes
   `/sessions/<sid>/...` to the peer). Collision checks: the local special
   cases match `subLow == "/adopt"` and `"/stop"` exactly, so a session route
   named `/session/terminate` and an interaction route named
   `/interactions/<iid>` cannot collide. `isEvents` in `proxyToTarget` is true
   when the forwarded path is `/events` or ends with `/events` (task 15: the
   peer hop forwards `/sessions/<sid>/events`, which the original
   `startsWith("/events")` test misclassified as a 10 s route and cut off with
   `502` mid-poll); a new long-poll route must match that shape or keep its own
   `wait` under the 10 s proxy default (our orchestrator feed is not proxied;
   the session long-poll keeps `/events`).
7. **`GET /events` on the orchestrator made long-poll unconditionally — would
   break today's callers/tests.** Today it returns immediately. Redesign: keep
   non-blocking when `ext=2`/`wait` is absent; only `wait=<ms>` with `ext=2`
   long-polls.
8. **`POST /prompt` body stripping and response bodies.** Today the body is
   stripped and the success body is `started\n`. Changing either in v1 would
   break callers (attach prints body on non-200; tests assert `started`).
   Redesign: keep v1 stripping and `started\n`; v2 verbatim body + structured
   `accepted`/`duplicate` rows only under `ext=2`.
9. **`POST /reply` body escaping mismatch — resolved in task 8.**
   `rpcclient.rpcPostReply` escapes fields with `escTsv` while the server used
   to split raw. `/reply` now unescapes each of the two cells once (identity
   for the safe-charset `iid` and answer tokens) and still accepts the raw
   legacy body; no tab/CR/LF-bearing field is ever part of the reply body.
10. **`after` parse fallback and cursor gaps — silent today.** `parseBiggestInt`
    failure falls back to `0` and asks for the ring without gap detection
    (`rpc.nim:530-535`, `bridgeRowsAfter`). Adding validation unconditionally
    could break a v1 client that passes an empty `after=`. Redesign: keep v1
    behaviour; in `ext=2` reject invalid/negative cursors with `400` and report
    gaps with `409 expired_cursor` carrying `oldest_seq`/`latest_seq` (body
    only, because of item 5).
11. **`GET /health` and `GET /sessions` CLI parsing.** Both check `c.len >= N`
    and ignore extras (`orchestrator.nim:866-872`, `884-895`), so appended
    columns are safe; still gated by `ext=2` to keep v1 rows byte-identical
    and avoid newer-client assumptions on older servers.
12. **`ask` event identity — resolved in task 8.** `ask` now carries the
    16-hex `iid` and `ask_resolved` has one four-cell shape (outcome, answer,
    by); the ask-gate generation is reused across asks and resets on restart and
    is kept only as the descriptor's diagnostic `gen`. `/reply` matches on
    `iid` (plus `inc` when supplied); the generation-checked gate submission
    makes the match atomic, so a reused generation cannot resurrect a stale
    answer.
13. **Ordering of auth vs routes.** `authOrchestrator` runs before route
    dispatch; adding new routes cannot accidentally be unauthenticated, but any
    new route that must bypass auth (none in v2) would need an explicit branch.
    `/capabilities` requires auth like every other route.
14. **Case sensitivity.** Top-level routes are matched on a lowercased path,
    but `/sessions/`/`/peers/` branches test `rawPath` (case-sensitive). All new
    route names are lowercase and clients must not vary case.

## 18. Out of scope for this contract

Project abstraction, remote directory picker, historical/resumable session
discovery, `:snap` integration, fleet administration UI, NAT traversal, TLS
termination inside 3code, and APK-side implementation. Fixture locations,
the transcript format, the sanitization rules and the regeneration commands
are section 21; this contract defines the grammar those fixtures parse
against.

## 19. Remaining unsupported operations (state after task 13)

Every built-in command family and special interaction is now reachable over
the wire except the ones listed here. Each is an explicit capability error,
never a silent no-op and never a false success:

| Operation | Wire answer | Why it stays unsupported |
|---|---|---|
| `:sandbox edit`, `:goal edit`, `:cyber edit`, `:cmd N edit` | `501 not_supported reason=terminal_only` | Hands the terminal screen to `$VISUAL`/`$EDITOR` over a policy, mode or command-log file. No remote equivalent exists (a client has no server-side editor); the client must render the body of a non-edit form instead (`:sandbox show`, `:goal`, `:cyber`, `:cmd N`). |
| `:computer` (and every sub-verb) | `501 not_supported reason=build_gated` | Compiled out unless the server was built with `-d:computerUse` (`types.nim computerUseBuild`); absent from `CommandNames` and from tab completion. A client must treat the capability as unavailable from the build, not attempt it. |
| `:!<shell>` | `501 not_supported reason=shell` | Runs through the session's sandboxed executor in the terminal. Deliberately no remote shell channel; a client must not expose one. |
| `:quit`, `:exit` | `501 not_supported reason=terminal_only` | Quitting is the embedder's job; terminating a session process is `POST /sessions/<sid>/stop`, and detaching is `POST /handoff`. |
| typed `:detach` on a headless session | `501 not_supported reason=controller_required` | Its remote equivalent is `POST /handoff` (lifecycle task 14 aligns the two). |
| browser-subscription provider login (`:provider new` with an oauth config such as openai/gpt-5.4) | structured interaction that fails with an explicit terminal-only error | The login flow drives a browser on the server host; the non-terminal wizard hook refuses it instead of pretending to complete. |
| bare permission answers typed as a command (`:a`, `:f`, `:d` with no path) | dispatches and answers `ok=0` “no sandbox ask is waiting” (`command_output` row) | A bare decision is terminal-card only; the wire answer is `POST /reply` (`ext=2&inc=`) with the outstanding 16-hex `iid`. |
| `:status` | `400 invalid_input reason=unknown_command command=:status` | Not a built-in command in this tree (`CommandNames` has no `:status`); status reporting is `:help`/`:tokens`/`:version`/`:session`/`:sandbox show`/`:goal`/`:cyber`, all `direct`. |
| historical/resumable session discovery, project picker, fleet admin UI, NAT traversal, `:snap` integration | n/a | Contract §18 out-of-scope: other frontends, not this server. |

The goal and cybernetic mode families reached parity in task 13: bare status,
arm/`!`/`cancel`/`abort`/`new`/`rename` and the kickoff turn run the same
shared composition (`turns.composeModeKickoff`) on both hosts, with the
kickoff `⚑`/`◈` item published as a `notice` row; evidence lives in
`tests/tty/test_mode_commands.nim` and the capability matrix §2.

## 20. Proxy forwarding, boundaries and framing (implemented task 15)

Every session route of the contract was checked three ways against one live
headless session hosted by a second orchestrator in the same fleet: direct to
the session, through `/sessions/<sid>/<subpath>` (local proxy), and through
`/peers/<machine>/sessions/<sid>/<subpath>` (peer proxy). The proxied status
and body must be byte-identical to the direct answer. Evidence:
`tests/core/test_orch_proxy_matrix.nim` (six tests: route matrix, ambiguous
fragments, auth boundaries, long polls, fleet behaviour, simultaneous attach
viewer + remote client).

**Forwarding contract (frozen).** `proxyToTarget` rebuilds the upstream request
from four things only: the HTTP method, the request body verbatim, the raw
query string (`subPath & "?" & req.url.query`, never re-encoded), and a fresh
`Content-Type: text/plain; charset=utf-8` + `Authorization: Bearer
<upstream token>`. Client headers (including `Origin`, `If-None-Match`,
`Accept-Encoding`) are never forwarded, and response headers are never copied:
the proxied answer is the upstream status code and body, served with
`Content-Type: text/plain; charset=utf-8` and a real `Content-Length`. The
proxy does not follow redirects (`maxRedirects = 0`), so a 3xx keeps its own
status instead of being resolved here. Limits of the raw forwarding, which no
client may rely on: the HTTP server parses the request-target with
`parseUri`, so a literal `#` ends the query (a fragment delimiter is not
valid in a request-target — percent-encode it), and a literal space in the
target is refused by the request-line parser (`400`).

**Verified through both proxy layers, byte-identical to the direct answer:**
`GET /id` (v1 and `ext=2`), `/capabilities`, `/session/summary`, `/snapshot`,
`/interactions`, `/scrollback`, `/events?seq=1` (v1 and `ext=2`), the v2 cursor
errors (`400 invalid_input`, `400 not_supported`, `409 stale_target`), the
input rejections (`400 reason=empty|op_id|unknown_command`, `501
reason=terminal_only|controller_required|build_gated`, v1 `400 error: unknown
command`), `/reply` (v1 and `ext=2&inc=` with and without a pending ask),
`/cancel` (v1, `ext=2&inc=`, stale inc, stale turn), `/session/terminate`
preconditions (`400 missing_inc`, `409` stale inc), `DELETE /clients/<cid>`,
`POST /clients/register` cross-hop round-trip, the v2 prompt ack shape
(`accepted`/`duplicate`, `queue_pos`, `turn`, `seq`; a duplicate replay through
either hop is byte-identical), a percent-encoded query (`op=op%2Dencoded%5Fq`),
multiline prompts with tabs/CR/backslash (the `user` event carries the body
byte-for-byte, the row carries the stripped text), `:help` command execution
with its `command_output` row, and a >20 KB `/snapshot` body intact through
both hops.

**Ambiguous fragments.** Nested `/../`, `/./`, `//`, trailing `/`, percent-
encoded `..` and a percent-encoded `/` in the sid are forwarded unaltered and
refused by the session (`404 no such endpoint`); the proxy never normalises a
path, so nothing can be walked into an orchestrator admin route
(`/sessions/<sid>/../admin/stop` -> session 404, orchestrators alive). A
missing subpath (`/sessions/<sid>`), an empty sid (`/sessions//id`) and an
upper-case proxy prefix (`/SESSIONS/...`) answer `404 no such endpoint`.
Session route names are lowercased upstream, so `/sessions/<sid>/ID` still
resolves at the session.

**Auth boundaries.** `authOrchestrator` runs before every route and before any
proxying: missing/malformed/wrong bearer -> `401 unauthorized`, any `Origin`
header -> `403 forbidden: origin header`, and the local admin token is required
for `/admin/stop`, `/admin/pair`, `/admin/reload-fleet` and `/peers/remove`;
`/peers/sync` additionally refuses the client credential (`403 forbidden: not
permitted for client scope`). The client credential reaches the session proxy
on both layers; the upstream credential is substituted (`/sessions/<sid>/...`
with the session's own token, `/peers/<machine>/...` with this machine's fleet
device token) and re-checked upstream — a client token used directly against a
session is `401`, and a session token is not an orchestrator credential
(`401`). The peer hop forwards **only** `/peers/<machine>/sessions/<sid>/...`;
everything else under `/peers/<machine>/` (`/peers/sync`, `/peers/remove`,
`/admin/*`, `/pair/exchange`, `/events`, `/sessions`, `/capabilities`) answers
`404 no such endpoint` and changes nothing on the peer. Before task 15 a
client-scope credential could reach the peer's `/peers/sync` this way and have
it merge an injected peer row (device-scope authority borrowed through the
hop); the restriction closes that.

**Long polls and control routes.** The long-poll budget (29 s) applies when the
forwarded path is `/events` or ends with `/events`, on every hop, so a session
poll survives the peer layer; the 10 s default applies to every other route.
`GET /capabilities` advertises both (`proxy_events_timeout_ms=29000`,
`proxy_default_timeout_ms=10000`). Two polls held past the 10 s default on the
two hops keep every control route inside 2 s (`/sessions/<sid>/id`,
`/snapshot`, `/id?ext=2`, the peer `/id`, `/sessions?ext=2`, `/health`,
`/capabilities`, the orchestrator `/events`), and a prompt posted through the
peer hop wakes both held polls with the rows from `watermark + 1`.

**Unchanged fleet behaviour.** `/pair/exchange` still authenticates by
single-use nonce only (`401` bad/reused nonce, `403` with `Origin`, `200` +
bundle with a valid nonce), `/peers/sync` still merges strictly-higher rev rows
for the fleet device token only (a foreign fleet key is `401`, no client
credential, no unauthenticated merge), and `/peers/remove?target=<name>` is
admin-only and leaves a tombstone (`status=removed`, bumped rev). Session stop
and terminate across the proxy layers behave as in §12: `/sessions/<sid>/stop`
with a stale `inc` is `409`, with the live one ends the session,
`/session/terminate?ext=2&inc=` through the local proxy ends the process, and
once a session is gone both hops answer the same `404 error: session not
running: <sid>`. `tests/core/test_orchestrator.nim` (lifecycle, 3-node
introduction, cross-fleet attach, tombstones, hot-reload join) passes
unchanged.

**Simultaneous clients.** A terminal `3code a <machine>:<sid>` viewer attached
through the peer proxy path (registered as a `remote-tty` client) and a remote
HTTP client through the local proxy path drive turns on the same session at
the same time: each side's turn appears in the other's snapshot and feed, the
viewer's long poll survives the 10 s default, `:q` drops the client count
without touching the session, and the remote client keeps prompting after the
viewer left.

## 21. Protocol fixtures: locations, generation and regeneration

Sanitized, reproducible protocol fixtures live in the tree so the Android
client (`~/p/3droid`) can develop against real captured wire data without a
live session, a live model or any credential. Every fixture is produced by
running **this worktree's real server code** — the provider-stub binary with
disposable `HOME`/`XDG_*`/`TMPDIR` roots — through the generator, never
hand-written and never copied from a user's machine.

### 21.1 Locations

| Path | What it is |
|---|---|
| `tests/testdata/fixtures/protocol/*.txt` | The 15 checked-in fixtures (table below). |
| `tests/tools/gen_protocol_fixtures.nim` | The generator: starts the servers, drives every scenario, sanitizes and verifies redaction before writing. |
| `tests/core/test_protocol_fixtures.nim` | The replay test: parses every fixture through the documented contract (sections 5–14) and re-checks redaction. It never starts a server. |
| `build/3code_stub_<hash>` | The provider-stub binary the generator drives (built from this worktree, see 21.4). |

| Fixture | Scope | Covers |
|---|---|---|
| `discovery.txt` | orchestrator + session (direct and proxied) | `/capabilities` on both scopes, `/health`, `/sessions?ext=2` (17 columns) vs `/sessions` (9), `/attention?ext=2`, `/peers`, `/revoked`, `/id?ext=2` (13) vs `/id` (10), `/session/summary`, idle `/snapshot` — with the orchestrator discovering an independently started headless session. |
| `creation.txt` | orchestrator | `POST /sessions/new` without `dir` (orchestrator cwd `<ROOT>/proj`) and with `?dir=`, v2 prompt ack, rows before/after, proxied `/id?ext=2` and `/snapshot`. |
| `snapshot_streaming.txt` | headless session | `/snapshot` idle, mid-stream (open partial assistant row) and final; the event ring, `/events?seq=1`, `/session/summary`, legacy `/scrollback`. |
| `turn_rows.txt` | headless session | One turn with every semantic event family: multiline/tabbed prompt, accumulated reasoning, paired `tool_call`/`tool_result` (`call_id=t1`), streamed deltas + `row_delta`, `usage`, `end`, `session_state`, `input_accepted`, a duplicate `op` replay, `/snapshot`, `/session/summary`, `/scrollback`. |
| `turn_error.txt` | headless session | The `error` family: `error` event, `error` row with `code=internal`, `end error`, then recovery of the same session with a resumed cursor (`after=<seq>`). |
| `command_output.txt` | headless session | `:help`, `:tokens`, `:version`, `:model list`, `:sandbox show`, `:sandbox allow ./vault`, `:a` and `:sandbox bogus` (`ok=0` rows), the duplicate-op replay, the v1 `started` ack, and the rejections `unknown_command` (`:status`), `terminal_only` (`:quit`, `:sandbox edit`), `controller_required` (`:detach`), `shell` (`:!`), `build_gated` (`:computer`). |
| `interaction_text.txt` | headless session (`--experimental`) | `:provider update stub`: text descriptor with default + regex validator, `validation_failed` republish with `last_error` on the same `iid`, valid retry, and an empty answer taking the default; pending state in `/snapshot`, `/interactions`, `/session/summary`. |
| `interaction_confirm.txt` | headless session | `:provider edit openai`: text (default), confirm with `yes_label`/`no_label` + validation retry, models text (default). |
| `interaction_choice.txt` | headless session (`--experimental`) | `:provider add <failing url>`: three text fields, then the `choice` with option pairs, `out_of_range`, an unknown identity (`409 reason=unknown`), and explicit cancellation (`?cancel=1` → `cancelled`). |
| `permission.txt` | interactive (tty) session + orchestrator | Two permission asks: remote `allow` (ask root grant), remote `allow-dir` (`Folder`, widened to `vaultb`), a delayed answer for the first ask rejected `409 stale_target reason=unknown` with `ask=<IID_ASK_A> current=<IID_ASK_B>`, open-ask descriptors in `/snapshot`/`/interactions`/`/session/summary`, and the orchestrator `/attention?ext=2` + feed (`attention`, `ask_resolved`, `attention_resolved`, `session_activity`). |
| `cancellation.txt` | headless session | Streaming turn: busy prompt `409 busy` + `input_rejected`, `409 stale_target` for the wrong incarnation and the wrong turn, matching `/cancel` → `ok`, events ending `cancelled`, snapshot, summary, `/id?ext=2`. |
| `gap_recovery.txt` | headless session | A char-streamed reply overflows the 2000-event ring: `409 expired_cursor` (`oldest_seq`/`latest_seq`), `/snapshot` + watermark as the resync source, `/events?seq=1`, and `409 stale_target reason=cursor_ahead`. |
| `orchestrator_feed.txt` | orchestrator | The wide feed for one live session: `session_created`, `session_state`, `session_activity`, `turn_finished`, plus `/capabilities?ext=2`, `/attention?ext=2`, `/sessions?ext=2` and the proxied snapshot. |
| `termination.txt` | orchestrator + headless session | `409 stale_target` and `200 stopped` on `/sessions/<sid>/stop?inc=`, `session_removed reason=terminated`, `409`/`200 terminated` on `/session/terminate?ext=2&inc=`, and `session_removed reason=gone` read with a resumed feed cursor. |
| `errors.txt` | orchestrator + session | `401 unauthorized` (no/bad token), `403 forbidden` (client credential on `/admin/stop`, client scope on `/peers/sync`; the same credential succeeds on `/health` and `/sessions?ext=2`), `404 no such endpoint` and `404 error: session not running`, `400 invalid_input` (cursor, empty reply, unknown command), `409 stale_target` (incarnation, cursor ahead, unknown ask, unknown interaction), `400 not_supported reason=ext`, `501 not_supported`. |

### 21.2 Fixture transcript format

Plain text, one fixture per file:

```
# protocol-fixture: <name>          fixture identity (must equal the file name)
# contract: docs/remote-frontend.md (contract 2, ext=2)
# generator: tests/tools/gen_protocol_fixtures.nim
# regenerate: docs/remote-frontend.md section 21
# scenario: <one-line description>
# note: <one-line caveat; several allowed>
### <METHOD> <path>[?<query>]        one request
--- scope session|orchestrator        which side served it (proxy hops say orchestrator)
--- auth <credential placeholder>     which credential class carried the request
--- request                          next lines are the raw request body (optional)
--- status <code>                    next lines are the raw response body
--- end                              exchange terminator
```

Body lines are the raw wire bytes of that response body, one TSV record per
line; a body that is empty has no lines between `--- status` and `--- end`.
Request bodies are the raw body sent (for `/prompt`, `/reply`,
`/interactions/<iid>`). Real tabs separate cells, so the escaping rules of
section 14 apply verbatim: `\t`, `\r`, `\n`, `\\` are the two-character wire
sequences; `row`/`row_delta`/`interaction` event payloads are inner-escaped
and then wire-escaped again (double escaping for values).

### 21.3 Sanitization

Every fixture passes through the generator's sanitizer before it is written;
the values below never appear in the tree. Angle-bracket placeholders are the
only substitutions:

| Placeholder | Replaces |
|---|---|
| `<ROOT>`, `<BASE>` | the fixture's disposable root (and the base temp dir), raw and URL-encoded (`?dir=%2F..`). |
| `<SID>`, `<SID_2>`, `<SID_A>`, `<SID_B>` | session ids (`yyyyMMdd'T'HHmmss`). |
| `<PID>`, `<PID_2>`, `<PID_A>` | process ids (session and orchestrator). |
| `<INC>`, `<INC_2>`, `<INC_A>`, `<INC_B>`, `<ORCH_INC>`, `<WRONG_INC>` | session/orchestrator incarnations and the synthetic wrong incarnation used by `stale_target` cases. |
| `<SESSION_TOKEN>`, `<ORCH_TOKEN>`, `<CLIENT_TOKEN>`, `<FLEET_KEY>`, `<FLEET_ID>`, `<MACHINE_ID>` | the per-session RPC token, the orchestrator local token, the configured client credential, the fleet key/id and this node's machine id. |
| `<SESSION_URL>`, `<ORCH_URL>`, `<PROVIDER_URL>`, `<PROVIDER_PORT>` | the loopback RPC endpoints and the local failing provider endpoint. |
| `<IID_ASK_A>`, `<IID_ASK_B>`, `<IID_TEXT_1>`, `<IID_TEXT_2>`, `<IID_NAME>`, `<IID_CONFIRM>`, `<IID_KEY>`, `<IID_MODELS>`, `<IID_CHOICE>`, `<UNKNOWN_IID>` | the minted 16-hex interaction/ask ids and the synthetic unknown one. |
| `<UNKNOWN_SID>`, `<TS>`, `<ELAPSED>` | the synthetic unknown session id, unix timestamps and `usage` elapsed values. |

The generator refuses to write a fixture when any registered literal is still
present, when a 16+-character lowercase hex run remains (a token, incarnation
or id), when `127.0.0.1:<digits>` remains, or when `/tmp/`, `/home/`,
`/Users/` or the operator's `HOME` appears. `tests/core/test_protocol_fixtures.nim`
re-checks the same properties on the checked-in files plus the placeholder
vocabulary (an unknown `<NAME>` fails).

**Not normalized (volatile live values).** Counters and timing fields are kept
as observed: `seq`, `watermark`, `oldest_seq`/`latest_seq`, descriptor `gen`
and `expires_ms` remaining, `last_turn_elapsed_ms`, `usage elapsed` (masked as
`<ELAPSED>`), `/health` uptime, and `last_activity_ts` (masked as `<TS>`).
Regeneration therefore produces slightly different numbers in those cells; the
structure, ids, kinds, codes and field names are stable, and the replay test
asserts structure rather than those numbers.

### 21.4 Generation commands

Prerequisites: run from the worktree root `~/p/3code/dev/orchestrator`; the
gitignored `nimble.paths` must exist (see the shared build notes):

```sh
cd ~/p/3code/dev/orchestrator
[ -f nimble.paths ] || {
  echo '--noNimblePath'
  grep -- '--path:' ~/p/3code/nimble.paths | grep -v '/p/3code/src'
} > nimble.paths
```

The generator drives the prebuilt provider-stub binary of this worktree, so
build it first (pinned form; the stub path hash comes from the defines string
`-d:ssl -d:providerStub --threads:on `):

```sh
FLAGS=$(grep -- '--path:' nimble.paths | tr -d '"' | tr '\n' ' ')
nim c --skipParentCfg --hints:off --warnings:off -d:ssl -d:testPlainHttp \
  -d:noNotify -d:providerStub --threads:on --path:src --path:tests $FLAGS \
  --nimcache:build/3code_stub_660b33d9ec263e99.nimcache \
  -o:build/3code_stub_660b33d9ec263e99 src/threecode.nim
```

Build and run the generator (all 15 fixtures take ~20 s; a name selects one):

```sh
nim c --skipParentCfg --hints:off --warnings:off -d:ssl -d:testPlainHttp \
  -d:noNotify --path:src --path:tests $FLAGS \
  --nimcache:nimcache/gen_protocol_fixtures -o:/tmp/gen_protocol_fixtures \
  tests/tools/gen_protocol_fixtures.nim
/tmp/gen_protocol_fixtures                     # all fixtures
/tmp/gen_protocol_fixtures permission errors   # only the named ones
```

`THREECODE_STUB_BIN=/path/to/3code_stub` overrides the stub binary. The
generator creates `$TMPDIR/3code_protocol_fixtures_<pid>` and removes it after
each scenario; no real session, config, registry or `~/.3code` state is ever
touched.

Verify the fixtures against the documented contract and the redaction rules:

```sh
# pinned compile + run (fast, no network, no server)
nim c --skipParentCfg --hints:off --warnings:off -d:testing -d:ssl \
  -d:testPlainHttp -d:noNotify --path:src --path:tests $FLAGS \
  --nimcache:nimcache/pin_protofix -o:/tmp/test_protocol_fixtures \
  tests/core/test_protocol_fixtures.nim
/tmp/test_protocol_fixtures
# or through the normal harness (delete tests/core/test_protocol_fixtures after)
sh tests/tools/test_dispatch.sh files tests/core/test_protocol_fixtures.nim
```

### 21.5 Regeneration procedure

1. Rebuild the pinned stub (21.4) whenever anything under `src/` changed.
2. Rebuild and run `/tmp/gen_protocol_fixtures` (a single scenario name while
   iterating). Keep the run in the worktree root; the generator asserts
   readiness by polling, never by sleeping fixed intervals.
3. Read the written files and confirm every change is intentional. A contract
   change means updating `docs/remote-frontend.md` (sections 5–14),
   `tests/tools/gen_protocol_fixtures.nim` and
   `tests/core/test_protocol_fixtures.nim` together — never edit a fixture by
   hand; the next regeneration overwrites it and the redaction check is the
   generator's.
4. Run the replay test (21.4). It must print `8 [OK]`.
5. Never add a real token, a real path or user data to a fixture: the
   generator aborts instead of writing such a file, and the replay test fails
   on the checked-in tree.

### 21.6 For the `~/p/3droid` run

The fixtures are static text checked in with this worktree; the Android run
copies `tests/testdata/fixtures/protocol/` (or points its harness at it) and
replays each `--- status` body through its own parsers. Nothing on the Android
side needs Nim, a server or a credential. The stable contract points a client
can rely on while reading them are the field names, kinds, error codes and
record shapes of sections 2–14 of this document; the volatile counters and
timings listed in 21.3 change on every regeneration. A permission ask only
exists on an interactive session (`permission.txt` is the only fixture with
`ask`/`ask_resolved` at session scope and `interaction<TAB>…permission`
descriptors), and the client-facing identity of an ask or command interaction
is always the placeholder-carrying `iid` cell, never the ask-gate `gen`.

## 22. End-to-end acceptance pass (task 17)

The contract above is not only asserted by the per-feature suites: one Nim
remote probe, `tests/tty/test_acceptance.nim`, drives disposable headless and
interactive sessions, the orchestrator proxy path, the existing terminal client
(`3code attach` / `attach.nim`) and raw HTTP/TSV through `rpcclient.nim`. It is
the executable reference for “what the wire really does today”.

### 22.1 Running it

```sh
cd ~/p/3code/dev/orchestrator
FLAGS=$(grep -- '--path:' nimble.paths | tr -d '"' | tr '\n' ' ')
nim c --skipParentCfg --hints:off --warnings:off -d:testing -d:ssl \
  -d:testPlainHttp --path:src --path:tests $FLAGS \
  --nimcache:nimcache/pin_accept -o:/tmp/test_acceptance \
  tests/tty/test_acceptance.nim
/tmp/test_acceptance            # 3 tests, ~29 s
# or through the harness (delete tests/tty/test_acceptance afterwards)
sh tests/tools/test_dispatch.sh files tests/tty/test_acceptance.nim
```

It needs the pinned provider-stub binary (`build/3code_stub_660b33d9ec263e99`,
mtime newer than `src/`); `ensureStubBinary()` skips the rebuild when it is.
Every fixture is disposable (`$TMPDIR/3code_acceptance/<name>_<pid>` with its own
`HOME`/`XDG_*`/`TMPDIR`), polls for every condition and never touches a real
session, registry or config.

### 22.2 What it demonstrates (all green, observed this run)

1. **Headless through the orchestrator proxy** — both `/capabilities` scopes
   (`orch_feed`, `session` caps incl. `id_ext`, `interactions`, `lifecycle_v2`);
   `POST /sessions/new` with no `dir` lands in the orchestrator's own cwd;
   `/id?ext=2` is 13 columns with the 32-hex incarnation while v1 `/id` stays
   10; commands across families (`:help`, `:version`, `:tokens`, `:model list`,
   `:sandbox show`, `:goal`) answer `200 accepted` and publish one
   `command_output` row each without touching the model, `turn` or
   `/scrollback`; `:status`, `:detach`, `:sandbox edit`, `:!` and `:computer`
   are rejected `400 unknown_command` / `501 controller_required` /
   `terminal_only` / `shell` / `build_gated` with no row and no turn; a real
   prompt then yields `user`/`assistant` rows whose snapshot equals the fold of
   every event at or below its watermark (continuation reconstructs once);
   a duplicate `op` replays `duplicate` with a single `input_accepted`;
   a second prompt while busy is `409 busy reason=running`;
   `/cancel?ext=2&inc=&turn=` rejects the wrong incarnation
   (`409 stale_target reason=incarnation`) and an old turn (`reason=turn`,
   carrying the live `turn=`), cancels the live one, and the session keeps
   working afterwards; naming the *current* turn while idle answers
   `200 idle`; a char-streaming reply rolls the 2000-event ring, and
   `GET /sessions/<sid>/events?ext=2&after=0` **through the proxy** returns
   `409 expired_cursor` with `oldest_seq`/`latest_seq`, after which
   `after=oldest_seq-1` replays the retained suffix; `/sessions/<sid>/stop`
   rejects a stale incarnation and, with the live one, removes the session and
   puts `session_removed reason=terminated` on the wide feed.
2. **Interactive** — a follow-up submitted during a live turn queues
   (`queue_pos=1`, `turn=2`), its retry is a `duplicate` (one accept, no
   rejection), `/cancel` of turn 1 leaves the accepted queue entry to run as
   turn 2; a registered client whose long poll is dropped and that then
   unregisters drops `clients` to 0 without touching the turn, and a fresh
   client reconstructs everything from `GET /snapshot` plus events strictly
   after `watermark`; `3code attach <sid-prefix>` renders the banner, the
   replayed scrollback and a new turn sent from the viewer, then `:q` exits 0
   and the session is untouched (`clients` back to 0).
3. **Permission race and cross-session attention** — an interactive session's
   `write` under an `ask` rule arms an `iid` (16 hex) that appears in
   `GET /attention?ext=2` for a session that is *not* the selected one
   (`operation=sandbox-allow`, absolute `target`, `wide_offered=1`,
   `read_only=0`, live `expires_ms`), in the session list
   (`pending_interactions=interaction:<iid>`, `pending_count=1`,
   `state=waiting_ask`) and on the wide feed; terminal `:a` and a remote
   `deny` through the orchestrator proxy race for the same `iid` and produce
   exactly one final interaction row whose `by` matches its `answer`, exactly
   one state change in the world, and exactly one resolution on the feed;
   a late answer (direct and proxied) is `409 stale_target`; `/attention`
   clears and the pending columns go back to empty/`0` with `first_prompt`
   recorded; `/sessions/<sid>/stop?inc=` deliberately ends the headless
   session (`reason=terminated`), and the interactive session is ended through
   `POST /session/terminate?ext=2&inc=` (stale incarnation `409`, live one
   `terminated` and the process exits).

No source defect surfaced in this pass: every assertion above matched the
documented contract on the first run of the finished probe, and the wire was
unchanged, so the task-16 fixtures still replay (`8 [OK]`) without regeneration.

### 22.3 Verified limitations (do not assume otherwise)

- **`/attention` is orchestrator-direct only.** `/peers/<machine>/…` forwards
  only `/sessions/<sid>/…` (§20), so a peer's attention document is `404 no such
  endpoint`. A client that needs another machine's outstanding permissions asks
  that machine's orchestrator directly, or reads `GET /attention` locally.
- **Long-poll shapes.** Session `GET /events` always long-polls (even
  `?after=now`); only `?seq=1`, `/snapshot` and `/id?ext=2` col 12
  (`watermark`) answer instantly. Orchestrator `GET /events` blocks only with
  `wait>0`. Proxy timeouts are 29 s for anything ending in `/events`, 10 s for
  everything else (so `/snapshot` and `/interactions` must stay small).
- **Rows older than `SnapshotRowKeep` (2000) are unreachable** — there is no row
  paging; `rows_truncated=1` plus `omitted_before` is the whole signal.
- **Events older than `EventKeep` (2000) are gone.** Reconnect must be
  snapshot-first; an `after` cursor below `oldest_seq` is `409 expired_cursor`
  even through the session proxy.
- **One live 3code per directory** is a hard invariant (kernel dir lock in
  `$TMPDIR/3code/dirlock`): `POST /sessions/new` for a busy cwd fails with
  `500 ... reason=init_error` after the spawn timeout, so a test or deployment
  that needs two sessions on one host must give them different `cwd` and
  `TMPDIR`.
- **Headless sessions never arm the ask gate.** `ask`/`ask_resolved`,
  `GET /interactions`, `GET /attention` interaction rows and
  `pending_interactions` only appear for an *interactive* session whose ask
  gate is live (`ask_remote=1` in its `/capabilities`). A headless session
  under a sandbox ask rule denies immediately and answers
  `404 no_pending_ask`.
- **Observed headless deny, verbatim (probe this run).** A headless session
  whose cwd policy has `ask ./vault`, given a `write vault/out.txt` tool call,
  publishes `row r3 tool_result ok=0 text="error: ▤ ./vault/out.txt is denied by
  the policy (policy: <cwd>/.sandbox)"`, no `ask` event, no `interaction`
  record, an unchanged `.sandbox` file, `GET /interactions?ext=2` `200` empty
  and `ask_remote=0` in its `/capabilities`; `POST /reply` with a synthetic id
  answers `404 no_pending_ask` (v1) and
  `409 stale_target message=no pending ask reason=unknown ask=<id>` (v2).
  `GET /attention` is orchestrator-scope: a session answers `404 no such
  endpoint`.
- **No sandbox policy means no ask, silently.** The policy file is read from
  the session's *cwd*: a `.sandbox` in a different directory has no effect and
  the write succeeds unconfined. Environment and config (`sandbox = on`) decide
  whether the sandbox is armed at all; the stub provider binary needs
  `[test] stub_sandbox = on` (or `test.stub_sandbox=1` in the environment) to
  arm it, which is why every ask fixture sets it.
- **Commands never enter the conversation**, so a session driven only by
  commands keeps `turn=0`, an empty `/scrollback` and no `user` rows — a
  client cannot use the transcript to confirm a command ran; the
  `command_output` row (or `input_accepted` event) is the evidence.
- **`ok=0` is a command verdict** (§9.3), not a failed request.
- **`3code attach` needs a real terminal.** Its output is not sync-wrapped, so
  a harness must watch the live screen (or raw bytes), not a frame history.
- **`:computer` is build-gated, `:!` has no remote channel**, the edit verbs
  and `:quit` stay `terminal_only`, a typed `:detach` on headless stays
  `controller_required`, and `:status` does not exist (§19).

### 22.4 What the `~/p/3droid` run must not assume

- **Do not assume a fixed `seq`/`watermark`, row ids or `turn` across
  restarts.** A restart (`--resume`, crash respawn) mints a new 32-hex
  incarnation and restarts `seq`/`rN` at 1: key every cursor and row cache by
  incarnation and re-snapshot on `409 stale_target`.
- **Do not assume `/sessions?ext=2` cells are populated immediately.**
  `first_prompt` appears only after the first turn commits,
  `pending_interactions`/`pending_count` lag the ask by up to one probe, and a
  session whose summary probe fails still yields a (padded) row.
- **Do not assume `/attention` needs no polling fallback.** It is the
  authoritative recovery document, but it is local-only and it reports
  `unreachable probe_failed|snapshot_failed` rows for sessions it could not
  read; treat a session with neither an interaction nor an unreachable row as
  “no outstanding permission”, not as proof the session is healthy.
- **Do not assume an ack means the work ran.** `accepted` carries the target
  `turn` and `queue_pos`; the outcome is the `user`/`assistant`/`command_output`
  row plus the `end` event. A duplicate `op` replays the recorded ack and emits
  nothing.
- **Do not assume a dropped connection, a vanished client or `:q` ends work.**
  Only `POST /session/terminate?ext=2&inc=` (session-local) and
  `POST /sessions/<sid>/stop?inc=` (orchestrator, clears `autoResume`) are
  termination; `POST /handoff` is detach.
- **Do not assume `/id` carries more than 10 columns or `/scrollback` more
  than 2, and never assume a session route exists at the peer hop.** The frozen
  v1 shapes (10-column `/id`, 2-column `/scrollback`, 9-column `/sessions`,
  3-column session `/events`) are what `attach.nim`/`rpcclient.nim` parse; ask
  for more only via `ext=2` routes and capability tokens.
- **Do not assume the orchestrator's `Host` check.** There is none (a tunnel
  must work): the bearer token plus network binding is the boundary, so the
  client must never downgrade to plaintext across an untrusted network and must
  keep its token out of logs, fixtures and APK resources.
- **Do not assume a provider wizard can be answered out of order.** One generic
  interaction is live at a time beside the permission ask; a late answer is
  `409 stale_target` and validation failures keep the same `iid`.
- **Do not assume the fixture text is the wire.** Fixtures substitute
  placeholders for every volatile value (§21.3); the parser must key on field
  names, kinds and record shapes, not on the literal cells.
