discard """
  action: run
"""

import std/[os, strutils, unittest]
import threecode/pastedpaths

when defined(posix):
  import std/posix

type
  ProbeScript = ref object
    calls: seq[string]
    kind: PastedPathFileKind

proc scriptedProbe(script: ProbeScript): PastedPathProbe =
  result = proc(path: string): PastedPathFileKind {.closure, gcsafe, raises: [].} =
    script.calls.add path
    script.kind

proc newProbe(kind = ppfRegularFile): (PastedPathProbe, ProbeScript) =
  let script = ProbeScript(kind: kind)
  (scriptedProbe(script), script)

proc fileUri(path: string): string =
  const Keep = {'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~', '/'}
  result = "file://"
  for c in path:
    if c in Keep: result.add c
    else: result.add "%" & int(c).toHex(2)

proc checkRejected(payload: string; platform = pppNative) =
  let (probe, script) = newProbe()
  let parsed = recognizePastedPath(payload, probe, platform)
  check parsed.kind == pprText
  check parsed.originalText == payload
  check script.calls.len == 0

proc checkFile(payload, expected: string; platform = pppNative) =
  let (probe, script) = newProbe()
  let parsed = recognizePastedPath(payload, probe, platform)
  check parsed.kind == pprLocalFile
  check parsed.originalText == payload
  if parsed.kind == pprLocalFile:
    check parsed.path == expected
  check script.calls == @[expected]

suite "conservative pasted-path syntax":
  test "POSIX paths accept surrounding whitespace, quotes, and escaped spaces":
    checkFile("  /tmp/plain.png\t", "/tmp/plain.png", pppPosix)
    checkFile("\"/tmp/my picture.png\"", "/tmp/my picture.png", pppPosix)
    checkFile("'/tmp/my picture.png'", "/tmp/my picture.png", pppPosix)
    checkFile("/tmp/my\\ picture.png", "/tmp/my picture.png", pppPosix)
    checkFile("\"/tmp/my\\ picture.png\"", "/tmp/my picture.png", pppPosix)
    checkFile("relative.png", "relative.png", pppPosix)
    checkFile("images/picture.png", "images/picture.png", pppPosix)

  test "file URIs are strictly percent-decoded without plus conversion":
    checkFile("file:///tmp/my%20picture.png", "/tmp/my picture.png", pppPosix)
    checkFile("FILE:///tmp/my%20picture.png", "/tmp/my picture.png", pppPosix)
    checkFile("file://localhost/tmp/my%20picture.png",
              "/tmp/my picture.png", pppPosix)
    checkFile("file:///tmp/a+b.png", "/tmp/a+b.png", pppPosix)
    checkFile("file:///tmp/100%25.png", "/tmp/100%.png", pppPosix)
    checkFile("file:///tmp/caf%C3%A9.png", "/tmp/caf\xC3\xA9.png", pppPosix)
    checkFile("\"file:///tmp/my%20picture.png\"",
              "/tmp/my picture.png", pppPosix)
    checkFile("file:///tmp/a%20b.png", "/tmp/a b.png", pppPosix)

  test "native Windows paths and file URIs have explicit Windows semantics":
    checkFile("C:\\Users\\Alice\\Pictures\\shot.png",
              "C:\\Users\\Alice\\Pictures\\shot.png", pppWindows)
    checkFile("C:/Users/Alice/Pictures/shot.png",
              "C:/Users/Alice/Pictures/shot.png", pppWindows)
    checkFile("  \"C:\\Users\\Alice\\My Pictures\\shot.png\"  ",
              "C:\\Users\\Alice\\My Pictures\\shot.png", pppWindows)
    checkFile("images\\shot.png", "images\\shot.png", pppWindows)
    checkFile("file:///C:/Users/Alice/My%20Pictures/shot.png",
              "C:\\Users\\Alice\\My Pictures\\shot.png", pppWindows)
    checkFile("file://localhost/C:/Users/Alice/shot.png",
              "C:\\Users\\Alice\\shot.png", pppWindows)

  test "ambiguous, multiline, quoted, and remote payloads stay text":
    for payload in [
      "", "   \t", "/tmp/a.png /tmp/b.png", "/tmp/my image.png",
      "'/tmp/a.png' '/tmp/b.png'", "\"/tmp/a.png\" trailing",
      "/tmp/a.png\n/tmp/b.png", "/tmp/a.png\r\nprose",
      "first line\nsecond line", "file:///tmp/a.png\nfile:///tmp/b.png",
      "'/tmp/a.png\"", "\"/tmp/a.png'", "\"/tmp/a.png",
      "/tmp/a.png'", "'/tmp/a.png'extra", "/tmp/a\tb.png",
      "file://example.com/tmp/a.png", "file://127.0.0.1/tmp/a.png",
      "file://localhost:80/tmp/a.png", "file://user@localhost/tmp/a.png",
      "https://example.com/a.png", "mailto:user@example.com",
      "file:///tmp/a.png?query", "file:///tmp/a.png#fragment",
      "file:///tmp/a b.png", "file:///tmp/a\\b.png",
      "C:\\Users\\Alice\\shot.png"
    ]:
      checkRejected(payload, if payload.startsWith("C:"): pppPosix else: pppNative)

  test "Windows rejects drive-relative, rooted, and UNC paths":
    for payload in [
      "C:shot.png", "C:", "\\shot.png", "/shot.png",
      "\\\\server\\share\\shot.png", "\\\\?\\C:\\shot.png",
      "file://server/share/shot.png", "file:///shot.png",
      "file:///C:shot.png", "file:///C|/shot.png",
      "C:\\shot.png:stream", "C:\\bad|name.png", "C:\\bad*name.png",
      "C:\\bad?name.png", "C:\\folder.\\shot.png", "C:\\folder \\shot.png",
      "file:///C:/bad%3Astream.png", "file:///C:/bad%7Cname.png",
      "file:///C:/folder./shot.png", "NUL", "NUL.png",
      "C:\\Windows\\System32\\con.txt", "images\\COM1.png",
      "file:///C:/Temp/LPT9.png"
    ]:
      checkRejected(payload, pppWindows)
    checkFile("file:///C:/normal.txt", "C:\\normal.txt", pppWindows)

  test "malformed URI escapes and encodings stay text":
    for payload in [
      "/tmp/\xC0\xAF.png", "/tmp/\xED\xA0\x80.png", "/tmp/\xFF.png",
      "file:///tmp/%", "file:///tmp/%2", "file:///tmp/%GG",
      "file:///tmp/%C0%AF.png", "file:///tmp/%E0%80%AF.png",
      "file:///tmp/%ED%A0%80.png", "file:///tmp/%F4%90%80%80.png",
      "file:///tmp/%FF.png", "file:///tmp/%00.png",
      "file:///tmp/%0A.png", "file:///tmp/%0D.png",
      "file:///tmp/%E2%82.png", "file:///tmp/%80.png"
    ]:
      checkRejected(payload, pppPosix)
    checkRejected("/tmp/bad\x00name.png", pppPosix)
    checkRejected("/tmp/dangling\\", pppPosix)

  test "oversized payloads and nil probes preserve the original bytes":
    let oversized = "/tmp/" & repeat('a', MaxPastedPathBytes) & ".png"
    checkRejected(oversized, pppPosix)
    let payload = "  /tmp/exact.png\t"
    let parsed = recognizePastedPath(payload, nil, pppPosix)
    check parsed.kind == pprText
    check parsed.originalText == payload

  test "non-regular and missing files stay text with exact original payload":
    for kind in [ppfMissing, ppfDirectory, ppfSpecialFile]:
      let (probe, script) = newProbe(kind)
      let payload = "  \"/tmp/not-a-regular-file.png\"\t"
      let parsed = recognizePastedPath(payload, probe, pppPosix)
      check parsed.kind == pprText
      check parsed.originalText == payload
      check script.calls == @["/tmp/not-a-regular-file.png"]

