.. title:: 3code - orchestrator, attach, detach, and fleet auto-introduction

## Goals & house style

Keep 3code's core identity intact while adding multi-machine remote control and
background session management:

- **Normal mode unchanged forever:** `3code` in a terminal is one process per
  session, zero daemons installed, respects scrollback, exits cleanly.
- **Attach works without an orchestrator:** `3code attach` (`3code a`) connects
  directly to any running local `3code` session over its local RPC endpoint,
  with real-time mirroring into the original terminal.
- **Opt-in orchestrator (`3code orchestrator` / `3code o`):** Single binary,
  installed explicitly via `3code o install` (`systemd --user` / `launchd`),
  keeping headless sessions alive across reboots and bridging them across
  machines and mobile clients.
- **Disposable orchestrator:** Killing, crashing, or upgrading the orchestrator
  must **never** affect running `3code` sessions.
- **Auto-introduction:** Pair a device or server with *one* orchestrator in your
  fleet and it learns about the rest of the fleet automatically — propagating
  only when attachments change, never via ongoing gossip traffic.
- **No built-in NAT traversal:** Plain HTTP/HTTPS + authenticated fleet keys;
  users bring Tailscale, WireGuard, SSH, or a reverse proxy.
- **Keep `--acp` as-is:** Third-party multi-agent orchestrators continue using
  [acp.nim](../src/threecode/acp.nim). 3code's built-in orchestrator is
  3code-only and speaks an open, documented, `curl`-friendly plain-text/TSV
  HTTP protocol evolved from [rpc.nim](../src/threecode/rpc.nim).

---

## 1. CLI subcommands & unambiguous shortening

Leading bare subcommands dispatch before main prompt parsing:

| Canonical | Existing aliases | Shortest unambiguous prefix |
|---|---|---|
| `attach` | — | `a` |
| `detach` | — | `d` |
| `orchestrator` | — | `o` |
| `provider` | — | `p` |
| `sandbox` | `sb`, `box` | `sa` |
| `setup` | — | `se` |
| `unsetup` | — | `u` |
| `wall` | — | `w` |

Rules:
1. Exact subcommand match (built-in, alias, or plugin-registered) always wins.
2. Otherwise, if the leading bare token (after `-c`/`-C`/`-x`) is a strict
   prefix of **exactly one** known subcommand, dispatch to that subcommand
   (`3code a`, `3code o start`, `3code p ls`).
3. Ambiguous prefixes (e.g. `s` matching `sandbox` and `setup`) do **not**
   dispatch; they fall through as prompt text (or fail with a clear ambiguity
   hint when clearly invoked without prompt context).
4. `--` terminates subcommand/option parsing so any prompt starting with a
   subcommand prefix (e.g. `3code -- a quick question`) always runs as a prompt.
   Quoted prompts (`3code "a quick question"`) contain spaces and never match a
   subcommand.
5. Sub-subcommands of `orchestrator` (`start`, `stop`, `status`, `install`,
   `uninstall`, `pair`, `join`, `peers`, `sessions`, `new`) follow the same
   unambiguous-prefix rule (e.g. `3code o st` is ambiguous between `start`,
   `stop`, `status`; `3code o sta` vs `3code o sto` vs `3code o stat` resolves
   cleanly).

---

## 2. Hardened default-on local RPC

Every live `3code` session — both headless (`3code --rpc`) and interactive CLI
— exposes a local loopback RPC listener by default (opt-out via `--no-rpc` or
`[settings] rpc = off`).

### Transport & security (safe for non-technical users)

- Bind `127.0.0.1:0` (ephemeral loopback port). Using loopback TCP with a
  mandatory per-instance secret works identically across Linux, macOS, Windows,
  and Termux with Nim's `std/asynchttpserver` and `std/httpclient` (no hand-rolled
  HTTP-over-`AF_UNIX` parser needed; an `AF_UNIX` transport remains a clean
  drop-in option later behind the registry's endpoint field).
- On startup, generate a 256-bit cryptographically random hex bearer token and
  write the registry file inside a `0700` directory with `0600` file permissions:
  ```
  ~/.local/share/3code/rpc/<pid>
  port \t pid \t cwd \t epoch \t session_id \t mode \t token \n
  ```
  where `mode` is `interactive` or `headless`.
