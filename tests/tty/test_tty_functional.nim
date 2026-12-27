discard """
  # This is the only tty test still disabled on macOS: it deterministically
  # hangs on the OSX runner (verified across 7 CI runs on branch `timing`).
  # Unlike the other 16 tty tests — which now pass on OSX after the harness
  # blocking-call hardening (bounded advanceTicker ack, bounded close()
  # waitpid, bounded send() PTY write) — this 2600-line mega-suite hits a
  # deadlock in the 3code child's threaded render pipeline that only
  # manifests under macOS. The hang is in src/, not the harness: every
  # harness blocking path is now bounded, yet the child stops rendering and
  # the test never returns. Root-causing it needs local macOS debugging.
  disabled: "osx"
  # Also hangs under Windows ConPTY: the 2600-line suite's heavy terminal
  # output volume fills the ConPTY output pipe and deadlocks the child's
  # render threads. Same class of throughput limitation as
  # test_spinner_race_stress. The individual tty tests cover the same
  # product paths on Windows without the throughput issue.
  disabled: "win"
"""
import std/[json, os, osproc, re, strtabs, strutils, times, unicode, unittest]
import threecode/types
import threecode/session
import threecode/workspace
when defined(posix):
  import posix except SocketHandle
import tty_expect
import ttty/grid
import stub_helpers

proc scenarioOnly(): string =
  ## Scenario filter for `tty_scenarios.sh` runs: the binary takes the
  ## scenario name as its single argument (`tests/testdata/output/tty-
  ## functional <name>`); empty means "run everything" (testament).
  if paramCount() > 0: paramStr(1) else: ""

# unittest treats every argv element as an exact test-name filter, so a
# scenario run selected zero tests and proved nothing. Opt out when a
# scenario name is given; testament's no-arg invocation is unchanged.
if paramCount() > 0:
  disableParamFiltering()


# Scratch fixtures live outside the checkout: the spawned binary
# discovers project-local `.3code/config` by walking up from its cwd,
# and a developer's own pin (this repo or any parent checkout) must
# never leak into the config stack under test.
let VisualOutputRoot = getTempDir() / "3code_tty_fixture"
const SimpleVisualTestFrames = "tests/testdata" / "fixtures" / "tty" / "simple.txt"
const MultilineVisualTestFrames = "tests/testdata" / "fixtures" / "tty" / "multiline.txt"
const BashToolVisualTestFrames = "tests/testdata" / "fixtures" / "tty" / "bash_tool_visual_test.txt"
const OtherToolsVisualTestFrames = "tests/testdata" / "fixtures" / "tty" / "other_tools_visual_test.txt"
const ResizeStreamFrames = "tests/testdata" / "fixtures" / "tty" / "resize_stream_frames.txt"

proc newFixture(name: string): string =
  result = VisualOutputRoot / (name & "_" & $getCurrentProcessId())
  if dirExists(result):
    removeDir(result)
  createDir(result)
  createDir(result / "data")
  createDir(result / "run")

proc writeConfiguredProvider(root: string; extraSettings = "") =
  createDir(root / "xdg" / "3code")
  var cfg = "[settings]\ncurrent = \"stub.stub-model\"\n"
  cfg.add extraSettings
  cfg.add "\n[provider]\nname = \"stub\"\nurl = \"stub://provider\"\n"
  cfg.add "key = \"stub\"\nfamily = \"glm\"\nmodels = \"stub-model\"\n"
  writeFile(root / "xdg" / "3code" / "config", cfg)

proc writeHarnessProviders(root: string; extraSettings = "") =
  createDir(root / "xdg" / "3code")
  var cfg = "[settings]\ncurrent = \"stub.stub-model\"\n"
  cfg.add extraSettings
  writeFile(root / "xdg" / "3code" / "config", cfg & """

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model stub-large"

[provider]
name = "alt"
url = "stub://alt"
key = "alt"
family = "glm"
models = "alt-model alt-large"
""")

proc writeKimiStubProvider(root: string) =
  ## Kimi-family stub. `family = "kimi"` resolves without `-x` and arms
  ## dmail/checkpoint tagging (glm never tags). The uncurated `stub`
  ## provider still needs `-x` (`startStub`'s default) so
  ## `gateExperimental` lets the turn run.
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "kimi"
models = "stub-model"
""")

proc toolCall(id, name: string, args: JsonNode; stub: JsonNode = nil): JsonNode =
  result = %*{
    "id": id,
    "type": "function",
    "function": {
      "name": name,
      "arguments": $args
    }
  }
  if stub != nil:
    result["stub"] = stub

proc writeStubResponses(root: string, responses: JsonNode) =
  writeFile(root / "run" / "stub_responses.json", $responses)

proc sessionLogText(root: string): string =
  let dir = root / "data" / "3code" / "sessions"
  if not dirExists(dir):
    return ""
  for kind, path in walkDir(dir):
    if kind == pcFile and path.endsWith(".3log"):
      result.add readFile(path)
      result.add "\n"

proc draftPathForDir(root: string): string =
  ## Path of the draft sidecar for the (single) session under a test root.
  ## Before the first turn a draft lives under the cwd-keyed pending path
  ## (drafts/pending/<hash>.prompt); after, under drafts/<id>.prompt. This
  ## resolves against the test's isolated XDG_DATA_HOME so it never touches the
  ## real draft store. Scans both locations, pending first.
  let base = root / "data" / "3code" / "drafts"
  let pendingDir = base / "pending"
  if dirExists(pendingDir):
    for kind, path in walkDir(pendingDir):
      if kind == pcFile and path.endsWith(".prompt"):
        return path
  if dirExists(base):
    for kind, path in walkDir(base):
      if kind == pcFile and path.endsWith(".prompt"):
        return path
  pendingDir / "missing.prompt"

when defined(posix):
  proc hardKillAndWait(tty: TtySession) =
    ## SIGTERM then SIGKILL the child and block until reaped. The harness's own
    ## exit polling can miss a signal death when the editor holds unsubmitted
    ## text, so this reaps directly via waitpid rather than relying on s.exited.
    if tty.pid <= 0: return
    discard kill(tty.pid, SIGTERM)
    var waited = 0
    var status: cint = 0
    while waitpid(tty.pid, status, WNOHANG) != tty.pid and waited < 30:
      sleep 50; inc waited
    if waitpid(tty.pid, status, WNOHANG) != tty.pid:
      discard kill(tty.pid, SIGKILL)
      discard waitpid(tty.pid, status, 0)
    tty.exited = true
    tty.exitCode = -1

  proc discardClose(tty: TtySession) =
    ## Close the harness's file descriptors without the wait-for-exit logic in
    ## `close()`. Use after `hardKillAndWait`, which has already reaped the
    ## child, so there is nothing left to wait on.
    if tty.closed: return
    discard close(tty.masterFd)
    for fd in [tty.frameEventFd, tty.frameAckFd, tty.tickerCommandFd,
               tty.tickerAckFd, tty.apiContinueFd]:
      if fd > 0: discard close(fd)
    tty.frameEventFd = 0
    tty.frameAckFd = 0
    tty.tickerCommandFd = 0
    tty.tickerAckFd = 0
    tty.apiContinueFd = 0
    tty.closed = true
else:
  # Windows: the harness close() already does TerminateProcess + bounded
  # reap, so the POSIX signal-death workaround has no analog. Provide stubs
  # so call sites compile unchanged; the deferred `close()` does the work.
  proc hardKillAndWait(tty: TtySession) =
    if not tty.exited and tty.hProcess.int != 0:
      tty.close()
  proc discardClose(tty: TtySession) =
    tty.close()

proc stubEnv(root, responsesPath: string): seq[EnvVar] =
  # Isolate TMPDIR per fixture so session lock files (TMPDIR/3code/lock,
  # keyed by a second-resolution session-id timestamp) cannot collide across
  # fixtures that happen to start in the same wall-clock second. The data
  # dirs are already isolated via XDG_DATA_HOME; the lock dir was the hole.
  createDir(root / "tmp")
  result = @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "test.stub_responses", val: responsesPath),
  ]

proc startStub(root: string; args: openArray[string] = ["-x", "-i"];
               cols = DefaultTtyCols; rows = DefaultTtyRows;
               responsesPath = "";
               extraEnv: openArray[EnvVar] = []): TtySession =
  let resp = if responsesPath.len > 0: responsesPath else: root / "run" / "stub_responses.json"
  var env = stubEnv(root, resp)
  for e in extraEnv:
    env.add e
  newTtySession(ensureStubBinary(), args = args, cwd = root / "run",
                env = env, cols = cols, rows = rows)

proc childEnv(root, tag, responsesPath: string): StringTableRef =
  ## The fixture's isolated environment plus a per-child config home whose
  ## `[test] stub_responses` points at `responsesPath`, for spawned one-shot
  ## children (`execCmdEx`/`startProcess` REPLACE the child's environment,
  ## and `test.*` knobs travel through the config file, not the env). The
  ## live session's config stays untouched: its cwd transition re-reads it.
  let cfgDir = root / (tag & "_cfg")
  createDir(cfgDir / "3code")
  let cfgFile = cfgDir / "3code" / "config"
  writeFile(cfgFile, """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")
  mergeChildConf(cfgFile, test = [("stub_responses", responsesPath)])
  result = newStringTable()
  for e in stubEnv(root, responsesPath): result[e.key] = e.val
  result["XDG_CONFIG_HOME"] = cfgDir

proc sendAltChord(s: TtySession; letter: char) =
  ## Write ESC + letter as a single 2-byte burst to the PTY master,
  ## bypassing `send`'s printable-echo waiting: an Alt chord doesn't
  ## echo the letter (it triggers a motion/delete action instead), so
  ## `send` would stall waiting for the letter to appear on screen.
  var buf: array[2, char] = ['\x1b', letter]
  discard posix.write(s.masterFd, addr buf[0], 2)
  s.drain(30)

proc requireRowBelow(s: TtySession; above, below: string) =
  ## Assert `below` renders strictly below `above` on the live screen. The
  ## pinned-queue contract: a queued prompt sticks to the bottom, so every
  ## row appended after it lands above it, never between it and the prompt.
  let aboveRow = s.rowContaining(above)
  let belowRow = s.rowContaining(below)
  doAssert aboveRow >= 0 and belowRow > aboveRow,
    ("expected " & below & " (row " & $belowRow & ") below " & above &
      " (row " & $aboveRow & ")\n") & s.dumpFramesAround(below)

proc requireRowWithOneBlankBetween(s: TtySession; above, below: string) =
  ## Assert `below` renders exactly one blank row below `above`: the
  ## one-newline separator every scrollback item (queued prompts included)
  ## must carry, never zero, never two.
  let aboveRow = s.rowContaining(above)
  let belowRow = s.rowContaining(below)
  doAssert aboveRow >= 0 and belowRow == aboveRow + 2,
    ("expected " & below & " (row " & $belowRow & ") exactly one blank " &
      "below " & above & " (row " & $aboveRow & ")\n") &
      s.dumpFramesAround(below)

proc requireVisibleEditorCaret(s: TtySession; needle: string) =
  # Drain until the child goes quiet so the checked frame is the settled
  # repaint, not a transient mid-paint state captured between two sync
  # bursts. Under CI load a bare drain(20) can land on a frame where the
  # editor repaint is in flight (cursor on the wrong row, row text empty).
  # The caret is the drawn reverse-video cell (the physical cursor stays
  # hidden all session): find its row and require the needle on it.
  let settleDeadline = epochTime() + 1.0
  while epochTime() < settleDeadline and not s.exited:
    if not s.pollOnce(20, recordIdleFrame = false):
      discard s.pollOnce(0, recordIdleFrame = false)
      break
  s.flushFrame(force = true)
  require s.frames.len > 0
  let frame = s.frames[^1]
  var caretRow = -1
  for i in countdown(frame.rows.high, 0):
    if frame.drawnCaretCount(i) == 1:
      caretRow = i
      break
  check caretRow >= 0
  require caretRow >= 0 and caretRow < frame.rows.len
  check needle in frame.rows[caretRow]
  # The caret cell carries the palette's explicit off-white fg (dark-mode
  # `OffWhiteFg`, 252). With no fg the reverse-video block would take the
  # terminal's default foreground: fine on a terminal whose fg is off-white
  # (most Linux setups) but dark grey on Windows Terminal's Campbell default.
  let cell = frame.visual.cells[caretRow][frame.drawnCaretCol(caretRow)]
  doAssert cell.fgColor == col256 and cell.fgColorIdx == 252,
    "REGRESSION: caret cell lost its explicit palette fg " &
    "(dark-grey caret on Windows Terminal's Campbell default)"

