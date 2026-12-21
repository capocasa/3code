discard """
  disabled: "win"
"""
## POSIX attached-viewer promotion: `:detach` on a direct interactive session
## emits `promote` to the most recent `local-tty` viewer, which execv's itself
## into a new direct `--resume --promoted` session in the same terminal/PID,
## while any second viewer reconnects to the promoted process.
##
## Verification surface: two/three ttty grids of real PTY sessions plus the
## local RPC registry.
import std/[json, options, os, strutils, times, unittest]
import tty_expect
import stub_helpers
import threecode/rpcclient

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result); createDir(result / "run"); createDir(result / "tmp")
  createDir(result / "xdg" / "3code")
  writeFile(result / "xdg" / "3code" / "config", """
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

proc stubEnv(root, responsesPath: string): seq[EnvVar] =
  @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "test.stub_responses", val: responsesPath),
  ]

proc reply(text: string): JsonNode =
  %*{"role": "assistant", "preStreamDelayMs": 30,
     "content": text, "contentChunks": [text],
     "usage": {"promptTokens": 5, "completionTokens": 2,
               "totalTokens": 7, "cachedTokens": 0}}

proc waitReg(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 100:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0: return r
    sleep 25
  none(RpcEntry)

proc sendLine(tty: TtySession; text: string) =
  tty.send(text & "\n")

suite "attached viewer promotion on :detach":
  let stub = ensureStubBinary()

  test "direct-to-viewer promotion in place, then turn runs":
    let root = newFixture("detach_promote_single")
    let responses = root / "run" / "resp.json"
    writeFile(responses, $(%*[reply("first after promote.")]))
    let env = stubEnv(root, responses)
    let tty1 = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                             env = env, keepHistory = false)
    defer: tty1.close()
    tty1.expect "\u276f"
    let reg1 = waitReg(root, tty1.pid.int)
    check reg1.isSome
    let sid = reg1.get.sessionId
    check sid.len > 0

    let prefix = sid[0 ..< min(8, sid.len)]
    let tty2 = newTtySession(stub, args = ["a", prefix], cwd = root / "run",
                             env = env, keepHistory = false)
    defer: tty2.close()
    tty2.expect "attached to "
    sleep 200

    # Detach the direct session: the attached viewer is promoted in place.
    sendLine(tty1, ":detach")
    tty1.expect "detached " & sid
    check tty1.expectExit(0, timeoutMs = 5000)
    tty2.expect "promoted " & sid
    # Promotion replaces the attach viewer in place; the startup banner and
    # scrollback replay are skipped.
    tty2.drain(150)
    check "type a prompt" notin tty2.screenText()
    let reg2 = waitReg(root, tty2.pid.int)
    check reg2.isSome
    check reg2.get.sessionId == sid
    check reg2.get.mode == "interactive"
    check reg2.get.pid == tty2.pid.int

    # The promoted process is a live direct session: run a turn in it.
    sendLine(tty2, "after promote prompt")
    tty2.expectInHistory "after promote prompt"
    tty2.expectInHistory "first after promote."
    tty2.drain(200)
    tty2.expect "\u276f"
    tty2.expectAlive()
    sendLine(tty2, ":q")
    check tty2.expectExit(0, timeoutMs = 5000)

  test "a second viewer reconnects to the promoted process":
    let root = newFixture("detach_promote_second")
    let responses = root / "run" / "resp.json"
    writeFile(responses, $(%*[reply("shared view reply.")]))
    let env = stubEnv(root, responses)
    let tty1 = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                             env = env, keepHistory = false)
    defer: tty1.close()
    tty1.expect "\u276f"
    let reg1 = waitReg(root, tty1.pid.int)
    check reg1.isSome
    let sid = reg1.get.sessionId
    let prefix = sid[0 ..< min(8, sid.len)]

    let tty2 = newTtySession(stub, args = ["a", prefix], cwd = root / "run",
                             env = env, keepHistory = false)
    defer: tty2.close()
    tty2.expect "attached to "
    sleep 150
    let tty3 = newTtySession(stub, args = ["a", prefix], cwd = root / "run",
                             env = env, keepHistory = false)
    defer: tty3.close()
    tty3.expect "attached to "
    sleep 150

    sendLine(tty1, ":detach")
    check tty1.expectExit(0, timeoutMs = 5000)

    # Whichever viewer got promoted shows "promoted <sid>"; the other
    # reconnects to the newly published RPC endpoint.
    var promoted = -1
    var reconnected = false
    for _ in 0 ..< 150:
      tty2.drain(40)
      tty3.drain(40)
      if promoted < 0:
        if "promoted " & sid in tty2.screenText(): promoted = 2
        elif "promoted " & sid in tty3.screenText(): promoted = 3
      let other = if promoted == 2: tty3
                  elif promoted == 3: tty2
                  else: nil
      if other != nil and "reconnected" in other.screenText():
        reconnected = true
        break
      if promoted < 0:
        sleep 40
    check promoted > 0
    check reconnected
    let promTty = if promoted == 2: tty2 else: tty3
    let otherTty = if promoted == 2: tty3 else: tty2

    # A turn run by the promoted direct session streams to the reconnected
    # second viewer too.
    sendLine(promTty, "follow up prompt")
    promTty.expectInHistory "shared view reply."
    var seenByOther = false
    for _ in 0 ..< 150:
      otherTty.drain(40)
      if "shared view reply." in otherTty.screenText():
        seenByOther = true
        break
      sleep 40
    check seenByOther
    sendLine(promTty, ":q")
    check promTty.expectExit(0, timeoutMs = 5000)
