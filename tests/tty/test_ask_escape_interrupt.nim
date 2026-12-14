discard """
  disabled: "win"
  ## Under ConPTY conhost swallows raw ESC (see tty_expect.ctrlC); the
  ## interrupt path is covered on Windows by test_quit_signals.
"""
## Regression: the sandbox ask card's classic keys, driven through the
## real prompt. ESC used to interrupt the whole turn while the card
## waited; it now answers the displayed request with `deny`, and the
## explicit whole-turn interrupt stays on Ctrl-C. Ctrl-G allows the
## requested path, Ctrl-O allows its containing directory, and a draft
## typed while the card waits survives every one of them.
import std/[json, os, strutils, times, unittest]
import threecode/defaults
import tty_expect
import stub_helpers
import ttty/grid

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" /
    ("ask_esc_" & name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result / "run" / "vault")
  createDir(result / "data")
  createDir(result / "tmp")
  writeFile(result / "run" / "vault" / "out.txt", "secret\n")
  writeFile(result / "run" / ".sandbox",
    "deny /\n" & baselinePolicyText & "allow ./\nask ./vault/out.txt\ndeny ./locked\n")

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

proc toolCall(id, name: string, args: JsonNode): JsonNode =
  %*{"id": id, "type": "function",
     "function": {"name": name, "arguments": $args}}

proc writeDenialResponses(root: string; followUp = "After the answer ok.") =
  # A command whose stderr carries the sandbox's denial wording, so the
  # ask gate fires deterministically without depending on the host's
  # kernel sandbox backend.
  let command = "sh -c " &
    """"echo ./vault/out.txt: Permission denied; exit 13""""
  writeFile(root / "run" / "stub_responses.json", $(%*[
    {"role": "assistant", "content": "Reading the vault.",
     "contentChunks": ["Reading the vault."],
     "tool_calls": [toolCall("call_read", "bash", %*{"command": command})],
     "usage": {"promptTokens": 10, "completionTokens": 5,
               "totalTokens": 15, "cachedTokens": 0}},
    {"role": "assistant", "content": followUp,
     "contentChunks": [followUp],
     "usage": {"promptTokens": 10, "completionTokens": 5,
               "totalTokens": 15, "cachedTokens": 0}},
    # One spare per extra turn a queued prompt can start: the scenario
    # under test answers the card and then submits the draft.
    {"role": "assistant", "content": "Third answer ok.",
     "contentChunks": ["Third answer ok."],
     "usage": {"promptTokens": 10, "completionTokens": 5,
               "totalTokens": 15, "cachedTokens": 0}},
    {"role": "assistant", "content": "Fourth answer ok.",
     "contentChunks": ["Fourth answer ok."],
     "usage": {"promptTokens": 10, "completionTokens": 5,
               "totalTokens": 15, "cachedTokens": 0}},
  ]))

proc askEnv(root: string): seq[EnvVar] =
  result = @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "test.stub_sandbox", val: "1"),
    (key: "settings.ask_timeout_ms", val: "30000"),
  ]

proc policyText(root: string): string =
  readFile(root / "run" / ".sandbox")

proc typeText(s: TtySession; text: string) =
  for ch in text:
    s.send($ch)
    s.drain(10)

proc scriptedDenial(): string =
  "sh -c \"echo ./vault/out.txt: Permission denied; exit 13\""