suite "clipboard file-reference recognition":
  test "clipboard paths and URIs share the same conservative parser":
    let (probe, script) = newProbe()
    let fromPath = recognizePastedPath(
      "  \"/tmp/a clipboard image.png\"\t", probe, pppPosix)
    check fromPath.kind == pprLocalFile
    check fromPath.originalText == "  \"/tmp/a clipboard image.png\"\t"
    check fromPath.path == "/tmp/a clipboard image.png"

    let remote = recognizePastedPath("file://host/tmp/a.png", probe, pppPosix)
    check remote.kind == pprText
    check remote.originalText == "file://host/tmp/a.png"
    check script.calls == @["/tmp/a clipboard image.png"]

suite "pasted-path filesystem validation":
  setup:
    let root = getTempDir() / ("pastedpaths_" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)

  teardown:
    removeDir(root)

  test "real regular files are recognized without an extension heuristic":
    let plain = root / "plain.png"
    let spaced = root / "my picture.png"
    let text = root / "notes.txt"
    writeFile(plain, "not decoded here")
    writeFile(spaced, "not decoded here")
    writeFile(text, "plain text")

    checkFile("  " & plain & "\t", plain)
    checkFile("\"" & spaced & "\"", spaced)
    when defined(posix):
      # `\ ` escaping and POSIX-shaped `file://` URIs are POSIX conventions;
      # on native Windows `\` separates path components, so the same bytes
      # name an ordinary nonexistent path and stay text.
      checkFile(spaced.replace(" ", "\\ "), spaced)
      checkFile(fileUri(spaced), spaced)
      checkFile("file://localhost" & fileUri(spaced)[7 ..^ 1], spaced)
    else:
      for payload in [spaced.replace(" ", "\\ "), fileUri(spaced)]:
        let (probe, script) = newProbe()
        let parsed = recognizePastedPath(payload, probe)
        check parsed.kind == pprText
        check parsed.originalText == payload
        check script.calls.len == 0
    checkFile(text, text)

  test "directories, missing files, and special files are rejected unchanged":
    let directory = root / "directory.png"
    createDir(directory)
    let missing = root / "missing.png"
    for payload in [directory, missing, "  " & directory & "\n"]:
      let parsed = recognizePastedPath(payload)
      check parsed.kind == pprText
      check parsed.originalText == payload

    when defined(posix):
      let fifo = root / "fifo.png"
      check mkfifo(fifo.cstring, 0o600) == 0
      let payload = "  " & fifo & "\t"
      let parsed = recognizePastedPath(payload)
      check parsed.kind == pprText
      check parsed.originalText == payload

  test "a symlink to a regular file is validated as its target":
    let target = root / "target.png"
    let link = root / "link.png"
    writeFile(target, "bytes")
    createSymlink(target, link)
    check recognizePastedPath(link).path == link
