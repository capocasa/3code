discard """
  disabled: "win"
"""
## `3code -r N` counts back through this directory's sessions in `--list`
## order: `-r0` is the bare `-r`, `-r1` the one before it. Every value
## spelling of the flag accepts the number.
import std/[json, os, strutils, unittest]
import threecode/session
import tty_expect
import stub_helpers

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  # Canonical spelling: on macOS /var is a symlink to /private/var, and
  # the child's getCurrentDir() resolves it, so session-paths must index
  # the canonical cwd or `-r N` sees zero sessions for this directory.
  result = expandFilename(result)
  createDir(result / "data"); createDir(result / "run")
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

proc stubEnv(root, responsesPath: string): seq[EnvVar] =
  createDir(root / "tmp")
  @[
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "HOME", val: root),
    (key: "test.stub_responses", val: responsesPath),
  ]

proc seed(root, id, body: string) =
  ## A saved session for `root/run` with one user turn, in the cwd index.
  let sessDir = root / "xdg" / "3code" / "sessions"
  createDir(sessDir)
  writeFile(sessDir / (id & ".3log"),
    "session " & id & " profile=stub.stub-model" &
    " cwd=" & (root / "run") & "\n\n" &
    "user\n  " & body & "\n\n" &
    "assistant\n  reply to " & body & "\n\n")
  discard appendIndexAt(root / "xdg" / "3code" / "session-paths", root / "run", id)

suite "-r N resumes by position":
  var root = ""
  var resp = ""

  setup:
    root = newFixture("resume_position")
    writeConfiguredProvider(root)
    resp = root / "run" / "stub_responses.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "preStreamDelayMs": 50,
       "content": "LIVE_REPLY", "contentChunks": ["LIVE_REPLY"],
       "usage": {"promptTokens": 5, "completionTokens": 2,
                 "totalTokens": 7, "cachedTokens": 0}}
    ]))
    seed(root, "20260401T120000", "oldest question")
    seed(root, "20260402T120000", "middle question")
    seed(root, "20260403T120000", "newest question")

  teardown:
    removeDir(root)

  proc start(args: openArray[string]): TtySession =
    newTtySession(ensureStubBinary(), args = args, cwd = root / "run",
                  env = stubEnv(root, resp))

  test "-r1 replays the session before the latest; -r0 and bare -r the latest":
    let prev = start(["-r1", "-x", "-i"])
    prev.expectInHistory "middle question"
    prev.expectInHistory "resumed 20260402T120000"
    prev.send ":q\n"
    prev.expectExit(0, timeoutMs = 8000)

    # The space-separated and `=` spellings carry the number the same way.
    let latest = start(["-r", "0", "-x", "-i"])
    latest.expectInHistory "newest question"
    latest.send ":q\n"
    latest.expectExit(0, timeoutMs = 8000)

    let bare = start(["--resume=1", "-x", "-i"])
    bare.expectInHistory "middle question"
    bare.send ":q\n"
    bare.expectExit(0, timeoutMs = 8000)

  test "a position past the end is a not-found id, not the latest":
    let tty = start(["-r9", "-x", "-i"])
    tty.expectExit(3)
