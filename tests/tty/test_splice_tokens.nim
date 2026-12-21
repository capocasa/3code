discard """
  disabled: "win"
"""
## The `@.` `@>` splice tokens have to survive the boundaries that reset
## the live conversation: `:clear` wipes the messages and the toolLog the
## tokens read, and a resume rebuilds the session from disk. The echo in
## the transcript keeps the typed token (it is the user's own line), so
## the check reads the `.3log` `user` record: that is what the model was
## handed. A token with no value splices nothing rather than a note.
import std/[json, os, strutils, unittest]
import tty_expect
import stub_helpers

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "data")
  createDir(result / "run")
  createDir(result / "xdg" / "3code")

proc writeConfiguredProvider(root: string) =
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")

proc stubReply(content: string): JsonNode =
  %*{
    "content": content,
    "contentChunks": [content],
    "usage": {
      "promptTokens": 20, "completionTokens": 5,
      "totalTokens": 25, "cachedTokens": 0
    }
  }

proc writeStubResponses(root: string; replies: varargs[string]) =
  var arr = newJArray()
  for r in replies: arr.add stubReply(r)
  writeFile(root / "run" / "stub_responses.json", $arr)

proc stubEnv(root: string): seq[EnvVar] =
  createDir(root / "tmp")
  @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "test.stub_responses", val: root / "run" / "stub_responses.json"),
  ]

proc sessionLogText(root: string): string =
  let dir = root / "data" / "3code" / "sessions"
  if not dirExists(dir): return ""
  for kind, path in walkDir(dir):
    if kind == pcFile and path.endsWith(".3log"):
      result.add readFile(path)
      result.add "\n"

suite "prompt splice tokens across the clear and resume boundaries":
  test "@. @> answer before and after :clear, and again on resume":
    let root = newFixture("splice_tokens")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeStubResponses(root, "FIRST-REPLY", "SECOND-REPLY", "THIRD-REPLY")
    let stub = ensureStubBinary()
    let tty = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                            env = stubEnv(root), cols = 100, rows = 30)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "\u276f"
    tty.send "say FIRST\n"
    tty.expectInHistory "FIRST-REPLY"
    tty.drain(200)
    tty.send "quote: @. | prev: @>\n"
    tty.expectInHistory "SECOND-REPLY"
    tty.drain(200)
    check "quote: FIRST-REPLY | prev: say FIRST" in sessionLogText(root)

    # `:clear` wipes the messages and the toolLog the tokens read.
    tty.send ":clear\n"
    tty.drain(300)
    tty.send "after: @. | prev: @>\n"
    tty.expectInHistory "THIRD-REPLY"
    tty.drain(300)
    let cleared = sessionLogText(root)
    check "after: SECOND-REPLY | prev: quote: @. | prev: @>" in cleared
    check "[no model output yet]" notin cleared
    tty.send ":q\n"
    tty.expectExit(0, timeoutMs = 5000)

    # A resume rebuilds the session from disk: the raw previous prompt
    # rides its own record, the reply comes back with the conversation.
    writeStubResponses(root, "FOURTH-REPLY")
    let tty2 = newTtySession(stub, args = ["-r", "-x", "-i"], cwd = root / "run",
                             env = stubEnv(root), cols = 100, rows = 30)
    defer: tty2.close()
    tty2.expect "\u276f"
    tty2.send "resumed: @. | prev: @>\n"
    tty2.expectInHistory "FOURTH-REPLY"
    tty2.drain(300)
    let resumed = sessionLogText(root)
    check "resumed: THIRD-REPLY | prev: after: @. | prev: @>" in resumed
    check "[no prompt yet]" notin resumed
    tty2.send ":q\n"
    tty2.expectExit(0, timeoutMs = 5000)

  test "a token with no value splices nothing":
    let root = newFixture("splice_tokens_empty")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeStubResponses(root, "ONLY-REPLY")
    let stub = ensureStubBinary()
    let tty = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                            env = stubEnv(root), cols = 100, rows = 30)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
    tty.expect "\u276f"
    tty.send "first: @. @> @! @$ end\n"
    tty.expectInHistory "ONLY-REPLY"
    tty.drain(300)
    let log = sessionLogText(root)
    check "first:     end" in log
    check "[no model output yet]" notin log
    check "[no prompt yet]" notin log
    tty.send ":q\n"
    tty.expectExit(0, timeoutMs = 5000)
