discard """
  disabled: "win"
"""
## Interactive embedded RPC mirroring: a live interactive session serves the
## hardened loopback RPC by default, accepts a remote `/prompt` while idle
## and runs the turn locally (echoing it into scrollback), streams events,
## and cancels on `/cancel`. `--no-rpc` and `[settings] rpc = off` opt out.
##
## Verification surface: ttty grid of a real PTY session plus the real HTTP
## RPC endpoints of the child process.
import std/[json, os, options, strutils, times, unittest]
import tty_expect
import stub_helpers
import threecode/rpcclient

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result); createDir(result / "data"); createDir(result / "run")

proc writeConfiguredProvider(root: string; rpcOff = false) =
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"
""" & (if rpcOff: "rpc = \"off\"\n" else: "") & """

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")

proc stubEnv(root, responsesPath: string): seq[EnvVar] =
  createDir(root / "tmp")
  @[
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "HOME", val: root),
    (key: "PATH", val: getEnv("PATH")),
    (key: "test.stub_responses", val: responsesPath),
  ]

proc reply(text: string; delayMs = 0; chunks = 1): JsonNode =
  var contentChunks: seq[string] = @[]
  if chunks <= 1:
    contentChunks = @[text]
  else:
    let step = max(1, (text.len + chunks - 1) div chunks)
    var i = 0
    while i < text.len:
      let j = min(text.len, i + step)
      contentChunks.add text[i ..< j]
      i = j
  result = %*{
    "role": "assistant",
    "preStreamDelayMs": 30,
    "content": text,
    "contentChunks": contentChunks,
    "usage": {"promptTokens": 5, "completionTokens": 2,
              "totalTokens": 7, "cachedTokens": 0},
  }
  if delayMs > 0:
    result["contentChunkDelayMs"] = %delayMs

proc waitReg(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 100:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0:
        return r
    sleep 25
  none(RpcEntry)

proc anyEvents(baseUrl, token: string; sinceSeq: int64): seq[RpcEvent] =
  let r = rpcPollEvents(baseUrl, token, sinceSeq, timeoutMs = 1500)
  if r.ok: r.events else: @[]

suite "interactive embedded RPC mirroring":
  let stub = ensureStubBinary()

  test "remote prompt mirrors into the terminal and streams events":
    let root = newFixture("interactive_rpc_prompt")
    writeConfiguredProvider(root)
    let responses = root / "run" / "stub_responses.json"
    writeFile(responses, $(%*[
      {"role": "assistant", "content": "Remote mirrored reply.",
       "contentChunks": ["Remote ", "mirrored ", "reply."],
       "usage": {"promptTokens": 6, "completionTokens": 3,
                 "totalTokens": 9, "cachedTokens": 0}}]))
    let tty = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                            env = stubEnv(root, responses), keepHistory = false)
    defer: tty.close()

    tty.expect "\u276f"
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let baseUrl = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let id = rpcGetId(baseUrl, token)
    check id.isSome
    check not id.get.busy
    check id.get.mode == "interactive"

    let sent = rpcPostPrompt(baseUrl, token, "hello from remote")
    check sent.ok and sent.code == 200
    tty.expectInHistory "hello from remote"
    tty.expectInHistory "Remote mirrored reply."
    tty.drain(300)
    tty.expect "\u276f"

    let scroll = rpcGetScrollback(baseUrl, token)
    check scroll.ok
    var sawUser = false
    var sawReply = false
    for row in scroll.rows:
      if row.role == "user" and "hello from remote" in row.text:
        sawUser = true
      if row.role == "assistant" and "Remote mirrored reply." in row.text:
        sawReply = true
    check sawUser
    check sawReply

    var sawUserEvent = false
    var sawDelta = false
    var sawEnd = false
    var cursor = 0'i64
    for _ in 0 ..< 20:
      let evs = anyEvents(baseUrl, token, cursor)
      for ev in evs:
        cursor = max(cursor, ev.seqNum)
        case ev.kind
        of "user":
          if "hello from remote" in ev.text: sawUserEvent = true
        of "delta": sawDelta = true
        of "end":
          if ev.text == "end_turn": sawEnd = true
        else: discard
      if sawEnd: break
      sleep 100
    check sawUserEvent
    check sawDelta
    check sawEnd
    tty.expectAlive()

  test "--no-rpc and rpc = off do not publish an RPC endpoint":
    block:
      let root = newFixture("interactive_rpc_off_flag")
      writeConfiguredProvider(root)
      let responses = root / "run" / "stub_responses.json"
      writeFile(responses, $(%*[reply("never called")]))
      let tty = newTtySession(stub, args = ["-x", "-i", "--no-rpc"],
                              cwd = root / "run",
                              env = stubEnv(root, responses),
                              keepHistory = false)
      defer: tty.close()
      tty.expect "\u276f"
      sleep 300
      let p = root / "xdg" / "3code" / "rpc" / $tty.pid.int
      check not fileExists(p)
      tty.expectAlive()

    block:
      let root = newFixture("interactive_rpc_off_setting")
      writeConfiguredProvider(root, rpcOff = true)
      let responses = root / "run" / "stub_responses.json"
      writeFile(responses, $(%*[reply("never called")]))
      let tty = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                              env = stubEnv(root, responses),
                              keepHistory = false)
      defer: tty.close()
      tty.expect "\u276f"
      sleep 300
      let p = root / "xdg" / "3code" / "rpc" / $tty.pid.int
      check not fileExists(p)
      tty.expectAlive()

  test "POST /cancel interrupts the remote-triggered interactive turn":
    let root = newFixture("interactive_rpc_cancel")
    writeConfiguredProvider(root)
    let responses = root / "run" / "stub_responses.json"
    writeFile(responses, $(%*[
      reply("slow streamed reply", delayMs = 300, chunks = 12)]))
    let tty = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                            env = stubEnv(root, responses), keepHistory = false)
    defer: tty.close()

    tty.expect "\u276f"
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let baseUrl = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token

    let sent = rpcPostPrompt(baseUrl, token, "start slow turn")
    check sent.ok and sent.code == 200
    # Pump the PTY frame handshake while the turn streams.
    for _ in 0 ..< 8:
      tty.drain(50)
    let cancel = rpcPostCancel(baseUrl, token)
    check cancel.ok and cancel.code == 200

    var idle = false
    for _ in 0 ..< 100:
      tty.drain(25)
      let id = rpcGetId(baseUrl, token)
      if id.isSome and not id.get.busy:
        idle = true
        break
      sleep 100
    check idle
    tty.expectInHistory "start slow turn"
    tty.drain(300)
    tty.expect "\u276f"
    tty.expectAlive()
