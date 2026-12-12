discard """
  disabled: "win"
"""
## What a send must do before the request goes out:
##
##  * record the line in the prompt log *at send time*, so a request that
##    fails or times out still leaves it recallable after a restart (the
##    failure path never gets a second chance to write it);
##  * drop the draft sidecar that shadowed the buffer, so a submitted
##    `:goal ...` arm cannot come back as the next launch's prompt.
import std/[json, os, strutils, unittest]
import tty_expect
import stub_helpers
import threecode/session

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result); createDir(result / "data"); createDir(result / "run")
  createDir(result / "xdg" / "3code")
  # Resolved spelling: the app keys its pending draft by the cwd getcwd()
  # reports, and on macOS /var is a symlink into /private, so an
  # unresolved fixture path would name a different sidecar.
  result = expandFilename(result)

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

proc histFile(root: string): string = root / "xdg" / "3code" / "history"

proc histHas(root, text: string): bool =
  fileExists(histFile(root)) and text in readFile(histFile(root))

proc seedDraftPath(root: string): string =
  ## The cwd-keyed draft a session reserves before its first turn.
  ## The session's cwd is the getcwd spelling, which on macOS resolves
  ## the /var symlink the temp dir carries (the pty child chdir's into
  ## root/run, and getcwd answers /private/var/...), so mangle the
  ## resolved form or the expected path names a file nobody writes.
  root / "xdg" / "3code" / "drafts" / "pending" /
    (mangleCwd(expandFilename(root / "run")) & ".prompt")

proc sessionDraftPaths(root: string): seq[string] =
  let base = root / "xdg" / "3code" / "drafts"
  if dirExists(base):
    for kind, path in walkDir(base):
      if kind == pcFile and path.endsWith(".prompt"):
        result.add path

