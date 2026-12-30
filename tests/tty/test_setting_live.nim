discard """
  disabled: "win"
  ## tty tests are POSIX-only by convention (ConPTY timing).
"""
## `:setting KEY VALUE` in a real session: the change applies live, prints
## the new value, and rewrites the config file on disk.
import std/[os, strutils, times, unittest]
import tty_expect
import stub_helpers

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" /
    (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "data")
  createDir(result / "run")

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

proc stubEnv(root: string): seq[EnvVar] =
  createDir(root / "tmp")
  @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
  ]

suite ":setting live":
  test "applies live and rewrites the config file":
    let root = newFixture("setting_live")
    writeConfiguredProvider(root)
    let configFile = root / "xdg" / "3code" / "config"
    let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                            cwd = root / "run", env = stubEnv(root))
    defer: tty.close()
    tty.expect "❯"

    tty.send ":setting max_timeout 900\n"
    tty.expectInHistory "max_timeout = 900"
    tty.send ":setting notify off\n"
    tty.expectInHistory "notify = off"
    tty.send ":setting notify\n"
    tty.expectInHistory "notify = off"

    var saved = ""
    let deadline = epochTime() + 5.0
    while epochTime() < deadline:
      saved = readFile(configFile)
      if "max_timeout = 900" in saved and "notify = \"off\"" in saved:
        break
      discard tty.waitForOutput(50, recordFrame = false)
      sleep(50)
    check "max_timeout = 900" in saved
    check "notify = \"off\"" in saved

    tty.send ":q\n"
    tty.expectExit(0)
