## Local RPC discovery and authenticated HTTP/TSV client helpers.
##
## Shared by `3code attach`, `3code detach`, and `3code orchestrator`.
## Speaks the plain-text/TSV wire protocol from `rpc.nim` against both
## direct local `127.0.0.1:<port>` endpoints and remote orchestrator
## session proxy URLs (`http://<host>:<port>/sessions/<sid>`).

import std/[httpclient, httpcore, options, os, strutils, uri]
import util

type
  RpcEntry* = object
    port*: int
    pid*: int
    cwd*: string
    epoch*: int64
    sessionId*: string
    mode*: string
    token*: string
    registryPath*: string

  RpcIdentity* = object
    pid*: int
    cwd*: string
    model*: string
    busy*: bool
    version*: string
    sessionId*: string
    error*: string
    state*: string
    mode*: string
    clients*: int

  LocalSession* = object
    entry*: RpcEntry
    id*: RpcIdentity
    baseUrl*: string
    token*: string
    machine*: string   ## "" for local direct sessions; peer name for remote

  RpcEvent* = object
    seqNum*: int64
    kind*: string
    text*: string

  RpcScrollRow* = object
    role*: string
    text*: string

  RpcResponse* = object
    ok*: bool
    code*: int
    body*: string
    err*: string

  SessionMatchKind* = enum
    smkNone
    smkOne
    smkMultiple

  SessionMatch* = object
    kind*: SessionMatchKind
    session*: LocalSession
    matches*: seq[LocalSession]

func escTsv*(s: string): string =
  ## Escape backslash, tab, CR, LF for one-line TSV cells.
  s.multiReplace(("\\", "\\\\"), ("\t", "\\t"), ("\r", "\\r"), ("\n", "\\n"))

func unescTsv*(s: string): string =
  ## Mirror-image decoder for `rpc.esc` / `escTsv`.
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len:
      case s[i + 1]
      of '\\': result.add '\\'
      of 't': result.add '\t'
      of 'r': result.add '\r'
      of 'n': result.add '\n'
      else:
        result.add '\\'
        result.add s[i + 1]
      inc i, 2
    else:
      result.add s[i]
      inc i

proc rpcRegistryDir*(): string =
  userDataRoot() / "rpc"

proc parseRegistryLine*(line: string; path = ""): Option[RpcEntry] =
  ## Parse one registry line:
  ## `port \t pid \t cwd \t epoch [\t session_id \t mode \t token]`
  let trimmed = line.strip(chars = {'\r', '\n'})
  if trimmed.len == 0: return none(RpcEntry)
  let cells = trimmed.split('\t')
  if cells.len < 4: return none(RpcEntry)
  try:
    var e = RpcEntry(
      port: parseInt(cells[0]),
      pid: parseInt(cells[1]),
      cwd: unescTsv(cells[2]),
      epoch: parseBiggestInt(cells[3]),
      registryPath: path,
    )
    if cells.len >= 5: e.sessionId = unescTsv(cells[4])
    if cells.len >= 6: e.mode = unescTsv(cells[5])
    if cells.len >= 7: e.token = unescTsv(cells[6])
    if e.port > 0 and e.pid > 0:
      return some(e)
  except ValueError:
    discard
  none(RpcEntry)

proc discoverLocalRpc*(sweepStale = true): seq[RpcEntry] =
  ## List live local `3code` RPC entries from `~/.local/share/3code/rpc/`.
  let dir = rpcRegistryDir()
  if not dirExists(dir): return @[]
  for f in walkFiles(dir / "*"):
    let name = f.splitFile.name
    if name.len == 0 or not name.allCharsInSet(Digits):
      continue
    let pid =
      try: parseInt(name)
      except ValueError: -1
    if pid <= 0:
      continue
    if not pidAlive(pid):
      if sweepStale:
        try: removeFile(f)
        except OSError: discard
      continue
    try:
      let parsed = parseRegistryLine(readFile(f), f)
      if parsed.isSome:
        result.add parsed.get
    except CatchableError:
      discard

proc parseIdRow*(body: string): Option[RpcIdentity] =
  ## Parse `GET /id` TSV row:
  ## `pid cwd model busy version sessionid error [state mode clients]`
  let lines = body.splitLines()
  if lines.len == 0 or lines[0].len == 0:
    return none(RpcIdentity)
  let cells = lines[0].split('\t')
  if cells.len < 7:
    return none(RpcIdentity)
  try:
    var id = RpcIdentity(
      pid: parseInt(cells[0]),
      cwd: unescTsv(cells[1]),
      model: unescTsv(cells[2]),
      busy: cells[3] == "1",
      version: unescTsv(cells[4]),
      sessionId: unescTsv(cells[5]),
      error: unescTsv(cells[6]),
    )
    if cells.len >= 8 and cells[7].len > 0:
      id.state = unescTsv(cells[7])
    else:
      id.state = if id.error.len > 0: "error"
                 elif id.busy: "running"
                 else: "idle"
    if cells.len >= 9 and cells[8].len > 0:
      id.mode = unescTsv(cells[8])
    else:
      id.mode = "headless"
    if cells.len >= 10 and cells[9].len > 0:
      try: id.clients = parseInt(cells[9])
      except ValueError: discard
    return some(id)
  except ValueError:
    none(RpcIdentity)