- **Mandatory request checks (before any route runs):**
  1. Reject any request containing an `Origin` header with `403 Forbidden`
     (kills browser CSRF / `fetch(..., {mode: "no-cors"})`).
  2. Reject any request whose `Host` header is not `127.0.0.1[:port]` or
     `localhost[:port]` with `403 Forbidden` (kills DNS rebinding).
  3. Require `Authorization: Bearer <token>` verified with constant-time
     comparison; otherwise return `401 Unauthorized` (kills cross-UID access on
     shared hosts and browser access).

### Extended per-session HTTP/TSV protocol

Extends [rpc.nim](../src/threecode/rpc.nim) while staying 100% plain-text/TSV:

- `GET /id` -> one TSV row:
  `pid \t cwd \t model \t busy \t version \t session_id \t error \t state \t mode \t clients`
  (ten columns, **this is the real order** — an earlier revision of this
  document listed `state` before `version`; `rpc.nim` is authoritative and
  `attach.nim`/`rpcclient.parseIdRow` parse this order). `state` is
  `idle | running | waiting_ask | retrying | error`; `busy` is `true|false`.
  `?ext=2` appends `incarnation \t contract \t watermark` (columns 10–12).
- `GET /scrollback` -> TSV rows `role \t text` (allowed even while running via
  snapshot of committed turns, or `409` only during atomic commit). Frozen at
  two columns; headless answers `409 busy` mid-turn (the v2 route for a
  consistent view during a turn is `GET /snapshot`).
- `GET /events?after=N` -> long-poll (`<= 25s`) TSV rows `seq \t kind \t text`.
  v1 event kinds:
  `user`, `delta`, `reasoning`, `tool`, `notice`, `retry`, `error`, `usage`,
  `end`, `ask`, `ask_resolved`, `handoff`, `promote`. `?ext=2` adds
  `cursor_v2` (validated cursors, `409 expired_cursor`/`409 stale_target`),
  semantic `row`/`row_delta` publications, `interaction`, `input_accepted`,
  `input_rejected`, `session_state` and the structured `ask`/`ask_resolved`
  payloads.
- `POST /prompt` -> raw prompt text (empty body continues ongoing turn).
- `POST /cancel` -> interrupts active turn.
- `POST /reply` -> resolves a pending `ask` (sandbox grant / confirmation /
  question): body `<ask_id>\t<answer>`.
- `POST /clients/register` -> body `<kind>` (`local-tty | remote-tty | mobile | orchestrator`); returns `<client_id>`.
- `DELETE /clients/<client_id>` -> unregisters viewer on disconnect.
- `POST /handoff` -> initiates graceful detach/handoff (query `?force=1` skips
  yield-at-step-boundary).
- `POST /session/new?dir=DIR` -> existing session swap endpoint.

**Additive v2 surface (opt-in `?ext=2`, implemented and verified end to end).**
[docs/remote-frontend.md](remote-frontend.md) is the frozen contract for
everything below; this list only names the routes so this design document is not
misleading:

- `GET /capabilities` — `contract, min_contract, server, scope, incarnation,
  caps, limits` (+ `mode, ask_remote` at session scope). Session caps today:
  `capabilities, id_ext, snapshot, cursor_v2, prompt_ack, semantic_rows,
  interactions, ask_identity, lifecycle_v2`.
- `GET /session/summary` — key/value rows the orchestrator aggregates into
  `/sessions?ext=2` columns 9–16.
- `GET /snapshot` — one consistent point: state, incarnation, turn, watermark,
  bounded visible rows, outstanding interaction descriptors, truncation signal.
- `GET /events?ext=2&after=&inc=[&cid=]` — validated cursors, `?seq=1` watermark,
  semantic rows, interruptible long poll.
- `GET /interactions` / `POST /interactions/<iid>?ext=2&inc=[&cancel=1]` —
  descriptor list and answers for `choice`/`confirm`/`text` interactions.
- `POST /prompt?ext=2&op=` — verbatim body, command detection through the shared
  dispatcher, queueing on interactive sessions, structured ack, bounded dedup.
- `POST /reply?ext=2&inc=` — identity-checked permission answers at the ask
  gate (`allow` | `allow-dir` | `deny` | `cancel`).
- `POST /cancel?ext=2&inc=&turn=`, `POST /session/terminate?ext=2&inc=` —
  exact-incarnation cancellation and deliberate termination, distinct from
  `POST /handoff`.
- Headless colon commands execute through the same dispatcher as the terminal
  (`library.AgentSession.commandStatus`) and publish a `command_output` row; an
  unknown command is rejected (`400`) and never forwarded to the model.

