discard """
  action: run
  disabled: "win"
"""
## Handoff sidecar (session-scoped sandbox grants + rate-limit deadline),
## session grant restore, and the handoff RPC flag/forced-interrupt surface.
import std/[json, options, os, strtabs, strutils, times, unittest]
when defined(posix):
  import std/posix
import tty_expect
import stub_helpers
import threecode/[api, detach, rpcclient, sandbox]

proc ttyFixture(root: string) =
  createDir(root); createDir(root / "run"); createDir(root / "tmp")
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"
sandbox = off

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")

proc ttyEnv(root, responses: string): seq[EnvVar] =
  @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "test.stub_responses", val: responses),
  ]

proc waitRegByPid(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 100:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0: return r
    sleep 25
  none(RpcEntry)

proc waitSpawnedSid(root: string; oldPid: int; sid: string): int =
  ## PID of the detached successor process that took over `sid`.
  let dir = root / "xdg" / "3code" / "rpc"
  for _ in 0 ..< 200:
    if dirExists(dir):
      for f in walkFiles(dir / "*"):
        let r = parseRegistryLine(readFile(f), f)
        if r.isSome and r.get.pid != oldPid and r.get.sessionId == sid and
            r.get.mode == "headless":
          return r.get.pid
    sleep 25
  -1

proc newFixture(name: string): string =
  result = getTempDir() / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)

suite "handoff sidecar and session grants":
  test "sidecar roundtrips grants and rate-limit deadline, then clears":
    let root = newFixture("handoff_state_roundtrip")
    defer: removeDir(root)
    let path = root / "run" / "s1.3log"
    let deadline = int64(epochTime()) + 3600
    saveHandoffSidecar(path, HandoffState(
      continueTurn: true,
      rateLimitUntil: deadline,
      promotedFromPid: 4242,
      grants: @["allow /tmp/a", "readonly /tmp/b", "deny evil.example:443"]))
    let loaded = loadAndClearHandoffSidecar(path)
    check loaded.isSome
    let hs = loaded.get
    check hs.continueTurn
    check hs.rateLimitUntil == deadline
    check hs.promotedFromPid == 4242
    check hs.grants == @["allow /tmp/a", "readonly /tmp/b",
                         "deny evil.example:443"]
    check loadAndClearHandoffSidecar(path).isNone

  test "applySessionGrantRule restores a grant into the policy and snapshot":
    let root = newFixture("handoff_state_grants")
    defer: removeDir(root)
    let old = getCurrentDir()
    setCurrentDir(root)
    defer:
      setCurrentDir(old)
      clearSessionGrants()
    let target = root / "granted"
    createDir(target)
    let rule = "allow " & target
    check applySessionGrantRule(rule)
    check sessionGrantsSnapshot().len > 0
    check fileExists(root / ".3code" / "sandbox")
    let policy = readFile(root / ".3code" / "sandbox")
    check "allow" in policy
    clearSessionGrants()
    check sessionGrantsSnapshot().len == 0

  test "rate-limit deadline restore seeds the next call, past ignored":
    let future = int64(epochTime()) + 600
    restoreRateLimitDeadline(future)
    check pendingRateLimitDeadline() == future
    restoreRateLimitDeadline(int64(epochTime()) - 10)
    # A past deadline leaves the already-seeded future intact and never
    # sets a negative seed.
    check pendingRateLimitDeadline() == future

suite "interactive detach graceful vs forced":
  let stub = ensureStubBinary()

  test "graceful /handoff lets the running turn finish, then detaches":
    let root = newFixture("handoff_graceful")
    defer: removeDir(root)
    ttyFixture(root)
    let responses = root / "run" / "resp.json"
    writeFile(responses, $(%*[
      {"role": "assistant", "preStreamDelayMs": 50,
       "content": "slow reply completed",
       "contentChunks": ["slow ", "reply ", "completed"],
       "contentChunkDelayMs": 250,
       "usage": {"promptTokens": 5, "completionTokens": 2,
                 "totalTokens": 7, "cachedTokens": 0}}]))
    let tty = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                            env = ttyEnv(root, responses), keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f"
    let reg = waitRegByPid(root, tty.pid.int)
    check reg.isSome
    let baseUrl = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let sid = reg.get.sessionId
    check rpcPostPrompt(baseUrl, token, "go slow").code == 200
    for _ in 0 ..< 4:
      tty.drain(50)
    # Graceful handoff while the turn streams: waits for the turn to commit.
    let h = rpcPostHandoff(baseUrl, token)
    check h.ok and h.code == 200
    tty.expectInHistory "slow reply completed"
    # The direct process exits and spawns a headless successor.
    for _ in 0 ..< 100:
      tty.drain(50)
      if tty.exited: break
    check tty.expectExit(0, timeoutMs = 5000)
    let spawned = waitSpawnedSid(root, tty.pid.int, sid)
    check spawned > 0
    if spawned > 0:
      when defined(posix):
        discard posix.kill(Pid(spawned), SIGTERM)

  test "forced /handoff?force=1 interrupts the turn and detaches now":
    let root = newFixture("handoff_forced")
    defer: removeDir(root)
    ttyFixture(root)
    let responses = root / "run" / "resp.json"
    writeFile(responses, $(%*[
      {"role": "assistant", "preStreamDelayMs": 50,
       "content": "long never finished reply",
       "contentChunks": ["long ", "never ", "finished ", "reply"],
       "contentChunkDelayMs": 800,
       "usage": {"promptTokens": 5, "completionTokens": 2,
                 "totalTokens": 7, "cachedTokens": 0}}]))
    let tty = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                            env = ttyEnv(root, responses), keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f"
    let reg = waitRegByPid(root, tty.pid.int)
    check reg.isSome
    let baseUrl = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let sid = reg.get.sessionId
    check rpcPostPrompt(baseUrl, token, "go slow").code == 200
    for _ in 0 ..< 3:
      tty.drain(50)
    let t0 = epochTime()
    let h = rpcPostHandoff(baseUrl, token, force = true)
    check h.ok and h.code == 200
    for _ in 0 ..< 100:
      tty.drain(50)
      if tty.exited: break
    check tty.expectExit(0, timeoutMs = 5000)
    # Interrupted well before the 3.2s line could finish.
    check epochTime() - t0 < 3.0
    check "never finished reply" notin tty.historyText()
    let spawned = waitSpawnedSid(root, tty.pid.int, sid)
    check spawned > 0
    if spawned > 0:
      when defined(posix):
        discard posix.kill(Pid(spawned), SIGTERM)
