## Opt-in `3code orchestrator` (`3code o`) daemon and CLI.
##
## Single binary, early-dispatched in `src/threecode.nim` before heavy model
## catalog / prompt / plugin initialization so idle private RSS stays tiny.
##
## Key invariants:
##   - Reconciler, not parent: running `3code` sessions are detached processes
##     tracked by `session_id` (never PID). Stopping, crashing, or upgrading the
##     orchestrator never kills any running agent.
##   - On startup (daemon restart or machine reboot), reconciles `sessions.tsv`:
##     adopts live local RPC sockets and respawns missing `auto_resume=1`
##     sessions as detached `3code --rpc --resume=<sid> --continue`.
##   - Multi-machine auto-introduction: `pair` / `join` / `POST /peers/sync`
##     propagates peer additions and removals on change only, using strictly
##     increasing `rev` numbers for guaranteed loop-free termination.

import std/[asynchttpserver, asyncdispatch, atomics, httpclient, httpcore,
            options, os, strformat, strutils, tables, times, uri]
when defined(posix):
  import std/posix except SocketHandle
import util, types, buildversion, subcmd, rpc, rpcclient, detach, peers,
       orchservice, qr, config

const
  DefaultOrchBind* = "127.0.0.1:7337"
  PairNonceTtlSecs = 120'i64
  RespawnCooldownSecs = 4'i64
  ProxyEventsTimeoutMs = 29000
  ProxyDefaultTimeoutMs = 10000
  OrchEventKeep = 200
  SummaryProbeTimeoutMs = 1500
  SessionProbeTimeoutMs = 1000
  SessionEventsTimeoutMs = 2000
  SessionSnapshotTimeoutMs = 2000
  StoppedSidTtlSecs = 300'i64

type
  DesiredSession* = object
    sessionId*: string
    cwd*: string
    model*: string
    autoResume*: bool
    lastSeen*: int64

  PairNonce = object
    nonce: string
    expiresAt: int64

  AttentionItem = object
    ## One outstanding interaction of a live session, as the session itself
    ## reports it (`attention` feed rows, `GET /attention` records).
    iid: string
    kind: string
    prompt: string
    operation: string
    target: string
    scope: string
    wideOffered: string
    readOnly: string
    expiresMs: string

  FeedTail = object
    ## What the orchestrator knows about one live local session: its event
    ## cursor plus the session's own view (state, turn, outstanding asks), so
    ## the wide feed reports observed session facts, not remembered events.
    baseUrl: string
    token: string
    sid: string
    cursor: int64
    seen: bool
    incarnation: string
    state: string
    mode: string
    turn: int64
    clients: int
    outstanding: seq[AttentionItem]

  OrchStateObj = object
    dataDir: string
    localToken: string
    clientToken: string
    bindAddr: string
    endpoint: string
    incarnation: string
    startedAt: int64
    shutdown: Atomic[bool]
    fleet: FleetConfig
    peers: seq[PeerEntry]
    revoked: seq[RevokedEntry]
    desired: seq[DesiredSession]
    nonces: seq[PairNonce]
    respawnCooldown: Table[string, int64]
    localSessions: seq[LocalSession]
    feedTails: Table[int, FeedTail]
    stoppedSids: Table[string, int64]
    events: seq[string]
    nextEventSeq: int64

  OrchState = ref OrchStateObj

# ---------- Desired sessions persistence ----------

proc formatDesiredTsv*(rows: openArray[DesiredSession]): string =
  for r in rows:
    let ar = if r.autoResume: "1" else: "0"
    result.add &"{escTsv(r.sessionId)}\t{escTsv(r.cwd)}\t{escTsv(r.model)}\t{ar}\t{r.lastSeen}\n"

proc parseDesiredTsv*(body: string): seq[DesiredSession] =
  for line in body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    if c.len < 5: continue
    try:
      result.add DesiredSession(
        sessionId: unescTsv(c[0]),
        cwd: unescTsv(c[1]),
        model: unescTsv(c[2]),
        autoResume: c[3] == "1",
        lastSeen: parseBiggestInt(c[4]),
      )
    except ValueError:
      discard

proc saveDesired(st: OrchState) =
  let path = st.dataDir / "sessions.tsv"
  createDir(st.dataDir)
  chmodOwnerOnlyDir(st.dataDir)
  let tmp = path & ".tmp." & $getCurrentProcessId()
  writeFile(tmp, formatDesiredTsv(st.desired))
  chmodOwnerOnlyFile(tmp)
  moveFile(tmp, path)
  chmodOwnerOnlyFile(path)

proc loadDesired(dir: string): seq[DesiredSession] =
  let path = dir / "sessions.tsv"
  if not fileExists(path): return @[]
  try: parseDesiredTsv(readFile(path))
  except CatchableError: @[]

proc upsertDesired(st: OrchState; sid, cwd, model: string;
                   autoResume: bool) =
  let nowSec = toUnix(getTime())
  for i in 0 ..< st.desired.len:
    if st.desired[i].sessionId == sid:
      if cwd.len > 0: st.desired[i].cwd = cwd
      if model.len > 0: st.desired[i].model = model
      st.desired[i].autoResume = autoResume
      st.desired[i].lastSeen = nowSec
      saveDesired(st)
      return
  st.desired.add DesiredSession(
    sessionId: sid, cwd: cwd, model: model,
    autoResume: autoResume, lastSeen: nowSec,
  )
  saveDesired(st)

proc writeLocalOrchFile(dir, endpoint, token: string) =
  createDir(dir)
  chmodOwnerOnlyDir(dir)
  let dst = dir / "local"
  let tmp = dst & ".tmp." & $getCurrentProcessId()
  writeFile(tmp, &"{escTsv(endpoint)}\t{escTsv(token)}\t{getCurrentProcessId()}\n")
  chmodOwnerOnlyFile(tmp)
  moveFile(tmp, dst)
  chmodOwnerOnlyFile(dst)

proc removeLocalOrchFile(dir: string) =
  let path = dir / "local"
  if fileExists(path):
    try: removeFile(path)
    except OSError: discard

# ---------- Peer helpers & on-change propagation ----------

proc selfDeviceToken(st: OrchState): string =
  deriveDeviceToken(st.fleet.fleetKey, st.fleet.fleetId, st.fleet.machineId)

proc ensureSelfPeerEntry(st: OrchState): seq[PeerEntry] =
  ## Keep our own peer row current (fresh endpoint/name on restart); returns
  ## the changed row so startup can push the endpoint update once to peers.
  for i in 0 ..< st.peers.len:
    if st.peers[i].machineId == st.fleet.machineId:
      if st.peers[i].endpoint != st.fleet.endpoint or
          st.peers[i].name != st.fleet.machineName or
          st.peers[i].status != "active":
        st.peers[i].endpoint = st.fleet.endpoint
        st.peers[i].name = st.fleet.machineName
        st.peers[i].status = "active"
        st.peers[i].rev = maxPeersRev(st.peers) + 1
        savePeers(st.dataDir, st.peers)
        result.add st.peers[i]
      return
  let added = PeerEntry(
    machineId: st.fleet.machineId,
    name: st.fleet.machineName,
    endpoint: st.fleet.endpoint,
    rev: maxPeersRev(st.peers) + 1,
    status: "active",
  )
  st.peers.add added
  savePeers(st.dataDir, st.peers)
  result.add added

proc encodeSyncPayload(peers: openArray[PeerEntry];
                       revoked: openArray[RevokedEntry];
                       fleetId = ""): string =
  result = ""
  if fleetId.len > 0:
    result.add "fleet_id=" & fleetId & "\n"
  result.add formatPeersTsv(peers)
  if revoked.len > 0:
    result.add "---REVOKED---\n"
    result.add formatRevokedTsv(revoked)

proc decodeSyncPayload(body: string):
    tuple[fleetId: string, peers: seq[PeerEntry], revoked: seq[RevokedEntry]] =
  var b = body
  var fleetId = ""
  if b.startsWith("fleet_id="):
    let nl = b.find('\n')
    if nl > 0:
      fleetId = b[9 ..< nl].strip
      b = b[nl + 1 .. ^1]
    else:
      fleetId = b[9 .. ^1].strip
      b = ""
  let sep = "---REVOKED---"
  let idx = b.find(sep)
  if idx < 0:
    return (fleetId, parsePeersTsv(b), @[])
  let pPart = b[0 ..< idx]
  let rPart = b[idx + sep.len .. ^1]
  (fleetId, parsePeersTsv(pPart), parseRevokedTsv(rPart))

proc emitOrchEvent(st: OrchState; kind, text: string) =
  inc st.nextEventSeq
  st.events.add &"{st.nextEventSeq}\t{escTsv(kind)}\t{escTsv(text)}"
  if st.events.len > OrchEventKeep:
    st.events.delete(0)

proc orchEventsAfter(st: OrchState; after: int64): string =
  ## Feed rows with `seq > after`, in ascending order (already wire-escaped
  ## when emitted).
  for row in st.events:
    let tab = row.find('\t')
    if tab <= 0: continue
    let seq = try: parseBiggestInt(row[0 ..< tab])
              except ValueError: 0'i64
    if seq > after:
      result.add row & "\n"

proc orchCursorCheck(st: OrchState; after: int64):
    tuple[ok: bool, code: HttpCode, body: string] =
  ## Cursor rules of docs/remote-frontend.md §5.3 against the orchestrator's
  ## own 200-row feed retention.
  let watermark = st.nextEventSeq
  let count = st.events.len
  let oldest = if count > 0: watermark - count + 1 else: watermark + 1
  if after > watermark:
    return (false, Http409,
      &"error\tstale_target\tmessage=cursor ahead\treason=cursor_ahead\t" &
      &"current_watermark={watermark}\n")
  if after + 1 < oldest and after < watermark:
    return (false, Http409,
      &"error\texpired_cursor\tmessage=cursor expired\t" &
      &"oldest_seq={oldest}\tlatest_seq={watermark}\n")
  (true, Http200, "")

