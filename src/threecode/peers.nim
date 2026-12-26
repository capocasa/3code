## Fleet identity, HMAC-SHA256 device auth, pairing URIs, and on-change
## peer auto-introduction.
##
## Trust model:
##   - One 256-bit `fleetKey` + `fleetId` per personal fleet (`fleet.key`, 0600).
##   - Each machine or mobile client receives a `deviceId` and a bearer token
##     `<fleetId>:<deviceId>:<hmac_sha256(fleetKey, fleetId & ":" & deviceId)>`.
##   - Any orchestrator in the same fleet verifies the token locally with zero
##     N*N key exchange; revoking a lost device adds a tombstone in `revoked.tsv`.
##
## On-change auto-introduction:
##   - `peers.tsv` holds `(machine_id, name, endpoint, rev, active|removed)`.
##   - Merging applies strictly-higher `rev` rows and returns ONLY the changed
##     delta so forwarding `POST /peers/sync` terminates cleanly without loops.
##   - Fleet boundary guard: `verifyDeviceToken` rejects tokens from any other
##     `fleetId`, so foreign orchestrators never auto-merge peers.

import std/[options, os, strformat, strutils, uri]
when defined(posix):
  import std/posix
import libsha/sha256
import rpc, rpcclient

type
  FleetConfig* = object
    fleetId*: string
    fleetKey*: string
    machineId*: string
    machineName*: string
    endpoint*: string

  PeerEntry* = object
    machineId*: string
    name*: string
    endpoint*: string
    rev*: int64
    status*: string   ## "active" | "removed"

  RevokedEntry* = object
    deviceId*: string
    rev*: int64

# ---------- SHA-256 & HMAC-SHA256 (RFC 2104) ----------

proc sha256Bytes(data: string): array[32, byte] =
  let s = newSha256().add(data)
  s.finish()
  for i, w in s.values:
    result[i * 4] = byte(w shr 24)
    result[i * 4 + 1] = byte(w shr 16)
    result[i * 4 + 2] = byte(w shr 8)
    result[i * 4 + 3] = byte(w)

proc bytesToHex(b: openArray[byte]): string =
  const hex = "0123456789abcdef"
  result = newStringOfCap(b.len * 2)
  for v in b:
    result.add hex[int(v shr 4)]
    result.add hex[int(v and 0x0f)]

