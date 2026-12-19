## System clipboard access for the editor's cut/copy/paste commands.
##
## Writing goes through OSC 52 (`ESC ] 52 ; c ; <base64> ST`): the
## terminal itself forwards the payload to the OS clipboard, so no
## external tool is needed. Support is broad on modern terminals
## (xterm needs `allowWindowOps`, ghostty/kitty/WezTerm/iTerm2/
## Windows Terminal enable it by default or via one setting) and
## silently absent elsewhere, which is why every write is best-effort.
##
## Reading has no portable escape sequence, so `clipboardRead` shells
## out to the platform helper (pbpaste / wl-paste / xclip / xsel /
## PowerShell Get-Clipboard). The legacy text-only `clipboardRead` still
## returns "" on failure for existing callers. Attachment-aware callers use
## `acquireClipboard`: empty and failed reads are explicit outcomes and must
## never fall back to cached clipboard or editor kill-ring contents.

import std/[base64, options, os, osproc, strutils]
import std/unicode except runeAt
import threecode/pastedpaths

const
  MaxClipboardImageBytes* = 16 * 1024 * 1024
    ## Matches the draft-storage per-image bound. Native backends must bound
    ## subprocess output before constructing an outcome as well.
  MaxClipboardTextBytes* = 512 * 1024
    ## Matches the editor's existing bracketed-paste/input bound.

type
  ClipboardOutcomeKind* = enum
    ckImage      ## Raw encoded image bytes; highest acquisition priority.
    ckImageFile  ## A copied local image file reference.
    ckText       ## Ordinary clipboard text; empty text is still this variant.
    ckEmpty      ## Backend succeeded but exposed no supported representation.
    ckFailure    ## Backend unavailable, malformed, rejected, or timed out.

  ClipboardImage* = object
    ## Binary-safe owned image payload. Recognition/validation is downstream.
    data*: string
    mimeType*: string

  ClipboardFileReference* = object
    ## A file reference is not attachment ownership. Capture must copy the
    ## referenced bytes before insertion; neither field is read by this type.
    path*: string
    uri*: string                  ## Original URI, when the backend supplied one.
    nativeNormalized*: bool       ## Backend proved path/URI agreement natively.

  ClipboardFailureKind* = enum
    cfUnavailable ## No backend/display/helper, including a nil injected reader.
    cfTimeout     ## Backend exceeded its execution deadline.
    cfMalformed   ## Backend returned an invalid or unsupported representation.
    cfRejected    ## Backend ran but refused/failed the clipboard operation.

  ClipboardFailure* = object
    kind*: ClipboardFailureKind
    message*: string              ## Brief display-safe detail; never a command.

  ClipboardOutcome* = object
    ## A case object keeps representations mutually exclusive. Accessing an
    ## inactive field raises FieldDefect. Acquisition selects among the
    ## representations in one backend snapshot; it never consults an editor.
    case kind*: ClipboardOutcomeKind
    of ckImage:
      image*: ClipboardImage
    of ckImageFile:
      file*: ClipboardFileReference
    of ckText:
      text*: string
    of ckEmpty:
      discard
    of ckFailure:
      failure*: ClipboardFailure

proc `==`*(a, b: ClipboardOutcome): bool =
  if a.kind != b.kind: return false
  case a.kind
  of ckImage: a.image == b.image
  of ckImageFile: a.file == b.file
  of ckText: a.text == b.text
  of ckEmpty: true
  of ckFailure: a.failure == b.failure

type
  ClipboardReader* = proc(): ClipboardOutcome {.closure, gcsafe, raises: [].}
    ## Injectable acquisition boundary. Implementations own bounded platform
    ## I/O and return fresh outcome values; tests need no desktop clipboard.
    ## Callers invoke readers without holding the editor mutation lock.

proc clipboardReadFrom*(reader: ClipboardReader): ClipboardOutcome =
  ## Read one outcome through the original task-2 injection boundary.
  ## New attachment-aware platform backends should expose `ClipboardBackend`
  ## instead, so simultaneous representations retain strict priority.
  if reader == nil:
    return ClipboardOutcome(kind: ckFailure,
      failure: ClipboardFailure(kind: cfUnavailable,
                                message: "clipboard unavailable"))
  reader()