proc postSyncAsync(base, token, payload: string): Future[void] {.async.} =
  let client = newAsyncHttpClient()
  try:
    let url = base.strip(leading = false, trailing = true, {'/'}) & "/peers/sync"
    let f = client.request(url, httpMethod = HttpPost, body = payload,
      headers = newHttpHeaders({"Content-Type": "text/plain; charset=utf-8",
                                "Authorization": "Bearer " & token}))
    if await withTimeout(f, 2500):
      discard await f
  except CatchableError:
    discard
  finally:
    try: client.close()
    except CatchableError: discard

proc pushPeerDelta(st: OrchState; peerDelta: seq[PeerEntry];
                   revDelta: seq[RevokedEntry];
                   skipMachineId = ""): Future[void] {.async, gcsafe.} =
  ## Push ONLY the changed delta once to active peers (loop-free on-change sync).
  ## Async so a peer syncing back into this orchestrator never deadlocks the
  ## single-threaded accept loop.
  if peerDelta.len == 0 and revDelta.len == 0:
    return
  let payload = encodeSyncPayload(peerDelta, revDelta, st.fleet.fleetId)
  let tok = selfDeviceToken(st)
  var futs: seq[Future[void]]
  for p in st.peers:
    if p.status != "active" or p.machineId == st.fleet.machineId or
        (skipMachineId.len > 0 and p.machineId == skipMachineId) or
        p.endpoint.len == 0:
      continue
    futs.add postSyncAsync(p.endpoint, tok, payload)
  if futs.len > 0:
    await all(futs)

proc findActivePeerByName(st: OrchState; nameOrId: string): Option[PeerEntry] =
  for p in st.peers:
    if p.status == "active" and p.machineId != st.fleet.machineId and
        (p.name == nameOrId or p.machineId == nameOrId):
      return some(p)
  none(PeerEntry)

# ---------- Reconciler ----------

proc noteFeedTails(st: OrchState; live: seq[LocalSession])
proc tailSessionFeed(st: OrchState) {.async, gcsafe.}

proc reapSpawnedChildren() =
  ## Reap dead detached sessions this daemon forked. Without this a killed
  ## child stays a zombie, `pidAlive` keeps reporting it and the next
  ## auto-resume cannot take the directory lock ("already open (pid N)").
  when defined(posix):
    var status: cint
    while waitpid(-1, status, WNOHANG) > 0:
      discard