proc rpcRequest*(baseUrl, token, meth, path: string;
                 body = ""; timeoutMs = 5000): RpcResponse =
  ## Execute one authenticated HTTP/TSV call against `baseUrl & path`.
  let httpMeth =
    case meth.toUpperAscii
    of "GET": HttpGet
    of "POST": HttpPost
    of "DELETE": HttpDelete
    of "PUT": HttpPut
    of "HEAD": HttpHead
    of "PATCH": HttpPatch
    else: HttpGet
  let client = newHttpClient(timeout = timeoutMs)
  try:
    var hdrs = newHttpHeaders({"Content-Type": "text/plain; charset=utf-8"})
    if token.len > 0:
      hdrs["Authorization"] = "Bearer " & token
    let cleanBase = baseUrl.strip(leading = false, trailing = true, {'/'})
    let fullUrl = cleanBase & path
    let r = client.request(fullUrl, httpMethod = httpMeth, body = body, headers = hdrs)
    result = RpcResponse(ok: true, code: r.code.int, body: r.body)
  except CatchableError as e:
    result = RpcResponse(ok: false, code: 0, err: e.msg)
  finally:
    client.close()

proc rpcGetId*(baseUrl, token: string; timeoutMs = 2000): Option[RpcIdentity] =
  let r = rpcRequest(baseUrl, token, $HttpGet, "/id", timeoutMs = timeoutMs)
  if not r.ok or r.code != 200:
    return none(RpcIdentity)
  parseIdRow(r.body)

proc rpcGetScrollback*(baseUrl, token: string;
                       timeoutMs = 5000): tuple[ok: bool, code: int, rows: seq[RpcScrollRow]] =
  let r = rpcRequest(baseUrl, token, $HttpGet, "/scrollback", timeoutMs = timeoutMs)
  if not r.ok or r.code != 200:
    return (false, r.code, @[])
  var rows: seq[RpcScrollRow]
  for line in r.body.splitLines():
    if line.len == 0: continue
    let tab = line.find('\t')
    if tab <= 0: continue
    rows.add RpcScrollRow(
      role: line[0 ..< tab],
      text: unescTsv(line[tab + 1 .. ^1]),
    )
  (true, r.code, rows)

proc rpcPollEvents*(baseUrl, token: string; after: int64;
                    clientId = ""; timeoutMs = 30000): tuple[ok: bool, code: int, events: seq[RpcEvent]] =
  var path = "/events?after=" & $after
  if clientId.len > 0:
    path.add "&cid=" & encodeUrl(clientId, usePlus = false)
  let r = rpcRequest(baseUrl, token, $HttpGet, path, timeoutMs = timeoutMs)
  if not r.ok or r.code != 200:
    return (false, r.code, @[])
  var evs: seq[RpcEvent]
  for line in r.body.splitLines():
    if line.len == 0: continue
    let t1 = line.find('\t')
    if t1 <= 0: continue
    let t2 = line.find('\t', t1 + 1)
    if t2 <= t1: continue
    try:
      evs.add RpcEvent(
        seqNum: parseBiggestInt(line[0 ..< t1]),
        kind: line[t1 + 1 ..< t2],
        text: unescTsv(line[t2 + 1 .. ^1]),
      )
    except ValueError:
      discard
  (true, r.code, evs)

proc rpcPostPrompt*(baseUrl, token, text: string; timeoutMs = 5000): RpcResponse =
  rpcRequest(baseUrl, token, $HttpPost, "/prompt", body = text, timeoutMs = timeoutMs)

proc rpcPostCancel*(baseUrl, token: string; timeoutMs = 5000): RpcResponse =
  rpcRequest(baseUrl, token, $HttpPost, "/cancel", timeoutMs = timeoutMs)

proc rpcPostReply*(baseUrl, token, askId, answer: string; timeoutMs = 5000): RpcResponse =
  rpcRequest(baseUrl, token, $HttpPost, "/reply",
             body = escTsv(askId) & "\t" & escTsv(answer), timeoutMs = timeoutMs)

proc rpcRegisterClient*(baseUrl, token, kind: string; timeoutMs = 5000): string =
  let r = rpcRequest(baseUrl, token, $HttpPost, "/clients/register",
                     body = kind, timeoutMs = timeoutMs)
  if r.ok and r.code == 200: r.body.strip else: ""

proc rpcUnregisterClient*(baseUrl, token, clientId: string; timeoutMs = 2000) =
  if clientId.len == 0: return
  discard rpcRequest(baseUrl, token, $HttpDelete,
                     "/clients/" & encodeUrl(clientId, usePlus = false),
                     timeoutMs = timeoutMs)