proc hmacSha256Hex*(key, msg: string): string =
  const BlockSize = 64
  var kBlock: array[BlockSize, byte]
  if key.len > BlockSize:
    let hashed = sha256Bytes(key)
    for i in 0 ..< 32: kBlock[i] = hashed[i]
  else:
    for i in 0 ..< key.len: kBlock[i] = byte(key[i])
  var ipad = newString(BlockSize + msg.len)
  for i in 0 ..< BlockSize:
    ipad[i] = chr(kBlock[i] xor 0x36'u8)
  for i in 0 ..< msg.len:
    ipad[BlockSize + i] = msg[i]
  let inner = sha256Bytes(ipad)
  var opad = newString(BlockSize + 32)
  for i in 0 ..< BlockSize:
    opad[i] = chr(kBlock[i] xor 0x5c'u8)
  for i in 0 ..< 32:
    opad[BlockSize + i] = chr(inner[i])
  bytesToHex(sha256Bytes(opad))

# ---------- Device tokens ----------

proc deriveDeviceToken*(fleetKey, fleetId, deviceId: string): string =
  let mac = hmacSha256Hex(fleetKey, fleetId & ":" & deviceId)
  fleetId & ":" & deviceId & ":" & mac

proc verifyDeviceToken*(fleet: FleetConfig; token: string;
                        revoked: openArray[RevokedEntry]): tuple[ok: bool, deviceId: string] =
  let parts = token.strip.split(':')
  if parts.len != 3:
    return (false, "")
  let (fid, did, sig) = (parts[0], parts[1], parts[2])
  if fid.len == 0 or did.len == 0 or sig.len != 64:
    return (false, "")
  if not constTimeEq(fid, fleet.fleetId):
    return (false, "")
  for r in revoked:
    if r.deviceId == did:
      return (false, "")
  let expected = hmacSha256Hex(fleet.fleetKey, fid & ":" & did)
  if not constTimeEq(sig, expected):
    return (false, "")
  (true, did)

# ---------- Pair URI ----------

proc encodePairUri*(endpoint, nonce, machineName: string): string =
  "3code://pair?url=" & encodeUrl(endpoint, usePlus = false) &
    "&nonce=" & encodeUrl(nonce, usePlus = false) &
    "&name=" & encodeUrl(machineName, usePlus = false)

proc decodePairUri*(raw: string): Option[tuple[endpoint, nonce, name: string]] =
  let s = raw.strip
  if not s.startsWith("3code://pair?"):
    return none(tuple[endpoint, nonce, name: string])
  let query = s["3code://pair?".len .. ^1]
  var endpoint, nonce, name: string
  for pair in query.split('&'):
    if pair.len == 0: continue
    let eq = pair.find('=')
    if eq <= 0: continue
    let k = pair[0 ..< eq]
    let v = decodeUrl(pair[eq + 1 .. ^1], decodePlus = false)
    case k
    of "url": endpoint = v
    of "nonce": nonce = v
    of "name": name = v
    else: discard
  if endpoint.len == 0 or nonce.len == 0:
    return none(tuple[endpoint, nonce, name: string])
  some((endpoint, nonce, name))

# ---------- TSV serialization & loop-free merge ----------

proc formatPeersTsv*(peers: openArray[PeerEntry]): string =
  for p in peers:
    result.add &"{escTsv(p.machineId)}\t{escTsv(p.name)}\t{escTsv(p.endpoint)}\t{p.rev}\t{escTsv(p.status)}\n"

proc parsePeersTsv*(body: string): seq[PeerEntry] =
  for line in body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    if c.len < 5: continue
    try:
      result.add PeerEntry(
        machineId: unescTsv(c[0]),
        name: unescTsv(c[1]),
        endpoint: unescTsv(c[2]),
        rev: parseBiggestInt(c[3]),
        status: unescTsv(c[4]),
      )
    except ValueError:
      discard

proc formatRevokedTsv*(revoked: openArray[RevokedEntry]): string =
  for r in revoked:
    result.add &"{escTsv(r.deviceId)}\t{r.rev}\n"

proc parseRevokedTsv*(body: string): seq[RevokedEntry] =
  for line in body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    if c.len < 2: continue
    try:
      result.add RevokedEntry(
        deviceId: unescTsv(c[0]),
        rev: parseBiggestInt(c[1]),
      )
    except ValueError:
      discard

proc mergePeers*(local: var seq[PeerEntry];
                 incoming: openArray[PeerEntry]): seq[PeerEntry] =
  ## Merge `incoming` into `local` using strictly-higher `rev` per `machineId`.
  ## Returns ONLY the entries that actually changed (for 1-hop propagation).
  for incEntry in incoming:
    if incEntry.machineId.len == 0:
      continue
    var foundIdx = -1
    for i in 0 ..< local.len:
      if local[i].machineId == incEntry.machineId:
        foundIdx = i
        break
    if foundIdx < 0:
      local.add incEntry
      result.add incEntry
    elif incEntry.rev > local[foundIdx].rev:
      local[foundIdx] = incEntry
      result.add incEntry

proc mergeRevoked*(local: var seq[RevokedEntry];
                   incoming: openArray[RevokedEntry]): seq[RevokedEntry] =
  for incEntry in incoming:
    if incEntry.deviceId.len == 0:
      continue
    var foundIdx = -1
    for i in 0 ..< local.len:
      if local[i].deviceId == incEntry.deviceId:
        foundIdx = i
        break
    if foundIdx < 0:
      local.add incEntry
      result.add incEntry
    elif incEntry.rev > local[foundIdx].rev:
      local[foundIdx] = incEntry
      result.add incEntry

proc maxPeersRev*(peers: openArray[PeerEntry]): int64 =
  for p in peers:
    if p.rev > result: result = p.rev

# ---------- Persistence ----------

proc defaultMachineName*(): string =
  let envName = getEnv("HOSTNAME")
  if envName.len > 0: return envName
  when defined(windows):
    let comp = getEnv("COMPUTERNAME")
    if comp.len > 0: return comp
  when defined(posix):
    var buf: array[256, char]
    if gethostname(cast[cstring](addr buf[0]), cint(buf.len - 1)) == 0:
      buf[buf.len - 1] = '\0'
      let h = ($cast[cstring](addr buf[0])).strip
      if h.len > 0: return h
    try:
      if fileExists("/etc/hostname"):
        let h = readFile("/etc/hostname").strip
        if h.len > 0: return h
    except CatchableError: discard
  "machine"

proc writeFileOwnerOnly(path, content: string) =
  let dir = path.parentDir
  if dir.len > 0:
    createDir(dir)
    chmodOwnerOnlyDir(dir)
  let tmp = path & ".tmp." & $getCurrentProcessId()
  writeFile(tmp, content)
  chmodOwnerOnlyFile(tmp)
  moveFile(tmp, path)
  chmodOwnerOnlyFile(path)

proc saveFleet*(dir: string; fleet: FleetConfig) =
  let content =
    &"fleet_id={fleet.fleetId}\n" &
    &"fleet_key={fleet.fleetKey}\n" &
    &"machine_id={fleet.machineId}\n" &
    &"machine_name={fleet.machineName}\n" &
    &"endpoint={fleet.endpoint}\n"
  writeFileOwnerOnly(dir / "fleet.key", content)

proc loadFleet*(dir: string): Option[FleetConfig] =
  let path = dir / "fleet.key"
  if not fileExists(path):
    return none(FleetConfig)
  var f: FleetConfig
  try:
    for line in readFile(path).splitLines():
      let eq = line.find('=')
      if eq <= 0: continue
      let k = line[0 ..< eq].strip
      let v = line[eq + 1 .. ^1].strip
      case k
      of "fleet_id": f.fleetId = v
      of "fleet_key": f.fleetKey = v
      of "machine_id": f.machineId = v
      of "machine_name": f.machineName = v
      of "endpoint": f.endpoint = v
      else: discard
  except CatchableError:
    return none(FleetConfig)
  if f.fleetId.len == 0 or f.fleetKey.len == 0 or f.machineId.len == 0:
    return none(FleetConfig)
  some(f)

proc loadOrCreateFleet*(dir, defaultName, defaultEndpoint: string): FleetConfig =
  let existing = loadFleet(dir)
  if existing.isSome:
    result = existing.get
    if defaultEndpoint.len > 0 and result.endpoint != defaultEndpoint:
      result.endpoint = defaultEndpoint
      saveFleet(dir, result)
    return
  let name = if defaultName.len > 0: defaultName else: defaultMachineName()
  result = FleetConfig(
    fleetId: generateHexToken(8),
    fleetKey: generateHexToken(32),
    machineId: generateHexToken(8),
    machineName: name,
    endpoint: defaultEndpoint,
  )
  saveFleet(dir, result)

proc savePeers*(dir: string; peers: openArray[PeerEntry]) =
  writeFileOwnerOnly(dir / "peers.tsv", formatPeersTsv(peers))

proc loadPeers*(dir: string): seq[PeerEntry] =
  let path = dir / "peers.tsv"
  if not fileExists(path): return @[]
  try: parsePeersTsv(readFile(path))
  except CatchableError: @[]

proc saveRevoked*(dir: string; revoked: openArray[RevokedEntry]) =
  writeFileOwnerOnly(dir / "revoked.tsv", formatRevokedTsv(revoked))

proc loadRevoked*(dir: string): seq[RevokedEntry] =
  let path = dir / "revoked.tsv"
  if not fileExists(path): return @[]
  try: parseRevokedTsv(readFile(path))
  except CatchableError: @[]