suite "the sandbox ask card's classic keys":
  test "ESC denies the request, not the turn":
    when defined(windows): skip()
    else:
      let root = newFixture("deny")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeDenialResponses(root, followUp = "After the denial ok.")
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "deny_frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send "read the vault"
      tty.send "\n"
      tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000
      tty.expectInHistory "ESC      :d       no", 30_000

      tty.send "\x1b"
      tty.expectInHistory "denied; not retried", 8_000
      # A denial is the absence of a grant: it writes no rule, so the
      # ask rule keeps its meaning and the next attempt asks again.
      check "deny ./vault/out.txt" notin policyText(root)
      check "ask ./vault" in policyText(root)
      # ... and the turn is not interrupted: it carries on with the
      # model's next step.
      tty.expectInHistory "After the denial ok.", 20_000
      tty.expectNo "interrupted by user"
      tty.expectAlive()
      echo "  PASS: ESC denied the displayed request and the turn lived on"

  test "Ctrl-C still interrupts the waiting turn":
    when defined(windows): skip()
    else:
      let root = newFixture("ctrl-c")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeDenialResponses(root)
      let policyBefore = policyText(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrl_c_frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send "read the vault"
      tty.send "\n"
      tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000

      let t0 = epochTime()
      tty.send "\x03"
      tty.expectInHistory "interrupted by user", 8_000
      let elapsed = epochTime() - t0
      doAssert elapsed < 6.0,
        "Ctrl-C left the ask waiting: took " & formatFloat(elapsed, ffDecimal, 1) &
        "s (the ask countdown ran instead)"
      # An interrupt is not an answer: the ask rule must stay as it was.
      check policyText(root) == policyBefore
      tty.expectAlive()
      echo "  PASS: Ctrl-C interrupted the ask in ",
        formatFloat(elapsed, ffDecimal, 2), "s"

  test "Ctrl-D at the waiting card quits the session":
    # Ctrl-D is the quit key, and the card is a prompt: a user who presses
    # it there wants out, not a denial. It woke the gate (no 60s countdown
    # stall) and exited.
    when defined(windows): skip()
    else:
      let root = newFixture("ctrl-d")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeDenialResponses(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrl_d_frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send "read the vault"
      tty.send "\n"
      tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000

      let t0 = epochTime()
      tty.send "\x04"             # Ctrl-D at the card
      tty.expectExit(0, timeoutMs = 20_000)
      let elapsed = epochTime() - t0
      doAssert elapsed < 6.0,
        "Ctrl-D at the card did not quit: took " &
        formatFloat(elapsed, ffDecimal, 1) & "s (the ask countdown ran instead)"
      echo "  PASS: Ctrl-D at the card quit the session in ",
        formatFloat(elapsed, ffDecimal, 2), "s"

  test "Ctrl-G allows the requested path":
    when defined(windows): skip()
    else:
      let root = newFixture("ctrl-g")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeDenialResponses(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrl_g_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000
      tty.send "\x07"       # Ctrl-G
      tty.expectInHistory "+allow ./vault/out.txt", 30_000
      check "allow ./vault/out.txt" in policyText(root)
      tty.expectAlive()
      echo "  PASS: Ctrl-G allowed the requested path"

  test "Ctrl-O allows the containing directory":
    when defined(windows): skip()
    else:
      let root = newFixture("ctrl-o")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      # A directory ask: the card offers the folder row, so Ctrl-O has
      # somewhere to widen to.
      writeFile(root / "run" / ".sandbox",
        "deny /\n" & baselinePolicyText & "allow ./\nask ./vault\n")
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrl_o_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      tty.expectInHistory "Ctrl-O   :f       yes, with parent directory", 30_000
      tty.send "\x0f"       # Ctrl-O
      tty.expectInHistory "+allow ./vault", 30_000
      check "allow ./vault" in policyText(root)
      tty.expectAlive()
      echo "  PASS: Ctrl-O allowed the directory"

  test "Ctrl-X 1 stays the digit alias for Ctrl-G":
    when defined(windows): skip()
    else:
      let root = newFixture("ctrlx")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrlx_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000
      # Ctrl-X then 1: two ordinary keys every terminal delivers, mapped
      # to the same allow command as Ctrl-G.
      tty.send "\x18"
      tty.drain(50)
      typeText(tty, "1")
      tty.expectInHistory "+allow ./vault/out.txt", 30_000
      check "allow ./vault/out.txt" in policyText(root)
      tty.expectAlive()
      echo "  PASS: Ctrl-X 1 answered the ask"

  test "Ctrl-X 4 stays the digit alias for the deny key":
    when defined(windows): skip()
    else:
      let root = newFixture("ctrlx4")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrlx4_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      tty.expectInHistory "ESC      :d       no", 30_000
      tty.send "\x18"
      tty.drain(50)
      typeText(tty, "4")
      # The command's own stderr says "Permission denied"; wait for the
      # gate's resolution line, which only paints after the key is
      # processed, before reading the policy.
      tty.expectInHistory "denied; not retried", 30_000
      check "deny ./vault/out.txt" notin policyText(root)
      check "ask ./vault" in policyText(root)
      tty.expectAlive()
      echo "  PASS: Ctrl-X 4 denied the path"

  test "a draft typed under the card survives the answer and submits":
    when defined(windows): skip()
    else:
      let root = newFixture("draft")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeDenialResponses(root, followUp = "Second answer ok.")
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "draft_frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send "read the vault"
      tty.send "\n"
      tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000
      tty.expectInHistory "ESC      :d       no", 30_000
      # While the card waits, the editor stays live: type the first line
      # of a multiline draft.
      typeText(tty, "first line")
      tty.expectInHistory "first line", 10_000
      tty.send "\x07"       # Ctrl-G: allow the path, card and all
      tty.expectInHistory "+allow ./vault/out.txt", 30_000
      # The answer never touches the editor: the draft is still there.
      tty.expectInHistory "first line", 10_000
      # Shift+Enter (`CSI 13;2u`), the chord the prompt's kitty mode
      # expects: a real newline inside the draft, never a submit.
      tty.send "\x1b[13;2u"
      tty.drain(50)
      typeText(tty, "second line")
      tty.expectInHistory "second line", 10_000
      tty.send "\n"
      # The submitted prompt is exactly what the user typed, both lines:
      # "first line" then "second line".
      tty.expectInHistory "first line", 20_000
      tty.expectAlive()
      check "first line" in tty.screenText()
      check "second line" in tty.screenText()
      echo "  PASS: the draft survived the card and submitted intact"

  test "Ctrl-G posts nothing at the idle prompt; Ctrl-O is show-last there":
    # Hard rule (3CODE.md): with no ask ongoing the ask keys post nothing -
    # no grant is written and no :allow/:allow-dir command is submitted
    # (no prompt fill, no echo). Ctrl-O carries a second job everywhere
    # else: it is the elision row's expand key (`show-last`), so without a
    # card it runs `:show` instead - here with no call to show yet. Ctrl-G
    # stays fully inert with no countdown on screen.
    when defined(windows): skip()
    else:
      let root = newFixture("idle-keys")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeDenialResponses(root, followUp = "Idle keys ok.")
      let policyBefore = policyText(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "idle_keys_frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send "\x07"       # Ctrl-G at idle: no ask, no countdown, no-op
      tty.drain(300)
      check policyText(root) == policyBefore
      tty.expectNo ":allow"
      # Ctrl-O at idle is `show-last`: `:show` as a key, echoed like the
      # typed command, with nothing to show yet.
      tty.send "\x0f"       # Ctrl-O
      tty.expectInHistory "no tool calls yet", 10_000
      typeText(tty, "read the vault")
      tty.send "\x07"       # Ctrl-G mid-draft: no-op, draft untouched
      tty.send "\n"
      tty.expectInHistory "read the vault", 10_000
      # The draft submits as typed: no allow command reached the
      # prompt log, and no grant was written.
      tty.drain(300)
      check policyText(root) == policyBefore
      tty.expectNeverInHistory ":allow-dir"
      tty.expectAlive()
      echo "  PASS: idle Ctrl-G posted nothing; idle Ctrl-O ran :show"

  test "white command above a magenta permission prompt":
    when defined(windows): skip()
    else:
      let root = newFixture("brightcard")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeDenialResponses(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = true)
      defer:
        tty.writeFrameArtifact(root / "brightcard_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000
      # The card is volatile viewport chrome: in test-frame mode the
      # gui thread paints it only on the ticker handshake, so pump
      # frames (like the retry-notice waits) until a recorded frame
      # carries a key row, then assert that frame's cell color. The
      # live grid at this point may already hold a later repaint.
      # The card renders incrementally (one renderLine per row), so
      # find a frame carrying the LAST card row: by then every card
      # row has been painted with the card up. Assert each card row's
      # leading cell in that frame.
      var cardFrame = -1
      let cardDeadline = epochTime() + 15.0
      while epochTime() < cardDeadline and cardFrame < 0 and
          not tty.exited:
        tty.advanceTicker()
        tty.drain(100, recordFrame = true)
        for fi in 0 ..< tty.frames.len:
          for r in 0 ..< tty.frames[fi].rows.len:
            if "no in " in tty.frames[fi].rows[r]:
              cardFrame = fi
              break
          if cardFrame >= 0: break
      doAssert cardFrame >= 0,
        "ask card never appeared in a recorded frame\n" &
        tty.dumpFramesAround("no in ")
      proc fgAt(needle: string): Color =
        # Color of the first cell of the card row (the row's leading
        # cell carries the row tone; the needle starts mid-row).
        for r in 0 ..< tty.frames[cardFrame].rows.len:
          if needle in tty.frames[cardFrame].rows[r] and
              tty.frames[cardFrame].visual.cells[r].len > 0:
            return tty.frames[cardFrame].visual.cells[r][0].fgColor
        colDefault
      check fgAt("$ " & scriptedDenial()) == colBrightWhite
      check fgAt("▤ allow ./vault/out.txt?") == colMagenta
      check fgAt("Ctrl-G   :a       yes") == colMagenta
      check fgAt("Ctrl-O   :f       yes, with parent directory") == colMagenta
      check fgAt("ESC      :d       no") == colMagenta
      check fgAt("no in ") == colMagenta
      tty.send "\x07"       # answer it so the session ends clean
      tty.expectInHistory "+allow ./vault/out.txt", 30_000
      tty.expectAlive()
      echo "  PASS: white command, magenta ask"

  test "ask keys rebind per action in [shortcuts]":
    # allow/allow-dir/deny are configurable per action: with allow
    # rebound to Cmd-G and allow-dir unbound, the card names the new
    # key (and falls back to :f with no key), Cmd-G grants, and the
    # old Ctrl-G/Ctrl-O defaults do nothing while the card waits.
    when defined(windows): skip()
    else:
      let root = newFixture("rebind")
      defer: removeDir(root)
      # Provider plus a [shortcuts] layer: allow -> Cmd-G, allow-dir off.
      createDir(root / "xdg" / "3code")
      writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[shortcuts]
allow = "CmdG"
allow-dir = ""

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")
      writeDenialResponses(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "rebind_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      # The card names the rebound key; no plain key for allow-dir
      # means its row falls back to the written :f alone.
      tty.expectInHistory "Cmd-G    :a       yes", 30_000
      tty.expectInHistory "           :f       yes, with parent directory", 5_000
      tty.expectNo "Ctrl-O   :f"
      # The old defaults are inert while it waits: the card survives.
      tty.send "\x07"       # Ctrl-G: no longer allow
      tty.send "\x0f"       # Ctrl-O: allow-dir unbound
      tty.drain(300)
      check "allow ./vault/out.txt" notin policyText(root)
      tty.expectInHistory "Cmd-G    :a       yes", 5_000
      # Cmd-G posts the decision itself: grant written, no command
      # typed into the prompt (no :allow echo in scrollback).
      tty.send "\x1b[103;9u"  # Cmd-G (CSI 103;9 u)
      tty.expectInHistory "+allow ./vault/out.txt", 30_000
      check "allow ./vault/out.txt" in policyText(root)
      tty.expectNeverInHistory ":allow"
      tty.expectAlive()
      echo "  PASS: [shortcuts] rebinds each ask action; old keys inert"