proc reconcileOnce(st: OrchState) =
  reapSpawnedChildren()
  let live = probeLocalSessions(sweepStale = true)
  st.localSessions = live
  noteFeedTails(st, live)
  var liveSids = initTable[string, LocalSession]()
  for s in live:
    if s.id.sessionId.len > 0:
      liveSids[s.id.sessionId] = s
  let nowSec = toUnix(getTime())
  var dirty = false
  for i in 0 ..< st.desired.len:
    let sid = st.desired[i].sessionId
    if sid in liveSids:
      st.desired[i].lastSeen = nowSec
      dirty = true
    elif st.desired[i].autoResume:
      let lastTry = st.respawnCooldown.getOrDefault(sid, 0'i64)
      if nowSec - lastTry >= RespawnCooldownSecs:
        st.respawnCooldown[sid] = nowSec
        let pid = spawnDetachedHeadless(st.desired[i].cwd, sid,
                                        st.desired[i].model, doContinue = true)
        if pid > 0:
          st.desired[i].lastSeen = nowSec
          dirty = true
  if dirty:
    saveDesired(st)

# ---------- Orchestrator-wide event feed (session mirror) ----------

type
  FetchResult = object
    ok: bool
    code: int
    body: string

  SessionSummary = object
    incarnation: string
    state: string
    mode: string
    turn: int64
    lastTurnElapsedMs: int64
    lastActivitySeq: int64
    clients: int
    pendingIid: string
    pendingCount: int

  SnapAttention = object
    watermark: int64
    open: AttentionItem
    outcomes: Table[string, tuple[outcome, by: string]]

proc asyncGet(base, token, path: string; timeoutMs: int):
    Future[FetchResult] {.async, gcsafe.} =
  ## One bounded GET against a local session. Every probe of a session goes
  ## through here: an unreachable upstream fails inside `timeoutMs` and never
  ## holds up another session or another route (the awaits keep this loop free).
  let cleanBase = base.strip(leading = false, trailing = true, {'/'})
  let client = newAsyncHttpClient()
  client.timeout = timeoutMs
  try:
    let f = client.request(cleanBase & path, httpMethod = HttpGet,
      headers = newHttpHeaders({"Authorization": "Bearer " & token}))
    if await withTimeout(f, timeoutMs):
      let resp = await f
      result.ok = true
      result.code = resp.code.int
      let bf = resp.body
      if await withTimeout(bf, timeoutMs):
        result.body = await bf
  except CatchableError:
    discard
  finally:
    try: client.close()
    except CatchableError: discard

proc parseSessionSummary(body: string): SessionSummary =
  for line in body.splitLines():
    let tab = line.find('\t')
    if tab <= 0: continue
    let key = line[0 ..< tab]
    let val = line[tab + 1 .. ^1]
    try:
      case key
      of "incarnation": result.incarnation = unescTsv(val)
      of "state": result.state = unescTsv(val)
      of "mode": result.mode = unescTsv(val)
      of "turn": result.turn = parseBiggestInt(val)
      of "last_turn_elapsed_ms": result.lastTurnElapsedMs = parseBiggestInt(val)
      of "last_activity_seq": result.lastActivitySeq = parseBiggestInt(val)
      of "clients": result.clients = parseInt(val)
      of "pending_count": result.pendingCount = parseInt(val)
      of "pending_interactions":
        if val.startsWith("interaction:"):
          result.pendingIid = val["interaction:".len .. ^1]
      else: discard
    except ValueError:
      discard

proc probeSessionIncarnation(s: LocalSession): string =
  ## The live incarnation of one session, from its own summary (falling back
  ## to `/id?ext=2`). Used to reject a stale deliberate termination before it
  ## can touch a newer process that reused the same session id.
  let r = rpcRequest(s.baseUrl, s.token, "GET", "/session/summary",
                     timeoutMs = SummaryProbeTimeoutMs)
  if r.ok and r.code == 200:
    let sum = parseSessionSummary(r.body)
    if sum.incarnation.len > 0: return sum.incarnation
  let r2 = rpcRequest(s.baseUrl, s.token, "GET", "/id?ext=2",
                      timeoutMs = SummaryProbeTimeoutMs)
  if r2.ok and r2.code == 200:
    let lines = r2.body.splitLines()
    if lines.len > 0:
      let c = lines[0].split('\t')
      if c.len >= 11: return unescTsv(c[10])
  ""

proc parseSnapshotAttention(body: string): SnapAttention =
  ## The session snapshot is the authority for what is outstanding right now:
  ## its `interaction` record is the answerable descriptor and a final
  ## `interaction` row carries the resolution (outcome, answer, by).
  result.outcomes = initTable[string, tuple[outcome, by: string]]()
  for line in body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    if c.len < 2: continue
    case c[0]
    of "watermark":
      try: result.watermark = parseBiggestInt(c[1])
      except ValueError: discard
    of "interaction":
      if c.len >= 15:
        result.open = AttentionItem(
          iid: unescTsv(c[1]), kind: unescTsv(c[2]), prompt: unescTsv(c[3]),
          operation: unescTsv(c[7]), target: unescTsv(c[8]),
          scope: unescTsv(c[9]), wideOffered: unescTsv(c[11]),
          readOnly: unescTsv(c[12]), expiresMs: unescTsv(c[14]))
    of "row":
      if c.len >= 18 and unescTsv(c[2]) == "interaction":
        let iid = unescTsv(c[13])
        let outcome = unescTsv(c[15])
        if iid.len > 0 and outcome.len > 0:
          result.outcomes[iid] = (outcome, unescTsv(c[17]))
    else: discard

proc findAttention(items: seq[AttentionItem]; iid: string): int =
  for i, it in items:
    if it.iid == iid: return i
  -1

proc emitAttention(st: OrchState; tail: FeedTail; item: AttentionItem) =
  emitOrchEvent(st, "attention",
    "sid=" & escTsv(tail.sid) & "\t" &
    "inc=" & escTsv(tail.incarnation) & "\t" &
    "iid=" & escTsv(item.iid) & "\t" &
    "kind=" & escTsv(item.kind) & "\t" &
    "prompt=" & escTsv(item.prompt))

proc emitAttentionResolved(st: OrchState; tail: FeedTail;
                           iid, outcome, by: string) =
  emitOrchEvent(st, "attention_resolved",
    "sid=" & escTsv(tail.sid) & "\t" &
    "inc=" & escTsv(tail.incarnation) & "\t" &
    "iid=" & escTsv(iid) & "\t" &
    "outcome=" & escTsv(outcome) & "\t" &
    "by=" & escTsv(by))

proc emitSessionState(st: OrchState; tail: FeedTail) =
  emitOrchEvent(st, "session_state",
    "sid=" & escTsv(tail.sid) & "\t" &
    "inc=" & escTsv(tail.incarnation) & "\t" &
    "state=" & escTsv(tail.state) & "\t" &
    "turn=" & $tail.turn & "\t" &
    "clients=" & $tail.clients)

proc emitTurnFinished(st: OrchState; tail: FeedTail; turn, elapsedMs: int64;
                      outcome: string) =
  emitOrchEvent(st, "turn_finished",
    "sid=" & escTsv(tail.sid) & "\t" &
    "inc=" & escTsv(tail.incarnation) & "\t" &
    "turn=" & $turn & "\t" &
    "outcome=" & escTsv(outcome) & "\t" &
    "elapsed_ms=" & $elapsedMs)

proc noteFeedTails(st: OrchState; live: seq[LocalSession]) =
  ## Session lifecycle, observed from the sessions the reconciler just
  ## probed: a session the orchestrator has not seen before is announced as
  ## `session_created` with its cursor at the session's current watermark
  ## (history is `/snapshot`'s job); a session that is gone is reported as
  ## `session_removed` together with a resolution for every interaction it
  ## still had outstanding.
  var livePids = initTable[int, bool]()
  var added: seq[LocalSession]
  for s in live:
    livePids[s.entry.pid] = true
    if s.token.len == 0 or s.baseUrl.len == 0: continue
    if st.feedTails.hasKey(s.entry.pid): continue
    added.add s
  # Removals first, so a session replaced by a new process under the same
  # id is never reported as present twice.
  var gone: seq[int]
  for pid in st.feedTails.keys:
    if pid notin livePids: gone.add pid
  for pid in gone:
    var tail = st.feedTails[pid]
    for item in tail.outstanding:
      emitAttentionResolved(st, tail, item.iid, "cancelled", "session")
    let reason =
      if tail.sid.len > 0 and st.stoppedSids.hasKey(tail.sid): "terminated"
      else: "gone"
    if tail.sid.len > 0: st.stoppedSids.del(tail.sid)
    emitOrchEvent(st, "session_removed",
      "sid=" & escTsv(tail.sid) & "\t" &
      "inc=" & escTsv(tail.incarnation) & "\t" &
      "reason=" & escTsv(reason))
    st.feedTails.del(pid)
  for s in added:
    var tail = FeedTail(baseUrl: s.baseUrl, token: s.token,
                        sid: s.id.sessionId, state: s.id.state,
                        mode: s.id.mode, seen: false)
    let w = rpcRequest(s.baseUrl, s.token, $HttpGet, "/session/summary",
                       timeoutMs = SessionProbeTimeoutMs)
    if w.ok and w.code == 200:
      let sum = parseSessionSummary(w.body)
      tail.incarnation = sum.incarnation
      if sum.state.len > 0: tail.state = sum.state
      if sum.mode.len > 0: tail.mode = sum.mode
      tail.turn = sum.turn
      tail.clients = sum.clients
      tail.cursor = sum.lastActivitySeq
      tail.seen = true
    st.feedTails[s.entry.pid] = tail
    emitOrchEvent(st, "session_created",
      "sid=" & escTsv(tail.sid) & "\t" &
      "inc=" & escTsv(tail.incarnation) & "\t" &
      "mode=" & escTsv(tail.mode) & "\t" &
      "cwd=" & escTsv(s.id.cwd) & "\t" &
      "source=local")
  let nowSec = toUnix(getTime())
  var stale: seq[string]
  for sid, ts in st.stoppedSids:
    if nowSec - ts > StoppedSidTtlSecs: stale.add sid
  for sid in stale: st.stoppedSids.del(sid)

proc resyncSessionAttention(st: OrchState; tail: FeedTail):
    Future[tuple[ok: bool, tail: FeedTail]] {.async, gcsafe.} =
  var t = tail
  ## Reconcile outstanding attention with the session's own snapshot, used
  ## whenever the event ring has a gap (expired cursor, new incarnation) or
  ## when the session's summary disagrees with what the feed has seen.
  let r = await asyncGet(t.baseUrl, t.token, "/snapshot",
                         SessionSnapshotTimeoutMs)
  if not r.ok or r.code != 200: return (false, tail)
  let snap = parseSnapshotAttention(r.body)
  if snap.watermark > t.cursor: t.cursor = snap.watermark
  var stillOpen: seq[AttentionItem]
  if snap.open.iid.len > 0:
    stillOpen.add snap.open
    if findAttention(t.outstanding, snap.open.iid) < 0:
      t.outstanding.add snap.open
      emitAttention(st, t, snap.open)
  var keep: seq[AttentionItem]
  for item in t.outstanding:
    let idx = findAttention(stillOpen, item.iid)
    if idx >= 0:
      keep.add stillOpen[idx]
      continue
    var outcome = "expired"
    var by = "unknown"
    if snap.outcomes.hasKey(item.iid):
      let rec = snap.outcomes[item.iid]
      outcome = rec.outcome
      by = rec.by
    emitAttentionResolved(st, t, item.iid, outcome, by)
  t.outstanding = keep
  return (true, t)

proc tailOneSession(st: OrchState; s: LocalSession) {.async, gcsafe.} =
  ## One bounded observation of a live session: its summary is the source of
  ## truth for state, turn and what is pending right now; its own event ring
  ## supplies the narrative (`attention`, `attention_resolved`,
  ## `ask_resolved`, `turn_finished`, `session_activity`). Resolution is
  ## published once, whichever side (terminal or remote client) answered.
  let pid = s.entry.pid
  if not st.feedTails.hasKey(pid): return
  var tail = st.feedTails[pid]
  if tail.baseUrl.len == 0 or tail.token.len == 0: return
  let sr = await asyncGet(tail.baseUrl, tail.token, "/session/summary",
                          SessionProbeTimeoutMs)
  if not sr.ok or sr.code != 200:
    st.feedTails[pid] = tail
    return
  let sum = parseSessionSummary(sr.body)
  if tail.incarnation.len > 0 and sum.incarnation.len > 0 and
      tail.incarnation != sum.incarnation:
    # A restarted session (new incarnation) invalidates every cursor and every
    # interaction the feed still believed outstanding.
    for item in tail.outstanding:
      emitAttentionResolved(st, tail, item.iid, "cancelled", "session")
    tail.outstanding = @[]
    tail.cursor = sum.lastActivitySeq
  if sum.incarnation.len > 0: tail.incarnation = sum.incarnation
  let firstView = not tail.seen
  var stateChanged = false
  if sum.state.len > 0 and tail.state != sum.state:
    tail.state = sum.state
    stateChanged = true
  if sum.mode.len > 0: tail.mode = sum.mode
  if tail.turn != sum.turn:
    tail.turn = sum.turn
    stateChanged = true
  if tail.clients != sum.clients:
    tail.clients = sum.clients
    stateChanged = true
  if stateChanged and not firstView: emitSessionState(st, tail)
  tail.seen = true
  var sawEnd = false
  var endOutcome = ""
  var fetched = 0
  var lastKind = ""
  var gap = false
  if sum.lastActivitySeq > tail.cursor:
    let path = "/events?ext=2&after=" & $tail.cursor & "&inc=" &
      encodeUrl(tail.incarnation, usePlus = false)
    let er = await asyncGet(tail.baseUrl, tail.token, path,
                            SessionEventsTimeoutMs)
    if er.ok and er.code == 200:
      for line in er.body.splitLines():
        if line.len == 0: continue
        let t1 = line.find('\t')
        if t1 <= 0: continue
        let t2 = line.find('\t', t1 + 1)
        if t2 <= t1: continue
        var seqNum = -1'i64
        try: seqNum = parseBiggestInt(line[0 ..< t1])
        except ValueError: continue
        if seqNum > tail.cursor: tail.cursor = seqNum
        inc fetched
        let kind = line[t1 + 1 ..< t2]
        lastKind = kind
        let payload = unescTsv(line[t2 + 1 .. ^1])
        case kind
        of "ask":
          let tab = payload.find('\t')
          let iid = (if tab >= 0: payload[0 ..< tab] else: payload).strip
          let prompt = if tab >= 0: payload[tab + 1 .. ^1].strip else: ""
          if iid.len > 0 and findAttention(tail.outstanding, iid) < 0:
            let item = AttentionItem(iid: iid, kind: "permission",
                                     prompt: prompt)
            tail.outstanding.add item
            emitAttention(st, tail, item)
        of "ask_resolved":
          emitOrchEvent(st, "ask_resolved",
            "session=" & escTsv(tail.sid) & "\t" & payload)
          var iid, outcome, by: string
          outcome = "answered"
          for cell in payload.split('\t'):
            let eq = cell.find('=')
            if eq <= 0: continue
            let key = cell[0 ..< eq]
            let val = unescTsv(cell[eq + 1 .. ^1])
            case key
            of "iid": iid = val
            of "outcome": outcome = val
            of "by": by = val
            else: discard
          if iid.len > 0:
            let idx = findAttention(tail.outstanding, iid)
            if idx >= 0: tail.outstanding.delete(idx)
            emitAttentionResolved(st, tail, iid, outcome,
                                  (if by.len > 0: by else: "unknown"))
        of "end":
          sawEnd = true
          endOutcome = payload.strip
        else: discard
    elif er.ok and er.code == 409:
      gap = true
  if fetched > 0:
    if lastKind.len > 24: lastKind = lastKind[0 ..< 24]
    emitOrchEvent(st, "session_activity",
      "sid=" & escTsv(tail.sid) & "\t" &
      "inc=" & escTsv(tail.incarnation) & "\t" &
      "seq=" & $sum.lastActivitySeq & "\t" &
      "summary=" & escTsv("events=" & $fetched & " last=" & lastKind))
  if gap:
    let gs = await resyncSessionAttention(st, tail)
    tail = gs.tail
  if sawEnd:
    var fresh = sum
    let fr = await asyncGet(tail.baseUrl, tail.token, "/session/summary",
                            SessionProbeTimeoutMs)
    if fr.ok and fr.code == 200: fresh = parseSessionSummary(fr.body)
    emitTurnFinished(st, tail, fresh.turn, fresh.lastTurnElapsedMs,
                     (if endOutcome.len > 0: endOutcome else: "end_turn"))
    var postChanged = false
    if fresh.turn != tail.turn:
      tail.turn = fresh.turn
      postChanged = true
    if fresh.clients != tail.clients:
      tail.clients = fresh.clients
      postChanged = true
    if fresh.state.len > 0 and fresh.state != tail.state:
      tail.state = fresh.state
      postChanged = true
    if postChanged: emitSessionState(st, tail)
  # The session's own pending flag decides what is outstanding now; a
  # mismatch with the feed's view is resolved from the session snapshot.
  var pendingIid = sum.pendingIid
  var pendingCount = sum.pendingCount
  let unknownPending = pendingIid.len > 0 and
                       findAttention(tail.outstanding, pendingIid) < 0
  let clearedPending = pendingCount == 0 and pendingIid.len == 0 and
                       tail.outstanding.len > 0
  if unknownPending or clearedPending:
    let fr = await asyncGet(tail.baseUrl, tail.token, "/session/summary",
                            SessionProbeTimeoutMs)
    if fr.ok and fr.code == 200:
      let fresh = parseSessionSummary(fr.body)
      pendingIid = fresh.pendingIid
      pendingCount = fresh.pendingCount
  let needResync =
    (pendingIid.len > 0 and findAttention(tail.outstanding, pendingIid) < 0) or
    (pendingCount == 0 and pendingIid.len == 0 and tail.outstanding.len > 0)
  if needResync and not gap:
    let ns = await resyncSessionAttention(st, tail)
    tail = ns.tail
  st.feedTails[pid] = tail

proc tailSessionFeed(st: OrchState) {.async, gcsafe.} =
  ## Mirror every live local session into the orchestrator-wide feed. Each
  ## session is probed with bounded, awaited requests, so one unreachable
  ## upstream never stalls another session or this daemon's other routes.
  let live = st.localSessions
  for s in live:
    await tailOneSession(st, s)

proc attentionDoc(st: OrchState): Future[string] {.async, gcsafe.} =
  ## `GET /attention`: the authoritative answer to "what needs an answer right
  ## now", read from each visible live session itself (its summary, and its
  ## snapshot when it reports a pending interaction). Never replayed from feed
  ## history, and one unreachable session never hides another.
  var doc = "attention\t" & $RemoteContractVersion & "\n" &
    "incarnation\t" & escTsv(st.incarnation) & "\n" &
    "watermark\t" & $st.nextEventSeq & "\n"
  var sessionCount = 0
  var attentionCount = 0
  let live = st.localSessions
  for s in live:
    let sid = s.id.sessionId
    if sid.len == 0: continue
    let sr = await asyncGet(s.baseUrl, s.token, "/session/summary",
                            SessionProbeTimeoutMs)
    if not sr.ok or sr.code != 200:
      doc.add "unreachable\t" & escTsv(sid) & "\tprobe_failed\n"
      continue
    let sum = parseSessionSummary(sr.body)
    inc sessionCount
    doc.add "session\t" & escTsv(sid) & "\t" & escTsv(sum.incarnation) &
      "\t" & escTsv(sum.state) & "\t" & escTsv(sum.mode) & "\n"
    if sum.pendingCount <= 0 and sum.pendingIid.len == 0: continue
    let nr = await asyncGet(s.baseUrl, s.token, "/snapshot",
                            SessionSnapshotTimeoutMs)
    if not nr.ok or nr.code != 200:
      doc.add "unreachable\t" & escTsv(sid) & "\tsnapshot_failed\n"
      continue
    let snap = parseSnapshotAttention(nr.body)
    if snap.open.iid.len == 0: continue
    inc attentionCount
    doc.add "interaction\t" & escTsv(sid) & "\t" & escTsv(sum.incarnation) &
      "\t" & escTsv(snap.open.iid) & "\t" & escTsv(snap.open.kind) &
      "\t" & escTsv(snap.open.prompt) & "\t" & escTsv(snap.open.operation) &
      "\t" & escTsv(snap.open.target) & "\t" & escTsv(snap.open.scope) &
      "\t" & escTsv(snap.open.wideOffered) & "\t" &
      escTsv(snap.open.readOnly) & "\t" & escTsv(snap.open.expiresMs) & "\n"
  doc.add "end_attention\t" & $sessionCount & "\t" & $attentionCount & "\n"
  return doc

# ---------- HTTP auth & reverse proxy ----------

proc headerVal(hdrs: HttpHeaders; key: string): tuple[found: bool, val: string] =
  if hdrs == nil: return (false, "")
  if hdrs.hasKey(key): return (true, $hdrs[key])
  let low = key.toLowerAscii
  for k, v in hdrs.pairs:
    if k.toLowerAscii == low: return (true, v)
  (false, "")

func isLoopbackHostHeader(hostVal: string): bool =
  let h = hostVal.strip.toLowerAscii
  if h.len == 0: return true
  if h.startsWith("[::1]"):
    return h == "[::1]" or h.startsWith("[::1]:")
  let colon = h.rfind(':')
  let name = if colon >= 0: h[0 ..< colon] else: h
  name in ["127.0.0.1", "localhost"]

proc authOrchestrator(st: OrchState; req: Request;
                      localOnly = false;
                      clientForbidden = false): tuple[ok: bool, isLocal: bool,
                        scope: string, deviceId: string,
                        code: HttpCode, msg: string] =
  ## Three credential classes, never interchangeable: the generated local
  ## admin token (every route), the configured `[orchestrator] client-token`
  ## (client scope: everything a device token reaches, minus the admin and
  ## inter-orchestrator routes), and a fleet device token (committed on
  ## this machine's fleet key). `scope` and the failure messages never
  ## echo a presented credential.
  if headerVal(req.headers, "origin").found:
    return (false, false, "", "", Http403, "forbidden: origin header\n")
  if localOnly:
    let hostHdr = headerVal(req.headers, "host")
    if hostHdr.found and not isLoopbackHostHeader(hostHdr.val):
      return (false, false, "", "", Http403, "forbidden: non-loopback host\n")
  let auth = headerVal(req.headers, "authorization")
  if not auth.found or not auth.val.strip.startsWith("Bearer "):
    return (false, false, "", "", Http401, "unauthorized\n")
  let tok = auth.val.strip[7 .. ^1].strip
  if constTimeEq(tok, st.localToken):
    return (true, true, "local", "local", Http200, "")
  if localOnly:
    return (false, false, "", "", Http403, "forbidden: local admin token required\n")
  if st.clientToken.len > 0 and constTimeEq(tok, st.clientToken):
    # A client credential is never an inter-orchestrator identity: peer
    # sync and propagation stay on the fleet device token.
    if clientForbidden:
      return (false, false, "", "", Http403,
              "forbidden: not permitted for client scope\n")
    return (true, false, "client", "client", Http200, "")
  let vr = verifyDeviceToken(st.fleet, tok, st.revoked)
  if vr.ok:
    return (true, false, "device", vr.deviceId, Http200, "")
  (false, false, "", "", Http401, "unauthorized\n")

proc textAns(req: Request; code: HttpCode; body: string): Future[void] {.async, gcsafe.} =
  await req.respond(code, body,
    newHttpHeaders({"Content-Type": "text/plain; charset=utf-8"}))

proc parseQuery(rawQuery: string): Table[string, string] =
  result = initTable[string, string]()
  for pair in rawQuery.split('&'):
    if pair.len == 0: continue
    let eq = pair.find('=')
    if eq < 0: result[pair] = ""
    else: result[decodeUrl(pair[0 ..< eq], decodePlus = false)] =
      decodeUrl(pair[eq + 1 .. ^1], decodePlus = false)

proc orchCapabilitiesTsv(st: OrchState): string =
  ## `GET /capabilities` (orchestrator scope): additive contract/caps/limits.
  result = "contract\t" & $RemoteContractVersion & "\n" &
    "min_contract\t1\n" &
    "server\t" & escTsv(buildversion.version()) & "\n" &
    "orch_version\t" & $OrchVersion & "\n" &
    "scope\torchestrator\n" &
    "incarnation\t" & escTsv(st.incarnation) & "\n" &
    "caps\tcapabilities,sessions_ext,cursor_v2,lifecycle_v2,orch_feed\n" &
    &"limits\tevent_keep={EventKeep},poll_budget_ms={PollBudgetMs}," &
      &"prompt_queue_cap={PromptQueueCap},max_clients={MaxClients}," &
      &"client_ttl_s={ClientTtlSecs},proxy_events_timeout_ms={ProxyEventsTimeoutMs}," &
      &"proxy_default_timeout_ms={ProxyDefaultTimeoutMs}," &
      &"orch_event_keep={OrchEventKeep}\n"

proc sessionExtCells(s: LocalSession): string =
  ## Columns 9–17 of `/sessions?ext=2` for one local session, read from the
  ## session's own `GET /session/summary` (cells already escaped once there,
  ## so they are re-emitted verbatim). Older sessions without the route fall
  ## back to empty/zero cells instead of dropping the row. Column 17
  ## `orch_version` is `0` when the session does not report one.
  var incarnation, contract, firstPrompt, truncated, lastSeq, lastTs: string
  var pending, pendingCount, orchVersion: string
  truncated = "0"
  lastSeq = "0"
  lastTs = "0"
  pendingCount = "0"
  orchVersion = "0"
  let r = rpcRequest(s.baseUrl, s.token, "GET", "/session/summary",
                     timeoutMs = SummaryProbeTimeoutMs)
  if r.ok and r.code == 200:
    for line in r.body.splitLines():
      let tab = line.find('\t')
      if tab <= 0: continue
      let key = line[0 ..< tab]
      let val = line[tab + 1 .. ^1]
      case key
      of "incarnation": incarnation = val
      of "contract": contract = val
      of "first_prompt": firstPrompt = val
      of "first_prompt_truncated": truncated = val
      of "last_activity_seq": lastSeq = val
      of "last_activity_ts": lastTs = val
      of "pending_interactions": pending = val
      of "pending_count": pendingCount = val
      of "orch_version":
        if val.len > 0: orchVersion = val
      else: discard
  &"{incarnation}\t{contract}\t{firstPrompt}\t{truncated}\t{lastSeq}\t" &
    &"{lastTs}\t{pending}\t{pendingCount}\t{orchVersion}"

proc formatLocalSessionRows(machinePrefix = ""; ext2 = false): string =
  for s in probeLocalSessions(sweepStale = true):
    let sid = s.id.sessionId
    if sid.len == 0: continue
    let proxyPath = "/sessions/" & encodeUrl(sid, usePlus = false)
    result.add &"{escTsv(machinePrefix)}\t{escTsv(sid)}\t{s.id.pid}\t" &
      &"{escTsv(s.id.cwd)}\t{escTsv(s.id.model)}\t{escTsv(s.id.state)}\t" &
      &"{escTsv(s.id.mode)}\t{s.id.clients}\t{escTsv(proxyPath)}"
    if ext2:
      result.add "\t" & sessionExtCells(s)
    result.add "\n"

proc parseExt(q: Table[string, string]): tuple[ok: bool, ext2: bool] =
  ## `ext=2` opts into v2 additions; absent/`1` stays byte-identical v1;
  ## unparseable values fall back to v1; a larger integer is rejected.
  let raw = q.getOrDefault("ext", "")
  if raw.len == 0: return (true, false)
  try:
    let v = parseInt(raw)
    if v > RemoteContractVersion: return (false, false)
    (true, v == RemoteContractVersion)
  except ValueError:
    (true, false)

proc proxyToTarget(req: Request; targetBase, targetToken, subPath: string): Future[void] {.async, gcsafe.} =
  ## Async upstream proxy: a long-poll `/events` forward must not block this
  ## orchestrator's accept loop (a synchronous client froze every other route
  ## until the poll returned).
  let cleanBase = targetBase.strip(leading = false, trailing = true, {'/'})
  let fullPath =
    if req.url.query.len > 0: subPath & "?" & req.url.query
    else: subPath
  # A session `/events` poll is a long poll wherever it surfaces: `/events`
  # directly on a peer, and `/sessions/<sid>/events` through the peer hop (the
  # inner hop's 25 s poll budget would otherwise be cut off by the 10 s
  # default).
  let subLow = subPath.toLowerAscii
  let isEvents = subLow == "/events" or subLow.endsWith("/events")
  let timeout = if isEvents: ProxyEventsTimeoutMs else: ProxyDefaultTimeoutMs
  # `maxRedirects = 0`: a 3xx from the upstream is forwarded with its own
  # status instead of being followed here.
  let client = newAsyncHttpClient(maxRedirects = 0)
  # Every proxied call is bounded end to end (connect, head and body): a
  # closed or blackholed upstream answers 502 inside the timeout instead of
  # parking this request and its client forever.
  client.timeout = timeout
  try:
    let f = client.request(cleanBase & fullPath, httpMethod = req.reqMethod,
      body = req.body,
      headers = newHttpHeaders({"Content-Type": "text/plain; charset=utf-8",
                                "Authorization": "Bearer " & targetToken}))
    if await withTimeout(f, timeout):
      let resp = await f
      await textAns(req, resp.code, await resp.body)
    else:
      await textAns(req, Http502, "error: upstream timeout\n")
  except CatchableError as e:
    await textAns(req, Http502, "error: upstream unreachable: " & e.msg & "\n")
  finally:
    try: client.close()
    except CatchableError: discard

proc waitForSpawnedSessionAsync(pid: int; timeoutMs = 4000): Future[Option[LocalSession]] {.async, gcsafe.} =
  var waited = 0
  while waited < timeoutMs:
    var found = none(LocalSession)
    {.cast(gcsafe).}:
      for s in probeLocalSessions(sweepStale = false):
        if s.id.pid == pid and s.id.sessionId.len > 0:
          found = some(s)
          break
    if found.isSome:
      return found
    await sleepAsync(60)
    inc waited, 60
  none(LocalSession)

proc fetchPeerSessionsAsync(peerName, endpoint, tok: string;
                             ext2 = false): Future[string] {.async, gcsafe.} =
  let client = newAsyncHttpClient()
  try:
    let peerPath = if ext2: "/sessions?ext=2" else: "/sessions"
    let url = endpoint.strip(leading = false, trailing = true, {'/'}) & peerPath
    let f = client.request(url, httpMethod = HttpGet,
      headers = newHttpHeaders({"Authorization": "Bearer " & tok}))
    if not await withTimeout(f, 2500):
      return ""
    let r = await f
    if r.code != Http200:
      return ""
    let body = await r.body
    var rows = ""
    for line in body.splitLines():
      if line.len == 0: continue
      let c = line.split('\t')
      if c.len < 9: continue
      let sid = unescTsv(c[1])
      let proxyPath = "/peers/" & encodeUrl(peerName, usePlus = false) &
        "/sessions/" & encodeUrl(sid, usePlus = false)
      rows.add &"{escTsv(peerName)}\t{c[1]}\t{c[2]}\t{c[3]}\t{c[4]}\t" &
        &"{c[5]}\t{c[6]}\t{c[7]}\t{escTsv(proxyPath)}"
      if ext2:
        for i in 9 .. 16:
          rows.add "\t" & (if i < c.len: c[i] else: "")
        # Column 17. A peer that predates orch_version omits it: that
        # is version 0, not a dropped row.
        let orchCell = if c.len > 17 and c[17].len > 0: c[17] else: "0"
        rows.add "\t" & orchCell
      rows.add "\n"
    return rows
  except CatchableError:
    return ""
  finally:
    try: client.close()
    except CatchableError: discard

proc handleOrchRequest(st: OrchState; req: Request): Future[void] {.async, gcsafe.} =
  let rawPath = req.url.path
  let path = rawPath.toLowerAscii
  let q = parseQuery(req.url.query)

  # Pairing exchange authenticates via one-time nonce instead of fleet token.
  if req.reqMethod == HttpPost and path == "/pair/exchange":
    if headerVal(req.headers, "origin").found:
      await textAns(req, Http403, "forbidden: origin header\n")
      return
    let lines = req.body.splitLines()
    var nonce, joinMachineId, joinName, joinEndpoint: string
    for l in lines:
      let eq = l.find('=')
      if eq <= 0: continue
      let k = l[0 ..< eq].strip
      let v = l[eq + 1 .. ^1].strip
      case k
      of "nonce": nonce = v
      of "machine_id": joinMachineId = v
      of "name": joinName = v
      of "endpoint": joinEndpoint = v
      else: discard
    let nowSec = toUnix(getTime())
    var kept: seq[PairNonce]
    for n in st.nonces:
      if n.expiresAt >= nowSec:
        kept.add n
    st.nonces = kept
    var matchedIdx = -1
    for i in 0 ..< st.nonces.len:
      if constTimeEq(st.nonces[i].nonce, nonce):
        matchedIdx = i
        break
    if matchedIdx < 0:
      await textAns(req, Http401, "error: invalid or expired pair nonce\n")
      return
    st.nonces.delete(matchedIdx)
    if joinMachineId.len == 0:
      joinMachineId = generateHexToken(8)
    let devTok = deriveDeviceToken(st.fleet.fleetKey, st.fleet.fleetId, joinMachineId)
    # Register joining orchestrator (if it supplied an endpoint) and propagate!
    if joinEndpoint.len > 0:
      let newPeer = PeerEntry(
        machineId: joinMachineId,
        name: if joinName.len > 0: joinName else: joinMachineId,
        endpoint: joinEndpoint,
        rev: maxPeersRev(st.peers) + 1,
        status: "active",
      )
      let delta = mergePeers(st.peers, @[newPeer])
      if delta.len > 0:
        savePeers(st.dataDir, st.peers)
        emitOrchEvent(st, "peers_changed", "added " & newPeer.name)
        {.cast(gcsafe).}:
          await pushPeerDelta(st, delta, @[], skipMachineId = joinMachineId)
    let bundle =
      &"fleet_id={st.fleet.fleetId}\n" &
      &"fleet_key={st.fleet.fleetKey}\n" &
      &"device_id={joinMachineId}\n" &
      &"device_token={devTok}\n" &
      "---PEERS---\n" &
      formatPeersTsv(st.peers) &
      "---REVOKED---\n" &
      formatRevokedTsv(st.revoked)
    await textAns(req, Http200, bundle)
    return

  # Admin-only local routes (`/peers/sync` stays reachable with a fleet
  # device token but never with the client credential).
  let isAdminRoute = path in ["/admin/stop", "/admin/pair", "/admin/reload-fleet",
                              "/peers/remove"]
  let isPeerSync = path == "/peers/sync"
  let auth = authOrchestrator(st, req, localOnly = isAdminRoute,
                              clientForbidden = isPeerSync)
  if not auth.ok:
    await textAns(req, auth.code, auth.msg)
    return

  if req.reqMethod == HttpGet and path == "/health":
    let uptime = toUnix(getTime()) - st.startedAt
    await textAns(req, Http200,
      &"{escTsv(st.fleet.machineId)}\t{escTsv(st.fleet.machineName)}\t" &
      &"{buildversion.version()}\t{uptime}\t{maxPeersRev(st.peers)}\n")
    return

  if req.reqMethod == HttpPost and path == "/admin/stop":
    st.shutdown.store(true, moRelease)
    await textAns(req, Http200, "stopping\n")
    return

  if req.reqMethod == HttpPost and path == "/admin/pair":
    let nowSec = toUnix(getTime())
    var kept: seq[PairNonce]
    for n in st.nonces:
      if n.expiresAt >= nowSec:
        kept.add n
    st.nonces = kept
    let nonce = generateHexToken(16)
    st.nonces.add PairNonce(nonce: nonce, expiresAt: nowSec + PairNonceTtlSecs)
    let uri = encodePairUri(st.endpoint, nonce, st.fleet.machineName)
    await textAns(req, Http200, uri & "\n")
    return

  if req.reqMethod == HttpPost and path == "/admin/reload-fleet":
    let fOpt = loadFleet(st.dataDir)
    if fOpt.isSome:
      st.fleet = fOpt.get
      st.peers = loadPeers(st.dataDir)
      st.revoked = loadRevoked(st.dataDir)
      discard ensureSelfPeerEntry(st)
      emitOrchEvent(st, "peers_changed", "fleet reloaded")
      await textAns(req, Http200, "reloaded\n")
    else:
      await textAns(req, Http404, "error: no fleet config\n")
    return

  if req.reqMethod == HttpGet and path == "/events":
    let ex = parseExt(q)
    if not ex.ok:
      await textAns(req, Http400,
        "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
      return
    if not ex.ext2:
      # v1: non-blocking, a junk `after` silently becomes 0 (today's wire).
      let after = try: parseBiggestInt(q.getOrDefault("after", "0"))
                  except ValueError: 0'i64
      await textAns(req, Http200, orchEventsAfter(st, after))
      return
    # v2 cursor semantics (docs/remote-frontend.md §5.3, §6.4).
    let incParam = q.getOrDefault("inc", "")
    if incParam.len > 0 and incParam != st.incarnation:
      await textAns(req, Http409,
        &"error\tstale_target\tmessage=incarnation mismatch\t" &
        &"current_inc={escTsv(st.incarnation)}\n")
      return
    let rawAfter = q.getOrDefault("after", "")
    var after = 0'i64
    if rawAfter.len == 0:
      after = 0
    elif rawAfter == "now":
      after = st.nextEventSeq
    else:
      try:
        after = parseBiggestInt(rawAfter)
      except ValueError:
        await textAns(req, Http400,
          "error\tinvalid_input\tmessage=invalid cursor\treason=cursor\n")
        return
      if after < 0:
        await textAns(req, Http400,
          "error\tinvalid_input\tmessage=invalid cursor\treason=cursor\n")
        return
    var waitMs = 0
    let rawWait = q.getOrDefault("wait", "")
    if rawWait.len > 0:
      try:
        waitMs = parseInt(rawWait)
      except ValueError:
        await textAns(req, Http400,
          "error\tinvalid_input\tmessage=invalid wait\treason=wait\n")
        return
      if waitMs < 0: waitMs = 0
      if waitMs > PollBudgetMs: waitMs = PollBudgetMs
    let deadline = getTime() + initDuration(milliseconds = waitMs)
    while true:
      let ck = orchCursorCheck(st, after)
      if not ck.ok:
        await textAns(req, ck.code, ck.body)
        return
      let outText = orchEventsAfter(st, after)
      if outText.len > 0 or waitMs <= 0 or getTime() >= deadline or
          st.shutdown.load(moAcquire):
        await textAns(req, Http200, outText)
        return
      await sleepAsync(25)

  if req.reqMethod == HttpGet and path == "/attention":
    # Authoritative outstanding-permission recovery for every visible live
    # session: answered from each session itself, never from feed history.
    let ex = parseExt(q)
    if not ex.ok:
      await textAns(req, Http400,
        "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
      return
    let incParam = q.getOrDefault("inc", "")
    if incParam.len > 0 and incParam != st.incarnation:
      await textAns(req, Http409,
        &"error\tstale_target\tmessage=incarnation mismatch\t" &
        &"current_inc={escTsv(st.incarnation)}\n")
      return
    let doc = await attentionDoc(st)
    await textAns(req, Http200, doc)
    return

  if req.reqMethod == HttpGet and path == "/capabilities":
    await textAns(req, Http200, orchCapabilitiesTsv(st))
    return

  if req.reqMethod == HttpGet and path == "/peers":
    await textAns(req, Http200, formatPeersTsv(st.peers))
    return

  if req.reqMethod == HttpGet and path == "/revoked":
    await textAns(req, Http200, formatRevokedTsv(st.revoked))
    return

  if req.reqMethod == HttpPost and path == "/peers/sync":
    let (syncFleet, incPeers, incRev) = decodeSyncPayload(req.body)
    if syncFleet.len > 0 and syncFleet != st.fleet.fleetId:
      await textAns(req, Http403, "forbidden: fleet mismatch\n")
      return
    let pDelta = mergePeers(st.peers, incPeers)
    let rDelta = mergeRevoked(st.revoked, incRev)
    if pDelta.len > 0: savePeers(st.dataDir, st.peers)
    if rDelta.len > 0: saveRevoked(st.dataDir, st.revoked)
    if pDelta.len > 0 or rDelta.len > 0:
      emitOrchEvent(st, "peers_changed", &"merged {pDelta.len + rDelta.len}")
      {.cast(gcsafe).}:
        asyncCheck pushPeerDelta(st, pDelta, rDelta, skipMachineId = auth.deviceId)
    await textAns(req, Http200, &"merged={pDelta.len + rDelta.len}\n")
    return

  if req.reqMethod == HttpPost and path == "/peers/remove":
    let target = q.getOrDefault("target", "").strip
    var delta: seq[PeerEntry]
    var revInc: seq[RevokedEntry]
    var maxRevRev = 0'i64
    for r in st.revoked:
      if r.rev > maxRevRev: maxRevRev = r.rev
    for i in 0 ..< st.peers.len:
      if (st.peers[i].name == target or st.peers[i].machineId == target) and
          st.peers[i].machineId != st.fleet.machineId:
        st.peers[i].status = "removed"
        st.peers[i].rev = maxPeersRev(st.peers) + 1
        delta.add st.peers[i]
        inc maxRevRev
        revInc.add RevokedEntry(
          deviceId: st.peers[i].machineId,
          rev: maxRevRev,
        )
    if delta.len == 0:
      await textAns(req, Http404, "error: peer not found\n")
      return
    let rDelta = mergeRevoked(st.revoked, revInc)
    savePeers(st.dataDir, st.peers)
    if rDelta.len > 0:
      saveRevoked(st.dataDir, st.revoked)
    emitOrchEvent(st, "peers_changed", "removed " & target)
    {.cast(gcsafe).}:
      asyncCheck pushPeerDelta(st, delta, rDelta)
    await textAns(req, Http200, "removed\n")
    return

  if req.reqMethod == HttpGet and path == "/sessions":
    let ext = parseExt(q)
    if not ext.ok:
      await textAns(req, Http400,
        "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
      return
    var rows: string
    {.cast(gcsafe).}:
      rows = formatLocalSessionRows("", ext2 = ext.ext2)
    if q.getOrDefault("all", "") in ["1", "true"]:
      let tok = selfDeviceToken(st)
      var futs: seq[Future[string]]
      for p in st.peers:
        if p.status != "active" or p.machineId == st.fleet.machineId or
            p.endpoint.len == 0:
          continue
        futs.add fetchPeerSessionsAsync(p.name, p.endpoint, tok, ext2 = ext.ext2)
      if futs.len > 0:
        let results = await all(futs)
        for chunk in results:
          rows.add chunk
    await textAns(req, Http200, rows)
    return

  if req.reqMethod == HttpPost and path == "/sessions/new":
    # No `dir` (or an empty one) means the orchestrator's own default working
    # directory — the same directory its detached children inherit.
    let reqDir = q.getOrDefault("dir", "")
    let dir = if reqDir.len > 0: reqDir else: safeCwd()
    let model = q.getOrDefault("model", "")
    let autoRes = q.getOrDefault("auto_resume", "1") != "0"
    let pid = spawnDetachedHeadless(dir, "", model, doContinue = false)
    if pid <= 0:
      await textAns(req, Http500, "error: failed to spawn session\n")
      return
    let spawned = await waitForSpawnedSessionAsync(pid)
    if spawned.isNone:
      await textAns(req, Http500, "error: spawned session did not register\n")
      return
    let s = spawned.get
    upsertDesired(st, s.id.sessionId, s.id.cwd, s.id.model, autoRes)
    await textAns(req, Http200, s.id.sessionId & "\n")
    return

  # Peer session proxy: /peers/<machine>/sessions/<sid>/<subpath>. Only session
  # routes cross the peer hop: the hop presents this machine's fleet device
  # token, so anything else (`/peers/sync`, `/admin/*`) would let a client-scope
  # caller borrow device authority on the peer.
  if rawPath.startsWith("/peers/"):
    let rest = rawPath[7 .. ^1]
    let slash1 = rest.find('/')
    if slash1 > 0:
      let peerName = decodeUrl(rest[0 ..< slash1], decodePlus = false)
      let afterPeer = rest[slash1 .. ^1]
      if not afterPeer.startsWith("/sessions/"):
        await textAns(req, Http404, "no such endpoint\n")
        return
      let pOpt = findActivePeerByName(st, peerName)
      if pOpt.isNone:
        await textAns(req, Http404, "error: unknown peer: " & peerName & "\n")
        return
      let tok = selfDeviceToken(st)
      await proxyToTarget(req, pOpt.get.endpoint, tok, afterPeer)
      return

  # Local session routes: /sessions/<sid>/<action|subpath>
  if rawPath.startsWith("/sessions/"):
    let rest = rawPath[10 .. ^1]
    let slash = rest.find('/')
    if slash > 0:
      let sid = decodeUrl(rest[0 ..< slash], decodePlus = false)
      let sub = rest[slash .. ^1]
      let subLow = sub.toLowerAscii
      if req.reqMethod == HttpPost and subLow == "/adopt":
        let cwd = q.getOrDefault("cwd", "")
        let model = q.getOrDefault("model", "")
        let cont = q.getOrDefault("continue", "0") in ["1", "true"]
        let wasStopped = st.stoppedSids.hasKey(sid)
        if wasStopped: st.stoppedSids.del(sid)
        let autoRes = q.getOrDefault("auto_resume", "1") != "0" and
          not wasStopped
        upsertDesired(st, sid, cwd, model, autoRes)
        st.respawnCooldown[sid] = toUnix(getTime())
        let pid = spawnDetachedHeadless(cwd, sid, model, doContinue = cont)
        if pid <= 0:
          await textAns(req, Http500, "error: failed to spawn headless session\n")
          return
        await textAns(req, Http200, "adopted\n")
        return
      if req.reqMethod == HttpPost and subLow == "/stop":
        let incParam = q.getOrDefault("inc", "")
        let found = findLocalBySessionId(sid)
        if found.isSome and incParam.len > 0:
          let curInc = probeSessionIncarnation(found.get)
          if incParam != curInc:
            await textAns(req, Http409,
              &"error\tstale_target\tmessage=incarnation mismatch\t" &
              &"reason=incarnation\tcurrent_inc={escTsv(curInc)}\n")
            return
        for i in 0 ..< st.desired.len:
          if st.desired[i].sessionId == sid:
            st.desired[i].autoResume = false
        saveDesired(st)
        st.stoppedSids[sid] = toUnix(getTime())
        if found.isSome:
          var curInc =
            if incParam.len > 0: incParam
            else: probeSessionIncarnation(found.get)
          var terminated = false
          if curInc.len > 0:
            let r = rpcRequest(found.get.baseUrl, found.get.token, "POST",
              "/session/terminate?ext=2&inc=" &
                encodeUrl(curInc, usePlus = false), timeoutMs = 4000)
            terminated = r.ok and r.code == 200
          if not terminated:
            discard rpcPostHandoff(found.get.baseUrl, found.get.token,
                                   force = true)
        await textAns(req, Http200, "stopped\n")
        return
      # Reverse-proxy to the live local session matching `sid`.
      let found = findLocalBySessionId(sid)
      if found.isNone:
        await textAns(req, Http404, "error: session not running: " & sid & "\n")
        return
      await proxyToTarget(req, found.get.baseUrl, found.get.token, sub)
      return

  await textAns(req, Http404, "no such endpoint\n")

# ---------- Subcommand handlers ----------

proc parseHostPort(bindAddr: string): tuple[host: string, port: int] =
  let colon = bindAddr.rfind(':')
  if colon <= 0:
    return (bindAddr, 7337)
  let h = bindAddr[0 ..< colon]
  let p =
    try: parseInt(bindAddr[colon + 1 .. ^1])
    except ValueError: -1
  (h, p)

proc validClientToken(token: string): bool =
  ## Same shape as `[orchestrator] client-token`: 16-512 printable non-space
  ## ASCII. The value is never echoed.
  if token.len < 16 or token.len > 512: return false
  for ch in token:
    if ch <= ' ' or ch > '~': return false
  true

proc runOrchStart(args: seq[string]): int =
  var bindAddr = DefaultOrchBind
  var machineName = ""
  var advertisedEndpoint = ""
  var cliToken = ""
  var i = 0
  while i < args.len:
    case args[i]
    of "--bind", "-b":
      if i + 1 >= args.len:
        stderr.writeLine "3code orchestrator start: --bind requires HOST:PORT"
        return ExitUsage
      bindAddr = args[i + 1]; inc i
    of "--name", "-n":
      if i + 1 >= args.len:
        stderr.writeLine "3code orchestrator start: --name requires VALUE"
        return ExitUsage
      machineName = args[i + 1]; inc i
    of "--endpoint", "-e":
      if i + 1 >= args.len:
        stderr.writeLine "3code orchestrator start: --endpoint requires URL"
        return ExitUsage
      advertisedEndpoint = args[i + 1]; inc i
    of "--token", "--client-token":
      if i + 1 >= args.len:
        stderr.writeLine "3code orchestrator start: --token requires VALUE"
        return ExitUsage
      cliToken = args[i + 1]; inc i
    else:
      if args[i].startsWith("--bind="): bindAddr = args[i][7 .. ^1]
      elif args[i].startsWith("--name="): machineName = args[i][7 .. ^1]
      elif args[i].startsWith("--endpoint="): advertisedEndpoint = args[i][11 .. ^1]
      elif args[i].startsWith("--token="): cliToken = args[i][8 .. ^1]
      elif args[i].startsWith("--client-token="): cliToken = args[i][15 .. ^1]
      else:
        stderr.writeLine "3code orchestrator start: unknown option: " & args[i]
        return ExitUsage
    inc i

  if cliToken.len > 0 and not validClientToken(cliToken):
    stderr.writeLine "3code orchestrator start: --token must be 16-512 printable non-space ASCII characters"
    return ExitUsage

  let (host, reqPort) = parseHostPort(bindAddr)
  if reqPort < 0:
    stderr.writeLine "3code orchestrator start: bad port in " & bindAddr
    return ExitUsage

  let server = newAsyncHttpServer()
  try:
    server.listen(Port(reqPort), host)
  except OSError as e:
    stderr.writeLine &"3code orchestrator: cannot bind {bindAddr}: {e.msg}"
    return 1
  let actualPort = server.getPort().int
  let localUrl = "http://" & (if host in ["0.0.0.0", "::", ""]: "127.0.0.1" else: host) &
                 ":" & $actualPort
  let effEndpoint = if advertisedEndpoint.len > 0: advertisedEndpoint else: localUrl

  # `[orchestrator] client-token` from the normal config layer stack (the
  # `-c`/`-C` flags were applied before this subcommand dispatched), or
  # `--token` on this start. The generated local admin token, the
  # `orchestrator/local` file and the fleet key are untouched: this
  # credential is additive, client-scope only, and written nowhere (a
  # `--token` value stays in memory; it is not copied into config). A
  # malformed config layer is reported (the message already has any
  # credential scrubbed out) and the daemon keeps running with whatever
  # earlier layers supplied, so an unrelated config typo cannot take the
  # fleet down. `--token` wins over the config value.
  let orchCfg = loadOrchestratorSettings()
  for w in orchCfg.warnings:
    stderr.writeLine("3code orchestrator: warning: " & w)
  if orchCfg.err.len > 0:
    stderr.writeLine("3code orchestrator: config: " & orchCfg.err)
  if cliToken.len > 0 and orchCfg.clientToken.len > 0 and
     not constTimeEq(cliToken, orchCfg.clientToken):
    stderr.writeLine("3code orchestrator: --token overrides [orchestrator] client-token")
  let configuredClientToken = if cliToken.len > 0: cliToken else: orchCfg.clientToken

  let dir = orchestratorDataDir()
  createDir(dir)
  chmodOwnerOnlyDir(dir)
  let st = OrchState(
    dataDir: dir,
    localToken: generateHexToken(32),
    bindAddr: &"{host}:{actualPort}",
    endpoint: effEndpoint,
    incarnation: generateHexToken(16),
    startedAt: toUnix(getTime()),
    fleet: loadOrCreateFleet(dir, machineName, effEndpoint),
    peers: loadPeers(dir),
    revoked: loadRevoked(dir),
    desired: loadDesired(dir),
    respawnCooldown: initTable[string, int64](),
    stoppedSids: initTable[string, int64](),
  )
  # The client credential must stay distinct from this machine's admin and
  # fleet credentials: a hand-edited config that collides with either is
  # dropped rather than inheriting a stronger scope.
  if configuredClientToken.len > 0:
    if constTimeEq(configuredClientToken, st.localToken) or
       constTimeEq(configuredClientToken, selfDeviceToken(st)):
      stderr.writeLine("3code orchestrator: client-token " &
        "matches a local orchestrator credential; client scope disabled")
    else:
      st.clientToken = configuredClientToken
  st.shutdown.store(false, moRelease)
  let bootDelta = ensureSelfPeerEntry(st)
  writeLocalOrchFile(dir, localUrl, st.localToken)

  # Reconcile immediately on boot / daemon restart.
  reconcileOnce(st)

  if st.clientToken.len > 0:
    stderr.writeLine("3code orchestrator: client auth enabled (bearer)")
  else:
    stderr.writeLine("3code orchestrator: client auth disabled " &
      "(pass --token or set [orchestrator] client-token)")
  echo &"3code orchestrator listening on {localUrl} " &
       &"machine={st.fleet.machineName} fleet={st.fleet.fleetId}"
  stdout.flushFile()

  proc cb(req: Request) {.async, gcsafe.} = await handleOrchRequest(st, req)
  proc loop() {.async, gcsafe.} =
    if bootDelta.len > 0:
      # One-shot endpoint announcement after a restart (a changed listen
      # port); peers update our row through the normal rev-merge path.
      {.cast(gcsafe).}:
        await pushPeerDelta(st, bootDelta, @[])
    var lastRec = toUnix(getTime())
    var lastTail = 0.0
    template periodicTick() =
      let nowSec = toUnix(getTime())
      if nowSec - lastRec >= 3:
        lastRec = nowSec
        {.cast(gcsafe).}:
          reconcileOnce(st)
      # Mirror session permission resolutions into the wide feed often enough
      # that an alerting client sees one promptly; each probe is bounded and
      # only fetches when the session ring moved, so this never holds a long
      # poll open on this loop.
      if epochTime() - lastTail >= 0.25:
        lastTail = epochTime()
        {.cast(gcsafe).}:
          await tailSessionFeed(st)
    while not st.shutdown.load(moAcquire):
      periodicTick()
      try:
        if server.shouldAcceptRequest():
          # While waiting for the next connection keep the reconciler and feed
          # mirror ticking, and poll shutdown so `/admin/stop` exits promptly
          # even when no further request arrives.
          let f = server.acceptRequest(cb)
          while not f.finished:
            if st.shutdown.load(moAcquire): break
            periodicTick()
            await sleepAsync(25)
          if st.shutdown.load(moAcquire): break
          await f
        else:
          await sleepAsync(25)
      except CatchableError:
        await sleepAsync(25)
    try: server.close()
    except CatchableError: discard

  try:
    waitFor loop()
  finally:
    removeLocalOrchFile(dir)
  0

proc runOrchJoin(args: seq[string]): int =
  if args.len < 1:
    stderr.writeLine "usage: 3code orchestrator join <3code://pair?...>"
    return ExitUsage
  let dec = decodePairUri(args[0])
  if dec.isNone:
    stderr.writeLine "3code orchestrator join: invalid pair URI"
    return ExitUsage
  let (remoteUrl, nonce, _) = dec.get
  let dir = orchestratorDataDir()
  createDir(dir)
  chmodOwnerOnlyDir(dir)

  let localOrch = readLocalOrchestrator()
  let existing = loadFleet(dir)
  let myMachineId = if existing.isSome: existing.get.machineId else: generateHexToken(8)
  let myName = if existing.isSome: existing.get.machineName else: defaultMachineName()
  let myEndpoint =
    if existing.isSome and existing.get.endpoint.len > 0: existing.get.endpoint
    elif localOrch.isSome: localOrch.get.endpoint
    else: ""

  let reqBody =
    &"nonce={nonce}\n" &
    &"machine_id={myMachineId}\n" &
    &"name={myName}\n" &
    &"endpoint={myEndpoint}\n"
  let r = rpcRequest(remoteUrl, "", "POST", "/pair/exchange",
                     body = reqBody, timeoutMs = 5000)
  if not r.ok or r.code != 200:
    stderr.writeLine "3code orchestrator join: failed: " &
      (if r.err.len > 0: r.err else: r.body.strip)
    return 1

  let pSep = "---PEERS---\n"
  let rSep = "---REVOKED---\n"
  let pIdx = r.body.find(pSep)
  let rIdx = r.body.find(rSep)
  let hdrPart = if pIdx >= 0: r.body[0 ..< pIdx] else: r.body
  var fleetId, fleetKey: string
  for line in hdrPart.splitLines():
    let eq = line.find('=')
    if eq <= 0: continue
    case line[0 ..< eq].strip
    of "fleet_id": fleetId = line[eq + 1 .. ^1].strip
    of "fleet_key": fleetKey = line[eq + 1 .. ^1].strip
    else: discard
  if fleetId.len == 0 or fleetKey.len == 0:
    stderr.writeLine "3code orchestrator join: malformed exchange response"
    return 1

  let newFleet = FleetConfig(
    fleetId: fleetId,
    fleetKey: fleetKey,
    machineId: myMachineId,
    machineName: myName,
    endpoint: myEndpoint,
  )
  saveFleet(dir, newFleet)

  let sameFleet = existing.isSome and existing.get.fleetId == fleetId
  var localPeers = if sameFleet: loadPeers(dir) else: @[]
  var localRev = if sameFleet: loadRevoked(dir) else: @[]
  if pIdx >= 0:
    let pEnd = if rIdx > pIdx: rIdx else: r.body.len
    let incPeers = parsePeersTsv(r.body[pIdx + pSep.len ..< pEnd])
    discard mergePeers(localPeers, incPeers)
  if rIdx >= 0:
    let incRev = parseRevokedTsv(r.body[rIdx + rSep.len .. ^1])
    discard mergeRevoked(localRev, incRev)
  savePeers(dir, localPeers)
  saveRevoked(dir, localRev)

  # If our local orchestrator is already running, hot-reload the new fleet
  # key + peers into it so joining needs no restart.
  if localOrch.isSome:
    discard rpcRequest(localOrch.get.endpoint, localOrch.get.token, "POST",
                       "/admin/reload-fleet", timeoutMs = 3000)

  echo &"joined fleet {fleetId} ({localPeers.len} peer(s) known)"
  0

proc orchestratorUsage(): string =
  """usage: 3code orchestrator <subcommand> [options]
  start [--bind HOST:PORT] [--name NAME] [--endpoint URL] [--token TOKEN]
  stop
  status
  sessions | ls
  new [dir] [--model M] [--no-auto-resume]
  install [--bind HOST:PORT]
  uninstall
  pair [--no-qr | --qr]
  join <3code://pair?...>
  peers [ls | rm <name|id>]
Short form: `3code o <subcommand>` (unambiguous prefixes supported)."""

proc orchestratorMain*(args: seq[string]): int =
  if args.len == 0 or args[0] in ["-h", "--help"]:
    echo orchestratorUsage()
    return 0
  const OrchSubcmds = [
    "install", "join", "new", "pair", "peers",
    "sessions", "start", "status", "stop", "uninstall",
  ]
  const OrchAliases = [("ls", "sessions")]
  let m = resolveSubcommand(args[0], OrchSubcmds, OrchAliases)
  if m.kind == smAmbiguous:
    stderr.writeLine formatAmbiguous("3code orchestrator", args[0], m.candidates)
    return ExitUsage
  if m.kind == smNone:
    stderr.writeLine "3code orchestrator: unknown subcommand: " & args[0]
    stderr.writeLine orchestratorUsage()
    return ExitUsage
  let rest = if args.len > 1: args[1 .. ^1] else: @[]

  case m.canonical
  of "start":
    return runOrchStart(rest)
  of "stop":
    let orchOpt = readLocalOrchestrator()
    if orchOpt.isNone:
      echo "orchestrator not running"
      return 0
    let r = rpcRequest(orchOpt.get.endpoint, orchOpt.get.token, "POST", "/admin/stop")
    if r.ok and r.code == 200:
      echo "orchestrator stopped (running sessions untouched)"
      return 0
    stderr.writeLine "3code orchestrator stop: failed"
    return 1
  of "status":
    let orchOpt = readLocalOrchestrator()
    if orchOpt.isNone:
      echo "orchestrator: stopped"
      return 1
    let r = rpcRequest(orchOpt.get.endpoint, orchOpt.get.token, "GET", "/health")
    if not r.ok or r.code != 200:
      echo "orchestrator: unreachable"
      return 1
    let c = r.body.strip.split('\t')
    if c.len >= 5:
      echo &"orchestrator: running  machine={unescTsv(c[1])}  endpoint={orchOpt.get.endpoint}  uptime={c[3]}s  peers_rev={c[4]}"
    else:
      echo &"orchestrator: running  endpoint={orchOpt.get.endpoint}"
    return 0
  of "sessions":
    let orchOpt = readLocalOrchestrator()
    if orchOpt.isNone:
      let local = probeLocalSessions(sweepStale = true)
      if local.len == 0: echo "no running sessions"
      for s in local:
        echo &"{s.id.sessionId}\t{s.id.mode}\t{s.id.state}\t{s.id.cwd}"
      return 0
    let r = rpcRequest(orchOpt.get.endpoint, orchOpt.get.token, "GET", "/sessions?all=1")
    if not r.ok or r.code != 200:
      stderr.writeLine "3code orchestrator sessions: failed"
      return 1
    if r.body.strip.len == 0:
      echo "no running sessions"
    else:
      for line in r.body.splitLines():
        if line.len == 0: continue
        let c = line.split('\t')
        if c.len < 9: continue
        let mach = unescTsv(c[0])
        let prefix = if mach.len > 0: mach & ":" else: ""
        echo &"{prefix}{unescTsv(c[1])}  {unescTsv(c[6])}  {unescTsv(c[5])}  {unescTsv(c[3])}"
    return 0
  of "new":
    let orchOpt = readLocalOrchestrator()
    if orchOpt.isNone:
      stderr.writeLine "3code orchestrator new: orchestrator is not running (run `3code o start`)"
      return 1
    var dir = safeCwd()
    var model = ""
    var autoRes = true
    var i = 0
    while i < rest.len:
      case rest[i]
      of "--model", "-m":
        if i + 1 < rest.len: model = rest[i + 1]; inc i
      of "--no-auto-resume":
        autoRes = false
      else:
        if not rest[i].startsWith("-"):
          dir = expandFilename(rest[i])
      inc i
    var path = "/sessions/new?dir=" & encodeUrl(dir, usePlus = false) &
      "&auto_resume=" & (if autoRes: "1" else: "0")
    if model.len > 0:
      path.add "&model=" & encodeUrl(model, usePlus = false)
    let r = rpcRequest(orchOpt.get.endpoint, orchOpt.get.token, "POST", path,
                       timeoutMs = 10000)
    if not r.ok or r.code != 200:
      stderr.writeLine "3code orchestrator new: " &
        (if r.err.len > 0: r.err else: r.body.strip)
      return 1
    echo r.body.strip
    return 0
  of "install":
    var bindAddr = DefaultOrchBind
    var i = 0
    while i < rest.len:
      if rest[i] in ["--bind", "-b"] and i + 1 < rest.len:
        bindAddr = rest[i + 1]; inc i
      elif rest[i].startsWith("--bind="):
        bindAddr = rest[i][7 .. ^1]
      inc i
    let (ok, msg) = installService(getAppFilename(), bindAddr)
    echo msg
    return if ok: 0 else: 1
  of "uninstall":
    let (ok, msg) = uninstallService()
    echo msg
    return if ok: 0 else: 1
  of "pair":
    var qrMode = 0  # 0 = auto (tty), 1 = force, -1 = off
    for a in rest:
      case a
      of "--no-qr": qrMode = -1
      of "--qr": qrMode = 1
      else:
        stderr.writeLine "3code orchestrator pair: unknown option: " & a
        return ExitUsage
    let orchOpt = readLocalOrchestrator()
    if orchOpt.isNone:
      stderr.writeLine "3code orchestrator pair: orchestrator is not running"
      return 1
    let r = rpcRequest(orchOpt.get.endpoint, orchOpt.get.token, "POST", "/admin/pair")
    if not r.ok or r.code != 200:
      stderr.writeLine "3code orchestrator pair: failed"
      return 1
    let uri = r.body.strip
    echo uri
    let isTty =
      when defined(posix): isatty(1.cint) != 0
      else: false
    let showQr = case qrMode
      of 1: true
      of -1: false
      else: isTty
    if showQr:
      let art = qrAscii(uri)
      if art.len > 0:
        stdout.write art
    return 0
  of "join":
    return runOrchJoin(rest)
  of "peers":
    let sub = if rest.len == 0: "ls" else: rest[0]
    if sub in ["ls", "list"]:
      let orchOpt = readLocalOrchestrator()
      let rows =
        if orchOpt.isSome:
          let r = rpcRequest(orchOpt.get.endpoint, orchOpt.get.token, "GET", "/peers")
          if r.ok and r.code == 200: parsePeersTsv(r.body) else: loadPeers(orchestratorDataDir())
        else:
          loadPeers(orchestratorDataDir())
      if rows.len == 0:
        echo "no peers configured"
      for p in rows:
        if p.status == "active":
          echo &"{p.name}  {p.endpoint}  id={p.machineId}  rev={p.rev}"
      return 0
    elif sub in ["rm", "remove"]:
      if rest.len < 2:
        stderr.writeLine "usage: 3code orchestrator peers rm <name|id>"
        return ExitUsage
      let orchOpt = readLocalOrchestrator()
      if orchOpt.isNone:
        stderr.writeLine "3code orchestrator peers rm: orchestrator is not running"
        return 1
      let r = rpcRequest(orchOpt.get.endpoint, orchOpt.get.token, "POST",
                         "/peers/remove?target=" & encodeUrl(rest[1], usePlus = false))
      if r.ok and r.code == 200:
        echo "removed " & rest[1]
        return 0
      stderr.writeLine "3code orchestrator peers rm: " &
        (if r.body.strip.len > 0: r.body.strip else: r.err)
      return 1
    else:
      stderr.writeLine "usage: 3code orchestrator peers [ls | rm <name|id>]"
      return ExitUsage
  else:
    return ExitUsage
