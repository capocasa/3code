discard """
  disabled: "win"
  ## Under ConPTY conhost swallows raw ESC (see tty_expect.ctrlC); the
  ## interrupt path is covered on Windows by test_quit_signals.
"""
## Regression: ESC while a sandbox ask is armed must interrupt the turn
## right away. The ask gate waits for an answer or its countdown; it used
## to ignore the interrupt flag, so ESC during the card painted
## "interrupted by user" only after the ask timed out (or the sandboxed
## command finished), not when the user pressed the key.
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

proc writeDenialResponses(root: string) =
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
    {"role": "assistant", "content": "After interrupt ok.",
     "contentChunks": ["After interrupt ok."],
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

proc appleEnv(root: string): seq[EnvVar] =
  ## TERM_PROGRAM is what Terminal.app exports; the UI reads it to name
  ## the Ctrl-X digit fallback instead of a chord the terminal drops.
  result = askEnv(root)
  result.add (key: "TERM_PROGRAM", val: "Apple_Terminal")

proc typeText(s: TtySession; text: string) =
  for ch in text:
    s.send($ch)
    s.drain(10)

proc scriptedDenial(): string =
  "sh -c \"echo ./vault/out.txt: Permission denied; exit 13\""

suite "ESC during a sandbox ask":
  test "ESC interrupts the waiting turn before the ask timeout":
    when defined(windows): skip()
    else:
      let root = newFixture("esc")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeDenialResponses(root)
      let policyBefore = policyText(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send "read the vault"
      tty.send "\n"
      tty.expectInHistory "Ctrl-1 or :a      allow ./vault/out.txt", 30_000

      let t0 = epochTime()
      tty.send "\x1b"
      tty.expectInHistory "interrupted by user", 8_000
      let elapsed = epochTime() - t0
      doAssert elapsed < 6.0,
        "ESC left the ask waiting: took " & formatFloat(elapsed, ffDecimal, 1) &
        "s (the ask countdown ran instead)"
      # A cancel is not an answer: the ask rule must stay as it was, not
      # flip to an allow or a deny.
      check policyText(root) == policyBefore
      tty.expectAlive()
      check "interrupted by user" in tty.historyText() or
            "interrupted by user" in tty.cleanRaw()
      echo "  PASS: ESC interrupted the ask in ",
        formatFloat(elapsed, ffDecimal, 2), "s (history shows ",
        "\"interrupted by user\")"

  test "Apple Terminal names and answers via the Ctrl-X digit chord":
    when defined(windows): skip()
    else:
      let root = newFixture("ctrlx")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = appleEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrlx_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      # The card must not promise a key this terminal cannot deliver.
      tty.expectInHistory "Ctrl-X 1 or :a      allow ./vault/out.txt", 30_000
      # Ctrl-X then 1: two ordinary keys Terminal.app delivers, mapped to
      # the same allow command as Ctrl+1 on a kitty-protocol terminal.
      tty.send "\x18"
      tty.drain(50)
      typeText(tty, "1")
      tty.expectInHistory "+allow ./vault/out.txt", 30_000
      check "allow ./vault/out.txt" in policyText(root)
      tty.expectAlive()
      echo "  PASS: Ctrl-X 1 answered the ask"

  test "Apple Terminal Ctrl-X 2 grants the directory":
    when defined(windows): skip()
    else:
      let root = newFixture("ctrlx2")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      # A directory ask: the card offers the folder row, so Ctrl-X 2 has
      # a :f command to reach.
      writeFile(root / "run" / ".sandbox",
        "deny /\nallow ./\nask ./vault\n")
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = appleEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrlx2_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      tty.expectInHistory "Ctrl-X 2 or :f      allow ./vault", 30_000
      tty.send "\x18"
      tty.drain(50)
      typeText(tty, "2")
      tty.expectInHistory "+allow ./vault", 30_000
      check "allow ./vault" in policyText(root)
      tty.expectAlive()
      echo "  PASS: Ctrl-X 2 granted the directory"

  test "Apple Terminal Ctrl-X 4 denies the path":
    when defined(windows): skip()
    else:
      let root = newFixture("ctrlx4")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = appleEnv(root),
                              keepHistory = false)
      defer:
        tty.writeFrameArtifact(root / "ctrlx4_frames.txt")
        tty.close()

      tty.expect "\u276f"
      typeText(tty, ":! " & scriptedDenial())
      tty.send "\n"
      tty.expectInHistory "Ctrl-X 4 or :d      deny  ./vault/out.txt", 30_000
      tty.send "\x18"
      tty.drain(50)
      typeText(tty, "4")
      # The command's own stderr says "Permission denied"; wait for the
      # gate's resolution line, which only paints after the key is
      # processed, before reading the policy.
      tty.expectInHistory "denied; not retried", 30_000
      check "deny ./vault/out.txt" in policyText(root)
      tty.expectAlive()
      echo "  PASS: Ctrl-X 4 denied the path"