type
  ClipboardSnapshot* = object
    ## All representations exposed by one backend operation. Fields use the
    ## same outcome variants as the final result, but `ckImage` is valid only
    ## in `image`, `ckImageFile` only in `file`, and `ckText` only in `text`.
    ## A backend must obtain this snapshot without consulting editor state.
    ## Native implementations are added independently behind this boundary.
    ## `failure` represents failure of the whole backend operation and is
    ## mutually exclusive with all three representation fields.
    failure*: Option[ClipboardFailure]
    image*: Option[ClipboardOutcome]
    file*: Option[ClipboardOutcome]
    text*: Option[ClipboardOutcome]

  ClipboardBackend* = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].}
    ## Injectable, bounded platform operation. It returns a fresh snapshot of
    ## the current clipboard, not a cache. Implementations own subprocess
    ## deadlines/output limits and must not perform editor or capture work.
    ## Callers invoke backends without holding the editor mutation lock.

proc clipboardFailure(kind: ClipboardFailureKind;
    message: string): ClipboardOutcome =
  ClipboardOutcome(kind: ckFailure,
    failure: ClipboardFailure(kind: kind, message: message))

proc unavailable(message = "clipboard unavailable"): ClipboardOutcome =
  clipboardFailure(cfUnavailable, message)

proc malformed(message: string): ClipboardOutcome =
  clipboardFailure(cfMalformed, message)

proc validateImage(outcome: ClipboardOutcome): ClipboardOutcome =
  case outcome.kind
  of ckEmpty:
    outcome
  of ckFailure:
    outcome
  of ckImage:
    if outcome.image.data.len == 0:
      malformed("clipboard image is empty")
    elif outcome.image.data.len > MaxClipboardImageBytes:
      malformed("clipboard image exceeds the input limit")
    else:
      outcome
  else:
    malformed("clipboard backend returned the wrong image representation")

proc validateFileReference(reference: ClipboardFileReference;
    probe: PastedPathProbe; platform: PastedPathPlatform): ClipboardOutcome =
  if reference.path.len > MaxPastedPathBytes:
    return malformed("clipboard file reference has an invalid path")
  if reference.uri.len == 0 and reference.path.len == 0:
    return malformed("clipboard file reference is empty")
  if reference.uri.len > MaxPastedPathBytes:
    return malformed("clipboard file URI exceeds the input limit")
  if probe == nil:
    return unavailable("clipboard file validation unavailable")

  let actualPlatform = if platform == pppNative:
    when defined(windows): pppWindows else: pppPosix
  else:
    platform
  let syntaxProbe = proc(_: string): PastedPathFileKind
      {.closure, gcsafe, raises: [].} = ppfRegularFile
  var normalized = reference
  if reference.uri.len > 0 and not reference.nativeNormalized:
    # Parse before any filesystem probe. URI-only references are normalized
    # here; when both fields exist, they must identify exactly the same path.
    # A native backend may instead prove agreement using its own URL API; that
    # is necessary for valid POSIX names (for example literal backslashes)
    # which the conservative pasted-text URI grammar deliberately rejects.
    let parsedUri = recognizePastedPath(reference.uri, syntaxProbe, actualPlatform)
    if parsedUri.kind != pprLocalFile:
      return malformed("clipboard file reference has an invalid URI")
    if reference.path.len > 0 and parsedUri.path != reference.path:
      return malformed("clipboard file path and URI disagree")
    normalized.path = parsedUri.path

  if recognizeStructuredPath(normalized.path, syntaxProbe,
      actualPlatform).kind != pprLocalFile:
    return malformed("clipboard file reference has an invalid path")
  let parsedPath = recognizeStructuredPath(normalized.path, probe, actualPlatform)
  if parsedPath.kind != pprLocalFile:
    return clipboardFailure(cfRejected,
      "clipboard image file is not a regular file")
  ClipboardOutcome(kind: ckImageFile, file: normalized)

proc validateText(outcome: ClipboardOutcome): ClipboardOutcome =
  case outcome.kind
  of ckEmpty, ckFailure:
    outcome
  of ckText:
    if outcome.text.len > MaxClipboardTextBytes:
      malformed("clipboard text exceeds the input limit")
    else:
      outcome
  else:
    malformed("clipboard backend returned the wrong text representation")