This section describes the protocol as implemented; the historical v1 route
list above is kept because every v1 body still answers byte-identically.

---

## 3. Embedded RPC inside interactive `3code` (real-time mirroring)

When running interactively in a terminal (e.g. Ghostty):

1. A lightweight background RPC listener thread runs alongside the REPL,
   protected by the same `Lock` + shared-heap (`allocShared0`) discipline used
   in [rpc.nim](../src/threecode/rpc.nim) and [library.nim](../src/threecode/library.nim)
   so Nim's non-atomic ORC refcounts are never touched across threads.
2. [minline.nim](../src/threecode/minline.nim) gains a wakeup primitive
   (self-pipe on POSIX `poll()` alongside `stdin`; event handle on Windows).
3. When a remote client sends `POST /prompt` while the terminal sits idle at `❯`:
   - The RPC thread enqueues the prompt and writes 1 byte to the wakeup pipe.
   - The main terminal thread wakes up, clears the blank prompt line, prints
     `❯ <remote prompt>` into scrollback, runs the turn locally, renders all
     output into the terminal **and** pushes matching `AgentEvent`s into the
     RPC event ring.
4. Same for `POST /reply`: if the terminal is waiting on an interactive sandbox
   ask and mobile approves it, the wakeup pipe unblocks the terminal prompt,
   prints the resolution, and continues.
5. **Result:** When you walk back to your home Ghostty window, every turn run
   from your phone or laptop is already in scrollback, cursor blinking at `❯`,
   with zero friction and still 1 process at home.

---

## 4. `3code attach` (`3code a`) — with or without an orchestrator

- **Discovery (zero-orchestrator capable):**
  1. Always scans `~/.local/share/3code/rpc/` directly (sweeping stale PIDs)
     and pings `GET /id` with each entry's bearer token.
  2. If a local orchestrator is running (discovered via
     `~/.local/share/3code/orchestrator/local`), also fetches remote peer
     sessions (`machine:session`).
- **Invocation:**
  - `3code a -l` / `--list`: terse table of live sessions (local + peers).
  - `3code a`: attaches immediately if 1 session exists (or 1 matches `cwd`);
    otherwise opens a terse keyboard-driven picker.
  - `3code a <query>`: matches by `session_id` prefix, PID, directory basename,
    or `<machine>:<query>`.
- **Thin streaming viewer:**
  - Registers itself via `POST /clients/register` (`local-tty` for direct local
    sockets, `remote-tty` when connecting through a remote peer orchestrator).
  - Fetches `/scrollback`, renders it at the **viewer's own terminal width** (no
    `mpx`/`tmux` width fighting), then streams `/events?after=N` while running
    local [minline.nim](../src/threecode/minline.nim)
    for prompt input.
  - `Ctrl-C` sends `POST /cancel`; `Ctrl-D` / `:q` unregisters the client and
    exits the viewer without affecting the session.
  - On receiving `event: handoff`, enters a short reconnect loop (polling the
    local registry or orchestrator by `session_id` up to 10s) and resumes
    streaming seamlessly from the new backing process.

---

## 5. `:detach` and Attached-Viewer Promotion

Users can detach the main interactive session via `:detach` (graceful, waits
for the current tool/model step to commit before swapping), `:detach!` (force
interrupt + swap now), or `3code detach [target]`.

### Promotion vs. headless fallback

1. **Yield at step boundary:** If a turn is running and not forced, set
   `yieldAfterStep = true`, print `detaching after current step… [f] force now`,
   and wait for the current step to commit to `.3log`.
2. **Choose successor:**
   - **POSIX with at least one connected `local-tty` viewer:**
     1. Pick the most recently active `local-tty` viewer (`target_cid`).
     2. Emit `promote\t<target_cid>` and `handoff\t<session_id>` into the RPC
        event ring (flush briefly so clients read it).
     3. Save `.3log` + RAM-only session sidecar (session-scoped sandbox grants,
        rate-limit wait deadline), release OS `flock`, unlink own registry file,
        and exit cleanly back to the shell.
     4. The chosen `3code attach` process sees `promote` for its own
        `client_id`, unregisters, and calls `execv` on itself:
        `3code --resume <session_id> --promoted [--continue]`
        inside its **exact existing terminal and PID**, skipping the startup
        banner/scrollback replay (already on screen!), acquiring the `flock`,
        and publishing its own local RPC socket for `<session_id>`.
     5. Any *other* attached viewers (phone, remote laptops, other local tabs)
        see `handoff` and automatically reconnect to the promoted process!
   - **No `local-tty` viewer connected (or on Windows):**
     1. Emit `handoff\t<session_id>`.
     2. Save `.3log` + session sidecar, release `flock`, unlink own registry
        file.
     3. If a local orchestrator is running, notify it to take over `<sid>`
        (marks it `auto_resume` and spawns detached `3code --rpc --resume <sid>`).
        Otherwise spawn detached (`setsid` / `CREATE_NEW_PROCESS_GROUP`)
        `3code --rpc --resume <sid> [--continue]` directly.
     4. Exit cleanly. Attached remote/mobile viewers see `handoff` and
        reconnect to the new headless process automatically.

