## Opt-in real Linux clipboard probe; not part of the deterministic unit suite.
## Run only with private WAYLAND_DISPLAY/XDG_RUNTIME_DIR or DISPLAY values.

import std/[os, strutils]
import threecode/[clipboard, pastedpaths]

proc require(condition: bool; message: string) =
  if not condition:
    raise newException(ValueError, message)

proc main() =
  let mode = paramStr(1)
  let fixture = if paramCount() >= 2: paramStr(2) else: ""
  let backend = if mode in ["wsl-fallback", "wsl-unavailable-fallback",
      "wsl-recovery-first", "wsl-recovery-second"]:
    # Exercise the production WSL selector with interoperability explicitly
    # disabled. On a non-WSL host this proves real Linux fallback behavior,
    # not native Windows-to-WSL transport.
    nativeWslClipboardBackend()
  else:
    nativeLinuxClipboardBackend()
  let outcome = acquireClipboard(backend, platform = pppPosix)
  case mode
  of "image":
    require(outcome.kind == ckImage, "expected image, got " & $outcome.kind)
    require(outcome.image.data == readFile(fixture), "PNG bytes differ")
    require(outcome.image.mimeType == "image/png", "wrong image MIME")
    if paramCount() >= 3:
      writeFile(paramStr(3), outcome.image.data)
    echo "image ok bytes=", outcome.image.data.len
  of "file":
    require(outcome.kind == ckImageFile, "expected file, got " & $outcome.kind)
    require(outcome.file.path == fixture, "path differs: " & outcome.file.path)
    echo "file ok path=", outcome.file.path
  of "text":
    require(outcome.kind == ckText, "expected text, got " & $outcome.kind)
    require(outcome.text == fixture, "text differs")
    echo "text ok bytes=", outcome.text.len, " value=", outcome.text.escape()
  of "empty":
    require(outcome.kind == ckEmpty, "expected empty, got " & $outcome.kind)
    echo "empty ok"
  of "wsl-fallback", "wsl-unavailable-fallback":
    require(outcome.kind == ckText, "expected fallback text, got " & $outcome.kind)
    require(outcome.text == fixture, "fallback text differs")
    echo "wsl fallback ok bytes=", outcome.text.len, " value=", outcome.text.escape()
  of "wsl-recovery-first":
    require(outcome.kind == ckText and outcome.text == "DISABLED-FIRST",
      "disabled first read differs")
    echo "wsl recovery first ok value=", outcome.text.escape()
  of "wsl-recovery-second":
    # The runner changes the clipboard between invocations and removes the
    # opt-out. On this non-WSL host PowerShell is absent, so selection must
    # recover through current Linux data, never the first generation.
    require(getEnv(WslInteropDisableEnv).len == 0, "opt-out was not removed")
    require(outcome.kind == ckText, "expected recovered text, got " & $outcome.kind)
    require(outcome.text == fixture, "recovered text differs")
    require(outcome.text != "DISABLED-FIRST", "stale first generation returned")
    echo "wsl recovery second ok value=", outcome.text.escape()
  of "unavailable":
    require(outcome.kind == ckFailure, "expected failure, got " & $outcome.kind)
    require(outcome.failure.kind == cfUnavailable,
      "expected unavailable, got " & $outcome.failure.kind)
    echo "unavailable ok"
  else:
    raise newException(ValueError, "unknown mode: " & mode)

when isMainModule:
  main()