proc acquireClipboard*(backend: ClipboardBackend;
    probe: PastedPathProbe = nativeProbe;
    platform = pppNative): ClipboardOutcome =
  ## Select raw image, then local image-file reference, then text from one
  ## current backend snapshot. Unsupported/unavailable higher-priority stages
  ## may fall through. Malformed, rejected, and timed-out representations fail
  ## closed rather than silently inserting lower-priority or stale contents;
  ## this prevents a corrupt explicit image offer from becoming a text paste.
  ## No result is cached and no editor kill-ring state is consulted.
  if backend == nil:
    return unavailable()
  let snapshot = try: backend() except CatchableError:
    return clipboardFailure(cfRejected, "clipboard read failed")

  if snapshot.failure.isSome:
    if snapshot.image.isSome or snapshot.file.isSome or snapshot.text.isSome:
      return malformed("clipboard backend mixed failure and representations")
    return ClipboardOutcome(kind: ckFailure, failure: snapshot.failure.get)

  var sawEmpty = false
  var sawUnavailable = false
  if snapshot.image.isSome:
    let image = validateImage(snapshot.image.get)
    case image.kind
    of ckImage:
      return image
    of ckEmpty:
      sawEmpty = true
    of ckFailure:
      if image.failure.kind == cfUnavailable: sawUnavailable = true
      else: return image
    else:
      return malformed("clipboard backend returned the wrong image representation")

  if snapshot.file.isSome:
    let file = snapshot.file.get
    case file.kind
    of ckImageFile:
      return validateFileReference(file.file, probe, platform)
    of ckEmpty:
      sawEmpty = true
    of ckFailure:
      if file.failure.kind == cfUnavailable: sawUnavailable = true
      else: return file
    else:
      return malformed("clipboard backend returned the wrong file representation")

  if snapshot.text.isSome:
    let text = validateText(snapshot.text.get)
    case text.kind
    of ckText:
      return text
    of ckEmpty:
      sawEmpty = true
    of ckFailure:
      if text.failure.kind == cfUnavailable: sawUnavailable = true
      else: return text
    else:
      return malformed("clipboard backend returned the wrong text representation")

  if sawUnavailable and not sawEmpty:
    unavailable()
  else:
    # No fields, or at least one backend explicitly reported an empty
    # representation, means the current clipboard exposed nothing usable.
    ClipboardOutcome(kind: ckEmpty)

when defined(windows):
  import std/winlean

proc runeBoundaryAtOrBefore(s: string; n: int): int =
  result = min(n, s.len)
  while result > 0 and result < s.len and
      (byte(s[result]) and 0xC0'u8) == 0x80'u8:
    dec result

proc osc52Wrap*(s: string): string =
  ## The full OSC 52 sequence carrying `s` to the clipboard.
  "\x1b]52;c;" & base64.encode(s, safe = true) & "\x1b\\"

proc clipboardWriteOsc52*(s: string): string =
  ## OSC 52 bytes for `s`, chunked to stay under terminal size limits.
  ## kitty caps the whole sequence at 100KB and other terminals have
  ## similar ceilings, so large payloads are truncated rather than
  ## dropped wholesale: the first 96KB of the selection still lands.
  const MaxPayload = 96 * 1024
  var t = s
  if t.len > MaxPayload:
    t = t[0 ..< runeBoundaryAtOrBefore(t, MaxPayload)]
  osc52Wrap(t)

when defined(posix):
  from std/osproc import Process, close, errorHandle, outputHandle, peekExitCode,
    kill, processID, startProcess, poUsePath
  include threecode/clipboard_process
elif defined(windows):
  from std/osproc import Process, close, errorHandle, outputHandle, peekExitCode,
    kill, processID, startProcess
  include threecode/clipboard_process_windows

when defined(windows):
  include threecode/clipboard_windows
elif defined(macosx):
  include threecode/clipboard_macos
elif defined(linux):
  include threecode/clipboard_linux
  include threecode/clipboard_windows
  include threecode/clipboard_wsl

proc clipboardRead*(): string =
  ## Best-effort legacy read of system clipboard text. Returns "" when no
  ## platform helper is available or the helper fails. New paste code must
  ## not interpret that empty string as permission to insert kill-ring data.
  try:
    when defined(macosx):
      execCmdEx("pbpaste").output
    elif defined(windows):
      let r = execCmdEx("powershell -NoProfile -Command Get-Clipboard")
      r.output.replace("\r\n", "\n")
    elif defined(posix):
      if fileExists("/usr/bin/wl-paste") or findExe("wl-paste").len > 0:
        execCmdEx("wl-paste").output
      elif findExe("xclip").len > 0:
        execCmdEx("xclip -selection clipboard -o").output
      elif findExe("xsel").len > 0:
        execCmdEx("xsel --clipboard --output").output
      else:
        ""
    else:
      ""
  except CatchableError:
    ""
