# Capability matrix — remote frontend vs. terminal

Scope of this document: what a remote frontend (the native Android client in
`~/p/3droid`) can do against **this** worktree *as it stands*, and what it
cannot. One row per built-in colon command (from `ui.nim`'s command table) and
one row per operation the remote contract requires. Later tasks in the
`orchestrator` cyber run update the "remote equivalent" column as they land.

## Verified state of this worktree

| Item | Observed (end of task 17) |
|---|---|
| Worktree | `~/p/3code/dev/orchestrator` |
| Branch | `orchestrator` (`git -C ~/p/3code/dev/orchestrator branch --show-current`) |
| HEAD | `6d742014 docs: attach, detach, orchestrator, local RPC security; add QR encoder` |
| `git status --short` | **not clean**: 11 modified tracked files (`docs/config.example`, `docs/orchestrator-design.md`, `src/threecode.nim`, `src/threecode/{config,fatprompt/runtime,library,orchestrator,rpc,sandbox,turns,ui}.nim`) — the whole cyber run is uncommitted by design (`no commits unless asked`) |
| Untracked (new this run) | `docs/capability-matrix.md`, `docs/remote-frontend.md`, `tests/tools/gen_protocol_fixtures.nim`, `tests/testdata/fixtures/protocol/` (15 fixtures), `tests/core/test_{events_cursor,orch_client_token,orch_events_cursor,orch_proxy_matrix,orch_sessions_rows,protocol_fixtures}.nim`, `tests/tty/test_{ask_identity,acceptance,command_dispatch,input_ack,interactions,lifecycle,mode_commands,orch_attention_feed,semantic_rows,snapshot}.nim` |
| Gitignored local state | `nimble.paths` (required before any pinned build), `3code`, `build/`, `nimcache/`, `testresults/` |
| Binary version string | `0.10.0-orchestrator-6d742014-unstaged` (`/tmp/3code_t17 --version`; `-unstaged` because the worktree carries the run's uncommitted source) |

### Reproducible build and test commands

```sh
cd ~/p/3code/dev/orchestrator

# build (same command as the `build` nimble task)
sh tests/tools/build_binary.sh 3code src/threecode.nim -d:noNotify

# one focused test (never `nimble test` with no arguments — that is the full suite)
sh tests/tools/test_dispatch.sh files tests/core/test_rpc.nim
```

Observed results this session:

- Build: exit 0, `proj: /home/carlo/p/3code/dev/orchestrator/src/threecode.nim`,
  `out: /home/carlo/p/3code/dev/orchestrator/3code.pending`, 175 `CC:` lines, and
  **zero** occurrences of `/home/carlo/p/3code/src` anywhere in the log. Every
  compiler diagnostic referenced `~/p/3code/dev/orchestrator/src/...`, so the
  build resolved worktree sources, not the main checkout's.
- Test: `PASS: tests/core/test_rpc.nim c (36.63 sec)`, `Tests passed: 1 / 1`,
  exit 0, and zero occurrences of `/home/carlo/p/3code/src` in the test log.

### Dependency-resolution prerequisite (new finding, not in the run notes)

The worktree has no `nimble.paths`, so `config.nims`'s fallback branch adds
*every* `~/.nimble/pkgs2/*` directory. That fallback resolves
`import sandwall/paths` to `sandwall-0.6.2-*`, which has no `msysDrivePath`, and
the build dies:

```
src/threecode/util.nim(6, 28) Error: undeclared identifier: 'msysDrivePath'
```

`nimble setup` cannot repair it on this machine (`Error: cannot read from file:
/home/carlo/.nimble/nimbledata2.json`). The working fix is a gitignored
`nimble.paths` pinning the same packages the main checkout pins, minus its
`--path:"/home/carlo/p/3code/src"` entry so the *worktree* `src` is the only
`threecode` tree on the search path:

```sh
cd ~/p/3code/dev/orchestrator
{ echo '--noNimblePath'; grep -- '--path:' ~/p/3code/nimble.paths | grep -v '/p/3code/src'; } > nimble.paths
```

## How to read the marks

| Mark | Meaning |
|---|---|
| **direct** | The effect is already reachable over an existing HTTP route today, with no server change. |
| **interactive** | Only exists on the interactive execution path: the line reaches `handleCommandResult` because the interactive host feeds remote input into the REPL's `readInput` (`threecode.nim:1736` `ui.remoteInputPollHook`). A headless session has no equivalent. |
| **frontend-local** | Presentation/chrome with no server-side effect; a remote frontend must render or store it itself. |
| **build-gated** | Compiled out unless the build define is set (`-d:computerUse`, `types.nim:81` `computerUseBuild`). |
| **(missing)** | No remote path exists at all today. |

---

## 1. Trace of the subsystems in this worktree

### Discovery

| Symbol | Location | Behavior |
|---|---|---|
| `probeLocalSessions` | `rpcclient.nim:272` | Scans `~/.local/share/3code/rpc/<pid>` registry entries (sweeping dead PIDs), `GET /id` with each entry's token, returns `LocalSession`s. This is the only ground truth for "is this session alive". |
| `formatLocalSessionRows` | `orchestrator.nim:308` | Emits the 9-column TSV row used by `GET /sessions`: `machine \t session_id \t pid \t cwd \t model \t state \t mode \t clients \t proxy_path`. `machine` is empty for local rows; `proxy_path` is `/sessions/<urlencoded sid>`. |
| `GET /sessions` | `orchestrator.nim:514` | Local rows; with `?all=1` it additionally fetches each active peer's `/sessions` (2.5 s timeout per peer), re-labels `machine` with the peer name and rewrites `proxy_path` to `/peers/<machine>/sessions/<sid>`. |
| `probeOrchestratorRemoteSessions` | `attach.nim:69` | Reads `orchestrator/local`, calls `GET /sessions?all=1`, keeps only rows with a non-empty `machine` (local sessions come from `probeLocalSessions`), and targets `baseUrl = orchestratorEndpoint & proxyPath` with the orchestrator token. |
| `discoverAllSessions` | `attach.nim:113` | `probeLocalSessions` + `probeOrchestratorRemoteSessions` — the terminal-client view of "everything I can attach to". |

Compatibility note: `attach.nim:85` and `orchestrator.nim:525` both reject rows
with fewer than 9 columns, so columns 0–8 must stay in place; any new session
detail must be appended.

### Session creation

| Symbol | Location | Behavior |
|---|---|---|
| `POST /sessions/new` | `orchestrator.nim:538` | `?dir=` defaults to `safeCwd()` (the orchestrator's own cwd), `?model=`, `?auto_resume=1`. Spawns a detached headless session, waits up to 4 s (`waitForSpawnedSession`) for it to register, `upsertDesired`, returns `session_id`. |
| `spawnDetachedHeadless` | `detach.nim:124` | `fork` + `setsid` + `execv` of `3code --rpc=0 [--resume=ID] [--cwd=DIR] [--model=…] [--continue]`; `/dev/null` on all three fds. Survives parent exit, SIGHUP and orchestrator restarts. |
| `upsertDesired` / `saveDesired` | `orchestrator.nim:98` / `:82` | Desired-state manifest `sessions.tsv` (`session_id, cwd, model, auto_resume, last_seen`). |
| `POST /sessions/<sid>/adopt` | `orchestrator.nim:578` | Interactive `:detach` hands the session to the orchestrator: upsert desired, start cooldown, spawn detached headless resuming `sid`. Not in `docs/orchestrator-design.md`. |
| `reconcileOnce` | `orchestrator.nim:243` | Startup/periodic reconciliation: indexes live local sessions **by session_id**, respawns every `autoResume` row that is not live, with `RespawnCooldownSecs` between attempts. |

### Interactive execution

| Symbol | Location | Behavior |
|---|---|---|
| `startInteractiveRpc` | `rpc.nim:674` | Generates a 256-bit token, fills the bridge metadata, spawns `interactiveServerThread`, waits up to 2 s for the loopback bind, writes the `rpc/<pid>` registry row. |
| `interactiveServerThread` | `rpc.nim:590` | Async HTTP server on `127.0.0.1:0`; every request goes through `checkLocalAuth` (Origin/Host/token) then `handleBridgeCommon`; adds interactive-only `GET /scrollback` (always 200) and `POST /prompt` (409 when busy, else enqueue), `POST /cancel`, and `POST /session/new` → 409 `error: interactive session cannot switch dir`. |
| Remote input → REPL | `threecode.nim:1736` | `ui.remoteInputPollHook` returns a queued prompt line to `ui.readInput` (`ui.nim:2633`) **as if typed**. Consequence: remote `:commands` are dispatched by the same REPL path in interactive mode. |
| `runAttachViewer` | `attach.nim:436` | Registers as `local-tty` (direct) or `remote-tty` (through a peer proxy), replays `/scrollback`, takes the event tail from `GET /events?seq=1`, polls `/events?after=N&cid=…`, `Ctrl-C` → `/cancel`, `:q`/`Ctrl-D` → unregister; on `promote` for its own client id it `execv`s itself into `3code --resume <sid> --promoted`. |

### Headless execution

| Symbol | Location | Behavior |
|---|---|---|
| `handleHeadless` | `rpc.nim:947` | Same auth + `handleBridgeCommon`, then `GET /scrollback` (409 while busy), `POST /prompt` (400 empty / 409 busy / 200 `started`), `POST /cancel` (`ok`/`idle`), `POST /session/new?dir=` (409 while busy; re-registers in the registry, returns the new `session_id`). |
| `openSession` | `rpc.nim:839` | Joins the previous turn thread, closes the old `AgentSession`, `initAgentSession` for the target dir, refreshes the registry. |
| `runRpcTurn` | `rpc.nim:863` | Emits `user`, `delta`, `reasoning`, `tool`, `notice`, `usage`, `retry`, `error`, `end` (`end_turn` / `cancelled` / `error`) into the event ring, then refreshes the `/scrollback` snapshot from `formatScrollbackTsv(messages)` and releases `busy`. |
| `startTurn` | `rpc.nim:928` | Reserves the busy slot atomically (`exchange(true)`), copies the prompt into shared memory, spawns `rpcTurnThread`. |

### Command dispatch

| Symbol | Location | Behavior |
|---|---|---|
| `CommandNames` | `sandboxcmd.nim:21` | The authoritative built-in command table (plus `:computer` only under `computerUseBuild`). Prefix resolution via `canonicalCommandName` (`:g` → `:goal`; ambiguous prefixes are errors). |
| `classifyCommand` | `ui.nim:98` | Maps a line to `ckUnknown / ckSafeImmediate / ckMutating / ckModal / ckQuit`. Handles `:!shell`, the trailing-`!` force marker, and whitespace (including newline) as the name/argument split. |
| `handleCommandResult` | `ui.nim:3083` | The single dispatcher. Returns `CommandResult` with body, ok, disposition (`cdTranscriptResult` / `cdHarnessOnly` / `cdModal`), plus `startGoalTurn`/`armMode`/`armText`, `followPrompt`, `detachRequested`/`detachForce`/`detachHeadless`, `btwQuestion`, `replayHistory`. |
| `AgentSession.command` | `library.nim:603` | The non-interactive embedding contract: `ckModal` → `"command requires an interactive terminal: …"`, `ckQuit` → raises `AgentError("use close() to end a session")`, unknown → `"unknown command: … (try :help)"`, otherwise dispatches and returns the plain body (and runs the goal/cyber kickoff turn for arm writes). |
| — | `rpc.nim` | **No command dispatch anywhere** (grep for `classifyCommand` / `handleCommandResult` / `canonicalCommandName` hits only `library.nim`). Headless `POST /prompt` goes to `promptBodyPtr` (`library.nim:472`), which adds the text as a user message unconditionally. |

### Queueing

| Symbol | Location | Behavior |
|---|---|---|
| `bridgePushPrompt` / `bridgePopPrompt` | `rpc.nim:366` / `:376` | Fixed ring of 16 shared prompt slots with a locked head/count; `false` when full. |
| `interactiveRpcPopPrompt` | `rpc.nim:762` | The interactive consumer, polled from `ui.readInput` via `remoteInputPollHook`. |
| Interactive `POST /prompt` | `rpc.nim:625` | 409 `busy` while a turn runs; otherwise enqueues and answers `started`. The ring is therefore a hand-off slot, **not** a follow-up queue: no queue depth, no position, no operation id, no dedup. |
| Headless `POST /prompt` | `rpc.nim:978` | 409 `busy`; never queues. |

### Permissions

| Symbol | Location | Behavior |
|---|---|---|
| `handleBridgeCommon` `/reply` | `rpc.nim:548` | Splits `ask_id \t answer`, rejects an empty answer (400), calls `deliverSandboxReply(ans)` — **`ask_id` is parsed and then ignored** — emits `ask_resolved`, clears `waiting_ask`, 200 `ok`; else 404 `no_pending_ask`. |
| `deliverSandboxReply` | `rpc.nim:460` | `allow\|a\|yes\|y` → `postAskAnswer(saAllow)`, `allow-dir\|allowdir\|dir\|ad` → `saAllowDir`, `deny\|d\|no\|n` → `saDeny`, `cancel\|c\|esc` → `postAskCancel`; `false` when `askGateArmed()` is false. |
| `askGateArmed` / `postAskAnswer` | `fatprompt/runtime.nim:584` / `:447` | The generation-checked gate. `postAskAnswer(answer, gen = -1)` defaults to the *current* `askGateArmGen`, so the caller's stamp is what protects a late press; `deliverSandboxReply` never passes one. |
| `armAskGate` / `askGateAvailable` | `fatprompt/runtime.nim:400` / `:378` | A gate arms only when the input thread runs **and** stdin is a tty. Headless sessions never arm: `turns.nim:789` degrades the wait to an immediate timeout, denies once, writes no rule, and emits no `ask` event. So `/reply` on a headless session always answers 404. |
| Ask events | `threecode.nim:1731` | Interactive only: `mirrorAskArmed` sets `waiting_ask` and pushes `ask` with the generation; `mirrorAskResolved` pushes `ask_resolved`. `/id`'s `state` only says `waiting_ask` — no operation, target or scope. |

### Termination

| Symbol | Location | Behavior |
|---|---|---|
| `POST /sessions/<sid>/stop` | `orchestrator.nim:591` | Clears `autoResume` for `sid` in `sessions.tsv`, then `rpcPostHandoff(force = true)` to the live session if found; answers `stopped`. The session is not respawned afterwards because `reconcileOnce` skips `autoResume = false` rows. |
| `POST /handoff` | `rpc.nim:564` | `?force=1&mode=headless\|promote`. Sets `handoffRequested`/`handoffMode`; with `force` on a busy interactive session it also calls `requestTurnInterrupt("rpc-handoff")`. Headless adds `st.s.interrupt()` (`rpc.nim:962`). `interactiveRpcRequestHandoff` (`rpc.nim:767`) is the in-process twin used by `:detach`. |
| `requestTurnInterrupt` | `api.nim:808` | Sets the single global turn-interrupt flag with a source label; consumed by the running turn. |
| `POST /cancel` | `rpc.nim:635` (interactive) / `:994` (headless) | Interactive: sets `cancelRequested` and calls `requestTurnInterrupt("rpc-cancel")` (`ok`) or `idle`. Headless: `st.s.interrupt()`. Neither takes a session incarnation or turn id. |
| `bridgeUnregisterClient` / `DELETE /clients/<cid>` | `rpc.nim:324` / `:579` | Viewer loss only removes a client slot; it never touches the turn or the process. |

---

## 2. Built-in colon commands

One row per name in `CommandNames` (`sandboxcmd.nim:21`) plus the handled-but-
unlisted names (`:plugins`, `:plugin`, `:?`, `:!`). "Kind" is `classifyCommand`'s
verdict for the common form. Since task 11 both hosts detect a leading colon
with `ui.classifyCommand`, never forward it to the model, and execute a
recognised command through `ui.handleCommandResult` (interactive REPL; headless
`library.AgentSession.commandStatus` while idle), publishing a `command_output`
row. Explicit rejections happen before dispatch: unknown name (`400`), `ckQuit`
and unsupported `ckModal` (`501 reason=terminal_only`), `:!` (`501 reason=shell`), `:computer`
without `-d:computerUse` (`501 reason=build_gated`) and headless forms needing
the interactive controller (`501 reason=controller_required`, tasks 13/14).
Mark `direct` means the command executes remotely through `POST /prompt` and
returns its body in a `command_output` row. `:status` is **not** a built-in
command in this tree (absent from `CommandNames` and `handleCommandResult`); it
is rejected as `unknown_command` like any other unknown name
(`tests/tty/test_command_dispatch.nim`).

| Command | Kind | Remote path today | Mark | Remote equivalent or explicit limitation |
|---|---|---|---|---|
| `:help`, `:?` | `ckSafeImmediate` | Both hosts: shared dispatcher, `command_output` row with identical body (static `renderHelpS`). | direct | Task 11: headless and terminal bodies compared byte-for-byte in `tests/tty/test_command_dispatch.nim`; no client-side command copy needed. |
| `:tokens` | `ckSafeImmediate` | Both hosts: shared dispatcher, `command_output` row (`no tokens used yet` or the cumulative token line). | direct | Task 11: identical headless/terminal body (`test_command_dispatch.nim`); per-turn counts still travel as `usage` events. |
| `:show`, `:s` | `ckSafeImmediate` | Both hosts: shared dispatcher, `command_output` row with the `toolLog` body. | direct | Body is the terminal transcript view; structured tool output is also in `tool_call`/`tool_result` rows. |
| `:unshow` | `ckSafeImmediate` | Both hosts: shared dispatcher, `command_output` row. | direct | Stops following a live tool call — a terminal viewport concept; no remote follow state. |
| `:log` | `ckSafeImmediate` | Both hosts: shared dispatcher, `command_output` row. | direct | Tool-call index body; stable `call_id`s live in the semantic tool rows. |
| `:cmd` | `ckSafeImmediate` (mutating with `edit`) | `:cmd [N]` both hosts (`command_output` row); `:cmd N edit` headless `501 not_supported reason=terminal_only` (task 13). | direct (`:cmd [N]`) / terminal-only (`:cmd N edit`) | `edit` hands the terminal to `$EDITOR` over the command log: no remote equivalent, explicit error. Evidence: `tests/tty/test_command_dispatch.nim` and `tests/tty/test_mode_commands.nim` (headless limits). |
| `:sessions` | `ckSafeImmediate` | Both hosts: shared dispatcher, lists saved transcripts in the session cwd. | direct | Lists saved **transcripts** (`.3log`) — not `GET /sessions` (live sessions); historical discovery stays out of scope. |
| `:session` | `ckSafeImmediate` | Both hosts: shared dispatcher, `command_output` row. | direct | Same value as `GET /id` field 6 (`sessionid`). |
| `:resume` | `ckMutating` | Both hosts list candidates bare; `:resume <id>` on headless runs on the RPC worker thread (task 13): the swap executes, `GET /id` field 6 / registry row / snapshot `session_id` follow the new id, `first_prompt` is replaced and the resumed transcript is replayed into the row stream. | direct | Same dispatcher swap as the terminal (`:sessions` -> quit -> `-r` collapsed into one command). Evidence: `tests/tty/test_mode_commands.nim` (`:resume <id> swaps the transcript in place and reports the new session`). `POST /session/new?dir=` stays the dir-swap route. |
| `:rename` | `ckSafeImmediate` bare / `ckMutating` with text | Both hosts: shared dispatcher, `command_output` row. | direct | Writes the session name into the `.3log` record; no name field in `/id` or `GET /sessions` yet. |
| `:summarize` | `ckMutating` | Both hosts: the dispatcher runs its synchronous meta call; headless executes it on the RPC worker thread so `/id`/`/snapshot` stay responsive, then publishes the `collapsed N message(s)` body as a `command_output` row and refreshes `/scrollback`. | direct | Task 13. Evidence: `tests/tty/test_mode_commands.nim` (`:summarize compacts the conversation headless`: 6 turns -> `collapsed ...` row, scrollback rows shrink). |
| `:clear` | `ckMutating` (follow text allowed) | Bare `:clear` both hosts (archives/clears, `command_output` row); `:clear <text>` headless runs on the worker thread (task 13): the clear runs in the dispatcher, the text runs as the next ordinary prompt on the fresh context and its reply is the command body; the implicit prompt is published as a `user` event/row (`library.implicitPromptHook`). | direct | Effect visible through `/scrollback`, `/snapshot` and the `user` row. Evidence: `tests/tty/test_mode_commands.nim` (`special interactions`). |
| `:goal` | `ckSafeImmediate` bare / `ckMutating` otherwise | Both hosts: bare status (armed goal text, or `no goal active; arm one with :goal <text>` with `ok=0`); arm / `:goal!` / `cancel` / `new` / `rename` run headless on the RPC worker thread through the terminal's shared kickoff composition (`turns.composeModeKickoff`) and run the kickoff turn (`⚑` item published as a `notice` row, `Goal armed:` user message in scrollback, verifier and retirement in the turn loop); `:goal edit` is `501 reason=terminal_only`. | direct | Task 13 parity. Evidence: `tests/tty/test_mode_commands.nim` (`goal family`: idle status + cancel bodies compared byte-for-byte with the terminal, arm runs the kickoff turn to a SATISFIED retirement); terminal side `tests/tty/test_goal_mode_ctrlr.nim`, `tests/core/test_goal.nim`. |
| `:cyber` | same as `:goal` | Same split as `:goal`: bare status (body is the armed plan text or `no cybernetic active; arm one with :cyber <text>` with `ok=0`), and `new`/`abort`/`cancel`/`!` plus the planning kickoff execute headless on the worker thread through the same shared composer (the plan phase drives the prompt; the `◈` item travels as a `notice` row); `:cyber edit` is `501 reason=terminal_only`. | direct | Task 13 parity: the arm writes `.3code/cyber` + state and runs the plan phase; a plan-verifier `BLOCKED` retires the run to `cyber-blocked`. Evidence: `tests/tty/test_mode_commands.nim` (`cyber family`); terminal loop `tests/tty/test_cyber_mode_ctrlr.nim`, `tests/core/test_cyber.nim`. |
| `:model` | `ckSafeImmediate` bare/`list` / `ckMutating` | Both hosts: shared dispatcher, `command_output` row; a successful `:model X` also updates `/id` field 3 and `/sessions` model (`syncHeadlessMeta`). | direct | Task 11: `:model`, `:model list`, `:model X` (valid, experimental-gated, unknown) compared identical headless vs terminal. |
| `:provider` | `ckSafeImmediate` bare/`list` · **`ckModal`** for `add`/`edit`/`update`/`new`/`pull` · `ckMutating` for switch-by-name | Non-modal forms both hosts (`command_output` row); modal verbs run through structured interactions (`choice`/`confirm`/`text`) remotely, terminal wizard unchanged. | direct (non-modal) / structured interaction (wizard) | Task 12: `tests/tty/test_interactions.nim`. Subscription browser logins stay an explicit terminal-only error. |
| `:reasoning` | `ckSafeImmediate` bare/`list` / `ckMutating` | Both hosts: shared dispatcher, `command_output` row. | direct | Profile setting write. |
| `:streaming` | `ckSafeImmediate` bare/`list`/`status` / `ckMutating` | Both hosts: shared dispatcher, `command_output` row. | direct | Profile/global setting. |
| `:verifier` | same shape as `:streaming` | Both hosts: shared dispatcher, `command_output` row. | direct | Verifier model selection/toggle. |
| `:private` | same shape | Both hosts: shared dispatcher, `command_output` row. | direct | Private mode changes where transcripts are stored; also session-scoped. |
| `:notify` | `ckSafeImmediate` | Both hosts dispatch it (`command_output` row, config write). | frontend-local | Desktop-notification chrome. A phone has its own notification path; the server value must not be misread as a remote capability. |
| `:tab-title` | `ckSafeImmediate` | Both hosts dispatch it (`command_output` row, config write). | frontend-local | Terminal tab title chrome. |
| `:prompt` | `ckSafeImmediate` | Both hosts: shared dispatcher, `command_output` row. | direct | Prints the assembled system prompt (`buildSystemPrompt`), same exposure as the terminal; authenticated clients only. |
| `:version` | `ckSafeImmediate` | Both hosts: shared dispatcher, `command_output` row. | direct | Task 11: identical headless/terminal body; `GET /id` field 5 (and `GET /health` field 3) carry the same `buildversion.version()`. |
| `:btw` | `ckSafeImmediate` | Bare usage hint both hosts; `:btw <question>` on headless runs on the worker thread (task 13): `library.commandStatus` fires the side call at the history owner, joins it, folds `?` + answer into the body (`command_output` row) and ledgers the side-call tokens; the question and answer never enter messages or scrollback. | direct | Task 13. Evidence: `tests/tty/test_mode_commands.nim` (`special interactions`: the side call is in flight while `GET /id` and `/snapshot` keep answering under 1 s; nothing added to scrollback). |
| `:sandbox`, `:sb` | `sckStatus` `show` → `ckSafeImmediate`; any other verb / on / off / rules → `ckMutating` | Both hosts: shared dispatcher, `command_output` row (`:sandbox show`/status, `on`/`off`, rules, clear, invalid verb); `:sandbox edit` headless `501 not_supported reason=terminal_only` (task 13: spawns `$EDITOR`, no remote equivalent). | direct / terminal-only (`edit`) | Task 11: `:sandbox show`, `allow`, `deny`, `ask`, `clear` and an invalid verb compared identical headless vs terminal. Rule writes also append the dispatcher's model-facing policy note to messages (same as terminal). Evidence: `tests/tty/test_command_dispatch.nim`, `tests/tty/test_mode_commands.nim`. |
| `:a`, `:allow` | bare → `sckAnswer`, `ckSafeImmediate`; with an argument → `sckRule`, `ckMutating` | Rule form (`:a ./path`) both hosts: shared dispatcher writes the rule and publishes `command_output`; bare form on headless dispatches and answers `ok=0` “no sandbox ask is waiting”. Permission answers over the wire are `POST /reply` (task 8: iid/gen/wide_offered checked). | direct (rule) / interactive (bare answer) | Task 11: rule body compared identical; a bare `:a` sent as `/prompt` is not an ask answer — use `/reply`. |
| `:f`, `:allow-dir` | same split; `saAllowDir` | Rule form both hosts via shared dispatcher; bare form on headless is `ok=0` “no sandbox ask is waiting”. Wire answers use `POST /reply` (`allow-dir` only when `wide_offered=1`, task 8). | direct (rule) / interactive (bare answer) | Never widen `allow-dir` beyond the descriptor's `wide_scope`; the bare `:f` answer is terminal-card only. |
| `:d`, `:deny` | same split; `saDeny` | Rule form both hosts via shared dispatcher; bare form on headless is `ok=0` “no sandbox ask is waiting”. Wire answers use `POST /reply` (`deny`). | direct (rule) / interactive (bare answer) | Denial writes no rule — the safe default for an unsupported remote answer. |
| `:detach` | `ckMutating` (`!` forces; `headless` switches mode) | Headless still `501 not_supported reason=controller_required` (re-verified in task 13; its wire equivalent is `POST /handoff?force=1&mode=headless\|promote`); interactive typed form triggers the handoff. | direct (wire) / interactive (typed) | Task 13 leaves the typed headless form an explicit error; the lifecycle task (14) owns the identity-checked handoff/stop semantics. Evidence: `tests/tty/test_mode_commands.nim`, `tests/tty/test_command_dispatch.nim`. |
| `:retry` | `ckSafeImmediate` bare/`list`/`status` / `ckMutating` | `:retry list|on|off` both hosts via shared dispatcher; bare `:retry` on headless runs on the worker thread (task 13): the dispatcher's empty submit becomes a turn on the conversation as it stands (no new user message) and its reply is the command body (`library` drains the queued empty submit). | direct | Task 13. Evidence: `tests/tty/test_mode_commands.nim` (bare `:retry` body is the reply; user rows unchanged). |
| `:computer` | build-gated (`ckSafeImmediate` bare/`list`/`status` / `ckMutating`) | Without `-d:computerUse`: `501 not_supported reason=build_gated` on both hosts (before dispatch). | build-gated | Absent from `CommandNames` unless built with `-d:computerUse` (`types.nim:81`). A remote frontend must report it as unavailable from capability discovery, not attempt it. |
| `:plugins` | `ckSafeImmediate` | Both hosts: shared dispatcher, `command_output` row. | direct | Not in `CommandNames` (completes/prefix-resolves to nothing) but reachable as an exact name. |
| `:plugin` | `ckSafeImmediate` bare/`debug` / `ckMutating` otherwise | Both hosts: shared dispatcher, `command_output` row. | direct | Runtime plugin tracing. |
| `:!` (shell) | `ckMutating` (force-marker never applies) | Rejected before dispatch on both hosts: `501 not_supported reason=shell`. | interactive | Runs through the session's sandboxed executor in the terminal; a remote frontend must not gain an unreviewed shell channel — explicit unsupported error. |
| `:quit`, `:exit` | `ckQuit` | Rejected before dispatch on both hosts: `501 not_supported reason=terminal_only`. | frontend-local | `AgentSession.command` raises `AgentError("use close() to end a session")`: quitting is the embedder's job. Terminating a *session process* over the wire is `POST /sessions/<sid>/stop` (direct). |
| *(unknown name)* | `ckUnknown` | `POST /prompt?ext=2`: `400 invalid_input reason=unknown_command command=…`; legacy v1 `400 error: unknown command: …` (both hosts, never forwarded) | direct (rejected) | Closed by task 10 and re-verified in task 11 (`:status` and `:frobnicate`): unknown colon input is rejected before the prompt path; escaped literal text uses `\:text` (v2). |

---

## 3. Required remote operations

"Mark" follows the same vocabulary. Route paths are the ones chosen in this
run and are kept for all later tasks.

| # | Operation | Route today | Mark | Remote equivalent or explicit limitation |
|---|---|---|---|---|
| 1 | Version / capability discovery | `GET /capabilities` (session + orchestrator) | direct | Task 4; re-verified task 17. Rows `contract, min_contract, server, scope, incarnation, caps, limits` (+ `mode, ask_remote` at session scope). Session caps today: `capabilities, id_ext, snapshot, cursor_v2, prompt_ack, semantic_rows, interactions, ask_identity, lifecycle_v2`; orchestrator caps: `capabilities, sessions_ext, cursor_v2, lifecycle_v2, orch_feed`. `limits` is built from the real exported constants (`event_keep=2000,poll_budget_ms=25000,prompt_queue_cap=16,op_dedup_cap=128,op_dedup_window_s=300,max_clients=64,client_ttl_s=60,snapshot_rows=2000`). Evidence: `tests/tty/test_acceptance.nim`, `tests/core/test_protocol_fixtures.nim`. |
| 2 | List registered instances | `GET /peers` (`:471`), `GET /revoked` (`:475`) | direct | Already TSV. Requires fleet auth; the local admin token also passes. |
| 3 | List live sessions (local + fleet) | `GET /sessions`, `GET /sessions?all=1` (`:514`) | direct | 9 columns, fixed positions (see §1). Dead peer → row simply absent (2.5 s per-peer timeout, no error signal). |
| 4 | Session identity across restarts (incarnation) | `GET /id?ext=2` col 10, `GET /sessions?ext=2` col 9, `GET /snapshot`, `GET /capabilities` | direct | 32-hex per-process incarnation (`id_ext`, task 14). Used by cursor_v2 (`inc=`), `/cancel`, `/session/terminate`, orchestrator `/stop?inc=` and the lifecycle feed. v1 `/id` stays 10 columns. |
| 5 | Session detail: cwd, model, state, mode, clients, proxy path | `GET /id` + `GET /sessions` | direct | Present: `state ∈ idle\|running\|waiting_ask\|retrying\|error`, `mode ∈ interactive\|headless`, `clients`, proxy path. |
| 6 | Session detail: first actual user prompt, recent activity, outstanding interaction | `/sessions?ext=2` cols 9–16, backed by `GET /session/summary` | direct | Task 4; re-verified task 17 (`interaction:<iid>` / `pending_count=1` while waiting, `first_prompt` only after the first turn commits, `truncated` flag at 512 bytes). Injected `<session_context>`/`<project_notes>` are stripped by `replayUserText`. Evidence: `tests/core/test_orch_sessions_rows.nim`, `tests/tty/test_acceptance.nim`. |
| 7 | New session (default cwd) | `POST /sessions/new` (`:538`) | direct | No-argument form already uses the orchestrator's `safeCwd()`. Returns `session_id` after waiting ≤ 4 s for registration. |
| 8 | New session in a directory | `POST /sessions/new?dir=` | direct | Supported, though the remote frontend scope is default-cwd only. |
| 9 | Adopt an existing session | `POST /sessions/<sid>/adopt` (`:578`) | direct | Undocumented in the design doc; used by interactive `:detach`. |
| 10 | Session swap (headless) | `POST /session/new?dir=` (`rpc.nim:1000`) | direct | Headless only; interactive answers 409 `error: interactive session cannot switch dir`. |
| 11 | Live session snapshot | `GET /snapshot` (plus frozen `GET /scrollback`) | direct | Task 6; re-verified task 17. One consistent point: `state, mode, incarnation, session_id, turn, watermark, client_count, rows_truncated, omitted_before`, bounded visible `row` records (22 columns, `snapshot_rows=2000`) and `interaction` descriptors, `end_snapshot == watermark`. `attach.nim` keeps using the frozen 2-column `/scrollback` per host. Evidence: `tests/tty/test_snapshot.nim`, `tests/tty/test_acceptance.nim`. |
| 12 | Event stream / continuation | `GET /events[?ext=2&after=&inc=&cid=]` | direct | Task 7; re-verified task 17. `cursor_v2`: `400 invalid_input reason=cursor`, `409 stale_target` (incarnation / cursor ahead), `409 expired_cursor` with `oldest_seq`/`latest_seq`, interruptible long poll in 60 ms slices, `?seq=1` watermark. `expired_cursor` also crosses the session proxy (a >2000-event streaming reply then `after=0` → `409`, `after=oldest_seq-1` replays) — evidence `tests/tty/test_acceptance.nim`. |
| 13 | Event fields | `seq \t kind \t text` (always 3 columns) | direct | Tasks 5/9/10/12/14; re-verified task 17. v1 kinds kept (`user delta reasoning tool notice usage retry error end ask ask_resolved handoff promote`); v2 adds `row`, `row_delta`, `interaction`, `input_accepted`, `input_rejected`, `session_state` and structured payloads. Never add a 4th column: `rpcPollEvents` and `test_rpc` index 0–2. |
| 14 | Prompt a session | `POST /prompt` (+ `?ext=2&op=`); `POST /sessions/<sid>/prompt` via proxy | direct | v2: verbatim body, structured `accepted`/`duplicate` ack with `op`, `queue_pos`, target `turn`, `seq`; rejected outcomes replay for the same `op`; bounded dedup 128 ids / 300 s (task 10). Headless busy → 409 `busy reason=running`. |
| 15 | Queued follow-up prompts | `POST /prompt?ext=2` on an interactive session | direct (interactive only) | v2 accepts while a turn runs and queues behind it (`queue_pos>=1`, 1-based; queue full → 409 `busy reason=queue_full`). Headless never queues: accepted is always `queue_pos=0`, busy → 409 (task 10). A cancelled turn leaves accepted queue entries to run next; deliberate termination drains them with `input_rejected op=… reason=cancelled detail=terminated` (task 14). |
| 16 | Cancel the active turn | `POST /cancel` / `POST /cancel?ext=2&inc=&turn=` | direct | Shared via `handleBridgeCommon`: cancels a pending generic interaction first, else interrupts the active turn (`ok`/`idle`). v2 checks `inc` (`409 stale_target reason=incarnation current_inc=…`) and `turn` (`409 stale_target reason=turn turn=<current>`); a stale cancel never touches a pending interaction or a newer turn (task 14). |
| 17 | Outstanding permission discovery | `GET /id` state `waiting_ask` + `ask` event | direct (interactive only) | Interactive: `ask` carries the generation, but not the operation, target, or scope. Headless: never emitted, because the gate never arms without a tty (`fatprompt/runtime.nim:378`; `turns.nim:789` degrades to deny-without-asking). Orchestrator-wide "what needs an answer right now" does not exist (task 9). |
| 18 | Answer a permission request | `POST /reply` `ask_id \t answer` (`rpc.nim:548`) | direct (interactive only) | Works only on an interactive session with a tty-backed input thread; headless always 404 `no_pending_ask`. `ask_id` is ignored → a delayed answer resolves the wrong ask (the known defect fixed by task 8). `allow`/`allow-dir`/`deny`/`cancel` only; no scope reporting. |
| 19 | Command execution over the wire | `POST /prompt?ext=2` | direct | Tasks 10/11: server detects commands with `ui.classifyCommand` and never forwards them to the model; interactive recognized commands queue to the REPL, headless recognized commands execute through `library.AgentSession.commandStatus` (same `ui.handleCommandResult` dispatch); both publish `command_output` rows whose bodies match the terminal. Task 13: the forms that run a turn or a model call of their own (goal/cyber mutating forms, `:clear <text>`, `:btw <question>`, `:summarize`, bare `:retry`, `:resume <id>`) execute on the RPC worker thread so control routes and `/snapshot` stay responsive; editor verbs (`:sandbox edit`, `:goal edit`, `:cyber edit`, `:cmd N edit`) are `501 not_supported reason=terminal_only`; `:detach` stays `501 reason=controller_required`; `:computer` is `501 reason=build_gated`; `:quit`/`:exit` are `reason=terminal_only`; unknown names (including `:status`) are `400 invalid_input reason=unknown_command`. Evidence: `tests/tty/test_command_dispatch.nim`, `tests/tty/test_mode_commands.nim`. |
| 20 | Structured command interactions (choice/confirm/text) | `GET /interactions`, `POST /interactions/<iid>`, `interaction` event + `row` family `interaction`, snapshot records | direct | Task 12 implemented: descriptors with exact 16-hex `iid` matching, defaults, `nonempty`/`regex:` validation, cancellation (`?cancel=1`, `/cancel`, turn cancel) and first-valid-wins across terminal and remote; provider `add/edit/update/new/pull` wizards run through it (`tests/tty/test_interactions.nim`). Terminal wizard path unchanged. |
| 21 | Client registration / liveness / unregistration | `POST /clients/register`, `GET /events?…&cid=`, `DELETE /clients/<cid>` (`rpc.nim:543`, `:519`, `:579`) | direct | 64 slots, 60 s TTL. A dropped client never affects the turn. |
| 22 | Detach / handoff | `POST /handoff` (`rpc.nim:564`) | direct | `?force=1` interrupts the turn first; `?mode=headless\|promote` chooses the successor. In headless a forced handoff does not exit the process, it only interrupts the turn and reports `ok`. |
| 23 | Deliberate termination | `POST /sessions/<sid>/stop[?inc=]` (orchestrator) and `POST /session/terminate?ext=2&inc=` (session) | direct | Orchestrator stop validates `inc` against the live session (`409 stale_target` and no effect when stale), clears `autoResume`, records `stoppedSids[sid]` (`session_removed reason=terminated`) and terminates the live process through `/session/terminate` (fallback forced handoff). Session terminate requires `inc` (`400 reason=missing_inc` / `409 reason=incarnation`), drains queued ops, interrupts a running turn and ends the process (interactive does not detach). `reconcileOnce` reaps dead forked children and skips `autoResume=false`; a crash stays eligible for auto-resume (task 14). |
| 24 | Distinguish detach / cancel / terminate | `DELETE /clients/<cid>` / dropped poll, `POST /cancel`, `POST /handoff`, `POST /session/terminate`, `POST /sessions/<sid>/stop` | direct | Task 14: client loss only updates the client table (turn/queue/ask survive, reattach replays); `/cancel` interrupts one turn of one incarnation; `/handoff` moves ownership (headless forced handoff exits, interactive promotes/detaches); `/session/terminate` and `/stop` deliberately end the process with identity checks and no respawn, while a killed process is still respawned by `reconcileOnce`. Evidence: `tests/tty/test_lifecycle.nim`. |
| 25 | Orchestrator-wide event feed | `GET /events[?after=&ext=2&inc=&wait=<ms>]` | direct | Task 9; re-verified task 17. Lifecycle/activity/attention/resolution/turn-finished kinds (`session_created/removed/state/activity`, `attention`, `attention_resolved`, `ask_resolved`, `turn_finished`, `peers_changed`) over a 200-row ring; `wait=` long poll (clamped to `poll_budget_ms`, non-blocking by default); `cursor_v2` rules and `409 expired_cursor`. Evidence: `tests/core/test_orch_events_cursor.nim`, `tests/tty/test_orch_attention_feed.nim`, `tests/tty/test_acceptance.nim`. |
| 26 | Fleet admin (pair, reload, revoke, remove peer) | `POST /admin/stop`, `/admin/pair`, `/admin/reload-fleet`, `/peers/remove`, `/pair/exchange` | direct | Local-admin only (`localOnly` set for the four admin routes, `orchestrator.nim:418`); a device token gets 403 `forbidden: local admin token required`. **Must stay local-only**; the new client credential (task 3) must not reach them. |
| 27 | Pairing a device | `POST /admin/pair` + `POST /pair/exchange` | direct | Nonce-based, exchange authenticates without a fleet token. |
| 28 | Peer session proxy | `/peers/<machine>/sessions/<sid>/<subpath>` | direct | Task 15: only `/sessions/<sid>/...` crosses the hop (`/peers/sync`, `/admin/*`, `/pair/exchange` under `/peers/<machine>/` answer `404 no such endpoint`); method, raw query, body and upstream status/body pass through unchanged, client headers and response headers are not copied and redirects are not followed; 29 s when the forwarded path is or ends with `/events`, 10 s otherwise; the hop presents this machine's fleet device token. Evidence: `tests/core/test_orch_proxy_matrix.nim`. |
| 29 | Local session proxy | `/sessions/<sid>/<subpath>` | direct | Same proxy, re-resolving `sid` through `probeLocalSessions` on every request (that is what makes handoff transparent); substitutes the session's own token (re-checked upstream), forwards ambiguous fragments unaltered and never normalises a path, and only `/adopt` and `/stop` are orchestrator-local. Evidence: `tests/core/test_orch_proxy_matrix.nim`. |
| 30 | Respawn after orchestrator restart / machine reboot | `reconcileOnce` (`:243`) | direct | Internal, no route. `autoResume` + `RespawnCooldownSecs`; a deliberate `/stop` clears the flag. Task 14: the daemon loop keeps reconciling/mirroring while waiting on accept, and `reconcileOnce` reaps dead forked children so a crash's zombie does not hold the directory lock and crash auto-resume works (`tests/tty/test_lifecycle.nim`). |
| 31 | Client credential configuration (non-admin remote token) | `[orchestrator] client-token` in the user config (`-c`/`-C` stack) | direct | Task 3. `authOrchestrator` resolves `local` / `client` / `device`; a client token is refused on `/admin/stop`, `/admin/pair`, `/admin/reload-fleet`, `/peers/remove` (`403 forbidden: local admin token required`) and `/peers/sync` (`403 ... not permitted for client scope`), and reaches `/capabilities`, `/health`, `/sessions`, `/events`, `/attention`, `/peers`, `/revoked` and the session proxy. Schema 16–512 printable ASCII; never echoed in errors; a repo `.3code/config` cannot set it. Evidence: `tests/core/test_orch_client_token.nim`. |
| 32 | Long-poll vs. control-route isolation | `proxyToTarget` | direct | Async upstream with an end-to-end timeout. Task 15: two session `/events` polls held past the 10 s default on both hops leave `/sessions/<sid>/id`, `/snapshot`, `/id?ext=2`, the peer `/id`, `/sessions?ext=2`, `/health`, `/capabilities` and the orchestrator `/events` all under 2 s, and a proxied prompt wakes both polls. Evidence: `tests/core/test_orch_proxy_matrix.nim`. |
| 33 | Backpressure / retention bounds | constants in `rpc.nim` / `orchestrator.nim` | direct | Tasks 6/7/10; re-verified task 17. `EventKeep = 2000`, `SnapshotRowKeep = 2000`, `MaxClients = 64`, `ClientTtlSecs = 60`, `PromptQueueCap = 16`, `OpDedupCap = 128`, `OpDedupWindowSecs = 300`, `PollBudgetMs = 25_000`, `PollSliceMs = 60`, orchestrator `OrchEventKeep = 200`, `ProxyEventsTimeoutMs = 29_000`, `ProxyDefaultTimeoutMs = 10_000`, `SummaryProbeTimeoutMs = 1500` — all exported as `/capabilities` `limits`. Retention expiry is `409 expired_cursor` (§12 above); snapshot truncation is `rows_truncated`/`omitted_before` (rows older than 2000 are unreachable, no paging). |

---

## 4. Feature-branch differences from `docs/orchestrator-design.md`

Observed in code, not documented in the design doc (or documented differently):

1. **`GET /id` column order differs.** Design §2 documents
   `pid cwd model state version session_id mode clients error`; the code emits
   `pid cwd model busy version session_id error state mode clients`
   (`rpc.nim:513`). Ten columns, different positions. Any client must parse the
   code's order, and task 2 must not "fix" the design order into the wire.
2. **`GET /events?seq=1` and `?after=now`** exist (`rpc.nim:522`, `:527`) and
   are undocumented in the design; `attach.nim:470` depends on `?seq=1` to
   avoid replaying scrollback twice.
3. **`POST /sessions/<sid>/adopt`** exists (`orchestrator.nim:578`) and is
   undocumented.
4. **`GET /events`, `GET /peers`, `GET /revoked`** on the orchestrator exist
   (`orchestrator.nim:457`, `:471`, `:475`); the design only mentions `GET
   /peers`. The orchestrator `/events` is non-blocking, in-memory and unbounded
   in the other direction (no ring trim), and today carries only
   `peers_changed`.
5. **`POST /reply` accepts `cancel`=`c`=`esc`** in addition to the documented
   answers, and ignores `ask_id`.
6. **Reconcile spawns `--rpc=0`** (`detach.nim:131`), not `--rpc`; the design's
   prose shows `--rpc`. The registry/behaviour is otherwise as designed.
7. **Headless sessions never ask for permission** — a tty-backed input thread is
   required to arm the gate (`fatprompt/runtime.nim:378`), so a headless
   session denies ask-ruled operations immediately without writing policy. The
   design implies `/reply` is universally available.
8. **`/scrollback` semantics differ per mode**: interactive always returns the
   snapshot; headless returns 409 `busy` during a turn (`rpc.nim:968`). The
   design describes one behaviour ("allowed even while running … or 409 only
   during atomic commit").
9. **The interactive prompt queue was a hand-off slot, not a queue**: legacy
   v1 `POST /prompt` while busy is still 409; v2 queues follow-ups (§8.2).
10. **`:detach` in an attached viewer** only unregisters that viewer — as
    designed — but the orchestrator-side `adopt` path means a detach from the
    *owning* interactive process can end in either promotion or a headless
    respawn chosen by `interactiveRpcPickLocalTtyClient` (`rpc.nim:792`), which
    picks the most recently seen `local-tty` client (TTL 60 s).
11. **`GET /sessions?all=1` rewrites the proxy path** to
    `/peers/<machine>/sessions/<sid>` and is the only place the machine name is
    mapped onto a peer lookup; `peers.nim`'s `findActivePeerByName` accepts
    either the peer name or its `machine_id`.
12. **`:plugins` / `:plugin` / `:?` / `:!` are dispatchable but not in
    `CommandNames`**, so tab completion and prefix resolution (`:pl`) do not
    offer them, while an exact spelling works. Worth remembering when the
    capability inventory is generated from the table.

---

**Decision (task 14).** Made detach, cancellation, handoff and deliberate
termination distinct end-to-end. `POST /cancel` moved into
`handleBridgeCommon`: v2 `?ext=2&inc=&turn=` validates incarnation and current
turn (`409 stale_target`, no effect when stale), cancels a pending generic
interaction first, else interrupts the active turn; accepted queue entries
survive cancellation and run after the cancelled turn. Client loss (dropped
long poll, `DELETE /clients/<cid>`, TTL prune) remains table-only and a fresh
client replays from `/events?ext=2&after=0&inc=` or `/snapshot`.
`POST /session/terminate?ext=2&inc=` (session-local, `200 terminated\n`)
requires identity, cancels interactions, drains queued v2 ops with
`input_rejected reason=cancelled`, interrupts running work and ends the process
(interactive exits rather than detaching); orchestrator
`POST /sessions/<sid>/stop?inc=` validates the live session incarnation,
clears `autoResume`, records `stoppedSids` and calls the session terminate
route (fallback forced handoff). `GET /id?ext=2` appends incarnation/contract/
watermark (`id_ext`), session `session_state` events fire on real state
changes, caps add `id_ext` + `lifecycle_v2`. Fixed two daemon defects found
while testing: the accept-wait loop stalled the reconciler/feed mirror unless
HTTP traffic arrived, and unreaped forked children stayed zombies that made
`pidAlive` block crash auto-resume on the directory lock (now `waitpid(WNOHANG)`
in `reconcileOnce`). Evidence: new `tests/tty/test_lifecycle.nim` (7 `[OK]`).

**Verification (task 14), re-run and recorded.** Pinned builds and focused
tests actually run in `~/p/3code/dev/orchestrator` (stub binary rebuilt after
the last `src/` edit):

```sh
FLAGS=$(grep -- '--path:' nimble.paths | tr -d '"' | tr '\n' ' ')
nim c --skipParentCfg --hints:off --warnings:off -d:ssl -d:testPlainHttp \
  -d:noNotify --path:src --path:tests $FLAGS \
  --nimcache:nimcache/pin_t14_bin -o:/tmp/3code_t14 src/threecode.nim
nim c --skipParentCfg --hints:off --warnings:off -d:ssl -d:testPlainHttp \
  -d:noNotify -d:providerStub --threads:on --path:src --path:tests $FLAGS \
  --nimcache:build/3code_stub_660b33d9ec263e99.nimcache \
  -o:build/3code_stub_660b33d9ec263e99 src/threecode.nim
sh tests/tools/test_dispatch.sh files tests/tty/test_lifecycle.nim
sh tests/tools/test_dispatch.sh files tests/tty/test_input_ack.nim \
  tests/tty/test_command_dispatch.nim tests/tty/test_snapshot.nim \
  tests/tty/test_semantic_rows.nim tests/tty/test_lifecycle.nim
sh tests/tools/test_dispatch.sh files tests/tty/test_ask_identity.nim \
  tests/tty/test_interactions.nim tests/tty/test_orch_attention_feed.nim
for t in test_rpc test_events_cursor test_orch_sessions_rows \
         test_orch_events_cursor test_orchestrator test_rpcclient \
         test_attach_detach; do
  nim c --skipParentCfg --hints:off --warnings:off -d:testing -d:ssl \
    -d:testPlainHttp --path:src --path:tests $FLAGS \
    --nimcache:nimcache/pin_t14_$t -o:/tmp/t14_$t tests/core/$t.nim
  /tmp/t14_$t
done
```

Observed: both pinned builds exit 0, zero `/home/carlo/p/3code/src` references
in the build log, `--version` -> `0.10.0-orchestrator-6d742014-unstaged`.

`tests/tty/test_lifecycle.nim` actual passing output (full transcript saved in
`.agents/task14-lifecycle-run.txt`):

```
$ sh tests/tools/test_dispatch.sh files tests/tty/test_lifecycle.nim
PASS: tests/tty/test_lifecycle.nim c (30.35 sec)
Tests passed: 1 / 1
Tests skipped: 0 / 1
tests/tty/test_lifecycle.nim c  reSuccess

$ ./tests/tty/test_lifecycle
[Suite] turn cancellation, queue behaviour, client detachment, termination
  [OK] active streaming cancellation checks incarnation and turn
  [OK] queued input after a cancelled turn runs; stale turn cancel rejected
  [OK] client detach during a turn never kills work; reattach sees it
  [OK] session terminate requires the live incarnation and ends the process
  [OK] interactive session terminate ends the process instead of detaching
  [OK] deliberate stop is not respawned while a crash is auto-resumed
  [OK] running work survives an orchestrator stop and restart
```

Also PASS: `test_input_ack`, `test_command_dispatch`, `test_snapshot`,
`test_semantic_rows`, `test_ask_identity`, `test_interactions`,
`test_orch_attention_feed`; `tests/core` `test_rpc` (4 `[OK]`),
`test_events_cursor` (6), `test_orch_sessions_rows` (2),
`test_orch_events_cursor` (4), `test_orchestrator` (3), `test_rpcclient` (4),
`test_attach_detach` (5). The compiled testament binaries
(`tests/tty/test_lifecycle` and the other tty test names above) were removed by
name after the runs.
## 5. Implementation Learnings

**Decision (task 13).** Brought the goal/cybernetic mode command families,
status reporting and the special interactions to headless parity by reusing the
existing dispatcher and the terminal controller's own kickoff composition
instead of new handlers. Changes: `turns.composeModeKickoff` /
`commitModeKickoffMessage` are now the one kickoff composer (`threecode.nim`'s
`runModeKickoff` and `library.commandStatus` both call them, so cyber's plan
phase drives the same planning/task/updater prompt and snapshots the session,
and goal's kickoff is identical on both hosts); `library.commandStatus` commits
the kickoff item (`⚑`/`◈` item to the transcript, which the turn event sink
maps to a `notice` row), folds the kickoff reply and harness receipts into the
body, runs a bare `:retry`'s queued empty submit
(`fatprompt.takeQueuedEmptySubmit`, drained from the input queue so the turn
loop never sees a stray empty line) and announces an implicit follow prompt
(`:clear <text>`) through `library.implicitPromptHook` so the RPC host
publishes its `user` event/row. `rpc.nim`: `commandTerminalOnly` (the
`$EDITOR` verbs `:sandbox edit`, `:goal edit`, `:cyber edit`, `:cmd N edit` →
`501 not_supported reason=terminal_only`), `commandRunsOnWorker` (goal/cyber
mutating forms, `:clear <text>`, `:btw <question>`, `:summarize`, bare `:retry`,
`:resume <id>), `commandNeedsController` reduced to `:detach`; the task-12
modal worker became `runRpcWorkerCommand` (installs the turn event sink so
kickoff turns stream, handles `:resume`'s session-id change: registry rewrite,
`sessionId`, `bridgeReplaceFirstPrompt`, `bridgeReplayHistoryRows` from
`formatScrollbackTsv`), both hosts' notice mapping now includes the `◈` cyber
marker. `:status` remains a non-command (`400 invalid_input
reason=unknown_command`); status reporting is `:goal`/`:cyber`/`:sandbox show`/
`:tokens`/`:session`/`:version`, all direct and body-identical to the terminal.
Evidence: new `tests/tty/test_mode_commands.nim` (6 `[OK]`); updated
`tests/tty/test_command_dispatch.nim` (terminal_only/controller_required
lists). Explicitly build-gated: `:computer` (`reason=build_gated`). Remaining
unsupported operations are listed in `docs/remote-frontend.md` §19.

**Verification (task 13), re-run and recorded.** Pinned builds and focused
tests actually run in `~/p/3code/dev/orchestrator` (stub binary rebuilt after
the last `src/` edit):

```sh
FLAGS=$(grep -- '--path:' nimble.paths | tr -d '"' | tr '\n' ' ')
nim c --skipParentCfg --hints:off --warnings:off -d:ssl -d:testPlainHttp \
  -d:noNotify --path:src --path:tests $FLAGS \
  --nimcache:nimcache/pin_t13_bin -o:/tmp/3code_t13 src/threecode.nim
nim c --skipParentCfg --hints:off --warnings:off -d:ssl -d:testPlainHttp \
  -d:noNotify -d:providerStub --threads:on --path:src --path:tests $FLAGS \
  --nimcache:build/3code_stub_660b33d9ec263e99.nimcache \
  -o:build/3code_stub_660b33d9ec263e99 src/threecode.nim
sh tests/tools/test_dispatch.sh files tests/tty/test_mode_commands.nim
sh tests/tools/test_dispatch.sh files tests/tty/test_command_dispatch.nim
sh tests/tools/test_dispatch.sh files tests/tty/test_goal_mode_ctrlr.nim
sh tests/tools/test_dispatch.sh files tests/tty/test_cyber_mode_ctrlr.nim
nim c --skipParentCfg --hints:off --warnings:off -d:testing -d:ssl \
  -d:testPlainHttp --path:src --path:tests $FLAGS \
  --nimcache:nimcache/pin_t13_test_goal -o:/tmp/test_goal_t13 \
  tests/core/test_goal.nim   # and tests/core/test_cyber.nim
```

Observed: both pinned builds exit 0, zero `/home/carlo/p/3code/src` references
in the build log, `--version` -> `0.10.0-orchestrator-6d742014-unstaged`,
stub binary newer than `src/`; `tests/tty/test_mode_commands.nim` PASS (6
`[OK]`), `test_command_dispatch.nim` PASS, `test_goal_mode_ctrlr.nim` PASS,
`test_cyber_mode_ctrlr.nim` PASS, `tests/core/test_cyber.nim` 12 `[OK]` / 0
failed, `tests/core/test_goal.nim` 43 `[OK]` / 0 failed when the binary runs
from an empty working directory (`/tmp/emptyrun`). Run from the worktree root,
three `test_goal.nim` checks fail (`the launch rule...`, `refuses to clobber
a live goal without force`, `force replaces the live goal`) because that suite
uses `cwd: "."` and the harness keeps its own armed `.3code/cyber` +
`.3code/cyber-state.json` in the worktree root, so `activeMode(".")` and
`cyberActive(".")` report cybernetic mode armed; `goal.nim`/`cyber.nim` are
untouched by this task and the harness file is not edited.

**Decision (task 11).** Routed headless colon commands through the existing
`ui.handleCommandResult` dispatcher (`library.AgentSession.commandStatus`, a
`CommandStatus{ok, body}` twin of `AgentSession.command`) instead of new mobile
handlers: `rpc.nim` `interpretRemoteInput` accepts recognized non-terminal
commands on headless sessions, `submitRemoteInput` answers the normal
acceptance envelope (`input_accepted` with `kind=command`, dedup recorded),
and `handleHeadless` executes the command synchronously while idle, publishes a
`command_output` row (`publishCommandOutput`, shared cleaning with the
interactive host) and refreshes `/id`/scrollback metadata. `ckModal`/`ckQuit`
(`501 reason=terminal_only`), `:!` (`reason=shell`) and `:computer` without
`-d:computerUse` stay explicit pre-dispatch errors; headless forms needing the
interactive controller (`:goal`/`:cyber` arm writes, `:clear <text>`, `:btw <q>`,
`:summarize`, bare `:retry`, `:resume <id>`, `:detach`, `:cmd ... edit`,
`:sandbox edit`) are
`501 reason=controller_required` until tasks 13/14. Files touched:
`src/threecode/library.nim`, `src/threecode/rpc.nim`,
`tests/tty/test_input_ack.nim`, new `tests/tty/test_command_dispatch.nim`,
`docs/remote-frontend.md`, `docs/capability-matrix.md`. Evidence: pinned builds
of `src/threecode.nim` and the stub (exit 0), `test_dispatch.sh files
tests/tty/test_command_dispatch.nim` PASS (3 `[OK]`: terminal/headless bodies
identical for `:help`, `:tokens`, `:version`, `:model`, `:sandbox` families;
no command in model prompt/transcript; acks/dedup/limitations), plus green
`test_input_ack`, `test_semantic_rows`, `test_interactive_rpc`, `test_snapshot`,
pinned `tests/core/test_rpc.nim` and pinned `tests/api/test_library.nim
-d:providerStub`. `:status` does not exist in this tree; it is rejected as
`unknown_command` and verified in the new test.

**Decision (task 1).** Recorded the verified worktree state, traced all ten
required subsystems to concrete symbols with line numbers, and wrote this matrix
with one row per built-in colon command (`CommandNames` in `sandboxcmd.nim:21`
plus the four dispatchable-but-unlisted spellings) and one row per required
remote operation, each marked direct / interactive / frontend-local /
build-gated / missing.

**Files touched.**

- `docs/capability-matrix.md` (new, this file).
- `nimble.paths` (new, **gitignored** — not part of the repo; see below).

**Reproducible build and test commands.**

```sh
cd ~/p/3code/dev/orchestrator
{ echo '--noNimblePath'; grep -- '--path:' ~/p/3code/nimble.paths | grep -v '/p/3code/src'; } > nimble.paths
sh tests/tools/build_binary.sh 3code src/threecode.nim -d:noNotify
sh tests/tools/test_dispatch.sh files tests/core/test_rpc.nim
```

**Observed results.**

- Branch `orchestrator`, HEAD `6d742014`, `git status --short` clean.
- First build attempt (no `nimble.paths`) failed:
  `src/threecode/util.nim(6, 28) Error: undeclared identifier: 'msysDrivePath'`
  — the `config.nims` fallback adds every `~/.nimble/pkgs2/*`, and resolution
  picked `sandwall-0.6.2-*` (no `msysDrivePath`) instead of `sandwall-0.5.36-*`.
  `nimble setup` fails on this machine
  (`Error: cannot read from file: /home/carlo/.nimble/nimbledata2.json`).
- After writing the gitignored `nimble.paths`: build exit 0, 175 `CC:` lines,
  every diagnostic referencing `~/p/3code/dev/orchestrator/src/...`, zero
  occurrences of `/home/carlo/p/3code/src`, `./3code --version` →
  `0.10.0-orchestrator-6d742014`. Note that with the nimcache output path the
  `CC:` lines are *relative* (`CC: threecode/orchestrator.nim`); the reliable
  worktree check is "no `/home/carlo/p/3code/src` anywhere in the log" plus the
  `proj:` line naming the worktree.
- `sh tests/tools/test_dispatch.sh files tests/core/test_rpc.nim` → exit 0,
  `PASS: tests/core/test_rpc.nim c (36.63 sec)`, `Tests passed: 1 / 1`.

**Unresolved dependencies / blockers for later tasks.**

- Task 3 must add a client credential that is **not** admin: `authOrchestrator`
  (`orchestrator.nim:278`) currently has only {local admin, fleet device}.
- `GET /id`'s field order (item 1 in §4) is already consumed verbatim by
  `rpcclient.nim` (`rpcGetId`) and `attach.nim`; any extended fields must be
  appended and capability-gated.
- Headless sessions cannot ask permissions at all today (§4 item 7), so task 8's
  ask-identity work is only exercisable on an interactive session unless a later
  task changes the gate's availability condition — worth confirming before the
  task-8 test design.
- Unknown colon commands reached the model on the headless path before task 10
  (`promptBodyPtr`, `library.nim:472`); task 10 now rejects them on both hosts
  (`submitRemoteInput` / `interpretRemoteInput` in `rpc.nim`).

### Task 16 (complete): sanitized, reproducible protocol fixtures

- **Files.** `tests/tools/gen_protocol_fixtures.nim` (generator, drives this
  worktree's stub binary against disposable roots), 15 fixtures under
  `tests/testdata/fixtures/protocol/*.txt`, `tests/core/test_protocol_fixtures.nim`
  (contract replay + redaction test), and `docs/remote-frontend.md` §21
  (locations, transcript format, placeholder table, exact generation commands,
  regeneration procedure, notes for the `~/p/3droid` run). No `src/` change.
- **Coverage.** discovery, creation, snapshot (idle/mid-stream/final),
  every semantic event family, tool call/result pairs, reasoning, all three
  command interaction kinds (text/confirm/choice with validation failure,
  retry, default, out-of-range, unknown id, cancellation), successful and
  stale permission answers (`allow`, `allow-dir` widening, stale ask
  rejection), cancellation (busy rejection, stale inc/turn, `end cancelled`),
  gap recovery (`expired_cursor`, cursor ahead, snapshot resync), the error
  catalogue (`401/403/404/400/409/501`, v1 and v2 bodies) and termination
  (`stopped`/`terminated`, `session_removed reason=terminated|gone`).
- **Sanitization.** Every secret, disposable path, pid, session id,
  incarnation, ask id, fleet/machine id and local endpoint is replaced by an
  angle-bracket placeholder; the generator aborts before writing if a
  registered literal, a 16+-char lowercase hex run, `127.0.0.1:<digits>` or a
  `/tmp/`, `/home/`, `/Users/` path survives. Volatile counters/timings
  (`seq`, `watermark`, `gen`, `expires_ms`, `elapsed` → `<ELAPSED>`,
  `last_activity_ts` → `<TS>`, `/health` uptime) are left live and documented.
- **Verification.** Pinned stub + generator builds exit 0; `/tmp/gen_protocol_fixtures`
  regenerates all 15 fixtures in ~19 s; replay test 8/8 `[OK]` both pinned and
  through `sh tests/tools/test_dispatch.sh files tests/core/test_protocol_fixtures.nim`
  (PASS 1/1, 7.6 s). Sensitivity probes: injecting a hex token, a `/home/`
  path, or dropping a snapshot column each fails the test as intended.
- **Test-harness fact worth keeping.** `stub_helpers.mergeChildConf` (used by
  the tty harness whenever dotted env keys are present) *drops* the existing
  `[test]` section and re-adds only its own entries, so `test.stub_responses`,
  `test.stub_sandbox` and `settings.ask_timeout_ms` must travel as dotted env
  keys for tty fixtures, never baked into the config file's `[test]` section.
  `test.stub_sandbox = 1` is what arms the ask gate in this container
  (`threecode.nim:256`); without it a write under an `ask` rule succeeds
  immediately.

### Task 17 (complete): focused acceptance and handoff

**Decision.** Accepted the whole contract with one disposable Nim probe rather
than more per-feature tests: `tests/tty/test_acceptance.nim` (3 tests, ~29 s)
is a remote frontend in miniature — `rpcclient.nim` plus raw HTTP/TSV — driving
headless and interactive sessions, the orchestrator proxy path, `3code attach`
and the wide feed. No source file changed in this task: every assertion matched
the documented behaviour, and the wire stayed byte-identical, so the task-16
fixtures replay (`8 [OK]`) without regeneration.

**What the probe exercises (all green, see docs/remote-frontend.md §22.2).**
Headless through the proxy: both `/capabilities` scopes, `POST /sessions/new`
with no `dir`, v1 vs v2 `/id`, six command families plus five explicit
rejections, model/transcript exclusion, snapshot-vs-event-fold continuation,
op dedup, `409 busy`, exact-incarnation cancellation and stale turn/incarnation
rejection, `409 expired_cursor` **through the session proxy** with
`after=oldest_seq-1` recovery, and `/stop?inc=` plus
`session_removed reason=terminated`. Interactive: queued follow-up
(`queue_pos=1`), duplicate replay, cancel that keeps the queue, dropped long
poll + unregister + snapshot/watermark reattach, `3code attach <prefix>`
banner/scrollback/prompt/`:q`, then a continuation check across the viewer's
turn. Permission race: pending `iid` in `/attention`, in `/sessions?ext=2` cols
15–16 and on the feed while another session is selected; terminal `:a` vs remote
`deny` through the proxy with exactly one final row whose `by` matches its
`answer`, one world change, one resolution; late answers `409 stale_target`
direct and proxied; `/attention` clears and the pending columns return to
empty/`0` with `first_prompt` recorded; `/stop?inc=` and
`/session/terminate?ext=2&inc=` end the two sessions.

**Files touched.** New `tests/tty/test_acceptance.nim`; docs only otherwise —
this matrix (§Verified state, §3 rows 1/6/11/12/13/25/31/33, this section),
`docs/remote-frontend.md` (§9.3 `ok=0` note, new §22 acceptance pass,
limitations, “must not assume”), `docs/orchestrator-design.md` (§2 real `/id`
column order + v2 route surface, §6 observed orchestrator routes, build/start
and verify block). Verbatim run:
`.agents/task17-acceptance-run.txt` (untracked).

**Observed facts worth keeping (all verified this session).**
- Headless commands: `:help`, `:version`, `:tokens`, `:model list`,
  `:sandbox show` produce `command_output` rows with `ok=1`; bare `:goal`
  produces `ok=0` with `no goal active; arm one with :goal <text>` (same body as
  the terminal). A command-only session keeps `turn=0`, an empty `/scrollback`
  and no `user` rows.
- `/cancel?ext=2&inc=&turn=` naming the *current* turn while idle answers
  `200 idle`; naming an older turn answers `409 stale_target reason=turn` with
  the live `turn=`; a wrong `inc` is `409 stale_target reason=incarnation`.
- Headless sessions never arm the ask gate (`ask_remote=0`): a sandbox `ask`
  rule denies immediately (`tool_result ok=0`), leaves `GET /interactions?ext=2`
  empty and the policy file untouched, and `POST /reply` answers
  `404 no_pending_ask` (v1) / `409 stale_target reason=unknown` (v2).
- The sandbox policy is read from the session's **cwd**: a `.sandbox` in another
  directory has no effect and the write succeeds unconfined. Ask fixtures need
  `test.stub_sandbox = 1` in the environment (stub binary).
- `3code attach`'s output is not sync-wrapped, so the tty harness records no
  frames for it (`historyText()` is empty); watch `screenText()` or accumulate
  `cleanRaw(freshRaw())`. Both ptys must be drained in the same loop: leaving a
  busy session's pty undrained blocks it on write and the turn never finishes.
- `stub_helpers.mergeChildConf` rewrites the shared `[xdg]/3code/config`, so two
  stub processes in one fixture need separate `stub_responses` files — writing
  both to `run/stub_responses.json` silently replaces the first session's turn
  script (symptom: a tool call never happens and no ask ever arms).

**Pinned commands used (this worktree).**
```sh
cd ~/p/3code/dev/orchestrator
FLAGS=$(grep -- '--path:' nimble.paths | tr -d '"' | tr '\n' ' ')
# full binary (exit 0; prints 0.10.0-orchestrator-6d742014-unstaged)
nim c --skipParentCfg --hints:off --warnings:off -d:ssl -d:testPlainHttp \
  -d:noNotify --path:src --path:tests $FLAGS \
  --nimcache:nimcache/pin_t17_bin -o:/tmp/3code_t17 src/threecode.nim
# acceptance probe (3 tests, ~29 s)
nim c --skipParentCfg --hints:off --warnings:off -d:testing -d:ssl \
  -d:testPlainHttp --path:src --path:tests $FLAGS \
  --nimcache:nimcache/pin_accept -o:/tmp/test_acceptance \
  tests/tty/test_acceptance.nim && /tmp/test_acceptance
# fixture replay (8 [OK])
nim c --skipParentCfg --hints:off --warnings:off -d:testing -d:ssl \
  -d:testPlainHttp --path:src --path:tests $FLAGS \
  --nimcache:nimcache/pin_protofix -o:/tmp/test_protocol_fixtures \
  tests/core/test_protocol_fixtures.nim && /tmp/test_protocol_fixtures
# harness runs (delete the testament binaries by name afterwards)
sh tests/tools/test_dispatch.sh files tests/tty/test_acceptance.nim    # PASS 1/1 28.5 s
sh tests/tools/test_dispatch.sh files tests/tty/test_lifecycle.nim     # PASS 1/1 32.8 s
```

**Handoff (state the Android run needs).** Revision `6d742014` on branch
`orchestrator`, working tree **not clean** (the run's 11 modified `src`/`docs`
files plus the untracked docs, tests and 15 protocol fixtures — nothing
committed, `CHANGELOG.md` untouched). Fixtures live in
`tests/testdata/fixtures/protocol/` (15 files; docs/remote-frontend.md §21).
Build/start: the pinned `nim c` above, then `3code o start -c <user config>
--bind 127.0.0.1:7337`; endpoint + admin token in
`$XDG_DATA_HOME/3code/orchestrator/local`. Provisioning of the non-admin client
credential stays debug-only (`[orchestrator] client-token` in the host's user
config, transferred over `adb` stdin into app-private storage, mode `0600`).
Verified limitations and “must not assume” list: docs/remote-frontend.md
§22.3/§22.4 — in particular `/attention` is orchestrator-direct (not proxied at
the peer hop), `expired_cursor` is real through the session proxy, one live
3code per directory, headless never arms asks, a restart changes the
incarnation and restarts `seq`/`rN`, and the orchestrator has no `Host` check.

**Unresolved.** None blocking. Two things a later task could still pick up:
`/attention` over the peer hop (a route would have to be added explicitly) and
`tests/tools/tty_times.txt` not listing the run's new tty tests (only affects
shard balance, never a run).