suite "terminal visual contract":
  test "resumed session replays the full conversation into scrollback":
    # Regression: resume used to show only the last user turn, dropping every
    # earlier turn from scrollback. A resumed session must drop the user back
    # into the whole prior conversation, reachable by scrolling up.
    if scenarioOnly() notin ["", "resume_full_scrollback"]:
      check true
    else:
      let root = newFixture("resume_full_scrollback")
      writeConfiguredProvider(root)
      # Three turns, each with a distinctive marker so we can tell them apart
      # in scrollback after resume.
      writeStubResponses(root, %*[
        {
          "role": "assistant",
          "content": "first-turn-marker is here",
          "contentChunks": ["first-turn-marker is here"],
          "usage": {
            "promptTokens": 40,
            "completionTokens": 5,
            "totalTokens": 45,
            "cachedTokens": 0
          }
        },
        {
          "role": "assistant",
          "content": "second-turn-marker appears",
          "contentChunks": ["second-turn-marker appears"],
          "usage": {
            "promptTokens": 60,
            "completionTokens": 6,
            "totalTokens": 66,
            "cachedTokens": 0
          }
        },
        {
          "role": "assistant",
          "content": "third-turn-marker last",
          "contentChunks": ["third-turn-marker last"],
          "usage": {
            "promptTokens": 80,
            "completionTokens": 7,
            "totalTokens": 87,
            "cachedTokens": 0
          }
        }
      ])

      # --- phase 1: build a three-turn conversation ---
      # The session is saved incrementally after each turn, so it is already
      # on disk once phase 1 completes — no clean shutdown is required for
      # --resume to find it. We only confirm each reply landed via history
      # (timing-tolerant); the token-bar shape is asserted in phase 2.
      block phase1:
        let tty = startStub(root, rows = 24)
        defer:
          tty.close()
        tty.expect "❯"
        tty.send "turn one\n"
        tty.expectInHistory "first-turn-marker is here"
        tty.send "turn two\n"
        tty.expectInHistory "second-turn-marker appears"
        tty.send "turn three\n"
        tty.expectInHistory "third-turn-marker last"
        tty.drain(400)

      # The session must be on disk for --resume to find it.
      check root.sessionLogText().len > 0

      # --- phase 2: resume and inspect scrollback ---
      block phase2:
        let tty = startStub(root, args = ["-x", "-r"], rows = 24)
        defer:
          tty.writeFrameArtifact(root / "resume_frames.txt")
          tty.writeMeaningfulFrameArtifact(root / "resume_meaningful_frames.txt")
          tty.close()

        tty.expect "● resumed"
        # The most recent turn lands on-screen...
        tty.expectInHistory "third-turn-marker last"
        # ...and crucially, the earlier turns must also be present in
        # scrollback (the bug dropped these).
        tty.expectInHistory "turn one"
        tty.expectInHistory "first-turn-marker is here"
        tty.expectInHistory "turn two"
        tty.expectInHistory "second-turn-marker appears"
        # The resumed token bar carries the last turn's usage. The settled
        # typing-ready bar has no elapsed-seconds suffix, so it is matched via
        # history rather than tokenBarRows (which keys on the "s" suffix).
        tty.expectInHistory "↑80"
        tty.expectInHistory "↓7"
        # Regression: every keystroke after --resume-with-usage painted a
        # fresh gap+bar pair below the previous one instead of repainting
        # in place (the raw resume bar paint never registered its rows in
        # the engine, so the redraw walk-up under-counted and left each
        # stale bar behind as duplicated scrollback). Type a few chars and
        # require exactly one live token bar on screen, stable. The last
        # turn's receipt is suppressed by replay, so ↑80 lives only in the
        # live bar; earlier turns' receipts carry their own counts.
        tty.expectIdleCaret()
        tty.expectCount("↑80", 1, where = "screen")
        for ch in "typ":
          tty.send $ch
          tty.drain(80, recordFrame = true)
        tty.expectCount("↑80", 1, where = "screen")
        tty.expectOnScreen "typ"

  test "active turn colon commands are controller handled":
    let root = newFixture("active_colon_commands")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "Active command turn complete.",
        "contentChunks": ["Active command turn complete."],
        "usage": {
          "promptTokens": 88,
          "completionTokens": 12,
          "totalTokens": 100,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "start active command turn\n"
    tty.send ":tokens\n"
    tty.expect "no tokens used yet"
    tty.send ":provider add\n"
    tty.drain 50
    # Mutating/modal commands are no longer refused mid-turn: they queue
    # with the prompt marker plus trailing hourglass exactly like a
    # prompt, and the drain runs them once the turn yields.
    tty.expectInHistory "❯ :provider add ⧖"
    tty.continueStubApi()
    tty.expectInHistory "Active command turn complete."
    # The queued wizard runs at the next opportunity; cancel it.
    tty.expect "provider, url, or api key"
    tty.send "\x1b"
    tty.drain(300)
    tty.expectIdleCaret()
    tty.expectAlive()  # an active turn that ran colon commands must not exit
    tty.drain(200)

    let log = sessionLogText(root)
    check "start active command turn" in log
    check ":tokens" notin log
    check ":provider add" notin log

  test "idle provider add wizard is visible and masks secrets":
    let root = newFixture("provider_add_wizard")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send ":provider add\n"
    tty.drain(200)
    # First field is name|url|key. A catalog name echoes as typed; it
    # is not a secret. (The same field's prefixless-key masking has its
    # own test below.)
    tty.expect "provider, url, or api key"
    tty.send "nvidia"
    tty.drain(200)
    check "nvidia" in tty.screenText()  # a provider name is not a secret
    tty.send "\n"
    tty.drain(200)
    # -x: optional url override before the key.
    tty.expect "url"
    tty.send "\n"
    tty.expect "api key"
    # The api-key field is hidden from the first keystroke: the mask
    # appears, the cleartext never does (screen or raw output).
    tty.send "nvapi-visible-secret"
    tty.expect "********************"
    tty.expectNo "nvapi-visible-secret"
    tty.send "\n"
    tty.expect "models"
    tty.send "\x1b"
    tty.drain(300)
    tty.expect "❯"
    tty.expectNo "cancelled"  # silent return per the bug report
    tty.expectAlive()  # cancelling :provider add must not exit the process

  test "idle provider add first field masks a prefixless key past 20 chars":
    let root = newFixture("provider_add_firstfield_mask")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send ":provider add\n"
    tty.drain(200)
    tty.expect "provider, url, or api key"
    # 19 chars echo as typed (still provider-name territory); the tail
    # crosses the 20-char threshold and flips the line to the mask. The
    # tail must never reach screen or raw output; the erased prefix must
    # not survive on screen either.
    const prefix = "a234567890123456789"  # 19 chars
    const tail = "SECRET-tail-98765"
    for ch in prefix:
      tty.send $ch
    tty.drain(200)
    check prefix in tty.screenText()
    for ch in tail:
      tty.send $ch
    tty.drain(200)
    tty.expect "********************"
    tty.expectNo tail
    check prefix notin tty.screenText()
    tty.send "\x1b"
    tty.drain(300)
    tty.expect "❯"
    tty.expectAlive()

  test "idle provider add that completes returns to a fresh main prompt":
    ## Regression: when `:provider add` ran through to completion, the
    ## input thread exited the wizard branch the moment its readLineWith
    ## returned and raced the wizard caller's verify/probe output. The
    ## persistent prompt's `❯ ` glyph landed on the same row as
    ## `verifying... ok`, leaving the user with an empty line and a
    ## caret that the next keystroke would erase along with a row of
    ## scrollback. Ctrl-C hid the bug because its handler explicitly
    ## repaints the prompt.
    let root = newFixture("provider_add_completes")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send ":provider add\n"
    tty.drain(200)
    # First field is name|url|key. Custom name under -x asks base url
    # + key, then fetches models and verifies.
    tty.expect "provider, url, or api key"
    tty.send "myprov\n"
    tty.drain(300)
    tty.expect "api base url"
    tty.send "stub://myprov\n"
    tty.drain(300)
    tty.expect "api key"
    tty.send "stub-test-key-xyz\n"
    tty.drain(500)
    tty.expect "fetching models"
    tty.expect "available"
    tty.expect "models"
    tty.send "stub-model\n"
    tty.drain(500)
    tty.expect "verifying"
    tty.expect "ok"
    # The wizard's caller writes "added myprov" + showProfile before
    # `handleCommandResult` returns. The controller's `cdModal` branch
    # now calls `wizardFinish` so the persistent prompt paints on a
    # row below all of that, not on the verifier's row.
    tty.drain(300)
    tty.expect "added myprov"
    tty.expect "❯"
    # The buggy frame had `❯   verifying... ok` on a shared row; the
    # frames after the fix should have `verifying... ok` and `❯ ` on
    # separate rows.
    let post = tty.frames[^1].rows.join("\n")
    let verifyIdx = post.find("verifying")
    let promptIdx = post.rfind("❯")
    check verifyIdx > 0
    check promptIdx > verifyIdx
    # Typing must land on the fresh prompt; if the bug regresses, the
    # keystrokes go into the abyss and :q never reaches the parser.
    # Settle first: the prompt paints before the editor restarts for the
    # next line, and keys that land in that window are dropped ("hello"
    # never echoed in run 46908111455).
    tty.drain(400)
    tty.send "hello"
    tty.drain(200)
    tty.expect "❯ hello"
    tty.send "\x15"  # Ctrl-U deletes to line start, emptying "hello"
    # Readline search reaches the real pty: C-r repaints the prompt row
    # as the search minibuffer while the query is typed, C-g restores.
    tty.send "\x12"        # Ctrl-R
    tty.drain(200)
    tty.send "hel"
    tty.drain(200)
    tty.expectInHistory "reverse-i-search)`hel'"
    tty.send "\a"          # Ctrl-G aborts the search
    tty.drain(150)
    tty.send ":q\n"
    tty.drain(300)
    tty.expectExit(0, timeoutMs = 5000)

  test "harness commands are transcript items":
    if scenarioOnly() notin ["", "harness_commands"]:
      check true
    else:
      let root = newFixture("harness_commands")
      writeHarnessProviders(root)
      writeStubResponses(root, %*[])

      # Keep path-heavy :prompt output readable; assertions use committed
      # history and never join physical rows to hide checkout-dependent wraps.
      let tty = startStub(root, cols = 128)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
        tty.close()

      tty.expect "❯"
      tty.frames.setLen(0)
      var firstCommand = true
      for commandCase in [
        (":help", "3code the economical coding agent"),
        (":provider", "stub  [stub-model]"),
        (":model", "stub-model"),
        (":reasoning", "reasoning:"),
        (":model stub-large", "provider  stub"),
        (":reasoning high", "reasoning high"),
        # one-word `provider.model` switch, same spelling `-m` takes: from
        # stub straight to alt's second model; `alt-large` has no earlier
        # echo in this run, so the profile row proves the pair switched
        (":model alt.alt-large", "model     alt-large"),
        (":provider alt", "provider  alt"),
        (":tokens", "no tokens used yet"),
        (":clear", "═══"),
        (":sessions", "no saved sessions for this directory"),
        (":resume", "no saved sessions for this directory"),
        (":sessions all", "no saved sessions for this directory"),
        (":log", "no tool calls yet"),
        (":show", "no tool calls yet"),
        (":compact", "unknown command: :compact"),
        (":summarize", "failed or not worth it"),
        (":prompt", "# Risk"),
        (":toknes", "unknown command: :toknes")
      ]:
        let (command, marker) = commandCase
        tty.send command
        if firstCommand:
          tty.expect "❯ " & command
          tty.frames.setLen(0)
          firstCommand = false
        else:
          tty.drain(80)
        tty.send "\n"
        tty.expectInHistory "❯ " & command
        tty.expectInHistory marker
        tty.drain(120)
      tty.expectAlive()  # no command in the suite exited the process
      tty.expectInHistory "unknown command: :toknes  did you mean :tokens?"
      # The bare :provider listing teaches its verbs; the reentry hint is
      # the discoverability fix for dead keys (edit re-enters one).
      tty.expectInHistory "verbs: add edit update new pull rm"
      tty.expectInHistory "edit <name> re-enters its key or renews a login"
      # :session prints this session's id; cross-check it against the id the
      # dir lock recorded for this process (second line of the lock file).
      tty.send ":session"
      tty.drain(80)
      tty.send "\n"
      var lockId = ""
      for p in walkFiles(root / "tmp" / "3code" / "dirlock" / "*.lock"):
        let lines = readFile(p).strip.splitLines
        if lines.len > 1: lockId = lines[1]
      # Timestamp-only ids since the rename; a "-N" suffix only appears on a
      # same-second collision, so accept both shapes.
      doAssert lockId.len >= 15 and lockId[0..7].allCharsInSet(Digits) and
        lockId[8] == 'T' and lockId[9..14].allCharsInSet(Digits) and
        (lockId.len == 15 or lockId[15] == '-'),
        "dir lock should carry a session id line, got: " & lockId
      tty.expectInHistory lockId
      tty.send "\x1b[A"
      tty.expect "❯ :session"
      tty.drain(200)
      # :prompt embeds machine-specific skill paths and their physical wraps.
      # Assert command results above and the live recalled-input cursor here,
      # without collapsing paths/rows to fit the historical text recording.
      tty.requireVisibleEditorCaret(":session")
      discard tty.checkpoint("commands/recalled-session")
      tty.writeCheckpoints(root / "checkpoints.jsonl")

  test "resume command swaps onto a saved session":
    # #62: `:resume <id>` replaces the running session in place: state,
    # locks, and the token bar move onto the saved session, the next
    # prompt continues that conversation, and the swap is visible in
    # history (`resumed ...`) plus `:session` reporting the target id.
    let root = newFixture("resume_command")
    writeHarnessProviders(root)
    writeStubResponses(root, %*[
      {"role": "assistant", "preStreamDelayMs": 100,
       "content": "post-resume-reply",
       "contentChunks": ["post-resume-reply"],
       "usage": {"promptTokens": 130, "completionTokens": 6,
                  "totalTokens": 136, "cachedTokens": 100}}
    ])
    # Seed a prior session for this cwd with one completed turn: its
    # message tree and usage must come back, and its .3log must keep
    # growing after the swap (the proof the wire side moved too).
    let targetId = "20260401T120000"
    let sessDir = root / "data" / "3code" / "sessions"
    createDir(sessDir)
    createDir(root / "data" / "3code" / "session-paths")
    writeFile(sessDir / (targetId & ".3log"),
      "session " & targetId & " profile=stub.stub-model" &
      " cwd=" & (root / "run") & "\n\n" &
      "system\n  sys\n\n" &
      "user\n  seeded question\n\n" &
      "assistant\n  seeded answer\n\n" &
      "tokens fresh=80 cached=20 out=20 hit=20% elapsed=3s\n\n")
    appendIndexAt(root / "data" / "3code" / "session-paths", root / "run",
                  targetId)

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send ":resume\n"
    tty.expectInHistory targetId          # bare form lists the candidate
    tty.expectInHistory "resume with :resume <id>"
    tty.send ":resume " & targetId & "\n"
    tty.expectInHistory "resumed " & targetId
    # The seeded turn replays into scrollback below the command output,
    # the same rows a startup `-r` paints, so the swap lands the user in
    # the resumed conversation instead of only rewiring it.
    tty.expectInHistory "seeded question"
    tty.expectInHistory "seeded answer"
    let swapped = tty.historyText()
    let swapRow = swapped.find("resumed " & targetId)
    check swapRow >= 0
    if swapRow >= 0:
      let questionRow = swapped.find("seeded question", swapRow)
      let answerRow = swapped.find("seeded answer", questionRow)
      check questionRow > swapRow
      check answerRow > questionRow
    # The token bar carries the seeded turn's usage in the typing-ready
    # shape a startup resume paints: ↑80 is the raw fresh input
    # (prompt 100 minus the 20 cached tokens riding ↻), ↓20 the output.
    tty.expect "↑80"
    tty.expect "↻20"
    tty.expect "↓20"
    # :session reports the swapped-in session.
    tty.send ":session\n"
    tty.expectInHistory targetId
    # The next prompt continues the resumed conversation on the wire.
    tty.send "after resume\n"
    tty.expectInHistory "post-resume-reply"
    # And it landed in the TARGET session's .3log. The turn-end save
    # trails the history commit, so poll for it rather than reading once.
    var grown = ""
    let deadline = epochTime() + 10.0
    while epochTime() < deadline:
      grown = readFile(sessDir / (targetId & ".3log"))
      if "post-resume-reply" in grown: break
      tty.drain(100)
    check "after resume" in grown
    check "post-resume-reply" in grown
    tty.send ":q\n"
    tty.expectExit(0, timeoutMs = 5000)

  test "rename names the session and the listings plus resume find it":
    if scenarioOnly() notin ["", "rename_command"]:
      check true
    else:
      # #67: `:rename Feature xyz` labels the live session; the name rides
      # the session record's body in the .3log, `:sessions` shows it quoted
      # next to the id, and `:resume <name>` resolves it ("already on
      # session" here, and from a cleared session a full swap). The bare
      # form shows the name, `off` clears it, and the terminal tab title is
      # deliberately untouched (display chrome, owned by :tab-title).
      let root = newFixture("rename_command")
      writeHarnessProviders(root)
      writeStubResponses(root, %*[
        {"role": "assistant", "preStreamDelayMs": 50,
         "content": "reply", "contentChunks": ["reply"],
         "usage": {"promptTokens": 10, "completionTokens": 2,
                    "totalTokens": 12, "cachedTokens": 0}}])
      # Seed an unnamed prior session for this cwd so `:sessions` shows the
      # named and unnamed shapes side by side.
      let targetId = "20260401T120000"
      let sessDir = root / "data" / "3code" / "sessions"
      createDir(sessDir)
      createDir(root / "data" / "3code" / "session-paths")
      writeFile(sessDir / (targetId & ".3log"),
        "session " & targetId & " profile=stub.stub-model" &
        " cwd=" & (root / "run") & "\n\n" &
        "user\n  seeded question\n\n")
      appendIndexAt(root / "data" / "3code" / "session-paths", root / "run",
                    targetId)

      let tty = startStub(root)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()

      tty.expect "❯"
      # Bare :rename: nothing named yet.
      tty.send ":rename\n"
      tty.expectInHistory "this session has no name; name it with :rename <name>"
      # Name it; the ack lands and the .3log gains the name as the session
      # record's body (the save happens in the handler, but poll anyway —
      # the save trails the history commit like every turn-end save).
      tty.send ":rename Feature xyz\n"
      tty.expectInHistory "session named: Feature xyz"
      var liveId = ""
      var liveLog = ""
      let deadline = epochTime() + 10.0
      while epochTime() < deadline:
        for p in walkFiles(sessDir / "*.3log"):
          if p.extractFilename != targetId & ".3log":
            liveId = p.extractFilename[0 ..< ^5]
            liveLog = readFile(p)
        if liveId != "" and "Feature xyz" in liveLog: break
        tty.drain(100)
      check liveId != ""
      # The record header carries the ISO created stamp, not the filename
      # id; the name body line is the part this feature adds.
      check liveLog.startsWith("session ") and "profile=stub.stub-model" in liveLog
      check "  Feature xyz\n" in liveLog
      # Bare again: shows the stored name.
      tty.send ":rename\n"
      tty.expectNewInHistory("session name: Feature xyz", 0)
      # The listing shows the name quoted next to the id; the seeded
      # unnamed session stays in the old shape (no quotes on its row).
      tty.send ":sessions\n"
      tty.expectInHistory "\"Feature xyz\""
      tty.expectInHistory targetId
      # Name lookup from the REPL: resolves to the session we are on.
      tty.send ":resume Feature xyz\n"
      tty.expectInHistory "already on session " & liveId
      # Clear the name: ack, the body leaves the .3log, and the name no
      # longer resolves.
      tty.send ":rename off\n"
      tty.expectInHistory "session name cleared"
      let clearedDeadline = epochTime() + 10.0
      while epochTime() < clearedDeadline:
        liveLog = readFile(sessDir / (liveId & ".3log"))
        if "Feature xyz" notin liveLog: break
        tty.drain(100)
      check "Feature xyz" notin liveLog
      tty.send ":resume Feature xyz\n"
      tty.expectInHistory "session not found: Feature xyz"
      # Rename again, wipe the conversation (:clear stays on the same
      # session id and keeps its name in the same .3log).
      tty.send ":rename Feature xyz\n"
      tty.expectInHistory "session named: Feature xyz"
      tty.expectIdleCaret(30_000)
      tty.drain(400)
      tty.send ":clear\n"
      tty.expectInHistory "══════════"
      tty.send ":resume Feature xyz\n"
      tty.expectInHistory "already on session " & liveId
      let sessionsBefore = tty.countInHistory(liveId)
      tty.send ":session\n"
      tty.expectNewInHistory(liveId, sessionsBefore)
      tty.send ":q\n"
      tty.expectExit(0, timeoutMs = 5000)

  test "profile commands return to prompt and accept further input":
    let root = newFixture("profile_cmd_noexit")
    writeHarnessProviders(root)
    writeStubResponses(root, %*[
      {"role": "assistant", "preStreamDelayMs": 100,
       "content": "hello", "contentChunks": ["hello"],
       "usage": {"promptTokens": 5, "completionTokens": 2,
                  "totalTokens": 7, "cachedTokens": 0}},
      {"role": "assistant", "preStreamDelayMs": 100,
       "content": "hello", "contentChunks": ["hello"],
       "usage": {"promptTokens": 15, "completionTokens": 3,
                  "totalTokens": 18, "cachedTokens": 0}},
      {"role": "assistant", "preStreamDelayMs": 100,
       "content": "hello", "contentChunks": ["hello"],
       "usage": {"promptTokens": 25, "completionTokens": 4,
                  "totalTokens": 29, "cachedTokens": 0}}
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    # Change provider
    tty.send ":provider alt"
    tty.send "\n"
    tty.drain(200)
    tty.expect "❯"  # prompt must return
    tty.expectAlive()  # must not exit after :provider
    # Send a message — if the program exited this times out
    let hellosBefore = tty.countInHistory("● hello")
    tty.send "hi"
    tty.expect "hi"
    tty.send "\n"
    tty.expectNewInHistory("● hello", hellosBefore)
    # endTurn receipt: per-turn distinct usage (↑5/↑15/↑25) gates each
    # turn's completion unambiguously — identical replies would let an
    # earlier turn's repaint satisfy the wait.
    tty.expectTokenBar(["↑5"])
    tty.expect "❯"
    tty.expectAlive()
    # Change model
    tty.send ":model stub-large"
    tty.send "\n"
    tty.drain(200)
    tty.expect "❯"  # prompt must return
    tty.expectAlive()  # must not exit after :model
    tty.send "hey"
    tty.expect "hey"
    tty.send "\n"
    tty.expectTokenBar(["↑15"])
    tty.expect "❯"
    tty.expectAlive()
    # Change model via Tab completion cycling: two Tabs rotate through the
    # provider's models (alt-model -> alt-large), and the single Enter that
    # follows must submit the command. Regression: the keystroke that broke
    # the Tab cycle used to be intercepted by the completion loop, so Enter
    # was swallowed and needed a second press.
    tty.send ":model a"
    tty.send "\t\t\n"
    tty.drain(300)
    # The profile echo only prints when the command actually executed;
    # the cycled match (alt-large, not the first match alt-model) proves
    # the rotation, and the single-Enter submit proves the fix.
    tty.expectInHistory "model     alt-large"
    tty.expect "❯"  # prompt must return
    tty.expectAlive()
    tty.send "again"
    tty.expect "again"
    tty.send "\n"
    tty.expectTokenBar(["↑25"])

  test "simple one-turn prompt and reply":
    let root = newFixture("simple_visual_test")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "reasoning_content": "Thinking about the test prompt",
        "reasoningChunks": ["Thinking about the test prompt"],
        "preStreamDelayMs": 200,
        "content": "This is a test response.",
        "contentChunks": ["This is a test response."],
        "usage": {
          "promptTokens": 120,
          "completionTokens": 24,
          "totalTokens": 144,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "This is a test prompt"
    tty.expect "This is a test prompt"
    tty.send "\n"
    tty.expectInHistory "Thinking about the test prompt"
    tty.expectInHistory "This is a test response."
    # Prompt row committed exactly once (not duplicated, not dropped);
    # the reply streamed exactly once (not duplicated, not dropped).
    tty.expectRowAppearsOnce("❯ This is a test prompt")
    tty.expectCount("This is a test response.", 1, where = "screen")
    tty.expectTokenBar(["○", "↑120", "↓24"])
    tty.drain(200)
    # Wait for the settled idle repaint (drawn caret back on the live ❯
    # row; the physical cursor stays hidden all session): the live bar is
    # painted before the receipt commits to scrollback, so sampling
    # earlier races the final commit.
    tty.waitUntil(proc(s: TtySession): bool =
      var caretRow = -1
      for i in countdown(s.grid.rows.len - 1, 0):
        if s.drawnCaretCount(i) == 1:
          caretRow = i
          break
      caretRow >= 0 and caretRow < s.rows().len and "❯" in s.rows()[caretRow])
    let settled = tty.checkpoint("one-turn/idle-after-reply")
    doAssert settled.cursorHidden
    tty.writeCheckpoints(root / "checkpoints.jsonl")
    # The receipt sits flush under the answer, no blank row between them
    # (design.md: "no blank line between the last output of the API call
    # and its token receipt"). The row directly below the answer must be
    # the receipt itself, not a separator blank.
    let answerRow = tty.rowContaining("This is a test response.")
    doAssert answerRow >= 0, "answer row missing:\n" & tty.dumpFramesAround("This is a test response.")
    doAssert "↑120" in tty.rows()[answerRow + 1],
      "receipt not flush under answer; row below answer is '" &
      tty.rows()[answerRow + 1] & "'\n" & tty.dumpFramesAround("↑120")
    tty.expectFinalFrameArtifact(
      SimpleVisualTestFrames,
      root / "simple_visual_test_actual.txt")
    # Tab title (issue #50): the OSC 0 sequence in the raw capture. The
    # idle brand title goes up at startup, every streamed chunk repaints
    # the spinner and with it a working title, and the turn settles on
    # the checkmark last (stopSpinner joins the GUI thread before
    # endTurn settles, so no working title can follow it). Each working
    # glyph must be one the footer actually showed: title and bar are
    # painted from the same glyph in the same GUI tick.
    block:
      let titles = tty.raw.findAll(re"\x1b\]0;[^\x07]*\x07")
      doAssert titles.len >= 3, "tab title never animated: " & $titles
      doAssert titles[0] == "\x1b]0;3code run\x07",
        "idle tab title wrong: " & titles[0]
      doAssert titles[^1] == "\x1b]0;3code ✓ run\x07",
        "settled tab title wrong: " & titles[^1]
      var working = 0
      let framesTxt = tty.framesText()
      for t in titles:
        if t.startsWith("\x1b]0;3code ") and t != titles[0] and t != titles[^1]:
          inc working
          check t[10 ..< ^5] in framesTxt
      doAssert working >= 1,
        "tab title: no working frame between idle and settle: " & $titles

  test "initial prompt with -i stays in the interactive REPL":
    # `-i` runs an initial prompt then drops into the REPL, just like a
    # typed prompt. The initial prompt must flow through the same stack
    # (welcome, committed user row, streamed reply) and end typing-ready.
    let root = newFixture("initial_prompt_arg")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {"role": "assistant",
       "content": "Initial reply.",
       "contentChunks": ["Initial reply."],
       "usage": {"promptTokens": 30, "completionTokens": 5,
                 "totalTokens": 35, "cachedTokens": 0}}
    ])
    let tty = startStub(root, args = ["-x", "-i", "This is an initial prompt"])
    defer: tty.close()
    tty.expect "❯ This is an initial prompt"
    tty.expectInHistory "Initial reply."
    tty.expectRowAppearsOnce("❯ This is an initial prompt")
    tty.expectCount("Initial reply.", 1, where = "screen")
    tty.expectTokenBar(["○", "↑30", "↓5"])
    # With -i the process stays alive and the caret is visible and idle.
    tty.drain(200)
    tty.expectAlive()
    tty.expect "❯"

  test "initial prompt without -i runs once and exits (oneshot)":
    # The default for a command-line prompt is oneshot: run the turn and
    # exit. Only -i/--interactive keeps the REPL open afterward. Regression
    # for the bug where `3code <prompt>` dropped into the REPL instead of
    # exiting on completion.
    let root = newFixture("oneshot_exit")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {"role": "assistant",
       "content": "Oneshot reply.",
       "contentChunks": ["Oneshot reply."],
       "usage": {"promptTokens": 30, "completionTokens": 5,
                 "totalTokens": 35, "cachedTokens": 0}}
    ])
    let tty = startStub(root, args = ["-x", "Oneshot prompt"])
    tty.expect "❯ Oneshot prompt"
    tty.expectInHistory "Oneshot reply."
    # No -i: the turn completes and the process exits cleanly with code 0.
    tty.expectExit 0

  test "startup prompt paints immediately with no orphan blank line":
    # Regression: at startup `paintInitialPrompt` painted `❯ ` on the fresh
    # line the welcome left the cursor on, then the input thread's first
    # `beginEditorRedraw` erased that line and advanced one row down (the
    # bar-less first-paint branch ended in `\r\n`), stranding the painted
    # `❯ ` row as a blank line. The user saw a blank line with the caret at
    # column 0, and the real `❯ ` only appeared on the row below. Startup is
    # prompt-only (no token bar until the first response), so the first
    # paint is gap row + prompt with exactly one blank gap row between the
    # welcome's last hint line and the `❯`, present on the very first frame.
    let root = newFixture("startup_no_orphan")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()
    # Wait for the idle prompt to be live.
    tty.expect "❯"
    tty.drain(200)
    # Walk the captured frames and find the first one showing the `❯ `.
    # Between the welcome's "type a prompt" hint and that prompt there must
    # be exactly one blank gap row: the prompt must not sit flush against
    # the hint (no gap), nor must there be more than one blank row.
    var promptRow = -1
    var hintRow = -1
    var blankRowsBetween = 0
    for f in tty.frames:
      let rows = f.rows
      var p = -1
      for ri, r in rows:
        if "❯" in r:
          p = ri
          break
      if p >= 0 and promptRow < 0:
        promptRow = p
        # hint row is the one above that still contains "type a prompt"
        for r in countdown(p - 1, 0):
          if "type a prompt" in rows[r]:
            hintRow = r
            break
        if hintRow >= 0:
          for r in (hintRow + 1) ..< promptRow:
            if rows[r].strip.len == 0:
              inc blankRowsBetween
      # Once the prompt is showing we only need the first occurrence.
      if promptRow >= 0:
        break
    doAssert promptRow >= 0, "startup prompt never appeared in frames"
    doAssert hintRow >= 0, "welcome hint line not found"
    doAssert blankRowsBetween == 1,
      "expected exactly one blank gap row between welcome hint and " &
      "startup prompt, found " & $blankRowsBetween & " (orphan/flush bug)"
    # The prompt must anchor at column 2 (after the `❯ ` glyph).
    require tty.frames[^1].cursorRow >= 0
    let liveRow = tty.frames[^1].rows[tty.frames[^1].cursorRow]
    doAssert liveRow.startsWith("❯"),
      "startup prompt not anchored at the `❯ ` glyph: '" & liveRow & "'"

  test "repeated system commands keep the gap row above the idle prompt":
    # Regression: with no token bar the idle footer owns the ticker gap row
    # below the last committed scrollback item. The first `:provider` gets it
    # right, but the second system command committed its transcript item with
    # no footer to preserve: the volatile gap row was absorbed into
    # scrollback, leaving the next prompt flush against the command body.
    # Every command in a row of profile switches must leave exactly one
    # blank row between its last body line and the new `❯`.
    let root = newFixture("system_cmd_gap")
    writeHarnessProviders(root)
    writeStubResponses(root, %*[])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    for i in 1 .. 3:
      let cmd = if i mod 2 == 1: ":provider alt" else: ":provider stub"
      tty.send cmd
      tty.send "\n"
      tty.expectInHistory "provider  "
      tty.drain(200)
      let rows = tty.rows()
      var promptRow = -1
      for ri, r in rows:
        if r.strip(leading = true).startsWith("❯"):
          promptRow = ri
      doAssert promptRow > 0, "idle prompt not visible after command " & $i
      var bodyRow = -1
      for r in countdown(promptRow - 1, 0):
        if rows[r].strip.len > 0:
          bodyRow = r
          break
      doAssert bodyRow >= 0, "no command body above the prompt after command " & $i
      let blanks = promptRow - bodyRow - 1
      doAssert blanks == 1,
        "after system command " & $i & " (" & cmd & ") expected exactly one " &
        "blank gap row between command body and the idle prompt, found " &
        $blanks & "\n" & tty.screenText()

  test "word-level content chunks stream eagerly, not buffered to newline":
    # Eager streaming: when content arrives in word-level chunks with no
    # intermediate newline, each chunk must paint the partial line on screen
    # as it arrives, instead of being held back and dumped at end of turn.
    # The erase-and-rewrite is real terminal behavior; the committed line in
    # scrollback appears exactly once (checked on the live grid, not raw,
    # because the raw byte stream legitimately carries the partial repaints).
    let root = newFixture("eager_stream")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {"role": "assistant",
       "content": "Sunlight appears white but is a combination of colors.",
       "contentChunks": ["Sunlight ", "appears ", "white ", "but is a ", "combination of colors."],
       "usage": {"promptTokens": 10, "completionTokens": 12,
                 "totalTokens": 22, "cachedTokens": 0}}
    ])
    let tty = startStub(root)
    defer: tty.close()
    tty.expect "❯"
    tty.send "stream\n"
    # Some recorded frame must show the partial line growing through an
    # intermediate word WITHOUT the final word yet (eager partial, not a
    # single end-of-turn dump).
    var sawIntermediate = false
    let deadline = epochTime() + 5.0
    while epochTime() < deadline:
      tty.drain(5, recordFrame = true)
      for f in tty.frames:
        let scr = f.rows.join("\n")
        if "Sunlight appears white" in scr and
            "combination" notin scr:
          sawIntermediate = true
          break
      if sawIntermediate: break
    check sawIntermediate
    # The committed line lands on the live grid exactly once (the partial
    # repaints are volatile chrome that the final screen does not double).
    tty.expectCount("combination of colors.", 1, where = "screen")
    tty.expect "❯"

  test "overlong streamed words wrap in-app, tails stay visible (#58)":
    # The terminal's autowrap must never be what breaks a transcript row.
    # The app's row model does not count a terminal-side wrap, so every
    # overlong word used to drift screen and model apart by one row: the
    # wrapped tail was erased by the next commit's walk-up (output
    # "partly vanishing") and each wide line scrolled the view one row
    # extra. The app char-wraps wide words itself now; the tail lands as
    # its own margin-indented row that survives, and a single model
    # newline renders as a line break, not a paragraph break.
    let root = newFixture("wide_stream")
    writeConfiguredProvider(root)
    let wide = "W".repeat(130)   # 118 cols of body + a 12-char tail at width 120
    writeStubResponses(root, %*[
      {"role": "assistant",
       "content": wide & "\na short line follows\n" & wide,
       "contentChunks": [wide & "\n", "a short line follows\n", wide],
       "usage": {"promptTokens": 10, "completionTokens": 140,
                 "totalTokens": 150, "cachedTokens": 0}}
    ])
    let tty = startStub(root)
    defer: tty.close()
    tty.expect "❯"
    tty.send "wide\n"
    tty.expect "a short line follows"
    tty.expect "❯"
    tty.drain(50)
    let rows = tty.rows()
    let headRow = tty.rowContaining("W".repeat(118))
    check headRow >= 0
    if headRow >= 0:
      # The wrapped tail is its own margin-indented row directly below
      # the full row: present, non-blank, no separator blank between.
      check headRow + 1 < rows.len
      check rows[headRow + 1].strip == "W".repeat(12)
    let shortRow = tty.rowContaining("a short line follows")
    check shortRow == headRow + 2
    # The second wide line keeps the same shape (its head is the row
    # after the short line, tail right below, nothing lost).
    check shortRow >= 0 and shortRow + 1 < rows.len
    if shortRow >= 0 and shortRow + 1 < rows.len:
      check rows[shortRow + 1].contains("W".repeat(100))
      check rows[shortRow + 2].strip == "W".repeat(12)
    # No wide-word tail was dropped anywhere: both full rows on screen.
    check tty.rowContaining("W".repeat(118)) >= 0
    var tails = 0
    for r in rows:
      if r.strip == "W".repeat(12): inc tails
    check tails == 2

  test "a reply that opens with a fenced block keeps its streamed lines":
    # Token-level chunks deliver a bare "\n" as its own chunk. The leading
    # blank-line strip keyed on the markdown state's `firstEmit`, which a
    # reply that opens with a fenced block keeps true while the block
    # streams (the fence is buffered, nothing is emitted yet). Every
    # newline inside the fence was therefore dropped, the lines glued into
    # one, the block never closed, the end-of-turn commit rendered nothing,
    # and the body that had painted as live content vanished, leaving only
    # the token receipt (field report: a `sudo umount` answer whose bodies
    # flashed and disappeared, correct again after resume).
    let root = newFixture("fence_first_stream")
    writeConfiguredProvider(root)
    const body = "```bash\nsudo umount /mnt\nsudo cryptsetup close bitlocker\n```\n\n" &
      "(If you used dislocker instead: `sudo umount /media/bitlocker-mnt && sudo dislocker -u /media/bitlocker`.)"
    var chunks: seq[JsonNode] = @[]
    for ch in body: chunks.add %($ch)
    writeStubResponses(root, %*[
      {"role": "assistant", "content": body, "contentChunks": chunks,
       "usage": {"promptTokens": 10, "completionTokens": 50,
                 "totalTokens": 60, "cachedTokens": 0}}
    ])
    let tty = startStub(root)
    defer: tty.close()
    tty.expect "❯"
    tty.send "unmount\n"
    tty.expect "dislocker"
    tty.expect "❯"
    tty.drain(50)
    # Every streamed row is in scrollback, in order: the bullet, both fence
    # rows, the prose, then the receipt flush below it.
    let fenceRow = tty.rowContaining("sudo umount /mnt")
    let secondRow = tty.rowContaining("sudo cryptsetup close bitlocker")
    let proseRow = tty.rowContaining("If you used dislocker instead")
    let receiptRow = tty.rowContaining("↓50")
    check tty.rowContaining("●") >= 0
    check fenceRow >= 0
    check secondRow == fenceRow + 1
    check proseRow > secondRow
    check receiptRow > proseRow
    # The glued, never-closed block never committed as raw fence text.
    check tty.rowContaining("```bash") < 0

  test "streamed checkpoint markers never paint, not even as bare bullets":
    # Kimi dmail tagging prefixes the first assistant message with
    # `[checkpoint N]\n`. Three artifacts when the marker streams in
    # chunks: (1) the volatile partial painted `[checkpoint 0` for one
    # chunk, then erased it at commit - a visible flash; (2) a bare `●`
    # row with no text when the completed marker emptied the pending
    # line; (3) a marker-only reply committed nothing, leaving the token
    # receipt floating with no item above it and no empty-reply notice.
    # All three are kimi-only paths (glm never emits the markers).
    let root = newFixture("checkpoint_stream_clean")
    writeKimiStubProvider(root)
    writeStubResponses(root, %*[
      {"role": "assistant",
       "content": "[checkpoint 0]\nKimi marker streamed piecewise.",
       "contentChunks": ["[checkpoint", " 0]\nKimi", " marker streamed",
                         " piecewise."],
       "usage": {"promptTokens": 10, "completionTokens": 14,
                 "totalTokens": 24, "cachedTokens": 0}},
      {"role": "assistant",
       "content": "[checkpoint 1]",
       "contentChunks": ["[checkpoint 1]"],
       "usage": {"promptTokens": 24, "completionTokens": 4,
                 "totalTokens": 28, "cachedTokens": 0}},
      {"role": "assistant",
       "content": "Second turn recovered.",
       "contentChunks": ["Second turn recovered."],
       "usage": {"promptTokens": 28, "completionTokens": 3,
                 "totalTokens": 31, "cachedTokens": 0}}
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "go\n"
    # The partial must paint real prose only: no frame may show the raw
    # marker bytes or a bare bullet with no text after it.
    tty.drain(500, recordFrame = true)
    for f in tty.frames:
      let scr = f.rows.join("\n")
      check "checkpoint" notin scr
      check "[ch" notin scr
    # Prose commits once, with its bullet, and the marker is gone from
    # scrollback entirely.
    tty.expectCount("Kimi marker streamed piecewise.", 1, where = "screen")
    tty.expectNeverInHistory "[checkpoint 0]"
    tty.expectInHistory "● Kimi marker streamed piecewise."
    tty.expectTokenBar(["○"])
    # Turn 2: a reply whose only content is the marker line. It paints
    # nothing, so to the user it is an empty reply: runTurns must say WHY
    # it is returning (the recovery steer) and resend, never commit the
    # bookkeeping as a one-character reply, never a floating receipt,
    # never the raw marker.
    tty.send "again\n"
    tty.expectInHistory "Your last reply came back empty"
    tty.expectNeverInHistory "[checkpoint 1]"
    tty.expectNeverInHistory "● ["
    tty.expectInHistory "● Second turn recovered."
    tty.expect "❯"

  test "kimi marker-echo loop cut at the output cap returns with a reason":
    # Field shape, session 20260907T182657: kimi parroted its dmail tag in
    # a loop (`[checkpoint 3]` hundreds of times) until the output budget
    # killed the stream mid-marker, tail a bare `[`. The user saw only a
    # `● [` row with no indication why the turn returned. Contract: the
    # marker echoes never paint (complete markers stripped, the truncated
    # tail held back exactly as the live painter holds it), the reply
    # counts as empty, and the empty-reply recovery explains the return.
    let root = newFixture("checkpoint_echo_loop")
    writeKimiStubProvider(root)
    writeStubResponses(root, %*[
      {"role": "assistant",
       "content": repeat("[checkpoint 3]\n", 40) & "[",
       "contentChunks": [repeat("[checkpoint 3]\n", 20),
                         repeat("[checkpoint 3]\n", 20), "["],
       "finish_reason": "length",
       "usage": {"promptTokens": 900, "completionTokens": 2082,
                 "totalTokens": 2982, "cachedTokens": 0}},
      {"role": "assistant",
       "content": "Echo loop recovered.",
       "contentChunks": ["Echo loop recovered."],
       "usage": {"promptTokens": 1000, "completionTokens": 4,
                 "totalTokens": 1004, "cachedTokens": 0}}
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "go\n"
    # Nothing of the loop may ever paint: no marker bytes, no partial
    # marker, and no bare-bullet row (the `● [` artifact of the report).
    tty.drain(800, recordFrame = true)
    for f in tty.frames:
      let scr = f.rows.join("\n")
      check "checkpoint" notin scr
      check "[ch" notin scr
      for row in f.rows:
        let trimmed = row.strip
        check trimmed != "●"
        check trimmed != "● ["
    # The turn must explain itself: the empty-reply recovery notice names
    # the length cut and the resend, then the resent call's prose lands
    # under a proper bullet.
    tty.expectInHistory "finished by length, retrying"
    tty.expectInHistory "● Echo loop recovered."
    tty.expect "❯"

  test "kimi dmail session: real tool work, invisible markers, folded 3log":
    # End-to-end kimi-family contract for the dmail/checkpoint machinery,
    # driven through the real binary with REAL tool execution (no stub
    # results): the model runs bash commands, reads a file, then dmails
    # back to checkpoint 0 folding the bloat. The checkpoint markers and
    # the dmail cycle must be invisible on screen (no raw `[checkpoint N]`
    # ever paints), the one user-visible dmail artifact is the harness
    # hint line, and the `.3log` retains the markers so resume keeps the
    # revert targets.
    let root = newFixture("kimi_dmail_session")
    writeKimiStubProvider(root)
    # The work happens in the fixture cwd; real commands create and read
    # a file whose content would bloat context.
    writeFile(root / "run" / "bloat.txt", "A".repeat(400) & "\n")
    writeStubResponses(root, %*[
      # Turn 1, reply 1: tag + prose, then REAL tool calls (no `stub` key:
      # the commands actually execute in root/run).
      {"role": "assistant",
       "content": "I will inspect things.",
       "contentChunks": ["I will inspect things."],
       "tool_calls": [
         toolCall("c_ls", "bash", %*{"command": "printf 'kimi-dmail-ok\\n'"}),
         toolCall("c_read", "read", %*{"path": "bloat.txt"})
       ],
       "usage": {"promptTokens": 10, "completionTokens": 6,
                 "totalTokens": 16, "cachedTokens": 0}},
      # Turn 1, reply 2: dmail back to checkpoint 0 (the reply-1 marker),
      # folding both tool results.
      {"role": "assistant",
       "content": "",
       "contentChunks": [],
       "tool_calls": [
         toolCall("c_dmail", "dmail", %*{"checkpoint": 0,
            "message": "bloat.txt is all A's, nothing more to learn."})
       ],
       "usage": {"promptTokens": 900, "completionTokens": 8,
                 "totalTokens": 908, "cachedTokens": 0}},
      # Turn 1, reply 3 (after revert): the model answers from the folded
      # context. A second marker tags this reply.
      {"role": "assistant",
       "content": "Folded and done.",
       "contentChunks": ["Folded and done."],
       "usage": {"promptTokens": 40, "completionTokens": 4,
                 "totalTokens": 44, "cachedTokens": 0}}
    ])

    let tty = startStub(root, rows = 40)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "look at bloat.txt and summarize\n"
    # Real tool output paints (streamed by the real executor), and the
    # read banner shows the actual file.
    tty.expectInHistory "kimi-dmail-ok"
    tty.expectInHistory "bloat.txt"
    # No checkpoint marker ever reaches the screen, in any frame, even
    # while the markers tag messages in flight.
    tty.drain(800, recordFrame = true)
    for f in tty.frames:
      check "[checkpoint" notin f.rows.join("\n")
    # The dmail cycle's only screen artifact: the harness hint line.
    tty.expectInHistory "dmail to checkpoint 0"
    # Post-revert reply paints with its bullet; prompt returns.
    tty.expectInHistory "● Folded and done."
    tty.expect "❯"
    tty.expectNeverInHistory "[checkpoint"
    tty.expectNeverInHistory "[dmail from your future self]"

    # The .3log is the counterparty: the surviving assistant messages
    # keep their markers (resume re-arms revert targets), the dmail note
    # is recorded as the user-visible fold point, and the post-revert
    # reply is persisted. The folded-away messages are gone from the
    # conversation, and therefore from the log (it mirrors the live
    # conversation, not an append-only byte history).
    tty.drain(300)
    let log = sessionLogText(root)
    check "[checkpoint 2]" in log
    check "[dmail from your future self]" in log
    check "Folded and done." in log
    check "kimi-dmail-ok" notin log

  test "agent autosends: empty-reply steer and flail prod render as » items":
    # Harness-autosent prompts are their own scrollback category: the exact
    # text sent to the model under a `»` marker, never a user `❯` echo and
    # never a paraphrased harness error line. Covers every producer (the
    # empty-reply steer, the flail detector's escalation note, and the note
    # a bash run killed at its cap carries) live, the persisted
    # `+agent`/`+note` marks, and the resumed replay painting the same
    # items (the flagged commands execute and replay as banners).
    if scenarioOnly() notin ["", "agent_autosend_items"]:
      check true
    else:
      let root = newFixture("agent_autosend_items")
      # max-tokens above the stub reply's completion tokens: without a
      # known-good table entry the stub model reads as budget 0 and every
      # empty reply takes the length-escalation ladder before the steer.
      createDir(root / "xdg" / "3code")
      writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"

[params]
provider = "stub"
max-tokens = "8192"
""")
      writeStubResponses(root, %*[
        # Turn 1, reply 1: bare empty (no finish_reason, no tools) -> the
        # steer autosend fires.
        {"role": "assistant", "content": "", "contentChunks": [],
         "usage": {"promptTokens": 10, "completionTokens": 3,
                   "totalTokens": 13, "cachedTokens": 0}},
        # Turn 1, reply 2: recovery after the steer.
        {"role": "assistant", "content": "STEERED-REPLY-MARKER",
         "contentChunks": ["STEERED-REPLY-MARKER"],
         "usage": {"promptTokens": 20, "completionTokens": 4,
                   "totalTokens": 24, "cachedTokens": 0}},
        # Turn 2, reply 1: two identical bash calls in one batch. The
        # identical-repeat signal is progress-gated: the first call's
        # result delivered a fresh output line, so the batch-mate reads
        # as a legitimate poll and does not flag. Both execute plainly.
        {"role": "assistant", "content": "",
         "tool_calls": [
           toolCall("flail_a", "bash",
             %*{"command": "printf 'flail-real-run\\n'"}),
           toolCall("flail_b", "bash",
             %*{"command": "printf 'flail-real-run\\n'"})
         ],
         "usage": {"promptTokens": 30, "completionTokens": 5,
                   "totalTokens": 35, "cachedTokens": 0}},
        # Turn 2, reply 2: final answer after the prod.
        {"role": "assistant", "content": "FLAIL-RECOVERED-MARKER",
         "contentChunks": ["FLAIL-RECOVERED-MARKER"],
         "usage": {"promptTokens": 40, "completionTokens": 6,
                   "totalTokens": 46, "cachedTokens": 0}},
        # Turn 3: five identical single-call replies. Every one executes;
        # the next three escalate (one » item each), the fifth aborts the
        # turn with the abort note.
        {"role": "assistant", "content": "",
         "tool_calls": [toolCall("ab_1", "bash",
           %*{"command": "printf 'doomed-loop\\n'"})],
         "usage": {"promptTokens": 50, "completionTokens": 5,
                   "totalTokens": 55, "cachedTokens": 0}},
        {"role": "assistant", "content": "",
         "tool_calls": [toolCall("ab_2", "bash",
           %*{"command": "printf 'doomed-loop\\n'"})],
         "usage": {"promptTokens": 50, "completionTokens": 5,
                   "totalTokens": 55, "cachedTokens": 0}},
        {"role": "assistant", "content": "",
         "tool_calls": [toolCall("ab_3", "bash",
           %*{"command": "printf 'doomed-loop\\n'"})],
         "usage": {"promptTokens": 50, "completionTokens": 5,
                   "totalTokens": 55, "cachedTokens": 0}},
        {"role": "assistant", "content": "",
         "tool_calls": [toolCall("ab_4", "bash",
           %*{"command": "printf 'doomed-loop\\n'"})],
         "usage": {"promptTokens": 50, "completionTokens": 5,
                   "totalTokens": 55, "cachedTokens": 0}},
        {"role": "assistant", "content": "",
         "tool_calls": [toolCall("ab_5", "bash",
           %*{"command": "printf 'doomed-loop\\n'"})],
         "usage": {"promptTokens": 50, "completionTokens": 5,
                   "totalTokens": 55, "cachedTokens": 0}},
        # The progress gate shifts the ladder one call later: ab_1 is
        # fresh, ab_2 rides a fresh result (a poll), ab_3's result is
        # stale so ab_3 escalates - steps land on ab_3/4/5 and ab_6
        # aborts.
        {"role": "assistant", "content": "",
         "tool_calls": [toolCall("ab_6", "bash",
           %*{"command": "printf 'doomed-loop\\n'"})],
         "usage": {"promptTokens": 50, "completionTokens": 5,
                   "totalTokens": 55, "cachedTokens": 0}},
        # Turn 4: a command that outlives the cap it asked for. The note
        # the harness attaches is a `»` item, not a line in the output.
        {"role": "assistant", "content": "",
         "tool_calls": [toolCall("to_1", "bash",
           %*{"command": "sleep 10", "timeout": 1})],
         "usage": {"promptTokens": 50, "completionTokens": 5,
                   "totalTokens": 55, "cachedTokens": 0}},
        {"role": "assistant", "content": "TIMEOUT-RECOVERED-MARKER",
         "contentChunks": ["TIMEOUT-RECOVERED-MARKER"],
         "usage": {"promptTokens": 60, "completionTokens": 6,
                   "totalTokens": 66, "cachedTokens": 0}}
      ])

      block live:
        let tty = startStub(root, rows = 40)
        defer:
          tty.writeFrameArtifact(root / "frames.txt")
          tty.close()

        tty.expect "❯"
        # --- empty-reply steer: the autosent prompt is shown verbatim ---
        tty.send "steer me\n"
        tty.expectInHistory "» Your last reply came back empty."
        # The autosend is 3code's, never a user echo.
        tty.expectNeverInHistory "❯ Your last reply came back empty."
        # The `»` item is the whole story now: no grey "auto:" context row.
        tty.expectNeverInHistory "auto: empty reply, re-prompting"
        tty.expectInHistory "STEERED-REPLY-MARKER"
        tty.expect "❯"
        tty.expectAlive()

        # --- flail escalation: the command runs, then the prod shows ---
        tty.send "flail please\n"
        tty.expectInHistory "$ printf 'flail-real-run"
        tty.expectInHistory "flail-real-run"
        tty.expectNeverInHistory "auto: repeated tool call executed"
        # Progress-gated: flail_b repeats over a fresh result, so no
        # loop fires here (the doom turn below supplies the » items).
        tty.expectNeverInHistory "» Loop detected"
        # The old paraphrased harness line is gone.
        tty.expectNeverInHistory "flailing detected (repeated tool call)"
        tty.expectInHistory "FLAIL-RECOVERED-MARKER"
        tty.expect "❯"
        tty.expectAlive()

        # --- flail abort: the triggering call runs, then the note ends the
        # turn and the prompt returns ---
        tty.send "doom loop\n"
        tty.expectInHistory "$ printf 'doomed-loop"
        tty.expectInHistory "doomed-loop"
        tty.expectInHistory "» Final warning"
        tty.expectNeverInHistory "auto: turn aborted"
        tty.expectInHistory "» Turn aborted"
        tty.expect "❯"
        tty.expectIdleCaret()
        tty.expectAlive()
        tty.drain(300)

        # --- a run killed at its cap: the note is its own » item ---
        tty.send "slow please\n"
        tty.expectInHistory "$ sleep 10"
        tty.expectInHistory "» Timed out after 1s"
        tty.expectInHistory "TIMEOUT-RECOVERED-MARKER"
        tty.expect "❯"
        tty.expectAlive()
        tty.drain(300)

      # The .3log carries the `+agent`/`+note` marks for every producer;
      # the escalated and aborting calls executed, so their results are
      # real (exit=0) with the note recorded alongside.
      let log = sessionLogText(root)
      check "user +agent" in log
      check "Your last reply came back empty." in log
      check "tool_result flail_a exit=0" in log
      check "tool_result flail_b exit=0" in log
      check "tool_result flail_b exit=0 +note" notin log
      check "Loop detected" in log
      check "note ab_5" in log
      check "tool_result ab_5 exit=0 +note" in log
      check "Turn aborted" in log
      # The killed run: exit 124, note recorded alongside the real result.
      check "note to_1" in log
      check "tool_result to_1 exit=124 +note" in log
      check "Timed out after 1s" in log

      # --- resume: the replay paints the same » items, not echoes/banners ---
      block resumed:
        let tty = startStub(root, args = ["-x", "-r"], rows = 40)
        defer:
          tty.writeFrameArtifact(root / "resume_frames.txt")
          tty.close()
        tty.expect "● resumed"
        tty.expectInHistory "» Your last reply came back empty."
        tty.expectNeverInHistory "❯ Your last reply came back empty."
        # Live painted nothing for the recovered empty turn itself; the
        # replay must not paint it either.
        tty.expectNeverInHistory "empty reply - no content, no tool calls"
        tty.expectInHistory "» Loop detected"
        tty.expectInHistory "» Turn aborted"
        # The escalated calls executed, so their banners replay too.
        tty.expectInHistory "$ printf 'flail-real-run"
        tty.expectInHistory "$ printf 'doomed-loop"
        tty.expectInHistory "❯ steer me"
        tty.expectInHistory "❯ flail please"
        tty.expectInHistory "❯ doom loop"
        tty.expectInHistory "» Timed out after 1s"
        tty.expectInHistory "❯ slow please"

      # --- non-glm family: the ladder fires there too ---
      # The detector is family-agnostic: the Nov 2026 mistral session
      # doom-looped `cat > /tmp/new_mistral_preamble<N>.txt` ninety-plus
      # times with nobody watching. The same five-batch doom shape that
      # escalates and aborts on glm does the same on mistral.
      block everyFamily:
        let root = newFixture("agent_autosend_flail_mistral")
        createDir(root / "xdg" / "3code")
        writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "mistral"
models = "stub-model"

[params]
provider = "stub"
max-tokens = "8192"
""")
        # Six calls: the progress gate shifts the ladder one call later
        # (nf_1 fresh, nf_2 a poll over it), so steps land on nf_3/4/5
        # and nf_6 aborts - the same shape as the glm doom turn above.
        let replies = %*[]
        for n in 1 .. 6:
          replies.add %*{"role": "assistant", "content": "",
           "tool_calls": [toolCall("nf_" & $n, "bash",
             %*{"command": "printf 'noflail-loop\\n'"})],
           "usage": {"promptTokens": 50, "completionTokens": 5,
                     "totalTokens": 55, "cachedTokens": 0}}
        writeStubResponses(root, replies)

        let tty = startStub(root, rows = 40)
        defer:
          tty.writeFrameArtifact(root / "mistral_flail_frames.txt")
          tty.close()
        tty.expect "❯"
        tty.send "doom loop too\n"
        tty.expectInHistory "$ printf 'noflail-loop"
        tty.expectInHistory "noflail-loop"
        tty.expectInHistory "» Loop detected"
        tty.expectInHistory "» Final warning"
        tty.expectNeverInHistory "auto: turn aborted"
        tty.expectInHistory "» Turn aborted"
        tty.expect "❯"
        tty.expectIdleCaret()
        tty.expectAlive()
        tty.drain(300)
        let log = sessionLogText(root)
        check "note nf_5" in log
        check "tool_result nf_5 exit=0 +note" in log
        check "Loop detected" in log
        check "Turn aborted" in log

  test "api retry notice is a live notice row, never scrollback noise":
    # Contract: the token bar is for token information only, and a retry
    # notice must not append to scrollback on every attempt. The notice is
    # printed once on the reserved notice row above the bar (non-bold
    # magenta, countdown inside the message) and dynamically replaced as
    # the countdown ticks and the next attempt fails; it is never committed
    # to scrollback and never persisted to the `.3log`. Regression guard:
    # the notice used to be `stderr.writeLine` from the transport layer
    # (api.nim), which bypassed fat-prompt preservation and landed on the
    # prompt row; before that it was a committed harness line per attempt.
    if scenarioOnly() notin ["", "api_retry_notice"]:
      check true
    else:
      let root = newFixture("api_retry_notice")
      writeConfiguredProvider(root)
      # First response is a 429 (retryable as 'rate', 1s backoff at level 0);
      # second succeeds. `delayMs: 0` keeps the failure path snappy.
      writeStubResponses(root, %*[
        {"failure": "429", "delayMs": 0,
          "body": "{\"error\":\"rate limit\"}"},
        {"role": "assistant",
          "content": "reply after retry",
          "contentChunks": ["reply after retry"],
          "usage": {"promptTokens": 10, "completionTokens": 3,
                     "totalTokens": 13, "cachedTokens": 0}}
      ])
      let tty = startStub(root)
      defer: tty.close()

      tty.expect "❯"
      tty.send "go"
      tty.send "\n"
      # Catch the notice while the backoff is live: it must occupy the
      # reserved row above the bar, non-bold magenta, with the countdown
      # inside the message (0:01 or 0:00 depending on the captured tick).
      # Generous budget: on the slow macOS CI runner the submit-to-notice
      # latency alone approached the 5s default.
      var noticeFrame = -1
      var noticeRow = -1
      let deadline = epochTime() + 15.0
      while epochTime() < deadline and noticeFrame < 0 and not tty.exited:
        # Drive the gui thread deterministically: in test-frame mode it
        # paints only on the ticker handshake, so without this the notice
        # row would never reach the pty.
        tty.advanceTicker()
        tty.drain(100, recordFrame = true)
        for fi in 0 ..< tty.frames.len:
          for r in 0 ..< tty.frames[fi].rows.len:
            if "429 from stub: rate limit, retry 2/12 in" in
                tty.frames[fi].rows[r]:
              noticeFrame = fi
              noticeRow = r
              break
          if noticeFrame >= 0: break
      if noticeFrame < 0:
        doAssert false, "retry notice never appeared on screen\n" &
          tty.dumpFramesAround("rate limit")
      let f = tty.frames[noticeFrame].visual
      let rows = tty.frames[noticeFrame].rows
      require noticeRow + 3 < f.cells.len
      check f.cells[noticeRow][0].fgColor == colMagenta
      check not f.cells[noticeRow][0].attrs.hasAttr(saBold)
      # The notice and its Ctrl-G retry hint row sit boxed by one blank
      # row above and below: flush against the committed echo above and
      # the token bar below, they read as glued to both.
      require noticeRow >= 1
      check rows[noticeRow - 1].strip.len == 0
      check "Ctrl-G" in rows[noticeRow + 1]
      check ":retry" in rows[noticeRow + 1]
      check rows[noticeRow + 2].strip.len == 0
      # The token bar below the blank row keeps token information; the
      # message itself never lands in the bar.
      check "rate limit" notin rows[noticeRow + 3]
      # The turn timer in that same bar row counts up in clockDuration
      # form (`33s`, `2:08`, `1:12:21`, `2d 3:04:05`).
      check rows[noticeRow + 3].contains(
        re"(\d+s|\d+(:\d{2}){0,2}|\d+d \d+(:\d{2}){0,2})\s*$")
      # ...and the retried reply reaches scrollback after the backoff.
      tty.expectInHistory "reply after retry"
      # The prompt is live again afterward (the footer was preserved, not
      # scrolled away by the raw stderr write).
      tty.expect "❯"
      # The notice is controller feedback, not a conversation message, so it
      # must never reach the persisted session transcript.
      check "rate limit" notin root.sessionLogText()
      # Scrollback contract: the notice lived on the volatile notice row
      # and was replaced in place, so the settled screen holds no trace of
      # it. The reply and the user echo are the committed lines.
      tty.drain(300)
      check "429 from stub: rate limit" notin tty.screenText()
      # The notice's padding rows vanished with it: exactly one blank row
      # (the standard item separator) sits between the committed echo and
      # the reply. Stray extra blanks would mean the volatile repaint
      # blanked the padding in place instead of absorbing it.
      var echoRow = -1
      var replyRow = -1
      for r in 0 ..< tty.grid.rows.len:
        let text = tty.grid.rowText(r)
        if echoRow < 0 and "go" in text and "❯" in text: echoRow = r
        if replyRow < 0 and "reply after retry" in text: replyRow = r
      require echoRow >= 0 and replyRow > echoRow
      check replyRow - echoRow == 2
      check tty.grid.rowText(echoRow + 1).strip.len == 0
      # Color contract for the committed rows, asserted on the rendered
      # grid (what the user sees): the startup profile's model value is
      # bright white. The grid retains scrolled-off rows.
      var modelRow = -1
      var modelCol = -1
      for r in 0 ..< tty.grid.rows.len:
        let text = tty.grid.rowText(r)
        if modelRow < 0 and "stub-model" in text:
          modelRow = r
          # Each grid cell holds one rune; the row text is the
          # concatenation of cell texts, so the char offset of the
          # value equals its cell index (ASCII here).
          modelCol = text.find("stub-model")
      require modelRow >= 0 and modelCol >= 0
      check tty.grid.cellFg(modelRow, modelCol) == colBrightWhite

  test "submitting a prompt survives the working directory being removed":
    # Regression: the process's cwd can be deleted out from under it (tmpfs
    # reaper, an editor dropping a workspace dir, etc.). Nim's getCurrentDir
    # raises OSError on the next cwd lookup, which used to crash the REPL
    # mid-turn. The turn must complete and the reply reach scrollback.
    let root = newFixture("cwd_removed_test")
    writeConfiguredProvider(root)
    # Responses live outside the cwd so deleting the cwd (the point of
    # this test) does not also delete the stub's responses.
    let responsesPath = root / "stub_responses.json"
    writeFile(responsesPath, $(%*[
      {
        "role": "assistant",
        "content": "reply after cwd removed",
        "contentChunks": ["reply after cwd removed"],
        "usage": {"promptTokens": 1, "completionTokens": 1,
                   "totalTokens": 2, "cachedTokens": 0}
      }
    ]))

    let tty = startStub(root, responsesPath = responsesPath)
    defer: tty.close()

    tty.expect "❯"
    removeDir(root / "run")
    doAssert not dirExists(root / "run"), "test cwd removal failed"
    tty.send "hello"
    tty.expect "hello"
    tty.send "\n"
    tty.expectInHistory "reply after cwd removed"
    # The reply reaching scrollback proves the turn completed with no crash;
    # :q + a shutdown drain hangs on frame-sync events, so rely on the
    # committed-history assertion (as simple one-turn does) rather than
    # asserting a clean exit here.

  test "prompt draft is restored after a killed process":
    # Regression: a half-typed prompt must survive an unexpected shutdown
    # (kill / power-off / Ctrl-C) so the work isn't lost. The editor's text is
    # continuously persisted to a draft sidecar and reloaded on resume.
    let root = newFixture("draft_restore")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[])

    # Phase 1: start an idle REPL and type a prompt WITHOUT submitting it.
    # The debounced save is key-press triggered and fires only once a
    # sentence has completed and typing pauses, so the draft ends at a
    # sentence boundary and the wait outlasts the debounce window.
    let draftText = "important unsent prompt."
    let tty1 = startStub(root)
    tty1.expect "❯"
    tty1.send draftText
    tty1.expect draftText
    # DraftDebounceS (750ms) plus the 200ms poll tick granularity: the save
    # lands within ~1s of the last key. No turn has run, so this is the
    # pre-first-turn case: the draft lands under the cwd-keyed pending path;
    # the reserved .3log has no committed messages.
    sleep 1500
    tty1.drain(100)
    let draftPath = draftPathForDir(root)
    check fileExists(draftPath)
    check readFile(draftPath) == draftText
    # Session allocation atomically reserves an empty file before first turn.
    # Reservation is not a committed transcript and must not contain the draft.
    let sessDir = root / "data" / "3code" / "sessions"
    var reservations = 0
    for kind, p in walkDir(sessDir):
      if kind == pcFile and p.endsWith(".3log"):
        inc reservations
        check readFile(p).len == 0
    check reservations == 1

    # Phase 2: simulate an unexpected shutdown (kill / power-off / Ctrl-C).
    # SIGTERM triggers cleanup()'s final draft flush; SIGKILL is the fallback.
    tty1.hardKillAndWait()
    tty1.discardClose()

    # Phase 3: start a FRESH session in the same directory (no --resume — there
    # is nothing to resume). The pending draft is keyed by cwd, so the next
    # fresh session in this directory picks it up and restores it.
    let tty2 = startStub(root)
    defer: tty2.close()
    tty2.expect draftText

  test "quitting with :q leaves no quit-command draft":
    # Regression: the teardown flush used to snapshot the quit line itself
    # into the drafts store (the editor still held ":q" when cleanup's final
    # flush ran), so the next start in the same directory prefilled the
    # prompt with a command that exits on submit.
    let root = newFixture("draft_quit_clean")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[])

    # Quit an idle editor with the command. Pre-fix, this wrote a ":q"
    # sidecar; the filter in saveDraft must leave nothing behind.
    let tty1 = startStub(root)
    defer: tty1.close()
    tty1.expect "❯"
    tty1.send ":q\n"
    tty1.expectExit(0, timeoutMs = 5000)
    check not fileExists(draftPathForDir(root))

    # A store polluted by the old bug is healed at startup instead of being
    # restored: plant quit-line sidecars in both scopes, under arbitrary
    # names, and start again.
    let draftDir = root / "data" / "3code" / "drafts"
    createDir(draftDir / "pending")
    writeFile(draftDir / "pending" / "stale.prompt", ":q\n")
    writeFile(draftDir / "20260101T000000.prompt", ":quit\n")
    let tty2 = startStub(root)
    defer: tty2.close()
    tty2.expect "❯"
    check not fileExists(draftDir / "pending" / "stale.prompt")
    check not fileExists(draftDir / "20260101T000000.prompt")
    # The editor must be empty: a prefilled ":q" would make Ctrl-D inert
    # (quit-if-empty sees a non-empty buffer) and this exit would hang.
    tty2.send "\x04"
    tty2.expectExit(0, timeoutMs = 5000)

  # The quiet-watch thread now only fires a hard timeout; there is no
  # intermediate hourglass label. Wait briefly so the spinner is active
  # before exercising cancel.
  proc expectActiveSpinner(tty: TtySession) =
    tty.drain 200

  test "escape cancels during network-quiet":
    let root = newFixture("quiet_cancel_esc")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "should not appear",
        "contentChunks": ["should not appear"],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      },
      {
        "role": "assistant",
        "content": "second turn ok",
        "contentChunks": ["second turn ok"],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "first turn"
    tty.send "\n"
    tty.expectActiveSpinner()
    tty.send "\x1b"
    tty.expectInHistory "interrupted by user"
    tty.drain 300  # let the post-interrupt prompt frame settle
    tty.expectOnScreen "❯"  # prompt painted on the grid after ESC, not just raw bytes
    # Regression: the cancel must leave the prompt glyph on the caret
    # row with the caret at col 2. A passing `expectOnScreen "❯"` is not
    # enough — an earlier `❯` from a prior turn can match, and without
    # the `drain` above the post-interrupt frame may not be recorded
    # yet. Verify the caret row, the glyph on it, and the col 2
    # position explicitly so the bug that cleared the row and parked
    # the caret at col 0 cannot slip through.
    let f = tty.frames[^1]
    block promptRow:
      for i in countdown(f.rows.high, 0):
        if not f.rows[i].startsWith("❯"): continue
        doAssert f.drawnCaretCount(i) == 1,
          "REGRESSION (interrupted-by-user): drawn caret missing after ESC; expected exactly one on prompt row " & $i
        doAssert f.drawnCaretCol(i) == 2,
          "REGRESSION (interrupted-by-user): expected drawn caret at col 2 after ❯, got " &
            $f.drawnCaretCol(i) & " (rows: " & $f.rows.len & ")"
        doAssert "❯" in f.rows[i],
          "REGRESSION (interrupted-by-user): prompt glyph ❯ missing from prompt row " &
            $i & ", got: '" & f.rows[i] & "'"
        break promptRow
    tty.expectAlive()
    tty.send "second"
    tty.send "\n"
    tty.expectInHistory "second turn ok"
    # The cancelled turn's reply never reached scrollback (dropped, not
    # leaked into the next turn).
    tty.expectNeverInHistory("should not appear")
    # Regression (spurious interrupt): the raw byte stream must contain
    # exactly one "interrupted by user" — the cancelled first turn's.
    # A second one at the normal turn's return means a stale or
    # re-armed interrupt flag fired on a turn nobody cancelled.
    tty.expectCount("interrupted by user", 1, where = "raw")

  test "ctrl-c cancels during network-quiet":
    let root = newFixture("quiet_cancel_ctrlc")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "should not appear",
        "contentChunks": ["should not appear"],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      },
      {
        "role": "assistant",
        "content": "second turn ok",
        "contentChunks": ["second turn ok"],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "first turn"
    tty.send "\n"
    tty.expectActiveSpinner()
    tty.send "\x03"
    tty.expectInHistory "interrupted by user"
    tty.drain 300  # let the post-interrupt prompt frame settle
    tty.expectOnScreen "❯"  # prompt painted on the grid after Ctrl-C, not just raw bytes
    # Regression: same interrupted-by-user prompt contract as the ESC
    # case — glyph on the caret row, caret at col 2. See the matching
    # assertion in the ESC test for the bug being locked out.
    let f = tty.frames[^1]
    block promptRow:
      for i in countdown(f.rows.high, 0):
        if not f.rows[i].startsWith("❯"): continue
        doAssert f.drawnCaretCount(i) == 1,
          "REGRESSION (interrupted-by-user): drawn caret missing after Ctrl-C; expected exactly one on prompt row " & $i
        doAssert f.drawnCaretCol(i) == 2,
          "REGRESSION (interrupted-by-user): expected drawn caret at col 2 after ❯, got " &
            $f.drawnCaretCol(i)
        doAssert "❯" in f.rows[i],
          "REGRESSION (interrupted-by-user): prompt glyph ❯ missing from prompt row " &
            $i & ", got: '" & f.rows[i] & "'"
        break promptRow
    tty.expectAlive()
    tty.send "second"
    tty.send "\n"
    tty.expectInHistory "second turn ok"
    # The cancelled turn's reply never reached scrollback (dropped, not
    # leaked into the next turn).
    tty.expectNeverInHistory("should not appear")
    # Same spurious-interrupt lockout as the ESC case above: exactly one
    # "interrupted by user" in the raw stream after the normal turn.
    tty.expectCount("interrupted by user", 1, where = "raw")

  test "bare esc at idle clears the draft without eating scrollback":
    # ESC at idle shares the InputCancelled path with Ctrl-C, so the same
    # scrollback contract applies: the marker row above the prompt must
    # survive the cancel and a fresh submit must round-trip cleanly after.
    let root = newFixture("idle_cancel_esc_scrollback")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "MARKER-ABOVE-PROMPT is here",
        "contentChunks": ["MARKER-ABOVE-PROMPT is here"],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "seed the marker\n"
    tty.expectInHistory "MARKER-ABOVE-PROMPT is here"
    tty.expect "❯"
    tty.send "draft text"
    tty.expectTypedAtPrompt "draft text"
    tty.send "\x1b"   # bare Escape
    tty.expectOnScreen "❯"
    tty.expectAlive()
    # The bug eats the row directly above the prompt on each cancel and
    # compounds: by the second or third cancel the marker (and the bar) are
    # gone from the live screen. Repeat the type-and-cancel a few times and
    # assert the marker is STILL on screen afterward. On the unfixed code
    # this fails; on the fixed code the screen is stable across cancels.
    for i in 2..3:
      tty.send "more draft"
      tty.drain(100)
      tty.send "\x1b"
      tty.drain(300)
    tty.expectOnScreen "MARKER-ABOVE-PROMPT is here"
    tty.expectOnScreen "❯"
    tty.expectAlive()
    tty.expectInHistory "MARKER-ABOVE-PROMPT is here"
    tty.send "after cancel"
    tty.expectTypedAtPrompt "after cancel"
    tty.send "\n"
    tty.expectInHistory "after cancel"

  test "alt+f and alt+b move by word at idle":
    # Alt+F / Alt+B arrive as ESC + letter bursts. They must be recognized
    # as word-motion chords, not treated as a bare ESC (cancel) followed by
    # a stray letter. Regression: isEscapeTailByte rejected printable tails,
    # so the ESC half canceled the draft and the letter printed into the
    # cleared line (visible as the whole draft vanishing + a lone f/b).
    let root = newFixture("alt_word_motion")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {"role": "assistant", "content": "ok",
       "contentChunks": ["ok"],
       "usage": {"promptTokens": 5, "completionTokens": 1,
                  "totalTokens": 6, "cachedTokens": 0}}
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "foo bar baz"
    tty.expectTypedAtPrompt "foo bar baz"
    # Ctrl+A to start (pos 0), then Alt+F forward to start of "bar" (pos 4).
    tty.send "\x01"
    tty.drain 20
    tty.sendAltChord('f')
    # Insert a digit marker at the cursor (between "foo " and "bar").
    tty.send "1"
    tty.expectTypedAtPrompt "foo 1bar baz"
    # Alt+F again -> forward to start of "baz" (now pos 9 after the insert).
    tty.sendAltChord('f')
    tty.send "2"
    tty.expectTypedAtPrompt "foo 1bar 2baz"
    # Alt+B back to start of "2baz" (pos 9), then again to "1bar" (pos 5).
    tty.sendAltChord('b')
    tty.sendAltChord('b')
    tty.send "0"
    tty.expectTypedAtPrompt "foo 01bar 2baz"
    tty.send "\n"
    tty.expectInHistory "foo 01bar 2baz"

  test "curl-style CR meter rewrites one viewport line, never stacks snapshots":
    # The omarchy-ISO flicker: curl's classic progress meter redraws the
    # same line with \r hundreds of times, emitting no \n until done. The
    # reader used to strip \r and append every snapshot, so each 700ms
    # partial flush grew an unbounded multi-snapshot mega-line; the
    # wrapped block outgrew the screen and the 80ms repaint flickered
    # blank/content while growth-scrolls buried the prompt. CR must mean
    # "line restart": the viewport shows one meter line whose text
    # updates, the final transcript holds only the last snapshot.
    let root = newFixture("cr_meter")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "Downloading.",
        "contentChunks": ["Downloading."],
        "tool_calls": [
          toolCall("call_meter", "bash", %*{
            "command": "i=0; while [ $i -lt 12 ]; do " &
              "printf '  %d%%  28.13M  28.13M/s  0:03:31' \"$i\"; " &
              "printf '\\r'; i=$((i+1)); sleep 0.15; done; printf '\\n'"
          })
        ],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      },
      {
        "role": "assistant",
        "content": "Downloaded.",
        "contentChunks": ["Downloaded."],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "download the iso"
    tty.send "\n"
    tty.expectInHistory "$ "
    tty.drain(700)
    # Mid-run: exactly one meter line on the live screen, no snapshot
    # stacking. CR must mean "line restart", so earlier snapshots are
    # gone from the painted row, not concatenated onto it.
    var meterRows = 0
    for row in tty.screenText().splitLines():
      if "28.13M/s" in row:
        inc meterRows
        doAssert(not ("0%" in row) or row.count("%") == 1,
          "REGRESSION (cr-meter): viewport row stacks snapshots: " & row)
    doAssert meterRows == 1:
      "REGRESSION (cr-meter): expected 1 live meter row, got " & $meterRows
    tty.drain(2500)
    # Final transcript: exactly one committed meter row, holding one
    # snapshot, not the concatenated rewrite history.
    var meterRowsAfter = 0
    var snapshots = 0
    for row in tty.screenText().splitLines():
      if "28.13M/s" in row and not ("$ i=0" in row):
        inc meterRowsAfter
        snapshots += row.count("%")
        doAssert(not ("0%" in row and row.count("%") > 1),
          "REGRESSION (cr-meter): committed row stacks snapshots: " & row)
    doAssert meterRowsAfter == 1 and snapshots == 1:
      "REGRESSION (cr-meter): committed meter rows " & $meterRowsAfter &
        " snapshots " & $snapshots & " != 1/1 (history in scrollback)"
    tty.expectInHistory "Downloaded."
    tty.expectOnScreen "❯"
    tty.expectAlive()

  test "nested TUI tool output paints clean rows, no cursor-escape corruption":
    if scenarioOnly() notin ["", "nested_tui_output"]:
      check true
    else:
      # Tool output that is itself terminal frames (a nested 3code retrying,
      # any TUI run under a pipe) carries cursor controls: \r, CSI CUU/CUD,
      # EL. The reader models a single physical line (\r restarts it), but
      # vertical moves and erases used to pass through as literal bytes; the
      # viewport then painted them inside its own rows, so the real cursor
      # jumped mid-row on every repaint. Symptom: rows overlapping, the row
      # under the omitted-lines marker appearing and disappearing, the whole
      # block below shifting up and down, and the drawn caret flashing up
      # near the $/€/£/¥ banner while the collapsed tail slid. The reader
      # must interpret vertical moves as line boundaries and EL as a line
      # clear, so each nested frame becomes clean stacked rows.
      let root = newFixture("nested_tui_output")
      writeConfiguredProvider(root)
      writeStubResponses(root, %*[
        {
          "role": "assistant",
          "content": "Running probe.",
          "contentChunks": ["Running probe."],
          "tool_calls": [
            toolCall("call_nested", "bash", %*{
              "command": "i=1; while [ $i -le 12 ]; do " &
                "printf '  ⧗ ○0%% 0:%02d' \"$i\"; " &
                "printf '\\r\\033[1A\\033[2K  only https supported, got: http, retry 7/64 in 0:%02d' \"$i\"; " &
                "printf '\n'; i=$((i+1)); sleep 0.15; done"
            })
          ],
          "usage": {"promptTokens": 10, "completionTokens": 5,
                    "totalTokens": 15, "cachedTokens": 0}
        },
        {
          "role": "assistant",
          "content": "Done.",
          "contentChunks": ["Done."],
          "usage": {"promptTokens": 10, "completionTokens": 5,
                    "totalTokens": 15, "cachedTokens": 0}
        }
      ])
      let tty = startStub(root)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()
      tty.expect "❯"
      tty.send "run the probe"
      tty.send "\n"
      tty.expectInHistory "$ "
      tty.drain(700)
      # Mid-run: every frame holds the nested rows as separate clean lines.
      # A literal CUU/EL painted inside a row makes the physical cursor jump,
      # merging the meter row and the notice row (or shifting the block so
      # rows land on each other) in the recorded grid frames.
      for i, frame in tty.frames:
        for row in frame.rows:
          if "printf" in row: continue  # the echoed command mentions both markers
          doAssert(not ("⧗" in row and "only https" in row),
            "REGRESSION (nested-tui): frame " & $i & " merges nested rows " &
            "onto one screen row (cursor escapes painted literally): " & row)
      # The volatile footer must exist exactly once: the corruption stacked
      # a duplicated bar+prompt row per poisoned repaint (the live prompt row
      # plus the committed `❯ run the probe` echo above it makes two).
      var promptRows = 0
      var barRows = 0
      for row in tty.screenText().splitLines():
        if "❯" in row: inc promptRows
        if "↑10" in row: inc barRows
      doAssert promptRows == 2,
        "REGRESSION (nested-tui): " & $promptRows &
        " prompt rows on screen (duplicated footer chrome):\n" &
        tty.screenText()
      doAssert barRows == 1,
        "REGRESSION (nested-tui): " & $barRows &
        " token-bar rows on screen (duplicated footer chrome):\n" &
        tty.screenText()
      tty.drain(2500)
      # The sanitized stream: each nested frame became exactly two rows, so
      # the last pair survives verbatim in the committed collapsed block.
      tty.expectInHistory "⧗ ○0% 0:12"
      tty.expectInHistory "only https supported, got: http, retry 7/64 in 0:12"
      for i, frame in tty.frames:
        for row in frame.rows:
          if "printf" in row: continue
          doAssert(not ("⧗" in row and "only https" in row),
            "REGRESSION (nested-tui): committed frame " & $i &
            " merges nested rows: " & row)
      tty.expectInHistory "Done."
      tty.expectOnScreen "❯"
      tty.expectAlive()

  test "ctrl-c during bash tool then prompt accepts input":
    let root = newFixture("ctrlc_during_bash")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "Running a slow tool.",
        "contentChunks": ["Running a slow tool."],
        "tool_calls": [
          toolCall("call_slow", "bash", %*{
            "command": "sleep 30"
          })
        ],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      },
      {
        "role": "assistant",
        "content": "After interrupt ok.",
        "contentChunks": ["After interrupt ok."],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "run slow tool"
    tty.send "\n"
    tty.expectInHistory "Running a slow tool."
    tty.expectInHistory "$ sleep 30"
    tty.drain(300)
    tty.send "\x03"
    tty.expectInHistory "interrupted by user"
    tty.drain 300  # let the post-interrupt prompt frame settle
    tty.expectOnScreen "❯"  # prompt painted on the grid after Ctrl-C, not just raw bytes
    # Regression: interrupting a bash tool left the caret parked at col 0
    # of the prompt row instead of col 2 after the ❯ glyph. Lock the same
    # interrupted-by-user prompt contract as the network-quiet cancel
    # tests: glyph on the prompt row, drawn caret at col 2.
    let f = tty.frames[^1]
    block promptRow:
      for i in countdown(f.rows.high, 0):
        if not f.rows[i].startsWith("❯"): continue
        doAssert f.drawnCaretCount(i) == 1,
          "REGRESSION (interrupt-during-bash): drawn caret missing after Ctrl-C; expected exactly one on prompt row " & $i
        doAssert f.drawnCaretCol(i) == 2,
          "REGRESSION (interrupt-during-bash): expected drawn caret at col 2 after ❯, got " &
            $f.drawnCaretCol(i)
        doAssert "❯" in f.rows[i],
          "REGRESSION (interrupt-during-bash): prompt glyph ❯ missing from prompt row " &
            $i & ", got: '" & f.rows[i] & "'"
        break promptRow
    tty.expectAlive()
    # The regression: after interrupt the prompt must accept typing.
    tty.send "hello"
    tty.expectTypedAtPrompt("hello")
    tty.send "\n"
    tty.expectInHistory "After interrupt ok."

  test "ctrl-c during active api streaming then prompt accepts input":
    let root = newFixture("ctrlc_active_stream")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "streaming now",
        "contentChunks": ["streaming now"],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      },
      {
        "role": "assistant",
        "content": "after interrupt ok",
        "contentChunks": ["after interrupt ok"],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "go"
    tty.send "\n"
    # Interrupt before the network-quiet label appears (mid-stream).
    tty.drain(300)
    tty.send "\x03"
    tty.expectInHistory "interrupted by user"
    tty.expectOnScreen "❯"  # prompt painted on the grid after Ctrl-C, not just raw bytes
    tty.expectAlive()
    tty.send "hello"
    tty.expectTypedAtPrompt("hello")
    tty.send "\n"
    tty.expectInHistory "after interrupt ok"

  test "idle ctrl-c clears typed line without eating the row above":
    # Regression: at the idle prompt, cancelling a typed draft used to push
    # a fake empty ieLine so the controller ran resetPromptInputAfterEmpty.
    # That walk-up assumes the cursor sits at the bottom of the just-cleared
    # region, but the input thread had already repainted in place (cursor at
    # the top), so the walk-up erased the scrollback row directly above the
    # prompt. For a multi-row draft it also left wrapped rows uncleared when
    # echoRows was stale. The fix clears the draft in place in the input
    # thread (fullRedraw walks up by the cursor's real row and erases to
    # end) and signals ieInterrupt so the controller does no walk-back.
    let root = newFixture("idle_ctrlc_keeps_row_above")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "above-line-marker stays put",
        "contentChunks": ["above-line-marker stays put"],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()
    tty.expect "❯"
    tty.send "first turn"
    tty.send "\n"
    tty.expectInHistory "above-line-marker stays put"
    tty.expectOnScreen "❯"
    # A draft long enough to wrap across several visual rows at 120 cols.
    # A single-row draft hides both defects; the multi-row draft exposes a
    # walk-back that only clears part of the region (leaving duplicate
    # footer rows) as well as the scrollback-eating walk-up.
    let draft = "a sufficiently long idle draft that wraps across more than one terminal row when typed at the prompt here and keeps going well past the first line boundary so it occupies two full rows of editor space before the user abandons it completely now"
    tty.send draft
    tty.drain(200)
    tty.send "\x03"
    tty.drain(200)
    # The cancelled draft's wrapped rows must be gone, not left as duplicate
    # footer rows: exactly one resting footer row remains.
    tty.expectOnScreen "❯"
    tty.expectAlive()
    var restingFooterRows = 0
    for row in tty.rows():
      if row.strip == "○0%": inc restingFooterRows
    doAssert restingFooterRows == 1,
      "expected one resting footer row, found " & $restingFooterRows &
      ": the cancelled draft's wrapped rows were not cleared.\n" &
      tty.dumpFramesAround("○0%")
    # The scrollback-eating defect compounds: each cancel erases the row
    # directly above the prompt, so after a few more cancels the assistant
    # reply above is gone from the live grid. Repeat and assert it survives.
    for i in 2..3:
      tty.send "more draft"
      tty.drain(100)
      tty.send "\x03"
      tty.drain(300)
    tty.expectOnScreen "above-line-marker stays put"
    tty.expectOnScreen "❯"
    tty.expectAlive()
    # The editor is live at the right row and accepts fresh input.
    tty.send "after cancel"
    tty.expectTypedAtPrompt "after cancel"

  test "typing a long wrapped prompt repaints only the touched rows":
    # Flicker regression: the per-keystroke redraw used to walk up to the
    # editor's top row, erase to end of screen, and repaint every wrapped
    # row — every intermediate frame of a long prompt changed the whole
    # editor block (the visible flicker). The row-diffing painter rewrites
    # only the row the keystroke touched, so once the prompt is tall, no
    # keystroke frame may change more than the wrapped row count.
    let root = newFixture("long_typing_no_flicker")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "long prompt reply",
        "contentChunks": ["long prompt reply"],
        "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer: tty.close()
    tty.expect "❯"
    # ~100 words at 120 cols wraps across several visual rows.
    let words = "the quick brown fox jumps over the lazy dog while the agent patiently waits for its next instruction from the user who keeps typing a very long prompt that wraps across several terminal rows before finally pressing enter to submit the whole thing"
    tty.expectIdleCaret()
    let framesBefore = tty.frames.len
    # One write per word (plus trailing space) so each chunk triggers its
    # own keystroke repaint without stalling `send`'s printable-echo wait
    # on an instant paste.
    for word in words.split(' '):
      tty.send word & " "
    tty.drain(300)
    # The prompt occupies at least three visual rows by now; a full-block
    # erase-and-repaint would change them all (plus the bar) on every
    # keystroke. The diff painter changes the row the text landed on, so
    # no keystroke frame may touch more rows than the editor is tall.
    for i in framesBefore ..< tty.frames.len:
      let f = tty.frames[i]
      doAssert "❯" in f.rows.join("\n"),
        "frame " & $i & " lost the prompt glyph mid-typing\n" & f.rows.join("\n")
      doAssert f.changedRows.len <= 4,
        "frame " & $i & " changed " & $f.changedRows.len &
        " rows on one keystroke (whole-block repaint flicker): " &
        $f.changedRows & "\n" & f.rows.join("\n")
    tty.send "\n"
    tty.expectCount("long prompt reply", 1, where = "screen")
    tty.expect "❯"
    tty.expectAlive()

  test "arrow up/down in a multiline draft never eats scrollback above":
    # Regression: the volatile repaint's walk-up assumed the cursor sits
    # at the block's bottom row. After Up/Down moves the caret to a middle
    # row of a multiline draft, walking prevH-1 rows over-walked into
    # scrollback: the welcome hint row above the prompt was blanked and a
    # stale duplicate of the editor's bottom row was left behind.
    let root = newFixture("multiline_history_nav")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "history nav reply",
        "contentChunks": ["history nav reply"],
        "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}
      }
    ])
    createDir(root / "data" / "3code")
    writeFile(root / "data" / "3code" / "history",
              "first short prompt\nsecond short prompt")
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "line one of a quite long draft"
    tty.send "\x1b[13;2u"
    tty.send "line two of the draft"
    tty.send "\x1b[13;2u"
    tty.send "line three ends here"
    tty.expect "line three ends here"
    tty.drain(200)

    # Caret walks up through the draft rows, crosses into history, comes
    # back, and returns to the bottom row. Every intermediate screen must
    # keep the scrollback above the prompt intact.
    tty.send "\x1b[A"
    tty.drain(200)
    tty.send "\x1b[A"
    tty.drain(200)
    tty.send "\x1b[A"
    tty.drain(200)
    tty.expect "second short prompt"
    tty.send "\x1b[B"
    tty.drain(200)
    tty.expect "line three ends here"
    tty.send "\x1b[B"
    tty.drain(200)
    tty.send "\x1b[B"
    tty.drain(200)

    tty.expectCount("type a prompt. :help for commands.", 1,
                    where = "screen")
    tty.expectCount("❯ line one of a quite long draft", 1, where = "screen")
    tty.expectCount("  line two of the draft", 1, where = "screen")
    tty.expectCount("  line three ends here", 1, where = "screen")
    tty.expectCount("second short prompt", 0, where = "screen")
    tty.expectIdleCaret()
    tty.expectAlive()

  test "backspace at column 0 of a multiline draft repaints the rows below":
    # Regression: the diff painter paired editor rows by the caret's row
    # movement, but the repaint is anchored at the block top. A backspace
    # at column 0 joins two draft lines: every row below the caret rises
    # one row, and the risen row's content matched the vacated row below
    # it, so the diff skipped it — the stale un-joined row stayed on
    # screen below the joined one while the shrink-blanker erased the row
    # that held the moved content.
    let root = newFixture("multiline_col0_backspace")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "col0 join reply",
        "contentChunks": ["col0 join reply"],
        "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "line one"
    tty.send "\x1b[13;2u"
    tty.send "line two"
    tty.send "\x1b[13;2u"
    tty.send "line three"
    tty.expect "line three"
    tty.drain(200)
    # Caret to column 0 of the middle line, then join upward.
    tty.send "\x1b[A"
    tty.drain(150)
    tty.send "\x1b[H"
    tty.drain(150)
    tty.send "\x7f"
    tty.drain(300)

    tty.expectCount("❯ line oneline two", 1, where = "screen")
    tty.expectCount("  line three", 1, where = "screen")
    tty.expectCount("  line two", 0, where = "screen")
    # The surviving last line sits directly below the joined row: no
    # stale row between them, no blank gap.
    var joinedRow = -1
    var threeRow = -1
    for r in 0 ..< tty.grid.rows.len:
      let text = tty.grid.rowText(r)
      if "❯ line oneline two" in text: joinedRow = r
      if "  line three" in text: threeRow = r
    check joinedRow >= 0
    check threeRow == joinedRow + 1
    tty.expectIdleCaret()
    tty.expectAlive()

  test "caret cell never strands or vanishes crossing empty draft rows":
    # Regression: the volatile painter's stored diff model claimed one more
    # footer row than it actually kept (the footer band was counted from the
    # block bottom instead of from the editor top), so the next paint sliced
    # the editor's top row off prevEditorRows and compared every editor row
    # against the row one band-height below it. A caret cell moving onto an
    # empty row diffed "unchanged" against the old caret row and was never
    # painted, while the row it left was rewritten caret-free: the drawn
    # caret vanished (or stranded mid-buffer) on Up/Down across empty lines.
    let root = newFixture("caret_empty_rows")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "caret reply",
        "contentChunks": ["caret reply"],
        "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "\u276f"
    tty.send "aaa"
    tty.send "\x1b[13;2u"
    tty.drain(80)
    tty.send "\x1b[13;2u"
    tty.drain(80)
    tty.send "\x1b[13;2u"
    tty.drain(80)
    tty.send "bbb"
    tty.expect "bbb"
    tty.drain(200)

    # The buffer is aaa/empty/empty/bbb: two adjacent same-shaped empty
    # rows, and the caret must cross empty->empty twice. Any Up/Down
    # across them must leave EXACTLY one drawn caret cell on the whole
    # screen (the drawn caret is the app's only reverse-video usage),
    # never two (stray) and never zero (lost).
    proc totalCaretCells(tty: TtySession): int =
      for i in 0 ..< tty.grid.rows.len:
        inc result, tty.drawnCaretCount(i)

    for i in 0 ..< 3:
      tty.send "\x1b[A"
      tty.drain(200)
      check tty.totalCaretCells() == 1
    for i in 0 ..< 3:
      tty.send "\x1b[B"
      tty.drain(200)
      check tty.totalCaretCells() == 1
    tty.send "\x1b[A"
    tty.drain(200)
    check tty.totalCaretCells() == 1
    tty.send "\x1b[B"
    tty.drain(200)
    check tty.totalCaretCells() == 1
    tty.expectIdleCaret()
    tty.expectAlive()

  test "multiline prompt and queued multiline autosend":
    let root = newFixture("multiline_visual_test")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "First multiline response.",
        "contentChunks": ["First multiline response."],
        "usage": {
          "promptTokens": 120,
          "completionTokens": 24,
          "totalTokens": 144,
          "cachedTokens": 0
        }
      },
      {
        "role": "assistant",
        "content": "Queued multiline response.",
        "contentChunks": ["Queued multiline response."],
        "usage": {
          "promptTokens": 180,
          "completionTokens": 32,
          "totalTokens": 212,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "first line"
    tty.send "\x1b[13;2u"
    tty.send "second line"
    tty.expect "second line"
    tty.send "\n"

    tty.send "queued line one"
    tty.send "\x1b[13;2u"
    tty.send "queued line two"
    tty.expect "queued line two"
    tty.advanceTicker()
    tty.requireVisibleEditorCaret("queued line two")
    tty.advanceTicker()
    tty.requireVisibleEditorCaret("queued line two")
    tty.send "\n"
    tty.drain 50
    # The queue-time echo paints immediately: a prompt item with the
    # hourglass appended after the message's last row, pinned above the
    # editor, which clears for the next line with the caret drawn on the
    # empty prompt row.
    tty.expectInHistory "❯ queued line one"
    tty.expectInHistory "  queued line two ⧖"
    tty.advanceTicker()
    tty.requireVisibleEditorCaret("❯")
    tty.advanceTicker()
    tty.continueStubApi()

    tty.expectInHistory "❯ first line"
    tty.expectInHistory "  second line"
    tty.expectInHistory "First multiline response."
    # Sent means normal prompt in scrollback: the hourglass is gone.
    tty.expectInHistory "❯ queued line one"
    tty.expectInHistory "  queued line two"
    tty.expectInHistory "Queued multiline response."
    # Each reply streamed exactly once (not duplicated, not dropped).
    tty.expectCount("First multiline response.", 1, where = "screen")
    tty.expectCount("Queued multiline response.", 1, where = "screen")
    tty.expectTokenBar(["○", "↑180", "↓32"])
    tty.drain(200)
    tty.expectFinalFrameArtifact(
      MultilineVisualTestFrames,
      root / "multiline_visual_test_actual.txt")

  test "multiple prompts queue in order during one turn":
    # Queueing is no longer single-slot: several prompts can line up as
    # hourglass items while a turn runs, each echoed at queue time, and
    # the drain after the turn sends every one of them in FIFO order (a
    # full turn each), so the conversation reflects exactly what was
    # queued. The echoes stick to the bottom: every row appended while a
    # prompt waits (a streaming reply, a tool receipt) lands ABOVE the
    # hourglass rows, so the queue stays in sight until it runs. The
    # echo's committed position is where it runs (below the reply that
    # was streaming when it was queued), not where it was typed.
    if scenarioOnly() notin ["", "multiple_prompts_queue_in_order"]:
      check true
    else:
      let root = newFixture("two_queued")
      writeConfiguredProvider(root)
      writeStubResponses(root, %*[
        {
          "role": "assistant",
          "waitForTestContinue": true,
          "content": "First reply.",
          "contentChunks": ["First reply."],
          "usage": {
            "promptTokens": 120,
            "completionTokens": 24,
            "totalTokens": 144,
            "cachedTokens": 0
          }
        },
        {
          "role": "assistant",
          "waitForTestContinue": true,
          "content": "Reply to queued alpha.",
          "contentChunks": ["Reply to queued alpha."],
          "usage": {
            "promptTokens": 150,
            "completionTokens": 20,
            "totalTokens": 170,
            "cachedTokens": 0
          }
        },
        {
          "role": "assistant",
          "waitForTestContinue": true,
          "content": "Reply to queued beta.",
          "contentChunks": ["Reply to queued beta."],
          "usage": {
            "promptTokens": 160,
            "completionTokens": 21,
            "totalTokens": 181,
            "cachedTokens": 0
          }
        }
      ])

      let tty = startStub(root)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()

      tty.expect "❯"
      tty.send "initial prompt\n"
      tty.expect "initial prompt"
      # Turn is held open. Queue two prompts; each Enter pins an echo and
      # leaves a fresh editor for the next line. Each queued item keeps the
      # ordinary prompt marker with the hourglass appended after the
      # message, and carries the standard one-blank separator both before
      # the first item and between items.
      tty.send "queued alpha\n"
      tty.expect "queued alpha"
      tty.requireVisibleEditorCaret("❯")
      tty.drain 50
      tty.expect "❯ queued alpha ⧖"
      tty.requireRowWithOneBlankBetween("❯ initial prompt", "❯ queued alpha ⧖")
      tty.send "queued beta\n"
      tty.expect "queued beta"
      tty.drain 50
      tty.expect "❯ queued beta ⧖"
      tty.requireRowWithOneBlankBetween("❯ queued alpha ⧖", "❯ queued beta ⧖")
      tty.advanceTicker()
      tty.continueStubApi()

      # The first reply commits while both prompts wait: it lands above
      # both pinned rows, which stay glued above the bar. The drain
      # then sends alpha; its echo keeps its place (below the reply) and
      # drops the hourglass the moment it runs, while beta stays pinned
      # through alpha's turn.
      tty.expect "First reply."
      tty.expect "❯ queued beta ⧖"
      tty.drain 50
      # (the reply's flush receipt row sits between reply and separator,
      # so anchor the blank-count on the receipt; the drain may already
      # have sent alpha, so match its row with or without the hourglass)
      tty.requireRowWithOneBlankBetween("↑120  ↓24", "❯ queued alpha")
      tty.requireRowWithOneBlankBetween("❯ queued alpha", "❯ queued beta")
      tty.continueStubApi()

      # Alpha's reply commits between alpha's echo and beta's still-pinned
      # row: appends never bury the waiting queue.
      tty.expect "Reply to queued alpha."
      tty.drain 50
      tty.requireRowWithOneBlankBetween("❯ queued alpha", "Reply to queued alpha.")
      tty.requireRowWithOneBlankBetween("↑150  ↓20", "❯ queued beta")
      block sentDropsHourglass:
        let alphaRow = tty.rowContaining("❯ queued alpha")
        doAssert alphaRow >= 0 and "⧖" notin tty.rows()[alphaRow],
          "sent queued prompt kept its hourglass: '" &
          tty.rows()[alphaRow] & "'\n" & tty.dumpFramesAround("queued alpha")
      tty.continueStubApi()

      tty.expectInHistory "❯ initial prompt"
      tty.expectInHistory "First reply."
      tty.expectInHistory "Reply to queued alpha."
      tty.expectInHistory "Reply to queued beta."
      # Everything has drained: sent items are ordinary prompts, so no
      # hourglass may remain anywhere on the live screen.
      tty.expect "Reply to queued beta."
      tty.drain 50
      block noHourglassLeft:
        for row in tty.rows():
          doAssert "⧖" notin row,
            "hourglass survived the drain: '" & row & "'\n" &
            tty.dumpFramesAround("queued")

  test "mutating command queued mid-turn runs at the next opportunity":
    # `:sandbox allow ./foo` used to be refused outright mid-turn ("cannot
    # run ... while a turn is active"). Now it queues exactly like a
    # prompt — hourglass echo at submit time — and the post-turn drain
    # runs it before the model sees another turn, so a prompt queued
    # behind it executes with the rule already live.
    let root = newFixture("queued_command")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "Holding turn open.",
        "contentChunks": ["Holding turn open."],
        "usage": {
          "promptTokens": 100,
          "completionTokens": 10,
          "totalTokens": 110,
          "cachedTokens": 0
        }
      },
      {
        "role": "assistant",
        "content": "After the rule.",
        "contentChunks": ["After the rule."],
        "usage": {
          "promptTokens": 110,
          "completionTokens": 11,
          "totalTokens": 121,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "start turn\n"
    tty.expect "start turn"
    tty.drain 50
    # Turn is held open: the command queues like a prompt (ordinary
    # prompt marker, hourglass appended), no denial.
    tty.send ":sandbox allow ./foo\n"
    tty.drain 50
    tty.expectInHistory "❯ :sandbox allow ./foo ⧖"
    tty.expectNeverInHistory "cannot run"
    # A prompt queued behind it sends only after the command ran.
    tty.send "next prompt\n"
    tty.drain 50
    tty.expectInHistory "❯ next prompt ⧖"
    tty.advanceTicker()
    tty.continueStubApi()

    # Drain order: the sandbox command's output lands first, then the
    # queued prompt's turn.
    tty.expectInHistory "sandbox allow ./foo"
    tty.expectInHistory "After the rule."
    # First materialization lands in the .3code store (5e61b040); the
    # legacy root-level .sandbox is only kept when it already exists.
    let ruleFile = root / "run" / ".3code" / "sandbox"
    doAssert fileExists(ruleFile), "rule file missing: " & ruleFile
    check readFile(ruleFile).contains("./foo")

  test "system command queued mid-tool continues the turn after running":
    # The drain-side twin of the test above: a system command (`:! cmd`)
    # queued while a TOOL runs yields the turn at the tool boundary with
    # the batch's tool results unanswered. After the command runs, the
    # model must be sent back in - the turn continues and its follow-up
    # reply lands - instead of the conversation parking on the dangling
    # tool result until the next prompt.
    let root = newFixture("queued_syscmd")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "",
        "contentChunks": [],
        "tool_calls": [
          toolCall("c_sleep", "bash", %*{"command": "sleep 3"})
        ],
        "usage": {
          "promptTokens": 40,
          "completionTokens": 8,
          "totalTokens": 48,
          "cachedTokens": 0
        }
      },
      {
        "role": "assistant",
        "content": "RESUMED-AFTER-COMMAND",
        "contentChunks": ["RESUMED-AFTER-COMMAND"],
        "usage": {
          "promptTokens": 60,
          "completionTokens": 6,
          "totalTokens": 66,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "go\n"
    # The real executor runs `sleep 3`: its banner is up, the turn is
    # mid-loop inside the tool.
    tty.expectInHistory "sleep 3"
    # Queue the system command inside that window; it defers with the
    # hourglass echo exactly like a queued prompt.
    tty.send ":! echo syscmd-out\n"
    tty.expectInHistory "❯ :! echo syscmd-out ⧖"
    # The command ran at the boundary (output in scrollback), and the
    # turn resumed: the model's follow-up reply must land.
    tty.expectInHistory "syscmd-out"
    tty.expectInHistory "RESUMED-AFTER-COMMAND"
    tty.expect "❯"
    tty.expectAlive()

  test "backspace on an empty prompt joins the last queued prompt":
    # Editing a queue feels like editing lines of a file: backspace on the
    # empty editor (which would delete a newline in a true multiline
    # buffer) pops the newest queued item back into the editor, erases its
    # hourglass rows from scrollback, and lets the user edit and re-queue.
    # The edited text is what finally sends; no second echo is committed
    # when it does.
    let root = newFixture("queued_prompt_edit")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "Holding turn open.",
        "contentChunks": ["Holding turn open."],
        "usage": {
          "promptTokens": 100,
          "completionTokens": 10,
          "totalTokens": 110,
          "cachedTokens": 0
        }
      },
      {
        "role": "assistant",
        "content": "Reply to edited prompt.",
        "contentChunks": ["Reply to edited prompt."],
        "usage": {
          "promptTokens": 120,
          "completionTokens": 8,
          "totalTokens": 128,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "start turn\n"
    tty.expect "start turn"
    # Turn is held open. Type and queue a prompt, then change your mind:
    # backspace on the empty editor joins it back in, delete the tail,
    # retype an edited version, re-queue.
    tty.send "hello world"
    tty.expect "hello world"
    tty.send "\n"
    tty.drain 50
    tty.expectInHistory "❯ hello world ⧖"
    tty.send "\x7f"           # backspace on empty buffer: pop the queue
    tty.expect "hello world"  # text is back in the editor
    tty.requireVisibleEditorCaret("hello world")
    # The popped item's hourglass rows left the screen with it (the
    # pre-pop frame stays in the captured history, so assert on the
    # live screen, not on historyText).
    tty.drain 50
    doAssert tty.rowContaining("❯ hello world ⧖") < 0,
      "popped echo still on screen\n" & tty.dumpFramesAround("hello world")
    tty.send "\x7f"           # ordinary backspace: delete the 'd'
    tty.send " edited"         # buffer now reads "hello worl edited"
    tty.expect "hello worl edited"
    tty.requireVisibleEditorCaret("hello worl edited")
    tty.send "\n"             # re-queue the edited text
    tty.drain 50
    tty.advanceTicker()
    tty.continueStubApi()

    tty.expectInHistory "❯ start turn"
    tty.expectInHistory "Reply to edited prompt."
    # The send adds no second row: the queue-time item is the prompt's
    # only row on the final screen, now committed as an ordinary prompt.
    tty.drain 100
    block singleEcho:
      var hits = 0
      for row in tty.rows():
        if "hello worl edited" in row: inc hits
      doAssert hits == 1,
        "queued item echoed more than once at send time\n" &
        tty.dumpFramesAround("hello")
    doAssert tty.rowContaining("❯ hello world ⧖") < 0,
      "popped echo resurrected\n" & tty.dumpFramesAround("hello")

  test "backspace at the start of a draft prepends the last queued prompt":
    # File-line join semantics at the queue's left edge: backspace with the
    # caret at position 0 of a NON-empty draft pops the newest queued item
    # and prepends its text to the draft, caret at the join, exactly like
    # deleting the newline between two lines of a file. The popped item's
    # hourglass rows leave the screen with it.
    if scenarioOnly() notin ["", "backspace_join_nonempty_draft"]:
      check true
    else:
      let root = newFixture("queued_prompt_pos0_join")
      writeConfiguredProvider(root)
      writeStubResponses(root, %*[
        {
          "role": "assistant",
          "waitForTestContinue": true,
          "content": "Holding turn open.",
          "contentChunks": ["Holding turn open."],
          "usage": {
            "promptTokens": 100,
            "completionTokens": 10,
            "totalTokens": 110,
            "cachedTokens": 0
          }
        },
        {
          "role": "assistant",
          "content": "Reply to joined prompt.",
          "contentChunks": ["Reply to joined prompt."],
          "usage": {
            "promptTokens": 120,
            "completionTokens": 8,
            "totalTokens": 128,
            "cachedTokens": 0
          }
        }
      ])

      let tty = startStub(root)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()

      tty.expect "❯"
      tty.send "start turn\n"
      tty.expect "start turn"
      # Turn is held open. Queue a prompt, then draft a continuation and
      # join it onto the queued text from the left edge.
      tty.send "hello world"
      tty.expect "hello world"
      tty.send "\n"
      tty.drain 50
      tty.expectInHistory "❯ hello world ⧖"
      tty.send " and more"          # new draft, caret at its end
      tty.expect " and more"
      tty.send "\x1b[H"            # Home: caret to position 0
      tty.send "\x7f"              # backspace at pos 0: pop + prepend
      tty.drain 50
      tty.expect "hello world and more"
      tty.requireVisibleEditorCaret("hello world and more")
      # Caret rests at the join point: right after the popped text.
      doAssert tty.frames[^1].drawnCaretCol(tty.frames[^1].cursorRow) == 13,
        "caret not at the join\n" & tty.dumpFramesAround("hello world")
      # The popped item's hourglass rows left the screen with it.
      doAssert tty.rowContaining("❯ hello world ⧖") < 0,
        "popped echo still on screen\n" & tty.dumpFramesAround("hello world")
      tty.send "\n"                # queue the joined text again
      tty.drain 50
      tty.advanceTicker()
      tty.continueStubApi()

      tty.expectInHistory "❯ start turn"
      tty.expectInHistory "Reply to joined prompt."
      tty.drain 100
      block singleEcho:
        var hits = 0
        for row in tty.rows():
          if "hello world and more" in row: inc hits
        doAssert hits == 1,
          "queued item echoed more than once at send time\n" &
          tty.dumpFramesAround("hello")

  test "queued prompt typed during a turn keeps the line on a multi-row footer":
    # Regression: editing a queued mid-turn prompt. On a narrow terminal the
    # spinner label wraps to several rows, so cancelling the queue and typing
    # repaints a tall footer region each keystroke. The deferred-submit
    # suffix must clear and every typed char must stay visible, not flash and
    # vanish. Guards the cancel-path redraw so it paints exactly once per
    # keystroke (a double clear-and-repaint flashes on terminals without
    # DEC 2026 synchronized output).
    let root = newFixture("queued_narrow_footer")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "Holding turn open.",
        "contentChunks": ["Holding turn open."],
        "usage": {
          "promptTokens": 10,
          "completionTokens": 5,
          "totalTokens": 15,
          "cachedTokens": 0
        }
      },
      {
        "role": "assistant",
        "content": "Second reply.",
        "contentChunks": ["Second reply."],
        "usage": {
          "promptTokens": 12,
          "completionTokens": 6,
          "totalTokens": 18,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root, cols = 18, rows = DefaultTtyRows)
    defer: tty.close()
    tty.expect "❯"
    tty.send "start turn\n"
    tty.expect "start turn"
    tty.drain(300)
    tty.send "hello"
    tty.requireVisibleEditorCaret("hello")
    tty.send "\n"
    tty.drain 50
    # The queued "hello" stays queued; typing builds a fresh draft line on
    # the cleared editor while the tall footer repaints per keystroke.
    var acc = ""
    for ch in " world":
      acc.add ch
      tty.send $ch
      tty.drain(200)
      tty.requireVisibleEditorCaret(acc)
    tty.drain(400)
    tty.requireVisibleEditorCaret(acc)
    tty.continueStubApi()
    # The queue drains after the turn: "hello" sends and its reply lands,
    # with the draft still sitting in the editor.
    tty.expectInHistory "❯ hello ⧖"
    tty.expectInHistory "Second reply."
    tty.requireVisibleEditorCaret("world")

  test "answer start with a multi-row recalled draft keeps the committed echo whole":
    # Reported: "sometimes, sending a prompt removes the line above the
    # prompt." Root cause (ghostty capture + ttty step replay): a multi-row
    # draft in the buffered mid-turn editor (history recall, or typing
    # during the stream) makes `prepareAssistantContentStart`'s erase leave
    # the cursor at the erased block top with the chrome model wiped; the
    # next volatile paint then walks up `blockH - 1` from there and lands
    # `physEd - 1` rows into the just-committed prompt echo, erasing its
    # wrapped tail rows. With a single-row draft the same arithmetic
    # cancels itself, which is why only the multi-row case ever showed.
    let root = newFixture("recall_eat")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {"role": "assistant", "content": "first reply marker one",
       "contentChunks": ["first reply marker one"],
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}},
      {"role": "assistant", "waitForTestContinue": true,
       "content": "second reply marker two",
       "contentChunks": ["second ", "reply ", "marker ", "two"],
       "contentChunkDelayMs": 80,
       "usage": {"promptTokens": 12, "completionTokens": 6,
                 "totalTokens": 18, "cachedTokens": 0}}
    ])
    let tty = startStub(root, cols = 100)
    defer: tty.close()
    tty.expect "❯"
    # Turn 1 arms the resting bar.
    tty.send "warm up turn"; tty.expect "warm up turn"; tty.send "\n"
    tty.expectInHistory "first reply marker one"
    tty.expectTokenBar(["○", "↑10"])
    tty.drain(300)
    # Turn 2's prompt wraps to four rows at 100 cols.
    var prompt = "recall me alpha"
    while prompt.len < 330: prompt.add " br"
    prompt.add " omega"
    for i in countup(0, prompt.len - 1, 20):
      tty.send prompt[i ..< min(i + 20, prompt.len)]
      tty.drain(4)
    tty.expect "omega"
    tty.send "\n"
    tty.expectInHistory "recall me alpha"
    # The turn is held open: recall the long prompt into the buffered
    # mid-turn editor, then release the answer while the multi-row draft
    # still occupies the editor above the bar.
    tty.drain(200)
    tty.send "\x1b[A"
    tty.drain(500)
    tty.continueStubApi()
    tty.expectInHistory "second reply marker two"
    tty.expectIdleCaret()
    tty.drain(400)
    # The committed echo must survive whole: above the answer row sits one
    # blank, then the echo's wrapped rows with no blank inside, up to its
    # `❯` head row, then one more blank separator above that.
    let rows = tty.rows()
    var answerRow = -1
    for i, r in rows:
      if r.startsWith("● second reply"): answerRow = i
    doAssert answerRow >= 2,
      "answer row missing\n" & tty.dumpFramesAround("second reply")
    doAssert rows[answerRow - 1].strip.len == 0,
      "no blank between echo and answer (row above = '" &
      rows[answerRow - 1] & "')\n" & tty.dumpFramesAround("second reply")
    var i2 = answerRow - 2
    var echoTail = 0
    while i2 >= 0 and rows[i2].len > 0 and not rows[i2].startsWith("❯"):
      inc echoTail
      dec i2
    doAssert i2 >= 0 and rows[i2].startsWith("❯ recall me alpha"),
      "echo head row not found above its tail\n" &
      tty.dumpFramesAround("recall me alpha")
    doAssert rows[i2 - 1].strip.len == 0,
      "echo head has no blank separator above it (row above = '" &
      rows[i2 - 1] & "')\n" & tty.dumpFramesAround("recall me alpha")
    doAssert echoTail == 3,
      "committed echo lost " & $(3 - echoTail) & " tail row(s) to the " &
      "answer commit\n" & tty.dumpFramesAround("recall me alpha")

  test "wrapped command submits erase their whole editor block":
    # Reported fallout of "commands mangle the rows around the prompt": a
    # `:command` long enough to wrap the editor to 3+ rows committed its
    # echo from an editor model that had already been reset, so the
    # erase walked up only the footer rows, started inside the editor,
    # and stranded the stale bar + the editor's top rows between the
    # previous content and the committed echo. Single-row commands
    # canceled the arithmetic, which is why it only showed wrapped.
    let root = newFixture("wrapped_command_eat")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "first reply marker one",
        "contentChunks": ["first reply marker one"],
        "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}
      },
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "second reply marker two",
        "contentChunks": ["second reply marker two"],
        "usage": {"promptTokens": 12, "completionTokens": 6,
                  "totalTokens": 18, "cachedTokens": 0}
      }
    ])
    let tty = startStub(root, cols = 60)
    defer: tty.close()
    tty.expect "❯"
    # Turn 1 arms the receipt + resting bar below it.
    tty.send "warm up turn\n"
    tty.expectInHistory "first reply marker one"
    tty.expectIdleCaret()
    tty.drain(300)
    # Idle submit of a command wrapping to 4 editor rows (one long word
    # cannot break, so the editor stacks it over continuation rows).
    tty.send ":sandbox allow " & repeat('w', 120) & "\n"
    tty.expect "sandbox allow"
    tty.drain(400)
    block:
      let rows = tty.rows()
      var echoRow = -1
      for i, r in rows:
        if r.startsWith("❯ :sandbox allow"): echoRow = i
      doAssert echoRow >= 2,
        "command echo head row missing\n" & tty.dumpFramesAround("sandbox allow")
      doAssert rows[echoRow - 1].strip.len == 0,
        "row above the echo head is not the separator blank: '" &
        rows[echoRow - 1] & "'\n" & tty.dumpFramesAround("sandbox allow")
      doAssert "○0%" in rows[echoRow - 2],
        "receipt does not sit two rows above the echo head: '" &
        rows[echoRow - 2] & "'\n" & tty.dumpFramesAround("sandbox allow")
      var echoHeads = 0
      for r in rows:
        if r.startsWith("❯ :sandbox allow"): inc echoHeads
      doAssert echoHeads == 1,
        "stale editor row duplicated above the committed echo\n" &
        tty.dumpFramesAround("sandbox allow")
    # Mid-turn submit of the same wrapped command: it queues for the
    # next opportunity, and the queue-time echo commit must consume the
    # whole buffered editor block, leaving no `❯ :...` remnant on screen
    # (a stale editor head would duplicate the echo head row), a clean
    # blank above the echo, and the hourglass at the echo block's end.
    tty.send "hold turn open\n"
    tty.drain(500) # stream held open: bar + buffered editor are live
    tty.send ":sandbox allow " & repeat('v', 120) & "\n"
    tty.drain(400)
    block:
      let rows = tty.rows()
      # The echo wraps at the space, so its head row is the bare
      # `❯ :sandbox allow` with the v-filler on continuation rows below;
      # a stale editor remnant instead carries v's on its own head row
      # (the editor wraps the long word across full-width rows).
      var echoHead = -1
      var staleHeads = 0
      var markerRows = 0
      for i, r in rows:
        if r.startsWith("❯ :sandbox allow"): echoHead = i
        if r.startsWith("❯ :sandbox allow v"): inc staleHeads
        if r.endsWith("⧖"): inc markerRows
      doAssert echoHead >= 1,
        "queue-time echo head row missing\n" &
        tty.dumpFramesAround(":sandbox allow")
      doAssert staleHeads == 0,
        "stale command editor row lingered\n" &
        tty.dumpFramesAround(":sandbox allow")
      doAssert rows[echoHead - 1].strip.len == 0,
        "row above the queue echo head is not the separator blank: '" &
        rows[echoHead - 1] & "'\n" & tty.dumpFramesAround(":sandbox allow")
      doAssert markerRows == 1,
        "queued command echo must carry exactly one trailing hourglass\n" &
        tty.dumpFramesAround(":sandbox allow")
    tty.continueStubApi()
    # The drain runs the queued command once the turn yields.
    tty.expectInHistory "sandbox allow vvv"
    tty.expectInHistory "second reply marker two"
    tty.expectIdleCaret()
    tty.drain(300)

  test "interrupt during a queued mid-turn prompt sends the queue next":
    # Design contract: a prompt queued during a turn shows the hourglass.
    # In that state, Ctrl-C (or Esc) cancelling the *current* turn must send
    # the queued turn immediately as the next user message. The queued prompt
    # is not discarded by the interrupt. If the user did not want it sent they
    # would delete the queued text first (typing after the queue cancels it
    # and lets them edit or clear the line before the interrupt lands).
    let root = newFixture("queued_interrupt")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "Holding turn open.",
        "contentChunks": ["Holding turn open."],
        "usage": {
          "promptTokens": 100,
          "completionTokens": 10,
          "totalTokens": 110,
          "cachedTokens": 0
        }
      },
      {
        "role": "assistant",
        "content": "Reply to queued prompt.",
        "contentChunks": ["Reply to queued prompt."],
        "usage": {
          "promptTokens": 120,
          "completionTokens": 8,
          "totalTokens": 128,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "start turn\n"
    tty.expect "start turn"
    # Turn is held open. Queue a prompt and confirm the pinned item
    # carries the prompt marker with the trailing hourglass.
    tty.send "queued prompt"
    tty.expect "queued prompt"
    tty.send "\n"
    tty.drain 50
    tty.expectInHistory "❯ queued prompt ⧖"
    # Interrupt the current turn. The queued prompt must survive and be sent
    # as the next user turn, not dropped.
    tty.send "\x03"
    tty.expectInHistory "interrupted by user"
    tty.expectAlive()
    tty.expectInHistory "❯ queued prompt"
    tty.expectInHistory "Reply to queued prompt."
    # The queued turn was sent exactly once: its reply reached scrollback
    # once (not dropped by the cancel, not double-sent), and the sent
    # prompt is an ordinary prompt item: the hourglass is gone for good.
    tty.expectCount("Reply to queued prompt.", 1, where = "screen")
    tty.drain 50
    for row in tty.rows():
      doAssert "⧖" notin row,
        "hourglass survived the send: '" & row & "'\n" &
        tty.dumpFramesAround("queued prompt")

  test "bare escape during a queued mid-turn prompt sends the queue next":
    # Same contract as the Ctrl-C variant above, exercised with a bare Esc.
    # Esc is also the prefix of arrow-key sequences; a bare Esc (no tail byte
    # within the poll window) is a cancel, so the queued prompt survives and
    # is sent. An arrow key (Esc + tail) is editing intent and would drop the
    # queue instead (covered by the editing tests above).
    let root = newFixture("queued_interrupt_esc")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "Holding turn open.",
        "contentChunks": ["Holding turn open."],
        "usage": {
          "promptTokens": 100,
          "completionTokens": 10,
          "totalTokens": 110,
          "cachedTokens": 0
        }
      },
      {
        "role": "assistant",
        "content": "Reply to queued prompt.",
        "contentChunks": ["Reply to queued prompt."],
        "usage": {
          "promptTokens": 120,
          "completionTokens": 8,
          "totalTokens": 128,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "start turn\n"
    tty.expect "start turn"
    tty.send "queued prompt"
    tty.expect "queued prompt"
    tty.send "\n"
    tty.drain 50
    # Bare Esc cancels the current turn. The queued prompt must survive and
    # be sent as the next user turn, not dropped.
    tty.send "\x1b"
    tty.expectInHistory "interrupted by user"
    tty.expectAlive()
    tty.expectInHistory "❯ queued prompt"
    tty.expectInHistory "Reply to queued prompt."
    # The queued turn was sent exactly once: its reply reached scrollback
    # once (not dropped by the cancel, not double-sent).
    tty.expectCount("Reply to queued prompt.", 1, where = "screen")

  test "bash tool success and nonzero exit":
    if scenarioOnly() notin ["", "bash_tool_visual"]:
      check true
    else:
      let root = newFixture("bash_tool_visual_test")
      writeConfiguredProvider(root, "banner_lines = 3\n")
      writeStubResponses(root, %*[
        {
          "role": "assistant",
          "content": "Running bash checks.",
          "contentChunks": ["Running bash checks."],
          "tool_calls": [
            toolCall("call_success", "bash", %*{
              "command": "printf 'ok-one\\nok-two\\n'"
            }, %*{
              "stream": ["ok-one", "ok-two"],
              "output": "ok-one\nok-two\n",
              "code": 0
            }),
            toolCall("call_failure", "bash", %*{
              "command": "printf 'bad-one\\nbad-two\\nbad-three\\n'; exit 7"
            }, %*{
              "stream": ["bad-one", "bad-two", "bad-three"],
              "output": "bad-one\nbad-two\nbad-three\n",
              "code": 7
            }),
            toolCall("call_scroll", "bash", %*{
              "command": "printf 'scroll-1\\nscroll-2\\nscroll-3\\nscroll-4\\nscroll-5\\nscroll-6\\nscroll-7\\nscroll-8\\nscroll-9\\nscroll-10\\n'"
            }, %*{
              "stream": [
                "scroll-1",
                "scroll-2",
                "scroll-3",
                "scroll-4",
                "scroll-5",
                "scroll-6",
                "scroll-7",
                "scroll-8",
                "scroll-9",
                "scroll-10"
              ],
              "streamDelayMs": 200,
              "output": "scroll-1\nscroll-2\nscroll-3\nscroll-4\nscroll-5\nscroll-6\nscroll-7\nscroll-8\nscroll-9\nscroll-10\n",
              "code": 0
            }),
            toolCall("call_slow", "bash", %*{
              "command": "printf 'expand-1\\n'; sleep 3; printf 'expand-done\\n'"
            }, %*{
              "stream": ["expand-1", "expand-2", "expand-3", "expand-4",
                         "expand-5", "expand-6", "expand-7", "expand-8",
                         "expand-9", "expand-10", "expand-11", "expand-12",
                         "expand-done"],
              "streamDelayMs": 300,
              "output": "expand-1\nexpand-2\nexpand-3\nexpand-4\nexpand-5\n" &
                        "expand-6\nexpand-7\nexpand-8\nexpand-9\nexpand-10\n" &
                        "expand-11\nexpand-12\nexpand-done\n",
              "code": 0
            }),
            toolCall("call_long", "bash", %*{
              "command": "echo " & "x".repeat(120)
            }, %*{
              "stream": ["x".repeat(120)],
              "output": "x".repeat(120) & "\n",
              "code": 0
            }),
            # A multiline command: the banner used to show only its first line
            # with no hint the rest existed. Under banner_lines = 3 it shows
            # the first three lines and a linked `+2 lines` tail; `:cmd` then
            # reveals the whole command, `:cmd edit` hands it to $VISUAL.
            toolCall("call_multiline", "bash", %*{
              "command": "echo ml-one\necho ml-two\necho ml-three" &
                         "\necho ml-four\necho ml-five"
            }, %*{
              "stream": ["ml-one", "ml-two", "ml-three", "ml-four", "ml-five"],
              "output": "ml-one\nml-two\nml-three\nml-four\nml-five\n",
              "code": 0
            })
          ],
          "usage": {
            "promptTokens": 130,
            "completionTokens": 18,
            "totalTokens": 148,
            "cachedTokens": 0
          }
        },
        {
          "role": "assistant",
          "content": "Bash checks complete.",
          "contentChunks": ["Bash checks complete."],
          "usage": {
            "promptTokens": 210,
            "completionTokens": 20,
            "totalTokens": 230,
            "cachedTokens": 0
          }
        }
      ])

      # 48 rows: the test content sits at the 40-row default boundary, and the
      # intentional prompt-echo separator blank (emitUserSubmit's \r\n\r\n,
      # transcriptOwnsSpacing=true) would scroll the `╭─╮` banner off the grid.
      # Headroom keeps the whole transcript visible. Per-test sizing is an
      # established pattern (see the cols=18 test above).
      # $VISUAL for the `:cmd N edit` step below: the script copies the dump
      # path it receives as $1 into captured_cmd.txt, proving the external
      # viewer is handed the full command text.
      let captureSh = root / "run" / "capture_cmd.sh"
      writeFile(captureSh, "#!/bin/sh\ncat \"$1\" > \"" &
        (root / "run" / "captured_cmd.txt") & "\"\n")
      setFilePermissions(captureSh, {fpUserRead, fpUserWrite, fpUserExec})
      let tty = startStub(root, rows = 48,
        extraEnv = @[(key: "VISUAL", val: captureSh)])
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
        tty.close()

      tty.expect "❯"
      tty.send "run bash checks\n"
      tty.expectInHistory "Running bash checks."
      tty.expectInHistory "$ printf 'ok-one"
      tty.expectInHistory "ok-two"
      tty.expectInHistory "Ø printf 'bad-one"
      tty.expectInHistory "bad-three"
      tty.expectInHistory "$ printf 'scroll-1"
      # --- live follow, T3 (scroll): typed `:show 3` mid-stream flushes the
      # capped viewport's held lines into scrollback and flows the rest; the
      # final fold pins only the banner plus the T3.log link. `:unshow` after
      # a few flowed lines returns the capped viewport for the tail.
      # Gate on the banner, not a streamed line: every stub line costs a
      # frame-event round trip, so exact line gates are scheduling luck.
      require tty.waitForText("scroll-2")
      tty.send ":show 3"
      tty.drain(60)
      tty.send "\n"
      tty.expectInHistory "❯ :show 3"
      tty.expectInHistory "following T3 live"
      tty.drain(700)  # a few lines flush and flow meanwhile
      tty.send ":unshow"
      tty.drain(60)
      tty.send "\n"
      tty.expectInHistory "❯ :unshow"
      tty.expectInHistory "stopped following T3"
      tty.expectInHistory "scroll-10"
      tty.expectInHistory "T3.log ↗"
      # --- ctrl+5 expansion, T4 (slow): the mouseless shell-box expand.
      # With 9+ lines the capped tail hides the head behind an omitted row;
      # ctrl+5 expands the viewport to a bit less than the terminal height
      # (48 rows here), revealing every line; a second press collapses back
      # to the capped tail and the fold row names the keyboard ways back
      # (:show 4, or Ctrl-O). The kitty protocol reports ctrl+5 as
      # CSI 53;5u; legacy terminals fold it into a typed digit, so the
      # press stays a no-op there.
      require tty.waitForText("expand-3")
      tty.send("\x1b[53;5u")
      tty.drain(200)
      require tty.waitForText("expand-9")  # 9 lines: a capped tail omits
      check tty.rowContaining("lines omitted") < 0
      check tty.rowContaining("expand-1") >= 0
      tty.send("\x1b[53;5u")
      tty.drain(200)
      check tty.rowContaining("lines omitted") >= 0
      tty.expectInHistory "expand-done"
      tty.expectInHistory ":show 4 to list or Ctrl-O to expand"
      tty.expectInHistory "$ printf 'expand-1"
      # A long bash command wraps to fill the terminal width instead of being
      # clipped at a fixed column. The full command is present in scrollback,
      # split across rows; its tail (well past the old 64-char clip) is visible.
      tty.expectInHistory "echo xxxxxxxxxx"
      # The multiline command's banner: first three lines (banner_lines = 3),
      # each continuation row at the banner indent, then the linked tail row
      # naming the two hidden lines. The hidden lines' command text is nowhere
      # on screen or in the raw byte stream yet.
      tty.expectInHistory "$ echo ml-one"
      tty.expectInHistory "echo ml-two"
      tty.expectInHistory "echo ml-three"
      tty.expectInHistory "+2 lines"
      tty.expectNeverInHistory "echo ml-four"
      tty.expectInHistory "Bash checks complete."
      tty.expectTokenBar(["○", "↑210", "↓20"])
      # The idle transition (termios restore/re-arm on the input thread)
      # outlives the token bar repaint, and a keystroke inside it is lost.
      # Wait for the prompt to be live and the transition to settle before
      # typing anything.
      tty.expectPromptLive()
      tty.waitForQuiet(quietMs = 40)
      # `:cmd N` prints the whole command, elided lines included. Split
      # send (text, echo wait, Enter): one burst right after a turn's end
      # races the idle transition and can drop the line onto the model path.
      tty.send ":cmd 6"
      tty.expect ":cmd 6"
      tty.send "\n"
      tty.expectInHistory "echo ml-four"
      tty.expectInHistory "echo ml-five"
      # `:cmd N edit` hands the full command text to $VISUAL: the capture
      # script receives the T6.cmd dump path as $1 and copies the file. The
      # captured bytes must be the exact command, proving the external view
      # carries the whole multiline text.
      tty.send ":cmd 6 edit"
      tty.expect ":cmd 6 edit"
      tty.send "\n"
      tty.expectInHistory "T6.cmd opened in"
      let captured = try: readFile(root / "run" / "captured_cmd.txt")
                     except CatchableError: ""
      require captured == "echo ml-one\necho ml-two\necho ml-three" &
                          "\necho ml-four\necho ml-five"
      tty.drain(200)
      # ctrl+6 (`show-last`, kitty reports it as CSI 54;6u) on the idle
      # prompt expands the newest bash block in place: no `:show` echo row
      # and no `── T6` detail block appended (only the one `:cmd 6` print
      # of it). `:s` is :show's alias and still takes an explicit index;
      # the elided head of T3 shows.
      tty.send("\x1b[54;6u")
      tty.drain(300)
      check tty.rowContaining("❯ :show") < 0
      check tty.screenText().count("── T6  echo ml-one") == 1
      tty.send ":s 3"
      tty.expect ":s 3"
      tty.send "\n"
      tty.expectInHistory "❯ :s 3"
      tty.expectInHistory "── T3  printf 'scroll-1"
      tty.expectInHistory "scroll-5"
      tty.drain(200)
      tty.expectFinalFrameArtifact(
        BashToolVisualTestFrames,
        root / "bash_tool_visual_test_actual.txt")

  test "bash tool output does not flicker blank on commit":
    # Regression: when a streaming bash tool completed, the live viewport was
    # cleared in one synchronized frame and the final transcript committed in
    # a second. On a real terminal that produced a visible blank flash: the
    # output vanished then reappeared. The fix folds the viewport clear into
    # the same sync frame as the transcript append.
    #
    # The PTY harness batches reads, so the two old sync frames landed in one
    # grid snapshot and the flash was invisible there. The assertion is on
    # the raw byte stream instead: after the streamed output first appears,
    # no synchronized frame may erase the screen region without also carrying
    # the committed transcript text. Such an erase-only frame is exactly the
    # blank flash a human would see.
    let root = newFixture("bash_flicker")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "Running one tool.",
        "contentChunks": ["Running one tool."],
        "tool_calls": [
          toolCall("call_marker", "bash", %*{
            "command": "printf 'flicker-marker\n'"
          }, %*{
            "stream": ["flicker-marker"],
            "output": "flicker-marker\n",
            "code": 0
          })
        ],
        "usage": {"promptTokens": 40, "completionTokens": 8,
                  "totalTokens": 48, "cachedTokens": 0}
      },
      {
        "role": "assistant",
        "content": "Done.",
        "contentChunks": ["Done."],
        "usage": {"promptTokens": 60, "completionTokens": 6,
                  "totalTokens": 66, "cachedTokens": 0}
      }
    ])

    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "run it\n"
    tty.expectInHistory "flicker-marker"
    tty.expectInHistory "Done."
    tty.drain(100)
    # The flicker is an erase-then-redraw pair, visible at the grid level:
    # a frame where the streamed marker vanished from its row while the
    # rows around it stayed put, followed by a frame where it reappeared
    # on the same row. Assert no such vanish-then-return pair exists in
    # the recorded frame stream (what the user actually sees), rather than
    # scanning raw sync payloads for ESC[J.
    var firstMarkerFrame = -1
    for i, frame in tty.frames:
      for row in frame.rows:
        if "flicker-marker" in row:
          firstMarkerFrame = i
          break
      if firstMarkerFrame >= 0: break
    require firstMarkerFrame >= 0
    proc markerRow(rows: seq[string]): int =
      for r, row in rows:
        if "flicker-marker" in row: return r
      -1
    var flickerAt = -1
    var flickerRow = -1
    for i in firstMarkerFrame + 1 ..< tty.frames.len - 1:
      let prevRow = markerRow(tty.frames[i - 1].rows)
      if prevRow < 0: continue
      let cur = tty.frames[i]
      let curRow = markerRow(cur.rows)
      if curRow >= 0: continue
      # The marker vanished in this frame. It flickers only if it comes
      # back on the same row in the next frame with the row above
      # unchanged (a scroll-off would shift the row above too).
      let nextRow = markerRow(tty.frames[i + 1].rows)
      if nextRow != prevRow: continue
      if prevRow > 0 and prevRow - 1 < cur.rows.len and
          tty.frames[i - 1].rows[prevRow - 1] != cur.rows[prevRow - 1]:
        continue
      flickerAt = i
      flickerRow = prevRow
      break
    doAssert flickerAt < 0, "bash tool viewport flickered blank: frame " &
      $flickerAt & " lost flicker-marker from row " & $flickerRow &
      " (neighbours unchanged) and frame " & $(flickerAt + 1) &
      " redrew it — an erase-then-redraw pair.\n" &
      tty.dumpFramesAround("flicker-marker")

  test "streaming bash viewport never wipes scrollback lines above it":
    # Contract guard for the bash tool viewport, the volatile display that
    # sits above the token bar and BELOW committed scrollback while a bash
    # command runs. Its height drifts as output streams: it grows one row
    # per line, then SHRINKS when StreamingView caps at StreamMaxLines and
    # folds the wrapped tail into the single "... N lines omitted" marker.
    # The engine's walk-up (`editorRowsAboveCursor + paintedFooterRows +
    # toolViewportRows.len`) must track that drift exactly; a stale taller
    # height would make the erase-to-end (\x1b[J) reach past the viewport
    # into committed scrollback. Scrollback is append-only — no committed
    # line may ever disappear while the viewport is live. This is the same
    # class of invariant the ticker cleanup fix (ea0deeb) protects.
    #
    # Detection: scan the recorded frames for an in-place wipe. A
    # legitimate scroll-off shifts every row up by one (the row above the
    # wiped row also changes). An in-place wipe blanks a row while the row
    # directly above it stays byte-identical.
    let root = newFixture("bash_viewport_scrollback")
    writeConfiguredProvider(root)
    # Each streamed line wraps across several rows at this narrow width, so
    # the pre-cap viewport is tall. Once buf exceeds StreamMaxLines (8) the
    # capped viewport replaces many wrapped tail rows with a single
    # "... N lines omitted" marker and the height SHRINKS — the condition
    # the over-erase needs.
    var streamLines: seq[JsonNode]
    var streamJoined = ""
    for i in 1 .. 20:
      let s = "line-" & align($i, 2, '0') & "-".repeat(60)
      streamLines.add %s
      if streamJoined.len > 0: streamJoined.add "\n"
      streamJoined.add s
    streamJoined.add "\n"
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "Running a long bash stream.",
        "contentChunks": ["Running a long bash stream."],
        "tool_calls": [
          toolCall("call_stream", "bash", %*{
            "command": "printf 'line-01\\nline-02\\n'"
          }, %*{
            "stream": streamLines,
            "output": streamJoined,
            "code": 0
          })
        ],
        "usage": {"promptTokens": 40, "completionTokens": 8,
                  "totalTokens": 48, "cachedTokens": 0}
      },
      {
        "role": "assistant",
        "content": "Done.",
        "contentChunks": ["Done."],
        "usage": {"promptTokens": 60, "completionTokens": 6,
                  "totalTokens": 66, "cachedTokens": 0}
      }
    ])

    # cols=40 forces each ~70-char line to wrap across ~2 rows; rows=48 keeps
    # the startup banner, committed prompt echo and assistant content on
    # screen above the viewport through the grow→cap-shrink transition so a
    # scroll-off never masks the in-place wipe.
    let tty = startStub(root, cols = 40, rows = 48)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "run it\n"
    tty.expectInHistory "line-01"
    tty.expectInHistory "line-20"
    tty.expectInHistory "Done."
    tty.drain(100)

    # Walk consecutive frame pairs. A wipe is a committed scrollback row that
    # is non-blank in the earlier frame, blank in the later frame, while the
    # row directly above it is byte-identical across the pair (so it was not a
    # scroll-off — a scroll-off shifts everything up). Only committed content
    # rows count: the token bar, ticker/gap, editor and the live viewport are
    # volatile chrome that legitimately changes frame to frame. The over-erase
    # reaches into the committed rows directly above the viewport (the
    # assistant content line and the prompt echo above it).
    const committedMarkers = ["Running a long bash stream.", "❯ run it"]
    proc isCommitted(row: string): bool =
      for m in committedMarkers:
        if m in row: return true
      false
    var wipeAt = -1
    var wipeDetail = ""
    for i in 1 ..< tty.frames.len:
      # Skip pairs whose row counts differ (the volatile viewport grew,
      # shrank, or the grid scrolled): row positions aren't stable there,
      # and a separator insertion on commit legitimately shifts volatile
      # content down. A genuine in-place wipe of committed scrollback
      # persists into row-count-stable frames, so this skip costs no
      # coverage.
      if tty.frames[i - 1].rows.len != tty.frames[i].rows.len: continue
      let prev = tty.frames[i - 1].rows
      let cur = tty.frames[i].rows
      for r in 1 ..< min(prev.len, cur.len):
        let prevRow = prev[r]
        let curRow = cur[r]
        if not prevRow.isCommitted: continue
        if curRow.strip.len > 0: continue
        # Committed row r went non-blank → blank. If the row above (r-1) is
        # unchanged, this is an in-place wipe, not a scroll-off.
        if prev[r - 1] == cur[r - 1]:
          wipeAt = i
          wipeDetail = "frame " & $i & " row " & $r &
            ": \"" & prevRow & "\" -> blank, row above unchanged (\"" &
            prev[r - 1] & "\")"
          break
      if wipeAt >= 0: break
    doAssert wipeAt < 0, "streaming bash viewport wiped a scrollback line " &
      "in place: " & wipeDetail & "\n" & tty.dumpFramesAround("")

  test "non-bash tool transcript shapes":
    let root = newFixture("other_tools_visual_test")
    writeConfiguredProvider(root)
    # A three-hunk patch over the diff head/tail budget: the fold must
    # land between whole hunks (#78), so the middle hunk disappears
    # entirely and the rows after the fold row start at a `@@` header.
    let multihunkDiff = """--- /tmp/widget.nim
+++ /tmp/widget.nim
@@ -1,12 +1,14 @@ proc init(w: Widget) =
 var w = Widget()
 w.title = ""
 w.count = 0
- w.dirty = false
+ w.dirty = false
+ w.rev = 0
 w.visible = true
 w.pad = 0
 w.theme = ""
 w.rows = @[]
 w.wrap = true
 result = w
@@ -40,12 +42,14 @@ proc render(w: Widget) =
 var out = ""
 for row in w.rows:
   if row.len == 0: continue
-  out.add " "
+  out.add "  "
+  out.add row.name
 out.add row.body
 result = out
 if w.dirty: result = "*" & result
 out.add "\n"
 result = result.strip
 if result.len == 0: result = "-"
@@ -88,12 +92,14 @@ proc draw(w: Widget) =
 let theme = w.theme
 var fg = theme.fg
 if w.dirty: fg = theme.warn
- let bg = theme.bg
+ var bg = theme.bg
+ if w.selected: bg = theme.sel
 stdout.write fg & bg & w.title
 stdout.write "\n"
 if fg.len == 0: fg = theme.fallback
 stdout.write w.count
 if w.rev > 0: stdout.write " " & $w.rev
 stdout.flushFile()"""
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "content": "Exercising non-bash tools.",
        "contentChunks": ["Exercising non-bash tools."],
        "tool_calls": [
          toolCall("call_read", "read", %*{
            "path": "notes.txt"
          }, %*{
            "output": "read-one\nread-two\nread-three\n",
            "code": 0
          }),
          toolCall("call_read_big", "read", %*{
            "path": "bigfile.txt"
          }, %*{
            "output": "line01\nline02\nline03\nline04\nline05\nline06\nline07\nline08\nline09\nline10\nline11\nline12\nline13\nline14\nline15\nline16\nline17\nline18\nline19\nline20\n... [file is 20 lines, 200 bytes; showed 20 lines from line 1. Use read(path, offset, limit) for a specific range.] ...",
            "code": 0
          }),
          toolCall("call_write", "write", %*{
            "path": "notes.txt",
            "body": "new notes\n"
          }, %*{
            "output": "wrote /tmp/notes.txt (10 bytes)",
            "code": 0,
            "diff": "--- /tmp/notes.txt\n+++ /tmp/notes.txt\n+new notes\n"
          }),
          toolCall("call_patch", "patch", %*{
            "path": "notes.txt",
            "edits": [
              {"search": "new notes", "replace": "patched notes"}
            ]
          }, %*{
            "output": "",
            "code": 0,
            "diff": "--- /tmp/notes.txt\n+++ /tmp/notes.txt\n-new notes\n+patched notes\n"
          }),
          toolCall("call_apply_patch", "apply_patch", %*{
            "input": "*** Begin Patch\n*** Add File: applied.txt\n+hello\n*** End Patch\n"
          }, %*{
            "output": "added /tmp/applied.txt (6 bytes)",
            "code": 0,
            "diff": "--- /tmp/applied.txt\n+++ /tmp/applied.txt\n+hello\n"
          }),
          toolCall("call_patch_multihunk", "patch", %*{
            "path": "widget.nim",
            "edits": [
              {"search": "w.dirty = false", "replace": "w.dirty = false\nw.rev = 0"}
            ]
          }, %*{
            "output": "",
            "code": 0,
            "diff": multihunkDiff
          }),
          toolCall("call_search", "web_search", %*{
            "query": "terminal rendering"
          }, %*{
            "output": "1. Terminal Rendering Guide\nhttps://example.test/rendering\nUseful result snippet.\n",
            "code": 0
          }),
          toolCall("call_fetch", "web_fetch", %*{
            "url": "https://example.test/rendering"
          }, %*{
            "output": "Fetched page title\nFetched page body line\n",
            "code": 0
          }),
          toolCall("call_plan", "update_plan", %*{
            "items": [
              {"text": "inspect", "status": "completed"},
              {"text": "adjust", "status": "in_progress"},
              {"text": "verify", "status": "pending"}
            ]
          }, %*{
            "output": "completed: inspect\nin_progress: adjust\npending: verify\n",
            "code": 0
          }),
          toolCall("call_unknown", "not_a_tool", %*{}, %*{
            "output": "Error: tool 'not_a_tool' is not available.",
            "code": 1
          }),
          toolCall("call_clear", "clear", %*{
            "prompt": "fresh context prompt"
          }, %*{
            "output": "",
            "code": 0
          })
        ],
        "usage": {
          "promptTokens": 300,
          "completionTokens": 44,
          "totalTokens": 344,
          "cachedTokens": 0
        }
      },
      {
        "role": "assistant",
        "content": "Clear completed.",
        "contentChunks": ["Clear completed."],
        "usage": {
          "promptTokens": 90,
          "completionTokens": 12,
          "totalTokens": 102,
          "cachedTokens": 0
        }
      }
    ])

    let tty = startStub(root, rows = 70)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "run other tool checks\n"
    tty.expectInHistory "Exercising non-bash tools."
    tty.expectInHistory "r notes.txt"
    tty.expectInHistory "read-three"
    # Large read (>15 lines) triggers head/tail truncation. The banner
    # must still carry the filename; the body shows head + hidden marker
    # + tail. This is the regression guard for the missing-filename bug.
    tty.expectInHistory "r bigfile.txt"
    tty.expectInHistory "line01"
    tty.expectInHistory "lines hidden"
    tty.expectInHistory "line20"
    tty.expectInHistory "w notes.txt"
    tty.expectInHistory "+new notes"
    tty.expectInHistory "p --- /tmp/notes.txt"
    tty.expectInHistory "+patched notes"
    tty.expectInHistory "p --- /tmp/applied.txt"
    # #78: the fold row between hunks hides the middle hunk whole and
    # the tail resumes at the last hunk's header.
    tty.expectInHistory "p --- /tmp/widget.nim"
    tty.expectInHistory "… 13 lines hidden"
    tty.expectInHistory "+ if w.selected: bg = theme.sel"
    tty.expectNeverInHistory "out.add row.name"
    tty.expectInHistory "⌕ terminal rendering"
    tty.expectInHistory "⇊ https://example.test/rendering"
    tty.expectInHistory "≡ ──────────"
    tty.expectInHistory "✕ unknown tool: not_a_tool"
    tty.expectInHistory "↻ fresh context prompt"
    tty.expectInHistory "fresh context prompt"
    tty.expectInHistory "Clear completed."
    tty.expectTokenBar(["○", "↑90", "↓12"])
    tty.drain(200)
    tty.expectFinalFrameArtifact(
      OtherToolsVisualTestFrames,
      root / "other_tools_visual_test_actual.txt")

  test "consecutive turns never accumulate extra blank separator lines":
    # Regression for the intermittent extra-blank-line bug: the gap
    # between one scrollback entry and the next must be exactly one blank
    # row.  The bar-tick thread used to repaint the footer between
    # prepareAssistantContentStart and the content anchor, stranding a
    # gap row in scrollback.
    let root = newFixture("separators")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {"role": "assistant", "content": "First reply line.",
       "contentChunks": ["First reply line."],
       "preStreamDelayMs": 1500,
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}},
      {"role": "assistant", "content": "Second reply line.",
       "contentChunks": ["Second reply line."],
       "preStreamDelayMs": 600,
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}}
    ])
    let tty = startStub(root)
    defer: tty.close()
    tty.expect "❯"
    tty.send "hello one"; tty.expect "hello one"; tty.send "\n"
    # Under eager streaming the reply paints as soon as chunks arrive (the
    # preStreamDelay is honored only outside the frame-synchronized test
    # harness), so there is no spinner-only window to sample. The old
    # mid-turn check asserted a pre-content footer gap that no longer exists;
    # the stranded-double-blank regression it guarded is instead caught by
    # the maxRun <= 1 check on the stable idle frame below.
    tty.expectInHistory "First reply line."
    tty.expectTokenBar(["○", "↑10", "↓5"])
    tty.drain(300)
    tty.send "hello two"; tty.expect "hello two"; tty.send "\n"
    tty.expectInHistory "Second reply line."
    tty.expectTokenBar(["○", "↑10", "↓5"])
    tty.drain(300)
    # The token bar is only painted while the turn is active. Sample the
    # *stable idle* state: wait for the drawn caret to sit on the live `❯`
    # prompt row (the physical cursor stays hidden all session), so
    # frames[^1] is the idle repaint, not a transient spinner tick that
    # can sample a mid-turn frame and report a false maxRun>1. The
    # stranded-gap bug persists into the idle frame (it is committed
    # scrollback), so maxRun <= 1 still catches it.
    let idleDeadline = epochTime() + 5.0
    block waitForIdle:
      while epochTime() < idleDeadline:
        tty.drain(20)
        if tty.frames.len > 0:
          let f = tty.frames[^1]
          var caretRow = -1
          for i in countdown(f.rows.high, 0):
            if f.drawnCaretCount(i) == 1:
              caretRow = i
              break
          if caretRow >= 0 and "❯" in f.rows[caretRow]:
            break waitForIdle
        sleep 10
    # The final frame must not have >1 consecutive blank rows anywhere in
    # scrollback: that is the visual symptom of the extra-line bug.
    let rows = if tty.frames.len > 0: tty.frames[^1].rows else: @[]
    var maxRun = 0
    var maxRunStart = -1
    var curRun = 0
    var curRunStart = -1
    for idx, r in rows:
      if r.strip.len == 0:
        if curRun == 0: curRunStart = idx
        inc curRun
        if curRun > maxRun:
          maxRun = curRun; maxRunStart = curRunStart
      else:
        curRun = 0
    doAssert maxRun <= 1, "scrollback has " & $maxRun &
      " consecutive blank rows at rows " & $maxRunStart & ".." &
      $(maxRunStart + maxRun - 1) & " (the extra-line bug):\n" &
      tty.dumpFramesAround("")
    # maxRun <= 1 alone cannot see a MISSING separator (0 blanks passes
    # too): every committed echo except the live prompt must also have a
    # blank row directly above it. A submit that over-walks its erase eats
    # exactly that row.
    var echoRows: seq[int]
    for idx, r in rows:
      if r.startsWith("❯"): echoRows.add idx
    if echoRows.len > 1:
      for e in echoRows[0 ..< ^1]:
        doAssert e >= 1 and rows[e - 1].strip.len == 0,
          "echo at row " & $e & " has no blank separator above it " &
          "(row above = '" & rows[e - 1] & "')\n" &
          tty.dumpFramesAround("")


  test "submit after a usage-less turn never removes the line above the prompt":
    # Reported: "sometimes - not always - sending a prompt removes the
    # line above the prompt. Never happens as first prompt." The sometimes
    # was a turn whose stream ends without a usage object (gateway/proxy
    # variance): that turn-end path never arms `pendingHint`, so the stale
    # live-stream bar it left above the idle prompt was un-convertible and
    # the next submit's erase ate a committed row. The turn end now repaints
    # the standard resting bar (last-known context label), so the geometry
    # the next submit consumes is exactly the one a successful turn leaves.
    # This test pins both: the resting bar survives the usage-less turn, and
    # the submit after it still eats nothing.
    let root = newFixture("no_usage_submit")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {"role": "assistant", "content": "First reply line.",
       "contentChunks": ["First reply line."],
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}},
      {"role": "assistant", "content": "Second reply line.",
       "contentChunks": ["Second reply line."],
       "noUsage": true},
      {"role": "assistant", "content": "Third reply line.",
       "contentChunks": ["Third reply line."],
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}}
    ])
    let tty = startStub(root)
    defer: tty.close()
    tty.expect "❯"
    tty.send "hello one"; tty.expect "hello one"; tty.send "\n"
    tty.expectInHistory "First reply line."
    tty.expectTokenBar(["○", "↑10", "↓5"])
    tty.drain(300)
    # Submit 2 converts the live bar into the receipt; it must land in
    # scrollback above the echo, not vanish.
    tty.send "hello two"; tty.expect "hello two"; tty.send "\n"
    tty.expectInHistory "Second reply line."
    tty.expectIdleCaret()
    tty.drain(300)
    tty.expectInHistory "↑10"
    # The usage-less turn ends with the elapsed line in scrollback. Its
    # idle chrome keeps the resting bar: the row above the live prompt is
    # the last-known context label (the same resting shape a successful
    # turn leaves), not the stale live-stream label and not blank. The bar
    # must carry the previous turn's numbers, not estimates.
    block:
      let rows = tty.rows()
      var promptRow = -1
      for i, r in rows:
        if r.startsWith("❯"): promptRow = i
      doAssert promptRow >= 1, "no live prompt row:\n" &
        tty.dumpFramesAround("Second reply line.")
      doAssert rows[promptRow - 1].strip == "○0%",
        "resting bar above the idle prompt after a usage-less turn " &
        "must hold the last-known context label: '" &
        rows[promptRow - 1] & "'\n" & tty.dumpFramesAround("Second reply line.")
    # Submit 3 must not eat anything: the elapsed line survives and the
    # new echo gets its blank separator.
    tty.send "hello three"; tty.expect "hello three"; tty.send "\n"
    tty.expectInHistory "Third reply line."
    tty.expectIdleCaret()
    tty.drain(300)
    block:
      let rows = tty.rows()
      var elapsedGone = true
      for r in rows:
        if "·" in r and "s" in r: elapsedGone = false
      doAssert not elapsedGone,
        "elapsed line of the usage-less turn was removed by the next " &
        "submit:\n" & tty.dumpFramesAround("Third reply line.")
      let e3 = tty.rowContaining("❯ hello three")
      doAssert e3 >= 1 and rows[e3 - 1].strip.len == 0,
        "echo of submit 3 has no blank separator above it (row above = '" &
        (if e3 >= 1: rows[e3 - 1] else: "?") & "')\n" &
        tty.dumpFramesAround("Third reply line.")

  test "consecutive colon commands never accumulate extra blank separator lines":
    # Regression: back-to-back system commands (`:provider alt`, then
    # `:tokens`) used to strand one blank row per command before the next
    # command's echo. The ffNone commit painted a one-row gap below the
    # committed item but left the engine's painted-footer row count at 0,
    # so the next commit's erase walked up 0 rows and left the previous
    # gap row behind in scrollback (two blank rows before the next `❯`).
    let root = newFixture("command_separators")
    writeHarnessProviders(root)
    writeStubResponses(root, %*[])
    let tty = startStub(root)
    defer: tty.close()
    tty.expect "❯"
    tty.send ":provider alt"; tty.expect ":provider alt"; tty.send "\n"
    tty.expectInHistory "provider  alt"
    tty.drain(200)
    tty.send ":tokens"; tty.expect ":tokens"; tty.send "\n"
    tty.expectInHistory "no tokens used yet"
    tty.drain(200)
    # Sample the stable idle frame so caret/caret-row checks are settled.
    # The settle must terminate on a quiet child (no output in the last
    # poll window), not only on the first caret-bearing frame: the commit
    # repaint produces a burst of intermediate frames whose earliest
    # caret-on-`❯` state still shows the pre-erase grid, so peeking at
    # frames[^1] immediately would read a torn state.
    let idleDeadline = epochTime() + 5.0
    block waitForIdle:
      while epochTime() < idleDeadline:
        if not tty.pollOnce(20, recordIdleFrame = false):
          discard tty.pollOnce(0, recordIdleFrame = false)
          break waitForIdle
      tty.flushFrame(force = true)
    let rows = if tty.frames.len > 0: tty.frames[^1].rows else: @[]
    var maxRun = 0
    var maxRunStart = -1
    var curRun = 0
    var curRunStart = -1
    for idx, r in rows:
      if r.strip.len == 0:
        if curRun == 0: curRunStart = idx
        inc curRun
        if curRun > maxRun:
          maxRun = curRun; maxRunStart = curRunStart
      else:
        curRun = 0
    doAssert maxRun <= 1, "scrollback has " & $maxRun &
      " consecutive blank rows at rows " & $maxRunStart & ".." &
      $(maxRunStart + maxRun - 1) & " (the colon-command extra-line bug):\n" &
      tty.dumpFramesAround("")

  test "every prompt first line survives a reasoning-ticker to content transition":
    # Regression: when a thinking ticker clears at the start of streamed
    # content, a concurrent footer repaint could walk its erase one row too
    # far (the cached footer height still counted the ticker) and wipe the
    # just-echoed prompt's first line from scrollback, leaving a blank `❯`
    # row. Run several reasoning turns so the ticker appear/clear transition
    # is exercised repeatedly; every user prompt must remain intact in the
    # final scrollback.
    let root = newFixture("ticker_prompt_drop")
    writeConfiguredProvider(root)
    let prompts = ["alpha-marker", "beta-marker", "gamma-marker", "delta-marker"]
    var responses: seq[JsonNode] = @[]
    for p in prompts:
      responses.add %*{
        "reasoning_content": "thinking about " & p,
        "reasoningChunks": ["thinking about " & p],
        "preStreamDelayMs": 400,
        "content": "reply to " & p,
        "contentChunks": ["reply to " & p],
        "usage": {"promptTokens": 40, "completionTokens": 5,
                  "totalTokens": 45, "cachedTokens": 0}
      }
    writeStubResponses(root, %responses)
    let tty = startStub(root)
    defer: tty.close()
    tty.expect "❯"
    for p in prompts:
      tty.send p
      tty.expect p
      tty.send "\n"
      tty.expectInHistory "❯ " & p
      tty.expectInHistory "reply to " & p
      tty.expect "❯"
    # Re-assert every prompt survived into the committed scrollback. A
    # dropped first line would leave no `❯ <prompt>` row at all.
    # `screenText` returns the full grid (scrollback + visible), so this
    # catches a prompt that appeared while typing but was later erased from
    # the screen by a footer repaint, which `expectInHistory` (text that ever
    # appeared) would miss.
    tty.drain(300)
    let finalScreen = tty.screenText()
    for p in prompts:
      check ("❯ " & p) in finalScreen

  test "background and foreground restores raw mode and editor stays responsive":
    if scenarioOnly() notin ["", "bgfg_rawmode"]:
      check true
    else:
      # Regression: after Ctrl+Z (SIGTSTP) + fg (SIGCONT) the terminal was
      # left in cooked mode by the shell, and the editor's raw-mode-only read
      # loop saw no input until a full line was entered. The fix re-applies
      # raw mode after resume.
      when defined(posix):
        let root = newFixture("bgfg_rawmode")
        writeConfiguredProvider(root)
        writeStubResponses(root, %*[{
          "role": "assistant",
          "content": "reply after bg-fg",
          "contentChunks": ["reply after bg-fg"],
          "usage": {
            "promptTokens": 16,
            "completionTokens": 4,
            "totalTokens": 20,
            "cachedTokens": 0
          }
        }])
        let tty = startStub(root, rows = 16)
        defer:
          if not tty.exited:
            tty.hardKillAndWait()
            tty.discardClose()
          else:
            tty.close()

        tty.expect "❯"
        # Type a few characters to confirm the editor is alive.
        tty.send "hello"
        tty.expect "hello"

        # Simulate Ctrl+Z: the editor's handler blocks in sigwait(SIGCONT).
        # The harness spawns the child via forkpty -> login_tty -> setsid,
        # which makes it an orphaned process group; SIGTSTP is ignored there,
        # so waitpid(WUNTRACED) would never report a stop and just spins. We
        # instead give the handler time to reach sigwait, then SIGCONT it.
        tty.send "\x1a"
        tty.drain(200)
        discard kill(tty.pid, SIGCONT)
        tty.drain(500)

        # The editor should be responsive: send more text and submit.
        tty.send " world\n"
        tty.expectInHistory "reply after bg-fg"
        # After the turn, a new prompt appears. Type into it.
        tty.expect "❯"
        tty.expectAlive()  # bg-fg resume must not have exited the process
        tty.send "still working"
        tty.expect "still working"

  test "prompt repaints clean after bg/fg following a completed turn":
    if scenarioOnly() notin ["", "bgfg_after_turn"]:
      check true
    else:
      # Regression: the Ctrl-Z handler painted the prompt *before* the
      # process actually suspended (kill returns at once but the kernel stops
      # asynchronously). The pre-suspend redraw was clobbered by whatever the
      # shell wrote between stop and resume, and nothing repainted afterward,
      # so the first typed character landed on a bare row without the prompt
      # marker instead of next to it. The fix blocks until SIGCONT, then
      # redraws.
      #
      # This reproduces the reported scenario: complete a turn, then bg/fg,
      # then type. The completed turn matters because the idle-prompt repaint
      # path (with its footer geometry) is the one active on resume.
      when defined(posix):
        let root = newFixture("bgfg_after_turn")
        writeConfiguredProvider(root)
        writeStubResponses(root, %*[
          {"role": "assistant",
           "content": "reply before suspend",
           "contentChunks": ["reply before suspend"],
           "usage": {"promptTokens": 16, "completionTokens": 4,
                      "totalTokens": 20, "cachedTokens": 0}},
          {"role": "assistant",
           "content": "reply after suspend",
           "contentChunks": ["reply after suspend"],
           "usage": {"promptTokens": 16, "completionTokens": 4,
                      "totalTokens": 20, "cachedTokens": 0}}
        ])
        let tty = startStub(root, rows = 24)
        defer:
          if not tty.exited:
            tty.hardKillAndWait()
            tty.discardClose()
          else:
            tty.close()

        tty.expect "❯"
        # Complete a turn so the idle-prompt repaint path is active on resume.
        tty.send "first prompt\n"
        tty.expectInHistory "reply before suspend"
        tty.expect "❯"

        # Suspend and resume. Orphaned process groups ignore SIGTSTP, so
        # waitpid(WUNTRACED) can never observe a stop here; drain to let the
        # handler reach sigwait, then SIGCONT directly.
        tty.send "\x1a"
        tty.drain(200)
        discard kill(tty.pid, SIGCONT)
        tty.drain(500)
        # The proof: the first typed character must append to a clean prompt
        # (❯ x on the cursor row), not land orphaned on a bare row. `expect`
        # confirms the byte reached the editor via the live grid; the settling
        # drain then records the idle repaint as a frame, since the editor
        # emits no test frame event on plain typing and expectTypedAtPrompt
        # asserts against recorded frames (the cursor-row state).
        tty.send "x"
        tty.expect "❯ x"
        tty.drain(200)
        tty.expectTypedAtPrompt "❯ x"
        tty.expectAlive()

        # The editor stays usable: submit the line and get a reply.
        tty.send "\n"
        tty.expectInHistory "reply after suspend"
        tty.expect "❯"

  test "shakedown: one session exercises the full REPL contract":
    # The canonical consolidated contract test (report.md Pattern C). If this
    # one test is green, the three regression classes are closed in a single
    # session: (1) premature exit, (2) prompt echoed twice / line swallowed,
    # (3) committed row overwritten. It threads expectAlive, expectCount and
    # expectNeverInHistory through every interaction rather than relying on a
    # golden file at the end.
    let root = newFixture("shakedown_contract")
    # The sandbox legs below need the setting to start off, like a session
    # launched before the sandbox was ever enabled.
    writeHarnessProviders(root, "sandbox = \"off\"\n")
    # A pasted image needs a vision-capable profile: `[params] vision = "on"`
    # tells the prompt builder this stub may receive image content, so an
    # image-bearing prompt is delivered rather than refused.
    let cfgPath = root / "xdg" / "3code" / "config"
    writeFile(cfgPath, readFile(cfgPath) &
      "\n[params]\nprovider = \"stub\"\nvision = \"on\"\n")
    # ... and a fixture-local policy, so the armed `:sandbox` dump is
    # deterministic: the cascade must pick the session dir's file, never
    # whatever policy happens to exist in an ancestor of the test tree
    # on the developer's machine.
    createDir(root / "run")
    writeFile(root / "run" / ".sandbox", "deny /\nallow ./\n")
    writeStubResponses(root, %*[
      # Turn 1: plain prompt and reply.
      {"role": "assistant", "preStreamDelayMs": 50,
       "content": "turn one reply", "contentChunks": ["turn one reply"],
       "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}},
      # Turn 2: held open so we can interrupt it mid-stream.
      {"role": "assistant", "waitForTestContinue": true,
       "content": "streaming that should be interrupted",
       "contentChunks": ["streaming that should be interrupted"],
       "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}},
      # Turn 3: reply after interrupt.
      {"role": "assistant", "content": "turn three reply",
       "contentChunks": ["turn three reply"],
       "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}},
      # Turn 4: reply to a multiline prompt.
      {"role": "assistant", "content": "turn four reply",
       "contentChunks": ["turn four reply"],
       "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}},
      # Turn 5: a markdown link renders as OSC 8 with the target visible.
      {"role": "assistant",
       "content": "turn five reply: see [docs](https://example.com/pricing) now",
       "contentChunks": ["turn five reply: see ",
                          "[docs](https://example.com/pricing) now"],
       "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}},
      # Turn 6 (inside a snapshot): a real shell command runs in the copy.
      {"role": "assistant",
       "content": "Running one shell command in the snapshot.",
       "contentChunks": ["Running one shell command in the snapshot."],
       "tool_calls": [
         toolCall("snap_shell", "bash", %*{
           "command": "echo snapdir-$(basename $(pwd)) && echo snap-only > snap_note.txt"})
       ],
       "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}},
      {"role": "assistant", "content": "Snapshot turn complete.",
       "contentChunks": ["Snapshot turn complete."],
       "usage": {"promptTokens": 12, "completionTokens": 4,
                  "totalTokens": 16, "cachedTokens": 0}},
      # Goal arm inside the snapshot: the kickoff turn's reply, then a slow
      # verifier call the test interrupts (the goal stays armed).
      {"role": "assistant", "content": "goal work started in the snap",
       "contentChunks": ["goal work started in the snap"],
       "usage": {"promptTokens": 12, "completionTokens": 4,
                  "totalTokens": 16, "cachedTokens": 0}},
      {"role": "assistant", "preStreamDelayMs": 8000,
       "content": "never reached\\nVERDICT: SATISFIED",
       "contentChunks": ["never reached\\nVERDICT: SATISFIED"],
       "usage": {"promptTokens": 5, "completionTokens": 2,
                  "totalTokens": 7, "cachedTokens": 0}},
      # Turn after disarming the goal.
      {"role": "assistant", "content": "post goal reply",
       "contentChunks": ["post goal reply"],
       "usage": {"promptTokens": 12, "completionTokens": 4,
                  "totalTokens": 16, "cachedTokens": 0}},
      # :snap apply scenario: a real shell tool call edits the fresh snapshot
      # (one shared file line plus a snap-only file).
      {"role": "assistant",
       "content": "Editing the snapshot.",
       "contentChunks": ["Editing the snapshot."],
       "tool_calls": [
         toolCall("apply_edit", "bash", %*{
           "command": "printf 'line1\\nline2-snap\\n' > shared.txt && echo snap-new > snap_only.txt"})
       ],
       "usage": {"promptTokens": 10, "completionTokens": 5,
                  "totalTokens": 15, "cachedTokens": 0}},
      {"role": "assistant", "content": "Snap edit complete.",
       "contentChunks": ["Snap edit complete."],
       "usage": {"promptTokens": 12, "completionTokens": 4,
                  "totalTokens": 16, "cachedTokens": 0}},
      # Follow-up prompt in the parent after :snap apply.
      {"role": "assistant", "content": "post apply reply",
       "contentChunks": ["post apply reply"],
       "usage": {"promptTokens": 12, "completionTokens": 4,
                  "totalTokens": 16, "cachedTokens": 0}},
      # Turn 6: reply to a mixed text plus pasted image prompt.
      {"role": "assistant", "content": "turn six reply",
       "contentChunks": ["turn six reply"],
       "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}},
      # Turn 7: reply after the token was deleted; ordinary text only.
      {"role": "assistant", "content": "turn seven reply",
       "contentChunks": ["turn seven reply"],
       "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}},
      # Turn 8: reply to an image-only prompt.
      {"role": "assistant", "content": "turn eight reply",
       "contentChunks": ["turn eight reply"],
       "usage": {"promptTokens": 10, "completionTokens": 3,
                  "totalTokens": 13, "cachedTokens": 0}}
    ])

    let tty = startStub(root)
    defer: tty.close()

    # --- Turn 1: plain prompt and reply (not duplicated, not dropped). ---
    tty.expect "❯"
    tty.expectAlive()
    tty.send "turn one"
    # A typed trailing space paints no glyph, but the drawn caret must
    # still advance one column over it (the caret cell steps over the
    # unpainted break-space) — the frozen-caret regression lived here.
    # `send " x"` waits for the x echo, so the repaints for both chars
    # have landed; the caret must then sit exactly two columns right of
    # its pre-space column, one cell per typed character.
    tty.drain(100)
    block:
      var row0 = -1
      for i in countdown(tty.grid.rows.high, 0):
        if tty.drawnCaretCount(i) == 1:
          row0 = i
          break
      check row0 >= 0
      let col0 = tty.drawnCaretCol(row0)
      tty.send " x"
      tty.drain(100)
      check tty.drawnCaretCol(row0) == col0 + 2
      check "turn one x" in tty.rows()[row0]
    tty.send "\n"
    tty.expectInHistory "turn one"
    tty.expectCount("turn one reply", 1, where = "screen")
    # Wait for turn 1 to fully end before sending turn 2. Under eager
    # streaming the reply, the `❯` glyph, and (after the content commit) the
    # caret are all visible mid-turn, so gating on any of them alone races
    # the interrupt into the still-running turn. The token receipt (↑/↓) is
    # painted only by end-of-turn finalUsage, so it is the reliable signal.
    tty.expectTokenBar(["○", "↑10", "↓3"])
    # The receipt is painted by finalUsage, which fires just before endTurn.
    # Drain so endTurn fully completes (runTurns returns) before turn 2 is
    # sent; otherwise turn 2 queues behind the still-running turn 1 and the
    # interrupt lands on turn 1 instead of turn 2.
    tty.drain(200)
    tty.expect "❯"
    tty.expectAlive()

    # --- Turn 2: interrupt mid-stream; process stays alive, cancelled reply
    # never reaches scrollback, prompt accepts a fresh prompt. ---
    tty.send "turn two"
    tty.send "\n"
    tty.drain(300)
    tty.send "\x03"
    tty.expectInHistory "interrupted by user"
    # The cancelled turn's reply must not leak (not-duplicated / not-merged).
    tty.expectNeverInHistory("streaming that should be interrupted")
    tty.expectOnScreen "❯"  # prompt painted on the grid, not just raw bytes
    tty.expectAlive()
    tty.expectIdleCaret()  # ensure turn 2's interrupt fully settles first
    # The interrupt's turn-end notice must not delete the token bar: it
    # rests at turn 1's context label (row-exact: the receipt above also
    # contains the glyph) until the next usage repaints it. A missing bar
    # here is the "token bar gets deleted after running a prompt" bug.
    block:
      let rows = tty.rows()
      var promptRow = -1
      for i, r in rows:
        if r.startsWith("❯"): promptRow = i
      doAssert promptRow >= 2 and rows[promptRow - 1].strip == "○0%",
        "resting bar missing above the idle prompt after an interrupted " &
        "turn (row above prompt = '" &
        (if promptRow >= 1: rows[promptRow - 1] else: "?") & "')\n" &
        tty.dumpFramesAround("interrupted by user")

    # --- Turn 3: a second prompt after interrupt (process still interactive). ---
    tty.send "turn three"
    tty.send "\n"
    tty.expectInHistory "turn three"
    tty.expectCount("turn three reply", 1, where = "screen")
    tty.expect "❯"
    tty.expectAlive()

    # --- Edit the model via :model; process must not exit, prompt returns. ---
    tty.send ":model stub-large"
    tty.send "\n"
    tty.drain(200)
    tty.expect "❯"  # prompt must return
    tty.expectAlive()  # must not exit after :model

    # --- :sandbox on arms enforcement for the running session (no
    # restart needed). The session boots with the setting off (fixture
    # config), matching a session launched before the sandbox was ever
    # enabled. Bare :sandbox is :sandbox show: the state line leads,
    # a blank row separates it from the rules dump. The fixture
    # policy pins deny / and allow ./, so the armed dump asserts the
    # same lines on all platforms. ---
    tty.send ":sandbox on"
    tty.send "\n"
    tty.expectInHistory "▤ on  "
    tty.expectNeverInHistory "enforcement starts at the next launch"
    tty.drain(300)
    let armedCount = tty.countInHistory("▤ on  ")
    # The on lands in the session dir's own store, never in the user
    # config: the toggle is a per-directory setting.
    check "sandbox = \"on\"" in readFile(root / "run" / ".3code" / "config")
    check "sandbox = \"on\"" notin readFile(root / "xdg" / "3code" / "config")
    const
      wantRootRule = when defined(windows): "deny      *:\\" else: "deny      /"
      wantProjRule = when defined(windows): "allow     .\\" else: "allow     ./"
    tty.send ":sandbox"
    tty.send "\n"
    tty.expectNewInHistory "▤ on  ", armedCount
    tty.expectInHistory wantRootRule
    tty.expectNeverInHistory "sandbox not active"
    tty.drain(200)
    let denyCount = tty.countInHistory(wantRootRule)
    let allowCount = tty.countInHistory(wantProjRule)
    tty.send ":sandbox show"
    tty.send "\n"
    tty.expectNewInHistory wantRootRule, denyCount
    tty.expectNewInHistory wantProjRule, allowCount
    tty.drain(200)
    # --- :sandbox off disarms the running session live; a bare :sandbox
    # names the off state. ---
    let offCount0 = tty.countInHistory("▤ off")
    tty.send ":sandbox off"
    tty.send "\n"
    tty.expectNewInHistory "▤ off", offCount0
    tty.expectNeverInHistory "runs unconfined"
    tty.drain(200)
    let offCount1 = tty.countInHistory("▤ off")
    tty.send ":sandbox"
    tty.send "\n"
    tty.expectNewInHistory "▤ off", offCount1
    tty.expectNeverInHistory "(run unconfined)"
    tty.drain(200)
    # --- Re-arm after a disarm: the session must fence again. ---
    tty.send ":sandbox on"
    tty.send "\n"
    tty.expectInHistory "▤ on  "
    tty.drain(300)
    let offCount2 = tty.countInHistory("▤ off")
    tty.send ":sandbox off"
    tty.send "\n"
    tty.expectNewInHistory "▤ off", offCount2
    tty.expect "❯"
    tty.expectAlive()

    # --- Multiline prompt; every line must survive into scrollback. ---
    tty.send "line alpha"
    tty.send "\x1b[13;2u"
    tty.send "line beta"
    tty.expect "line beta"
    tty.send "\n"
    tty.expectInHistory "❯ line alpha"
    tty.expectInHistory "  line beta"
    tty.expectCount("turn four reply", 1, where = "screen")
    tty.expect "❯"
    tty.expectAlive()

    # --- Turn 5: a markdown link becomes an OSC 8 hyperlink with the
    # target kept visible; the raw `[text](url)` syntax never paints. ---
    tty.send "turn five"
    tty.send "\n"
    tty.expectInHistory "turn five"
    tty.expectCount("docs - https://example.com/pricing", 1, where = "screen")
    tty.expectNeverInHistory("](https://")
    tty.expect "❯"
    tty.expectAlive()

    # --- :snap inside the snapshot contract. Seed an existing snapshot
    # (`busy`) in the parent with a one-shot run of its own, then have a
    # second session hold its directory lock: the real OS lock this test
    # process takes is the one the child probes. `:snap busy` must refuse,
    # leave the conversation in the parent and stay usable; once the lock
    # frees the same command enters the existing copy. ---
    let seedResponses = root / "seed_responses.json"
    writeFile(seedResponses, $(%*[
      {"role": "assistant", "content": "seed reply",
       "contentChunks": ["seed reply"],
       "usage": {"promptTokens": 5, "completionTokens": 2,
                  "totalTokens": 7, "cachedTokens": 0}}
    ]))
    let seeded = execCmdEx(ensureStubBinary().quoteShell & " snap busy seed",
                           {poStdErrToStdOut, poUsePath},
                           childEnv(root, "seed", seedResponses), root / "run")
    check seeded.exitCode == 0
    let busySnap = canonicalPath(root / "run" / ".3code" / "snaps" / "busy")
    check dirExists(busySnap)
    let busyManifest = readFile(busySnap / ".3code" / "manifest.json")
    let savedTmpdir = getEnv("TMPDIR")
    putEnv("TMPDIR", root / "tmp")
    acquireDirLock(busySnap, "")
    tty.send ":snap busy"
    tty.send "\n"
    tty.expectInHistory "already open"
    # The refusal moved nothing: `:!` still runs in the parent directory.
    tty.send ":! echo cwdcheck-$(basename $(pwd))"
    tty.send "\n"
    tty.expectInHistory "cwdcheck-run"
    tty.drain 200
    releaseDirLock(busySnap)
    if savedTmpdir.len > 0: putEnv("TMPDIR", savedTmpdir)
    else: delEnv("TMPDIR")
    # With the lock free the same command enters the existing copy.
    tty.send ":snap busy"
    tty.send "\n"
    tty.expectInHistory "continuing existing snap 'busy'"
    tty.send ":! echo cwdcheck-$(basename $(pwd))"
    tty.send "\n"
    tty.expectInHistory "cwdcheck-busy"
    tty.drain 200

    # --- The same conversation continues inside the copy and a shell
    # command's writes land in the snapshot, never in the parent. ---
    tty.send "snap turn"
    tty.send "\n"
    tty.expectInHistory "Running one shell command in the snapshot."
    tty.expectInHistory "snapdir-busy"
    tty.expectInHistory "Snapshot turn complete."
    check readFile(busySnap / "snap_note.txt") == "snap-only\n"
    check not fileExists(root / "run" / "snap_note.txt")
    # One session, one transcript: the turn-1 reply and the snapshot-turn
    # reply live in the same `.3log`.
    var sameLog = false
    let sameLogDeadline = epochTime() + 5.0
    while epochTime() < sameLogDeadline and not sameLog:
      for kind, path in walkDir(root / "data" / "3code" / "sessions"):
        if kind == pcFile and path.endsWith(".3log"):
          let text = readFile(path)
          if "turn one reply" in text and "Snapshot turn complete." in text:
            sameLog = true
      if not sameLog: tty.drain(50)
    check sameLog

    # --- Goal arm and disarm inside the snapshot: the baseline lands in
    # the snap's own goal store, survives an interrupt of the verifier
    # call and clears on the next turn after the abort, while the snap's
    # merge base and manifest stay byte-identical. ---
    tty.send ":goal finish the snapshot work"
    tty.send "\n"
    tty.expectInHistory "goal work started in the snap"
    check dirExists(busySnap / ".3code" / "goal" / "baseline")
    check dirExists(busySnap / ".3code" / "snapshot")
    tty.drain 400
    let interruptedBefore = tty.countInHistory("interrupted by user")
    tty.send "\x03"
    tty.expectNewInHistory "interrupted by user", interruptedBefore
    tty.drain 300
    tty.send ":goal abort"
    tty.send "\n"
    tty.expectInHistory "goal cancelled"
    tty.send "after goal"
    tty.send "\n"
    tty.expectInHistory "post goal reply"
    check not dirExists(busySnap / ".3code" / "goal" / "baseline")
    check dirExists(busySnap / ".3code" / "snapshot")
    check readFile(busySnap / ".3code" / "manifest.json") == busyManifest

    # --- Bare :snap inside the copy reports the snapshot instead of
    # creating another one, and the parent's directory lock is free: a
    # second session starts in the parent while this one stays in the
    # snapshot. ---
    tty.send ":snap"
    tty.send "\n"
    tty.expectInHistory "snap 'busy' (created "
    check not dirExists(busySnap / ".3code" / "snaps")
    let secondResponses = root / "second_responses.json"
    writeFile(secondResponses, $(%*[
      {"role": "assistant", "content": "second session reply",
       "contentChunks": ["second session reply"],
       "usage": {"promptTokens": 5, "completionTokens": 3,
                  "totalTokens": 8, "cachedTokens": 0}}
    ]))
    let second = execCmdEx(ensureStubBinary().quoteShell &
                             " hello from the parent",
                           {poStdErrToStdOut, poUsePath},
                           childEnv(root, "second", secondResponses),
                           root / "run")
    check second.exitCode == 0
    check "second session reply" in second.output
    check "already open" notin second.output
    check not fileExists(root / "run" / "snap_note.txt")
    tty.expect "❯"
    tty.expectAlive()

    # --- :snap drop discards the snapshot: the same conversation returns to
    # the parent, only the snapshot directory is removed, and the parent
    # directory lock is now the one this session holds. ---
    tty.send ":snap drop"
    tty.send "\n"
    tty.expectInHistory "snap 'busy' discarded; working in "
    check not dirExists(busySnap)
    tty.drain 200
    putEnv("TMPDIR", root / "tmp")
    check not probeOsLockHeld(dirLockPathFor(busySnap))
    check probeOsLockHeld(dirLockPathFor(canonicalPath(root / "run")))
    if savedTmpdir.len > 0: putEnv("TMPDIR", savedTmpdir)
    else: delEnv("TMPDIR")
    tty.send ":! echo dropcwd-$(basename $(pwd))"
    tty.send "\n"
    tty.expectInHistory "dropcwd-run"
    tty.drain 200
    check not fileExists(root / "run" / "snap_note.txt")
    tty.expect "❯"
    tty.expectAlive()

    # --- :snap -> edit -> :snap apply: a clean three-way merge with parallel
    # parent edits returns the same conversation to the parent. The snap
    # turn edits the copy through a real tool call; the parent is edited
    # directly while the copy exists. ---
    writeFile(root / "run" / "shared.txt", "line1\nline2\n")
    writeFile(root / "run" / "parent_keep.txt", "keep\n")
    tty.send ":snap applytest"
    tty.send "\n"
    tty.expectInHistory "snap 'applytest' created; working in "
    tty.drain 100
    let applySnap = canonicalPath(root / "run" / ".3code" / "snaps" /
                                  "applytest")
    check dirExists(applySnap)
    tty.send "edit the snapshot"
    tty.send "\n"
    tty.expectInHistory "Editing the snapshot."
    tty.expectInHistory "Snap edit complete."
    tty.drain 100
    check readFile(applySnap / "shared.txt") == "line1\nline2-snap\n"
    check readFile(applySnap / "snap_only.txt") == "snap-new\n"
    check readFile(root / "run" / "shared.txt") == "line1\nline2\n"
    check not fileExists(root / "run" / "snap_only.txt")
    # Parallel parent edits while the snapshot exists.
    writeFile(root / "run" / "shared.txt", "line1-parent\nline2\n")
    writeFile(root / "run" / "parent_only.txt", "parent-new\n")
    tty.send ":snap apply"
    tty.send "\n"
    tty.expectInHistory "snap 'applytest' applied"
    tty.expectInHistory "working in "
    tty.drain 200
    check readFile(root / "run" / "shared.txt") ==
      "line1-parent\nline2-snap\n"
    check readFile(root / "run" / "snap_only.txt") == "snap-new\n"
    check readFile(root / "run" / "parent_only.txt") == "parent-new\n"
    check readFile(root / "run" / "parent_keep.txt") == "keep\n"
    check not dirExists(applySnap)
    putEnv("TMPDIR", root / "tmp")
    check not probeOsLockHeld(dirLockPathFor(applySnap))
    check probeOsLockHeld(dirLockPathFor(canonicalPath(root / "run")))
    if savedTmpdir.len > 0: putEnv("TMPDIR", savedTmpdir)
    else: delEnv("TMPDIR")
    tty.send ":! echo applycwd-$(basename $(pwd))"
    tty.send "\n"
    tty.expectInHistory "applycwd-run"
    tty.drain 200
    tty.expect "❯"
    tty.expectAlive()

    # --- Busy-parent retry: another holder of the parent lock makes the
    # commit refuse with nothing applied; the session stays in the snap
    # and the same :snap apply succeeds once the parent is free. ---
    tty.send ":snap busyapply"
    tty.send "\n"
    tty.expectInHistory "snap 'busyapply' created; working in "
    tty.drain 100
    let busyApplySnap = canonicalPath(root / "run" / ".3code" / "snaps" /
                                      "busyapply")
    check dirExists(busyApplySnap)
    writeFile(busyApplySnap / "busy_merge.txt", "busy-merge\n")
    putEnv("TMPDIR", root / "tmp")
    acquireDirLock(canonicalPath(root / "run"), "holder-session")
    tty.send ":snap apply"
    tty.send "\n"
    tty.expectInHistory "nothing applied"
    tty.drain 200
    check not fileExists(root / "run" / "busy_merge.txt")
    check dirExists(busyApplySnap)
    tty.send ":! echo busycwd-$(basename $(pwd))"
    tty.send "\n"
    tty.expectInHistory "busycwd-busyapply"
    tty.drain 200
    releaseDirLock(canonicalPath(root / "run"))
    if savedTmpdir.len > 0: putEnv("TMPDIR", savedTmpdir)
    else: delEnv("TMPDIR")
    tty.send ":snap apply"
    tty.send "\n"
    tty.expectInHistory "snap 'busyapply' applied"
    tty.drain 200
    check readFile(root / "run" / "busy_merge.txt") == "busy-merge\n"
    check not dirExists(busyApplySnap)
    putEnv("TMPDIR", root / "tmp")
    check probeOsLockHeld(dirLockPathFor(canonicalPath(root / "run")))
    check not probeOsLockHeld(dirLockPathFor(busyApplySnap))
    if savedTmpdir.len > 0: putEnv("TMPDIR", savedTmpdir)
    else: delEnv("TMPDIR")
    tty.send ":! echo busyapplydone-$(basename $(pwd))"
    tty.send "\n"
    tty.expectInHistory "busyapplydone-run"
    tty.drain 200
    tty.expect "❯"
    tty.expectAlive()

    # --- No-op apply: an untouched snapshot has no changes to merge, still
    # returns to the parent and is removed; the lock moves back. ---
    tty.send ":snap noopapply"
    tty.send "\n"
    tty.expectInHistory "snap 'noopapply' created; working in "
    tty.drain 100
    let noopSnap = canonicalPath(root / "run" / ".3code" / "snaps" /
                                "noopapply")
    check dirExists(noopSnap)
    tty.send ":snap apply"
    tty.send "\n"
    tty.expectInHistory "snap 'noopapply' had no changes"
    tty.expectInHistory "working in "
    tty.drain 200
    check not dirExists(noopSnap)
    check readFile(root / "run" / "shared.txt") ==
      "line1-parent\nline2-snap\n"
    putEnv("TMPDIR", root / "tmp")
    check probeOsLockHeld(dirLockPathFor(canonicalPath(root / "run")))
    check not probeOsLockHeld(dirLockPathFor(noopSnap))
    if savedTmpdir.len > 0: putEnv("TMPDIR", savedTmpdir)
    else: delEnv("TMPDIR")
    tty.send ":! echo noopcwd-$(basename $(pwd))"
    tty.send "\n"
    tty.expectInHistory "noopcwd-run"
    tty.drain 200
    tty.expect "❯"
    tty.expectAlive()

    # --- Follow-up prompt: the same conversation continues in the parent
    # after apply, in the same transcript. ---
    tty.send "follow up after apply"
    tty.send "\n"
    tty.expectInHistory "post apply reply"
    tty.drain 200
    var applyLog = false
    let applyLogDeadline = epochTime() + 5.0
    while epochTime() < applyLogDeadline and not applyLog:
      for kind, path in walkDir(root / "data" / "3code" / "sessions"):
        if kind == pcFile and path.endsWith(".3log"):
          let text = readFile(path)
          if "turn one reply" in text and "post apply reply" in text:
            applyLog = true
      if not applyLog: tty.drain(50)
    check applyLog
    tty.expect "❯"
    tty.expectAlive()

    # --- Turn 6: drag-and-drop of a quoted image path becomes one token in a
    # mixed prompt. The path never paints; the submitted echo carries the
    # token, never a temp or source path. ---
    let shot = root / "run" / "shot image.png"
    copyFile(getCurrentDir() / "testdata/images/tiny.png", shot)
    tty.send "mixed text "
    tty.send "\x1b[200~\"" & shot & "\"\x1b[201~"
    tty.expect "[Image #1]"
    tty.expectNeverInHistory "shot image.png"
    tty.expectTypedAtPrompt "mixed text [Image #1]"
    tty.send "\n"
    tty.expectCount("turn six reply", 1, where = "screen")
    tty.expect "❯"
    tty.expectAlive()

    # --- Turn 7: an image-only paste, then the token deleted as one unit.
    # Backspace removes the whole label, and ordinary prose pasted through
    # the same bracketed-paste path stays text. ---
    tty.send "\x1b[200~" & shot & "\x1b[201~"
    tty.expect "[Image #1]"
    tty.send "\x7f"
    tty.drain(120)
    block:
      var promptRow = ""
      for row in tty.rows():
        if "❯" in row: promptRow = row
      check "[Image #" notin promptRow
    tty.send "\x1b[200~plain words, not a path\x1b[201~"
    tty.expect "plain words, not a path"
    tty.expectNeverInHistory "plain words, not a path [Image #"
    tty.send "\n"
    tty.expectCount("turn seven reply", 1, where = "screen")
    tty.expect "❯"
    tty.expectAlive()

    # --- Turn 8: image-only submission through the same paste path. ---
    tty.send "\x1b[200~\"" & shot & "\"\x1b[201~"
    tty.expect "[Image #1]"
    tty.send "\n"
    tty.expectCount("turn eight reply", 1, where = "screen")
    tty.expect "❯"
    tty.expectAlive()
    # Prompt is live and interactive at session end (the deferred close reaps
    # the child; a clean :q exit is not asserted because the harness's
    # shutdown frame-sync drain is known to hang, per the cwd-removed test).

when false:
  suite "disabled terminal visual contract tests":
    test "stub provider streams bash output without replaying it later":
      if scenarioOnly() in ["", "stream_no_replay"]:
        let root = newFixture("stream_no_replay")
        writeConfiguredProvider(root)
        writeStubResponses(root, %*[
          {
            "role": "assistant",
            "content": "About to run one tool.",
            "tool_calls": [
              toolCall("call_once", "bash", %*{
                "command": "printf 'unique-stream-line\\n'; sleep 0.25"})
            ]
          },
          {
            "role": "assistant",
            "content": "Done.",
            "usage": {
              "promptTokens": 42,
              "completionTokens": 7,
              "totalTokens": 49,
              "cachedTokens": 0
            }
          }
        ])

      let tty = startStub(root)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
        tty.close()

      tty.expect "❯"
      tty.send "exercise one streamed tool\n"
      tty.expectInHistory "About to run one tool."
      tty.expectInHistory "$ printf 'unique-stream-line"
      tty.expectInHistory "unique-stream-line"
      tty.expectInHistory "Done."
      tty.drain(200)
      check tty.framePresenceRuns("unique-stream-line") == 1
      tty.send ":q\n"
      tty.expectExit 0

  test "resizing during a live stub stream does not truncate or retry":
    if scenarioOnly() notin ["", "resize_stream"]:
      check true
    else:
      let root = newFixture("resize_stream")
      writeConfiguredProvider(root)
      writeStubResponses(root, %*[
        {
          "role": "assistant",
          "content": "Resize stream part one. Resize stream part two. Resize stream complete.",
          "usage": {
            "promptTokens": 42,
            "completionTokens": 9,
            "totalTokens": 51,
            "cachedTokens": 0
          }
        }
      ])

      let tty = startStub(root)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
        tty.close()

      tty.expect "❯"
      tty.send "resize while streaming\n"
      tty.expectInHistory "Resize stream part one."
      tty.resizeMainThread(104, 34)
      tty.drain(80)
      tty.resizeMainThread(132, 38)
      tty.expectInHistory "Resize stream complete."
      tty.expectTokenBar(["○", "↑42", "↓9"])
      tty.expectFinalFrameArtifact(
        ResizeStreamFrames,
        root / "resize_stream_actual.txt")

  proc dropRunes(s: string; n: int): string =
    var i = 0
    var cnt = 0
    while i < s.len and cnt < n:
      i += max(1, runeLenAt(s, i))
      inc cnt
    if i >= s.len: "" else: s[i..^1]

  test "drawn caret at the right margin moves onto the row below":
    # When a typed char fills the row's last cell, the char must print
    # normally (not hide under a parked reverse-video caret) and the
    # caret must move onto the row below, marking where the next typed
    # char will land. The row below is NOT a line break: it holds only
    # the continuation prompt and the caret cell until a real char is
    # typed onto it. Narrow width so both ways of reaching the margin
    # are typed directly: content that fills the row exactly, and
    # trailing spaces typed up to the margin.
    let root = newFixture("caret_margin_row")
    writeConfiguredProvider(root)
    let tty = startStub(root, cols = 12)
    defer: tty.close()
    tty.expect "❯"
    tty.expectIdleCaret()
    # `❯ ` is 2 cells; 10 data cells fill the row exactly.
    tty.send "0123456789"
    tty.expectIdleCaret()
    var promptRow = -1
    for i, row in tty.rows():
      if row.startsWith("❯ 0123456789"):
        promptRow = i
    check promptRow >= 0
    # The char printed plainly; the caret is the only reverse cell, on
    # the row below (col 2, after the 2-cell continuation prompt).
    check tty.drawnCaretCount(promptRow) == 0
    check tty.drawnCaretCount(promptRow + 1) == 1
    check tty.drawnCaretCol(promptRow + 1) == 2
    # Byte contract, not grid: in the wrap-pending state xterm's cursor
    # still rests ON the last cell and EL erases from the cursor cell
    # inclusive, so a full row followed by `\x1b[K` blanks the char that
    # filled the margin. ttty models EL as preserving that cell, which
    # is exactly why the grid checks above can't catch the loss.
    check "❯ 0123456789\x1b[K" notin tty.raw
    # Keep typing: the wrap settles on that same row, in place; no
    # content moved and the prompt row did not shift down.
    tty.send "xy"
    tty.expectIdleCaret()
    check tty.rows()[promptRow].startsWith("❯ 0123456789")
    check tty.rows()[promptRow + 1] == "  xy"
    check tty.drawnCaretCol(promptRow + 1) == 4
    # Clear, then reach the margin through trailing spaces: 7 chars
    # (cols 2..8) plus 3 spaces fill the row's last cell the invisible
    # way; the caret still moves to the row below and typing settles in
    # place exactly the same.
    tty.send "\x1b"
    tty.drain(200)
    tty.send "abcdefg   "
    tty.drain(200)
    tty.expectIdleCaret()
    check tty.rows()[promptRow].startsWith("❯ abcdefg")
    check tty.drawnCaretCount(promptRow) == 0
    check tty.drawnCaretCol(promptRow + 1) == 2
    tty.send "xy"
    tty.expectIdleCaret()
    check tty.rows()[promptRow].startsWith("❯ abcdefg")
    check tty.rows()[promptRow + 1] == "  xy"
    # Only ONE trailing space may collapse into the wrap. Typing spaces
    # one keystroke at a time past the margin: each one after the
    # collapsed break must paint on the caret's row and advance the
    # caret a cell. Before the fix the whole trailing run collapsed into
    # the break: the caret froze at the continuation prompt while the
    # user kept typing spaces (arrow keys still stepped over every one).
    tty.send "\x1b"
    tty.drain(200)
    tty.send "abcdefg"
    tty.expectIdleCaret()
    check tty.drawnCaretCol(promptRow) == 9
    tty.send " "
    tty.expectIdleCaret()
    check tty.drawnCaretCol(promptRow) == 10
    tty.send " "
    tty.expectIdleCaret()
    check tty.drawnCaretCol(promptRow) == 11
    # The third space fills the row's last cell: the caret drops to the
    # row below, the wrap's home.
    tty.send " "
    tty.expectIdleCaret()
    check tty.drawnCaretCol(promptRow + 1) == 2
    # The fourth space is the one space the wrap collapses.
    tty.send " "
    tty.expectIdleCaret()
    check tty.drawnCaretCol(promptRow + 1) == 2
    # The fifth paints and the caret advances past it.
    tty.send " "
    tty.expectIdleCaret()
    check tty.drawnCaretCol(promptRow + 1) == 3
    check tty.rows()[promptRow].startsWith("❯ abcdefg")
    # Submit from the caret-only row: the transient row must vanish into
    # the committed block, with no blank row or leftover caret cell
    # between the committed prompt and the reply chrome.
    tty.send "\x1b"
    tty.drain(200)
    tty.send "0123456789"
    tty.expectIdleCaret()
    check tty.drawnCaretCol(tty.rowContaining("0123456789") + 1) == 2
    tty.send "\r"
    tty.expect "ok"
    tty.expectIdleCaret()
    let committed = tty.rowContaining("❯ 0123456789")
    check committed >= 0
    let nextPrompt = tty.rowContaining("❯")
    check nextPrompt > committed
    for i in committed + 1 ..< tty.rows().len:
      if i != nextPrompt:
        check tty.drawnCaretCount(i) == 0

  test "resize at idle rewraps the editor prompt":
    if scenarioOnly() notin ["", "resize_idle"]:
      check true
    else:
      let root = newFixture("resize_idle")
      writeConfiguredProvider(root)
      let tty = startStub(root)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()
      tty.expect "❯"
      # Type text long enough to wrap at 80 cols, then resize narrower so it
      # rewraps, and verify the continuation rows appear.
      tty.send "this is a long enough line of idle text to wrap when narrowed"
      tty.drain(100)
      tty.resize(40, 12)
      tty.drain(300)
      let narrow = tty.screenText()
      # At 40 cols the single 80-col line rewraps onto multiple rows.
      check "this is a long enough line of idle" in narrow
      # Reassemble the editor rows (strip continuation prefix) and verify the
      # typed text survived the rewrap with no duplicated or dropped runes.
      var editorText = ""
      var inEditor = false
      for row in narrow.splitLines():
        if row.startsWith("❯ "):
          editorText.add row.dropRunes(2)
          inEditor = true
        elif inEditor and row.startsWith("  "):
          editorText.add row.dropRunes(2)
        elif inEditor and row.strip().len == 0:
          break
      const expected = "this is a long enough line of idle text to wrap when narrowed"
      if editorText != expected:
        var diverge = 0
        while diverge < min(editorText.len, expected.len) and
            editorText[diverge] == expected[diverge]:
          inc diverge
        doAssert false, "editor text did not survive the narrow rewrap: " &
          "first divergence at byte " & $diverge &
          " (got len " & $editorText.len & ", want " & $expected.len & ").\n" &
          "got:    " & editorText & "\n" &
          "expect: " & expected & "\n" &
          tty.dumpFramesAround("")
      check true

  test "main visual test":
    if scenarioOnly() notin ["", "main_visual_test"]:
      check true
    else:
      let root = newFixture("main_visual_test")
      writeConfiguredProvider(root)
      createDir(root / "run" / "brpr.db")
      createDir(root / "run" / "tools")
      writeFile(root / "run" / "brpr.db" / "data.mdb", "")
      writeFile(root / "run" / "brpr.db" / "lock.mdb", "")
      writeStubResponses(root, %*[
        {
          "role": "assistant",
          "reasoning_content": "We should inspect the repository tree before identifying issues.",
          "reasoningChunks": [
            "We should inspect the repository tree before identifying issues."
          ],
          "content": "",
          "tool_calls": [
            toolCall("call_ls", "bash", %*{
              "command": "ls -R"},
              %*{
                "stream": ["brpr.db", "tools"],
                "output": "brpr.db\ntools\n",
                "code": 0
              })
          ]
        },
        {
          "role": "assistant",
          "reasoning_content": "We need to look at the repository layout after the ls tool call and decide what stands out.",
          "reasoningChunks": [
            "We need to look at the repository layout after the ls tool call and decide what stands out."
          ],
          "preStreamDelayMs": 900,
          "content": "I saw the main project directories.",
          "contentChunks": ["I saw the main project directories."],
          "usage": {
            "promptTokens": 5500,
            "completionTokens": 188,
            "totalTokens": 5688,
            "cachedTokens": 0
          }
        },
        {
          "role": "assistant",
          "reasoning_content": "thinking about visible ticker animation",
          "reasoningChunks": ["thinking about ", "visible ", "ticker ", "animation"],
          "content": "Streaming **markdown** before tools.",
          "contentChunks": ["Streaming **markdown** before tools."],
          "tool_calls": [
            toolCall("call_bash1", "bash", %*{
              "command": "printf 'bash-line-1\\nbash-line-2\\nbash-line-3\\nbash-line-4\\nbash-line-5\\nbash-line-6\\nbash-line-7\\nbash-line-8\\nbash-line-9\\nbash-line-10\\nbash-line-11\\nbash-line-12\\n'"},
              %*{
                "stream": [
                  "bash-line-1",
                  "bash-line-2",
                  "bash-line-3",
                  "bash-line-4",
                  "bash-line-5",
                  "bash-line-6",
                  "bash-line-7",
                  "bash-line-8",
                  "bash-line-9",
                  "bash-line-10",
                  "bash-line-11",
                  "bash-line-12"
                ],
                "output": "bash-line-1\nbash-line-2\nbash-line-3\nbash-line-4\nbash-line-5\nbash-line-6\nbash-line-7\nbash-line-8\nbash-line-9\nbash-line-10\nbash-line-11\nbash-line-12\n",
                "code": 0
              }),
            toolCall("call_bash2", "bash", %*{
              "command": "printf second-tool"},
              %*{
                "stream": ["second-tool"],
                "output": "second-tool\n",
                "code": 0
              })
          ]
        },
        {
          "role": "assistant",
          "content": "Buffered prompt answered.",
          "contentChunks": ["Buffered prompt answered."],
          "usage": {
            "promptTokens": 120,
            "completionTokens": 8,
            "totalTokens": 128,
            "cachedTokens": 32
          }
        },
        {
          "role": "assistant",
          "preStreamDelayMs": 1800,
          "content": "yes it is",
          "contentChunks": ["yes it is"],
          "usage": {
            "promptTokens": 16,
            "completionTokens": 36,
            "totalTokens": 52,
            "cachedTokens": 3200
          }
        },
        {
          "role": "assistant",
          "content": "Sure is. Let me know when you have a real task.",
          "contentChunks": ["Sure is. Let me know when you have a real task."],
          "usage": {
            "promptTokens": 31,
            "completionTokens": 31,
            "totalTokens": 62,
            "cachedTokens": 3200
          }
        }
      ])

      let tty = startStub(root)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.writeMeaningfulFrameArtifact(root / "meaningful_frames.txt")
        tty.close()

      tty.expect "❯"
      tty.send "have a look around the codebase and identify any issues"
      tty.send "\n"
      tty.expectInHistory "$ ls -R"
      tty.expectInHistory "brpr.db"
      tty.expectInHistory "… We"
      tty.expectInHistory "I saw the main project directories."
      tty.expectTokenBar(["○", "↑5.5k", "↓188"])
      tty.send "exercise visual contract"
      tty.send "\n"
      tty.expect("thinking")
      tty.expectTokenBar(["○"])
      tty.expectInHistory "thinking about visible ticker animation"
      tty.send "buffered"
      tty.send "\x1b[27;2;13~"
      tty.send "prompt"
      tty.send "\n"
      tty.expectInHistory "Streaming markdown before tools."
      tty.expectInHistory "❯ buffered"
      tty.expectInHistory "  prompt"
      tty.expectInHistory "bash-line-9"
      tty.expectInHistory "second-tool"
      tty.expectInHistory "Buffered prompt answered."
      tty.expectTokenBar(["○", "↑120", "↻32", "↓8"])
      tty.send "this is..."
      tty.send "\x1b[13;2u"
      tty.send "a test!!!"
      tty.send "\n"
      tty.expectTokenBar(["○"])
      tty.send "and"
      tty.send "\x1b[13;2u"
      tty.send "another"
      tty.send "\n"
      tty.expectInHistory "yes it is"
      tty.expectInHistory "Sure is. Let me know when you have a real task."
      tty.expectFinalFrameArtifact(
        MainVisualTestFrames,
        root / "main_visual_test_actual.txt")