proc rpcPostHandoff*(baseUrl, token: string; force = false;
                     mode = ""; timeoutMs = 5000): RpcResponse =
  var path = "/handoff"
  var params: seq[string]
  if force: params.add "force=1"
  if mode.len > 0: params.add "mode=" & encodeUrl(mode, usePlus = false)
  if params.len > 0:
    path.add "?" & params.join("&")
  rpcRequest(baseUrl, token, $HttpPost, path, timeoutMs = timeoutMs)

proc probeLocalSessions*(sweepStale = true; excludePid = 0): seq[LocalSession] =
  ## Discover live local `3code` sessions by scanning the registry and probing `/id`.
  for e in discoverLocalRpc(sweepStale = sweepStale):
    if excludePid > 0 and e.pid == excludePid:
      continue
    let baseUrl = "http://127.0.0.1:" & $e.port
    let idOpt = rpcGetId(baseUrl, e.token, timeoutMs = 1500)
    if idOpt.isSome:
      result.add LocalSession(
        entry: e,
        id: idOpt.get,
        baseUrl: baseUrl,
        token: e.token,
        machine: "",
      )

proc findLocalBySessionId*(sessionId: string; excludePid = 0): Option[LocalSession] =
  if sessionId.len == 0: return none(LocalSession)
  for s in probeLocalSessions(sweepStale = false, excludePid = excludePid):
    if s.id.sessionId == sessionId:
      return some(s)
  none(LocalSession)

proc matchSession*(sessions: openArray[LocalSession];
                   query, cwd: string): SessionMatch =
  ## Resolve a session target from `sessions`.
  ## - Empty `query`: unique session wins; else unique session in `cwd` wins;
  ##   else `smkMultiple`.
  ## - `machine:subquery`: filters to `machine` first.
  ## - Matches by exact `sessionId`, `sessionId` prefix, exact PID, or
  ##   exact/case-insensitive directory basename.
  if sessions.len == 0:
    return SessionMatch(kind: smkNone)
  if query.len == 0:
    if sessions.len == 1:
      return SessionMatch(kind: smkOne, session: sessions[0])
    var cwdHits: seq[LocalSession]
    let normCwd = normalizedPath(cwd)
    for s in sessions:
      if s.machine.len == 0 and normalizedPath(s.id.cwd) == normCwd:
        cwdHits.add s
    if cwdHits.len == 1:
      return SessionMatch(kind: smkOne, session: cwdHits[0])
    return SessionMatch(kind: smkMultiple, matches: @sessions)

  var machineFilter = ""
  var q = query
  let colon = query.find(':')
  if colon > 0:
    machineFilter = query[0 ..< colon]
    q = query[colon + 1 .. ^1]

  var pool: seq[LocalSession]
  for s in sessions:
    if machineFilter.len == 0 or s.machine == machineFilter:
      pool.add s
  if pool.len == 0:
    return SessionMatch(kind: smkNone)
  if q.len == 0:
    if pool.len == 1:
      return SessionMatch(kind: smkOne, session: pool[0])
    return SessionMatch(kind: smkMultiple, matches: pool)

  # 1. Exact sessionId or PID
  var exactHits: seq[LocalSession]
  for s in pool:
    if s.id.sessionId == q or $s.id.pid == q:
      exactHits.add s
  if exactHits.len == 1:
    return SessionMatch(kind: smkOne, session: exactHits[0])
  if exactHits.len > 1:
    return SessionMatch(kind: smkMultiple, matches: exactHits)
  # 2. SessionId prefix
  var prefixHits: seq[LocalSession]
  for s in pool:
    if s.id.sessionId.startsWith(q):
      prefixHits.add s
  if prefixHits.len == 1:
    return SessionMatch(kind: smkOne, session: prefixHits[0])
  if prefixHits.len > 1:
    return SessionMatch(kind: smkMultiple, matches: prefixHits)
  # 3. Directory basename match (exact, then case-insensitive)
  var dirHits: seq[LocalSession]
  for s in pool:
    let base = lastPathPart(s.id.cwd.strip(leading = false, trailing = true, {'/', '\\'}))
    if base == q:
      dirHits.add s
  if dirHits.len == 1:
    return SessionMatch(kind: smkOne, session: dirHits[0])
  if dirHits.len > 1:
    return SessionMatch(kind: smkMultiple, matches: dirHits)
  let qLow = q.toLowerAscii
  for s in pool:
    let base = lastPathPart(s.id.cwd.strip(leading = false, trailing = true, {'/', '\\'})).toLowerAscii
    if base == qLow or qLow in base:
      dirHits.add s
  if dirHits.len == 1:
    return SessionMatch(kind: smkOne, session: dirHits[0])
  if dirHits.len > 1:
    return SessionMatch(kind: smkMultiple, matches: dirHits)
  SessionMatch(kind: smkNone)
