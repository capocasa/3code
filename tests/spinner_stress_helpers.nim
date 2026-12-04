## Shared fixtures and helpers for the spinner/input/resize race stress tests.
import std/[os, posix, times]
import tty_expect, stub_helpers

proc newSpinnerFixture*(name: string): string =
  result = tempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result); createDir(result / "data"); createDir(result / "run")

proc writeSpinnerConfig*(root: string) =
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

proc spinnerStubEnv*(root, responsesPath: string; guiLive = false): seq[EnvVar] =
  createDir(root / "tmp")
  result = @[
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "HOME", val: root),
    (key: "test.stub_responses", val: responsesPath),
  ]
  if guiLive:
    # Keep the gui thread's real 80ms cadence: the cancel-vs-repaint
    # interleaving under test needs the free-running spinner ticks.
    result.add (key: "test.gui_live", val: "1")

proc rawSend*(s: TtySession; text: string) =
  if text.len == 0: return
  discard posix.write(s.masterFd, text[0].unsafeAddr, text.len)

proc settle*(s: TtySession; maxMs: int) =
  ## Drain until the turn is over (app idle, one caret drawn) or `maxMs`
  ## passed. The fixed sleeps this replaces kept waiting out the last
  ## queued turn after it had already finished, which on a 3-core mac or
  ## under qemu is minutes of a CI job (the stress windows inside the
  ## loops are untouched).
  let deadline = epochTime() + maxMs / 1000
  while epochTime() < deadline and not s.exited:
    s.drain(0)
    if s.turnIdle:
      var carets = 0
      for i in 0 ..< s.grid.rows.len:
        inc carets, s.drawnCaretCount(i)
      if carets == 1: return
    s.drain(50, recordFrame = false)
