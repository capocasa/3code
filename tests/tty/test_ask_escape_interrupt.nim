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
import tty_expect
import stub_helpers

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" /
    ("ask_esc_" & name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result / "run" / "vault")
  createDir(result / "data")
  createDir(result / "tmp")
  writeFile(result / "run" / "vault" / "out.txt", "secret\n")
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
      tty.expectInHistory "Ctrl-G or :a      allow ./vault/out.txt", 30_000
      tty.expectInHistory "Esc or :d         deny  ./vault/out.txt", 30_000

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
      tty.expectInHistory "Ctrl-G or :a      allow ./vault/out.txt", 30_000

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
      tty.expectInHistory "Ctrl-G or :a      allow ./vault/out.txt", 30_000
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
      writeFile(root / "run" / ".sandbox", "deny /\nallow ./\nask ./vault\n")
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrl_o_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      tty.expectInHistory "Ctrl-O or :f      allow ./vault", 30_000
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
      tty.expectInHistory "Ctrl-G or :a      allow ./vault/out.txt", 30_000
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
      tty.expectInHistory "Esc or :d         deny  ./vault/out.txt", 30_000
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
      tty.expectInHistory "Ctrl-G or :a      allow ./vault/out.txt", 30_000
      tty.expectInHistory "Esc or :d         deny  ./vault/out.txt", 30_000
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