If the user runs `:detach` from inside a *viewer* (not the direct session), it
simply disconnects that viewer (leaving the direct/headless session running).

---

## 6. `3code orchestrator` (`3code o`)

Single binary, dispatched **early** in `src/threecode.nim` (before model
catalog, prompt templates, or plugin loading) so OS demand paging + zero heavy
heap init keeps idle private RSS tiny (~2–5 MB) while sharing `.text` pages
with all running `3code` sessions.

### Subcommands

- `3code o start [--bind HOST:PORT] [--token TOKEN]` — run the orchestrator (foreground by
  default; suitable for `systemd`/`launchd`).
- `3code o stop` — cleanly stop the local orchestrator **without** touching any
  running `3code` sessions.
- `3code o status` — show running status, listen address, managed sessions,
  connected peers.
- `3code o install` / `uninstall` — write & enable user service:
  - **Linux:** `~/.config/systemd/user/3code-orchestrator.service` with
    `KillMode=process` (critical so `systemctl --user restart` never sends
    `SIGTERM`/`SIGKILL` to detached agent processes!) + check `loginctl
    show-user` and print the `loginctl enable-linger $USER` tip if linger is
    disabled.
  - **macOS:** `~/Library/LaunchAgents/dev.capocasa.3code.orchestrator.plist`
    loaded via `launchctl bootstrap`.
- `3code o sessions` (`ls`) — list sessions across local + peers.
- `3code o new [dir]` — spawn a new detached headless session (`auto_resume`).
- `3code o pair` — generate a short-lived pairing token + ASCII QR code.
- `3code o join <pair-token>` — join an existing fleet and pull its peers.
- `3code o peers [ls | rm <name>]` — inspect or revoke peers.

### Reconciler model (disposable orchestrator)

- State dir: `~/.local/share/3code/orchestrator/` (`0700`):
  - `local` (`0600`): local endpoint + local admin token for CLI commands.
  - `sessions.tsv`: desired-state manifest (`session_id \t cwd \t model \t auto_resume \t last_seen`).
  - `fleet.key` (`0600`): fleet root secret/key + this machine's `machine_id` and device key.
  - `peers.tsv`: versioned peer table.
- **Startup reconciliation** (same code path for daemon crash, upgrade, and
  machine reboot):
  1. Scan `~/.local/share/3code/rpc/` and index every live local agent by
     **`session_id`** (not PID!).
  2. For every row in `sessions.tsv` with `auto_resume = 1` whose `session_id`
     is not currently live, spawn a detached (`setsid`, or `systemd-run --user
     --scope` when available) `3code --rpc --resume <session_id> --continue`.
  3. On handoff/promotion, the orchestrator simply refreshes the backing socket
     for `session_id` — remote clients and mobile apps see uninterrupted
     session identity.

### Client credential (`[orchestrator] client-token`)

Remote frontends (the Android client) need a credential that is **not** the
local admin token and **not** the fleet device token. It is configured in the
user's normal config file, read at `3code o start` through the same `-c` / `-C`
layer stack as everything else:

```ini
[orchestrator]
client-token = "<16-512 printable ASCII chars>"   # alias: client_token
```

- **Distinct, non-admin.** `authOrchestrator` (`orchestrator.nim`) resolves the
  bearer token to a scope: `localToken` → `local` (everything), configured
  `client-token` → `client`, `verifyDeviceToken` → `device`. A client token is
  refused on `/admin/stop`, `/admin/pair`, `/admin/reload-fleet`,
  `/peers/remove` (`403 forbidden: local admin token required`) and on
  `/peers/sync` (`403 forbidden: not permitted for client scope`). It reaches
  discovery, `/health`, `/events` and the session routes — namely everything a
  device token reaches minus those routes.