suite "prompt log on send":
  test "the prompt is in the log while its request is still in flight":
    let root = newFixture("history_on_send")
    writeConfiguredProvider(root)
    # A reply that takes seconds to start streaming: anything the log holds
    # during that window was written by the submit itself, not by the turn.
    writeFile(root / "run" / "stub_responses.json", $(%*[
      {"role": "assistant", "preStreamDelayMs": 4000,
       "content": "SLOW_REPLY", "contentChunks": ["SLOW_REPLY"],
       "usage": {"promptTokens": 5, "completionTokens": 2,
                 "totalTokens": 7, "cachedTokens": 0}}
    ]))
    let stub = ensureStubBinary()
    let tty = newTtySession(stub,
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root, root / "run" / "stub_responses.json"))
    tty.expect "\u276f"
    tty.send "remember this prompt."
    tty.send "\n"
    var recorded = false
    for _ in 0 ..< 25:
      tty.drain(100)
      if histHas(root, "remember this prompt."):
        recorded = true
        break
    check recorded
    # The reply had not started streaming yet: the entry is on disk from the
    # send, not from the turn's completion.
    check "SLOW_REPLY" notin tty.cleanRaw()
    # The stub holds the reply 4s before streaming; on a loaded runner
    # the stream plus commit can outlast the default 5s wait.
    tty.expectInHistory "SLOW_REPLY", 30_000
    tty.send ":q\n"
    tty.expectExit(0, timeoutMs = 8000)
    check histHas(root, "remember this prompt.")
    tty.close()

  test "a timed-out request survives a restart":
    let root = newFixture("history_timeout")
    writeConfiguredProvider(root)
    # The stub never answers: every attempt times out (quiet read timeout,
    # the failure that hangs a real provider). -d:fastStubRetries keeps the
    # retry budget short, so the turn fails within seconds.
    var responses = newJArray()
    for _ in 0 ..< 4:
      responses.add %*{"failure": "read-timeout", "delayMs": 200}
    writeFile(root / "run" / "stub_responses.json", $responses)
    let stub = ensureStubBinary(extraDefines = "-d:fastStubRetries")
    let tty = newTtySession(stub,
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root, root / "run" / "stub_responses.json"))
    tty.expect "\u276f"
    tty.send "the request that times out"
    tty.send "\n"
    # Still on disk while the attempts are timing out.
    var recorded = false
    for _ in 0 ..< 25:
      tty.drain(100)
      if histHas(root, "the request that times out"):
        recorded = true
        break
    check recorded
    tty.expectInHistory "operation timed out"
    # Quit with Ctrl-D: a typed `:q` is recorded in the log too, and it would
    # sit above the timed-out prompt for the Up recall below.
    tty.send "\x04"
    tty.expectExit(0, timeoutMs = 10000)
    tty.close()
    check histHas(root, "the request that times out")

    # A restart reads the same log: the timed-out request is still
    # recallable, and the fresh session did not rewrite it away.
    let tty2 = newTtySession(stub,
                             args = ["-x", "-i"],
                             cwd = root / "run",
                             env = stubEnv(root, root / "run" / "stub_responses.json"))
    defer: tty2.close()
    tty2.expect "\u276f"
    check histHas(root, "the request that times out")
    # Up recalls it in the restarted session: the failed request is in the
    # prompt log, not only in the file the test read.
    tty2.drain(900)                       # let the boot escape-drain pass
    tty2.send "\x1b[A"
    tty2.expect "the request that times out"

  test "a sent :goal arm clears both draft scopes":
    let root = newFixture("goal_arm_both_scopes")
    writeConfiguredProvider(root)
    writeFile(root / "run" / "stub_responses.json", $(%*[
      {"role": "assistant", "preStreamDelayMs": 50,
       "content": "seed answer", "contentChunks": ["seed answer"],
       "usage": {"promptTokens": 5, "completionTokens": 2,
                 "totalTokens": 7, "cachedTokens": 0}},
      {"role": "assistant", "preStreamDelayMs": 50,
       "content": "GOAL_WORK_DONE", "contentChunks": ["GOAL_WORK_DONE"],
       "usage": {"promptTokens": 5, "completionTokens": 2,
                 "totalTokens": 7, "cachedTokens": 0}},
      {"role": "assistant", "preStreamDelayMs": 50,
       "content": "all done\nVERDICT: SATISFIED",
       "contentChunks": ["all done\nVERDICT: SATISFIED"],
       "usage": {"promptTokens": 5, "completionTokens": 2,
                 "totalTokens": 7, "cachedTokens": 0}}
    ]))
    let stub = ensureStubBinary()
    # Phase 1: give the working directory a session with committed content.
    let tty1 = newTtySession(stub,
                             args = ["-x", "-i"],
                             cwd = root / "run",
                             env = stubEnv(root, root / "run" / "stub_responses.json"))
    tty1.expect "\u276f"
    tty1.send "seed the session"
    tty1.send "\n"
    tty1.expectInHistory "seed answer"
    tty1.drain(300)
    tty1.send ":q\n"
    tty1.expectExit(0, timeoutMs = 8000)
    tty1.close()
    check not fileExists(seedDraftPath(root))

    # Phase 2: leave the cwd-keyed sidecar an interrupted pre-first-turn run
    # writes, then resume the committed session (a resume restores the
    # session-keyed draft only, so this sidecar just sits there).
    createDir(seedDraftPath(root).parentDir)
    writeFile(seedDraftPath(root), ":goal keep working.")

    let tty2 = newTtySession(stub,
                             args = ["-r", "-x", "-i"],
                             cwd = root / "run",
                             env = stubEnv(root, root / "run" / "stub_responses.json"))
    tty2.expect "\u276f"
    # The resumed session opens on an empty prompt: the cwd-keyed sidecar
    # is not a session draft, so nothing of the arm is prefilled here.
    tty2.expectNeverInHistory "keep working"
    # A sentence-ending arm with a typing pause: the debounce writes it
    # under the session scope (the .3log has content), so both scopes now
    # hold the arm text.
    tty2.send ":goal keep working."
    tty2.drain(1200)
    check fileExists(seedDraftPath(root))
    check sessionDraftPaths(root).len == 1
    tty2.send "\n"
    tty2.expectInHistory "\u2691 keep working."
    tty2.expectInHistory "GOAL_WORK_DONE"
    tty2.expectInHistory "\u2713"
    tty2.drain(400)
    # The send took its sidecar with it, whichever scope it was written
    # under.
    check not fileExists(seedDraftPath(root))
    check sessionDraftPaths(root).len == 0
    tty2.send ":q\n"
    tty2.expectExit(0, timeoutMs = 8000)
    check not fileExists(seedDraftPath(root))
    check sessionDraftPaths(root).len == 0
    tty2.close()

    # Phase 3: a plain launch in that directory opens on an empty prompt;
    # the arm lives in the log, not in the editor.
    let tty3 = newTtySession(stub,
                             args = ["-x", "-i"],
                             cwd = root / "run",
                             env = stubEnv(root, root / "run" / "stub_responses.json"))
    defer: tty3.close()
    tty3.expect "\u276f"
    tty3.drain(300)
    tty3.expectNeverInHistory "keep working"
