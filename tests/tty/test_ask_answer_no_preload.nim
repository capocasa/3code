## A sent ask answer must never come back as a preloaded prompt text.
## The Ctrl-key answer path (Ctrl-1/2/4, kitty CSI-u) used to stash the
## buffer as `prefillText` even when the buffer held the answer itself -
## a typed-but-unsubmitted `:a` - so the answer text reappeared at the
## next prompt in the same session and, via the teardown draft flush,
## preloaded a new session's startup. This pins the fix at the PTY level:
## type `:a`, answer with Ctrl-1, assert the idle prompt is empty, quit,
## assert no draft sidecar holds the answer, and restart in the same
## cwd to assert a fresh session preloads nothing.
import std/[json, os, strutils, times, unittest]
import tty_expect
import stub_helpers

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" /
    ("ask_no_preload_" & name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "data")
  createDir(result / "run" / "vault")
  writeFile(result / "run" / ".sandbox",
    "deny /\nallow ./\nask ./vault/out.txt\ndeny ./locked\n")

proc writeConfiguredProvider(root: string) =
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
""")

proc askEnv(root: string; askTimeoutMs: int): seq[EnvVar] =
  createDir(root / "tmp")
  result = @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "test.stub_sandbox", val: "1"),
    (key: "settings.ask_timeout_ms", val: $askTimeoutMs),
  ]
  writeFile(root / "run" / "stub_responses.json",
    $(%*[{"content": "ok"}]))

proc startSession(root: string): TtySession =
  newTtySession(ensureStubBinary(), args = ["-x", "-i"], cwd = root / "run",
                env = askEnv(root, 20_000), keepHistory = false)

proc typeText(s: TtySession; text: string) =
  for ch in text:
    s.send($ch)
    s.drain(10)

proc runShellCmd(s: TtySession; cmd: string) =
  s.typeText ":! " & cmd
  s.send "\n"
  s.drain(200)

proc scriptedDenial(): string =
  "sh -c \"echo ./vault/out.txt: Permission denied; exit 13\""

proc noDraftHolds(root: string; needle: string): bool =
  ## No draft sidecar under the fixture's data root contains `needle`.
  let drafts = root / "data" / "3code" / "drafts"
  if not dirExists(drafts): return true
  for kind, path in walkDir(drafts):
    if kind != pcFile: continue
    try:
      if needle in readFile(path): return false
    except CatchableError: discard
  for kind, path in walkDir(drafts / "pending"):
    if kind != pcFile: continue
    try:
      if needle in readFile(path): return false
    except CatchableError: discard
  true

proc promptRowEmpty(s: TtySession): bool =
  ## Exactly one drawn caret, and it sits on a row holding nothing but
  ## the idle `❯` prompt: the editor buffer is empty.
  var caretRow = -1
  var carets = 0
  for i in 0 ..< s.grid.rows.len:
    let n = s.drawnCaretCount(i)
    if n > 0:
      inc carets, n
      caretRow = i
  if carets != 1 or caretRow < 0 or caretRow >= s.grid.rows.len: return false
  var row: string
  for cell in s.grid.rows[caretRow]:
    row.add cell.text
  row.strip() in ["\u276f", "\u276f ~", "\u276f!"]

proc waitPromptRowEmpty(s: TtySession; timeoutS = 8.0): bool =
  ## Wait for the idle empty prompt, then re-check twice after settle
  ## pauses: a stale prefill paints one readLine late, so a single
  ## instantaneous check can race it and see a transiently empty row.
  let deadline = epochTime() + timeoutS
  while epochTime() < deadline and not s.exited:
    s.drain(0)
    if s.promptRowEmpty(): break
    sleep(50)
  for i in 0 ..< 6:
    sleep(500)
    s.drain(0)
    if not s.promptRowEmpty(): return false
  true

suite "ask answers never preload":
  test "Ctrl-1 with a typed :a answers, leaves the prompt empty, no startup preload":
    when defined(windows):
      # The whole test waits on the sandboxed rerun, which hangs on about
      # one spawn in three on the Windows runner (runs 46899498788,
      # 46917647065, 46932251557's sibling leg) and took the tty shard to
      # 8-12 minutes; the card/answer path is covered on Windows by
      # test_sandbox_ask_prompt's scripted legs.
      skip()
    else:
        let root = newFixture("key")
        defer: removeDir(root)
        writeConfiguredProvider(root)
        let tty = startSession(root)
        defer: tty.close()

        tty.expect "\u276f"
        runShellCmd(tty, scriptedDenial())

        # The ask card first: the answer key is only read while the gate is
        # up, and on Windows the stub command takes longer than the 200ms
        # drain above, so answering early loses the key to the 20s timeout.
        tty.expectInHistory "Ctrl-G or :a      allow ./vault/out.txt", 30_000
        # Type the answer into the buffer but answer with the key, not Enter.
        tty.typeText ":a"
        # Ctrl-1 in the kitty keyboard protocol: CSI 49;5u (key '1', ctrl).
        tty.send "\x1b[49;5u"
        # The receipt of the policy flip is the visible answer; the card
        # and its resolution line are gone.
        tty.expectInHistory "+allow ./vault/out.txt", 30_000
        # The re-execution is announced once, before the retry streams.
        tty.expectInHistory "Note: Command was re-executed after user approval",
          30_000
        # The sandboxed rerun spawns via CreateProcessWithLogonW, which
        # Defender/SmartScreen can stall for minutes on a cold runner;
        # 90s waits failed CI (2026-12). The wait doubles as the turn-end
        # check: the idle prompt comes back WITHOUT the typed answer text
        # preloaded.
        tty.expectIdleCaret(240_000)
        check waitPromptRowEmpty(tty)

        # The prefill stash rides the NEXT readLine restart: submit one line
        # and idle-interrupt to force the restart, then the prompt must be
        # empty, not preloaded with the answer text the old stash fed back.
        # The submitted line must be exactly "hi" - a stash that rides into
        # the restarted editor turns the next submit into ":ahi".
        tty.typeText "hi"
        tty.send "\n"
        tty.expectIdleCaret(30_000)
        tty.expectNeverInHistory ":ahi"
        tty.send "\x03"
        tty.drain(300)
        check waitPromptRowEmpty(tty)

        # The teardown must not persist the answer anywhere a later startup
        # would preload it from.
        tty.close()
        check noDraftHolds(root, ":a")

        # A new session in the same cwd starts with an empty prompt.
        let tty2 = startSession(root)
        defer: tty2.close()
        tty2.expect "\u276f"
        check waitPromptRowEmpty(tty2)

  test "a typed bare :sandbox allow is an answer too, never a draft":
    # The bare `:sandbox allow` spelling is the same answer as `:a`, so a
    # key press must drop that buffer just the same: one parser decides
    # what an answer is, and a newly accepted alias cannot answer the card
    # yet ride the draft into the next prompt.
    when defined(windows):
      skip()
    else:
      let root = newFixture("sbkey")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = startSession(root)
      defer: tty.close()

      tty.expect "\u276f"
      runShellCmd(tty, scriptedDenial())
      tty.expectInHistory "Ctrl-G or :a      allow ./vault/out.txt", 30_000
      tty.typeText ":sandbox allow"
      tty.send "\x1b[49;5u"
      tty.expectInHistory "+allow ./vault/out.txt", 30_000
      tty.expectIdleCaret(240_000)
      check waitPromptRowEmpty(tty)
      tty.close()
      check noDraftHolds(root, ":sandbox allow")