- **Nothing generated changes.** `localToken` is still a fresh 256-bit random
  per start, `orchestrator/local` still holds only the endpoint, admin token and
  pid fields, and `fleet.key` still owns the fleet. The client token is never
  written to any of them, and a configured value that collides with the local
  admin token or this machine's own device token is dropped at startup.
- **Schema.** 16-512 characters, printable non-space ASCII only
  (`0x21`-`0x7E`). Rejected values are reported by `path:line` without echoing
  the value; `parseConfigFile` also scrubs the value out of parsecfg's own
  error text. Only the user's own layers may set it — a repository-controlled
  `.3code/config` is ignored.
- **Fail closed for the credential.** A config layer that fails validation
  contributes no credential, and the daemon still starts (the error is printed
  to stderr, already redacted).
- **Round-trip.** `writeConfigFile` re-emits the line verbatim from
  `activeExtraConf`, and `mergeForeignEdits` restores the in-memory credential
  after its disk re-parse.

**Provisioning (private development only).** The user generates the token
out-of-band (`head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'`) and supplies
it at startup with `3code orchestrator start --token <value>`, or in the host
config as `[orchestrator] client-token` (`--token` wins). The Android client
enters that same value in Settings next to host and port and sends it as
`Authorization: Bearer`. It is never built into an APK, a build flag, a repo
fixture or a log line. Rotating is a new `--token` or a config edit plus an
orchestrator restart.

**Endpoint binding.** The client uses the same `endpoint` the admin reads from
`orchestrator/local` and presents its own token. The orchestrator still binds
`127.0.0.1:7337` by default; `--bind` may widen it, but the operator must put
TLS (reverse proxy, Tailscale, WireGuard, SSH tunnel) in front of any
non-loopback bind. No `Host` loopback check exists on the orchestrator (a
tunnel would fail it); the bearer token plus binding is the boundary.

### Orchestrator HTTP/TSV API

Authenticated with fleet/device credentials (local CLI uses the `0600` local
token; remote orchestrators use fleet-signed device tokens; remote frontends
use the client token above):

- `GET /health` -> `machine_id \t name \t version \t uptime \t peers_rev`
- `GET /sessions` -> TSV rows of local sessions (plus `?all=1` aggregating
  reachable peers).
- `POST /sessions/new?dir=DIR&model=M&auto_resume=1` -> spawns detached
  headless session, returns `session_id`.
- `POST /sessions/<sid>/stop[?inc=<hex>]` -> deliberate termination: stops the
  session, clears `auto_resume` and records the sid so the wide feed reports
  `session_removed reason=terminated`. A stale incarnation answers `409
  stale_target`.
- `ANY /sessions/<sid>/<subpath>` -> authenticated reverse-proxy to `<sid>`'s
  local RPC socket (transparently re-resolving `<sid>` across handoff!).
- `GET /peers` -> current `peers.tsv` rows.
- `POST /peers/sync` -> merges incoming peer rows by strictly higher `rev`,
  forwards deltas once to other known peers. `POST /peers/remove?target=<name>`
  writes a `status=removed` tombstone instead of deleting the row.

Observed route list as of the task-17 acceptance pass (all verified against a
running orchestrator; [docs/remote-frontend.md](remote-frontend.md) owns the
field-level contract):

- `GET /capabilities` -> orchestrator caps `capabilities, sessions_ext,
  cursor_v2, lifecycle_v2, orch_feed` plus limits, and the 32-hex incarnation.
- `GET /sessions` -> v1 nine columns; `?ext=2` appends columns 9–16
  (incarnation, contract, first_prompt, truncated flag, last_activity_seq,
  last_activity_ts, pending_interactions, pending_count) and forwards them from
  peers with padding.
- `GET /events[?after=&ext=2&inc=&wait=<ms>]` -> the wide feed (lifecycle,
  activity, attention, resolution and turn-finished rows, 200-row ring). Without
  `wait` it stays non-blocking, as it always was.
- `GET /attention[?ext=2&inc=]` -> the authoritative outstanding-permission
  document for every visible local session (`attention`, `incarnation`,
  `watermark`, `session`, `interaction`, `unreachable`, `end_attention`). The
  peer hop does not carry it.
- `ANY /peers/<machine>/sessions/<sid>/<subpath>` -> the peer hop. Only
  `/sessions/...` crosses it; anything else there is `404 no such endpoint`, so a
  client-scope credential cannot borrow this machine's device token to reach a
  peer's admin or sync routes.
- `POST /admin/stop`, `/admin/pair`, `/admin/reload-fleet`, `/peers/remove` ->
  local admin only; `POST /pair/exchange` bypasses the bearer check (nonce).

### Build, start and verify (observed in the task-17 acceptance pass)

Build this worktree's binary with the pinned form (the parent `config.nims`
and the shared `~/p/3code/dev/nimble.paths` can otherwise resolve the main
checkout's `src` and a local dev `sandwall` that does not compile here; see
`docs/capability-matrix.md`):

```sh
cd ~/p/3code/dev/orchestrator
FLAGS=$(grep -- '--path:' nimble.paths | tr -d '"' | tr '\n' ' ')
nim c --skipParentCfg --hints:off --warnings:off -d:ssl -d:testPlainHttp \
  -d:noNotify --path:src --path:tests $FLAGS \
  --nimcache:nimcache/pin_bin -o:3code src/threecode.nim
```

Start an orchestrator with the client credential configured (section “Client
credential”) on a loopback bind; put TLS, a reverse proxy, Tailscale or an SSH
tunnel in front of any wider bind:

```sh
3code o start -c /path/to/user/config --bind 127.0.0.1:7337
3code o status                       # listen address, sessions, peers
cat "$XDG_DATA_HOME/3code/orchestrator/local"   # endpoint + admin token (0600)
```

Sessions come from `POST /sessions/new` (no `dir` = the orchestrator's own cwd)
or from running `3code` / `3code --rpc` in a directory; `3code a` and
`3code attach <sid-prefix>` watch either from a terminal. `3code o stop`
(and `POST /admin/stop`) never touches a running session. The end-to-end check
is `tests/tty/test_acceptance.nim` (docs/remote-frontend.md §22): headless and
interactive sessions, the proxy path, `3code attach`, commands, queueing,
attention, permission races, reconnect, cancellation and termination in one
run.

---

## 7. Fleet trust & on-change auto-introduction

### Trust model

- The first orchestrator initializes a 256-bit `fleet_id` + HMAC/signing root
  key (`fleet.key`, `0600`).
- `3code o pair` outputs a compact pair URI (`3code://pair?...`) containing
  this orchestrator's endpoint, a short-lived one-time pairing nonce, and
  (during `join`) issues the joining device/orchestrator:
  1. A unique `device_id` + derived/signed device auth token verifiable by any
     orchestrator holding the same `fleet.key` (HMAC-SHA256 using `libsha`
     already in `threecode.nimble` — zero new dependencies!).
  2. The current `peers.tsv` snapshot.
- Revoking a lost phone or retired server adds a `revoked` tombstone for its
  `device_id` (or `machine_id`) with a bumped `rev`, propagated via the exact
  same `POST /peers/sync` mechanism.

### On-change propagation (zero ongoing chatter)

Each row in `peers.tsv`:
```
machine_id \t name \t endpoint \t rev \t status
```
where `status` is `active | removed`, plus `revoked.tsv` for revoked `device_id`s.

1. No background gossip loop or periodic heartbeats.
2. Only when a peer is added, updated, or removed (or a device is revoked):
   - Bump `rev` locally and persist `peers.tsv`.
   - Push `POST /peers/sync` once to all currently known `active` peers.
   - Emit a `peers_changed` event to any connected apps/terminals.
3. On receiving `POST /peers/sync`, a peer merges only rows with strictly higher
   `rev` than its local copy. If at least one row changed, it forwards the
   changed delta once to its other peers; otherwise it stops. Propagation
   terminates cleanly in 1–2 hops with zero loops.
4. Sleeping clients (phones, laptops) simply fetch `GET /peers` on wake or
   reconnect and merge any newer rows.
5. **Fleet boundary guard:** `POST /peers/sync` requires valid authentication
   under the same `fleet_id`. Connecting to an orchestrator with a different
   `fleet_id` never auto-merges peers.

---

## 8. Scope boundaries (explicitly out of v1)

- Mobile app UI (built next against the orchestrator HTTP/TSV API above).
- Mobile-launched workspace snapshotting / worktree isolation (plugs cleanly
  into `POST /sessions/new` once the orchestrator exists).
- Built-in NAT traversal / relay servers.
- Multi-agent orchestration (third-party tools continue using `3code --acp`).
