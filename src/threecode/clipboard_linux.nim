## Linux clipboard helpers, included by clipboard.nim after its common types.
##
## Wayland is preferred when wl-paste can list its regular CLIPBOARD offers.
## X11 is the fallback and always names `-selection clipboard`; PRIMARY is
## never read. xsel is retained only as a final text fallback. Helper output
## and execution are bounded before an outcome reaches acquisition/capture.

const
  MaxClipboardTypesBytes = 64 * 1024
  MaxClipboardUriListBytes = MaxPastedPathBytes

proc offeredTypes(data: string): seq[string] =
  for line in data.splitLines():
    let mime = line.strip()
    if mime.len > 0 and mime.len <= 256 and '\x00' notin mime:
      result.add mime

proc hasType(types: seq[string]; wanted: string): bool =
  for candidate in types:
    if candidate.cmpIgnoreCase(wanted) == 0:
      return true
  false

proc firstType(types: seq[string]; wanted: openArray[string]): string =
  for name in wanted:
    for candidate in types:
      if candidate.cmpIgnoreCase(name) == 0:
        return candidate
  ""

proc displayUnavailable(processResult: HelperProcessResult; wayland: bool): bool =
  if processResult.kind == hprUnavailable:
    return true
  if processResult.kind != hprCompleted:
    return false
  let diagnostic = processResult.error.toLowerAscii()
  if wayland:
    # Match connection establishment, not arbitrary helper failures. For
    # example, "exec cat: No such file or directory" means the compositor
    # connection succeeded and must not trigger an X11 generation mix.
    ("failed to connect" in diagnostic and "wayland" in diagnostic) or
      ("xdg_runtime_dir" in diagnostic and
       ("not set" in diagnostic or "invalid" in diagnostic))
  else:
    "can't open display" in diagnostic or
      "cannot open display" in diagnostic or
      "unable to open display" in diagnostic

proc emptyWaylandResult(processResult: HelperProcessResult): bool =
  processResult.kind == hprCompleted and processResult.exitCode != 0 and
    "nothing is copied" in processResult.error.toLowerAscii()

proc missingX11Target(processResult: HelperProcessResult): bool =
  ## xclip uses this diagnostic for both an unowned selection and an owner
  ## that does not support the requested target. Callers probe lower-priority
  ## targets before concluding that the selection is empty.
  processResult.kind == hprCompleted and processResult.exitCode != 0 and
    "error: target " in processResult.error.toLowerAscii() and
    " not available" in processResult.error.toLowerAscii()

proc uriListReference(data: string): ClipboardOutcome =
  ## RFC 2483 text/uri-list: CRLF records, comments and blank lines allowed.
  ## Exactly one local file URI is unambiguous. Never guess among several.
  if data.len > MaxClipboardUriListBytes:
    return failedOutcome(cfMalformed, "clipboard URI list exceeds the input limit")
  var reference = ""
  for rawLine in data.splitLines():
    let line = rawLine.strip(leading = false, trailing = true, chars = {'\r'})
    if line.len == 0 or line[0] == '#':
      continue
    if line[0] in Whitespace or line[^1] in Whitespace:
      return failedOutcome(cfMalformed, "clipboard URI list has unescaped whitespace")
    if reference.len > 0:
      return failedOutcome(cfMalformed,
        "clipboard contains multiple file references")
    reference = line
  if reference.len == 0:
    return emptyOutcome()

  let syntaxProbe = proc(_: string): PastedPathFileKind
      {.closure, gcsafe, raises: [].} = ppfRegularFile
  let parsed = recognizePastedPath(reference, syntaxProbe, pppPosix)
  if parsed.kind != pprLocalFile or
      not reference.toLowerAscii().startsWith("file://"):
    return failedOutcome(cfMalformed, "clipboard URI list has an invalid file URI")
  ClipboardOutcome(kind: ckImageFile, file: ClipboardFileReference(
    path: parsed.path, uri: reference))

const
  ClipboardImageTypes = ["image/png", "image/jpeg", "image/gif",
    "image/webp", "image/bmp"]
  WaylandTextTypes = ["text/plain;charset=utf-8", "text/plain",
    "UTF8_STRING", "STRING", "text"]
  X11TextTypes = ["UTF8_STRING", "text/plain;charset=utf-8",
    "text/plain", "STRING", "TEXT"]

proc imageOutcome(data, mimeType: string): ClipboardOutcome =
  if data.len == 0:
    emptyOutcome()
  else:
    ClipboardOutcome(kind: ckImage, image: ClipboardImage(
      data: data, mimeType: mimeType.toLowerAscii()))

proc readWayland(run: ClipboardProcessRunner; finder: ClipboardExecutableFinder;
    listed: var HelperProcessResult; connected: var bool): ClipboardSnapshot =
  let executable = finder("wl-paste")
  if executable.len == 0:
    return failedSnapshot(cfUnavailable, "wl-paste is unavailable")
  connected = false
  if not runChecked(run, executable, @["--no-newline", "--list-types"],
      MaxClipboardTypesBytes, listed):
    if emptyWaylandResult(listed):
      connected = true
      return ClipboardSnapshot()
    let kind = if displayUnavailable(listed, wayland = true):
      cfUnavailable
    else:
      processFailure(listed)
    return failedSnapshot(kind, "Wayland clipboard is unavailable")
  connected = true
  let types = offeredTypes(listed.output)
  result = ClipboardSnapshot()

  for wanted in ClipboardImageTypes:
    let imageType = firstType(types, [wanted])
    if imageType.len == 0:
      continue
    var image: HelperProcessResult
    if runChecked(run, executable, @["--no-newline", "--type", imageType],
        MaxClipboardImageBytes, image):
      let outcome = imageOutcome(image.output, imageType)
      if outcome.kind == ckImage:
        return ClipboardSnapshot(image: some(outcome))
      result.image = some(outcome)
      continue
    if emptyWaylandResult(image):
      if result.image.isNone:
        result.image = some(emptyOutcome())
      continue
    if displayUnavailable(image, wayland = true):
      return failedSnapshot(cfUnavailable, "Wayland display became unavailable")
    return ClipboardSnapshot(image: some(failedOutcome(processFailure(image),
      "Wayland clipboard image read failed")))

  if hasType(types, "text/uri-list"):
    var uris: HelperProcessResult
    if not runChecked(run, executable,
        @["--no-newline", "--type", "text/uri-list"],
        MaxClipboardUriListBytes, uris):
      if emptyWaylandResult(uris):
        result.file = some(emptyOutcome())
      elif displayUnavailable(uris, wayland = true):
        return failedSnapshot(cfUnavailable, "Wayland display became unavailable")
      else:
        return ClipboardSnapshot(file: some(failedOutcome(processFailure(uris),
          "Wayland clipboard file read failed")))
    else:
      let file = uriListReference(uris.output)
      if file.kind == ckImageFile or file.kind == ckFailure:
        return ClipboardSnapshot(file: some(file))
      result.file = some(file)

  let textType = firstType(types, WaylandTextTypes)
  if textType.len > 0:
    var text: HelperProcessResult
    if runChecked(run, executable, @["--no-newline", "--type", textType],
        MaxClipboardTextBytes, text):
      result.text = some(ClipboardOutcome(kind: ckText, text: text.output))
    elif emptyWaylandResult(text):
      result.text = some(emptyOutcome())
    elif displayUnavailable(text, wayland = true):
      return failedSnapshot(cfUnavailable, "Wayland display became unavailable")
    else:
      result.text = some(failedOutcome(processFailure(text),
        "Wayland clipboard text read failed"))
  return result

proc xclipRead(run: ClipboardProcessRunner; executable: string;
    target: string; maxBytes: int; processResult: var HelperProcessResult): bool =
  runChecked(run, executable,
    @["-selection", "clipboard", "-target", target, "-out"], maxBytes, processResult)

proc readX11(run: ClipboardProcessRunner; finder: ClipboardExecutableFinder;
    listed: var HelperProcessResult; displayConnected: var bool): ClipboardSnapshot =
  let executable = finder("xclip")
  if executable.len == 0:
    return failedSnapshot(cfUnavailable, "xclip is unavailable")
  displayConnected = false

  var types: seq[string]
  let haveTargets = xclipRead(run, executable, "TARGETS",
    MaxClipboardTypesBytes, listed)
  if not haveTargets:
    if displayUnavailable(listed, wayland = false):
      return failedSnapshot(cfUnavailable, "X11 display is unavailable")
    if not missingX11Target(listed):
      return failedSnapshot(processFailure(listed), "X11 clipboard is unavailable")
    displayConnected = true
  else:
    displayConnected = true
    types = offeredTypes(listed.output)

  # TARGETS is optional on older owners. Probe representations in priority
  # order instead of requiring it. A missing target falls through; all other
  # failures remain attached to that representation and fail closed later.
  result = ClipboardSnapshot()
  for wanted in ClipboardImageTypes:
    if haveTargets and firstType(types, [wanted]).len == 0:
      continue
    var image: HelperProcessResult
    if xclipRead(run, executable, wanted, MaxClipboardImageBytes, image):
      let outcome = imageOutcome(image.output, wanted)
      if outcome.kind == ckImage:
        return ClipboardSnapshot(image: some(outcome))
      result.image = some(outcome)
      continue
    if displayUnavailable(image, wayland = false):
      return failedSnapshot(cfUnavailable, "X11 display became unavailable")
    if haveTargets or not missingX11Target(image):
      # A target listed by TARGETS was an explicit offer. Its disappearance is
      # a rejected image, not permission to insert lower-priority text.
      return ClipboardSnapshot(image: some(failedOutcome(processFailure(image),
        "X11 clipboard image read failed")))

  if not haveTargets or hasType(types, "text/uri-list"):
    var uris: HelperProcessResult
    if xclipRead(run, executable, "text/uri-list", MaxClipboardUriListBytes, uris):
      let file = uriListReference(uris.output)
      if file.kind == ckImageFile or file.kind == ckFailure:
        return ClipboardSnapshot(file: some(file))
      result.file = some(file)
    elif displayUnavailable(uris, wayland = false):
      return failedSnapshot(cfUnavailable, "X11 display became unavailable")
    elif haveTargets or not missingX11Target(uris):
      return ClipboardSnapshot(file: some(failedOutcome(processFailure(uris),
        "X11 clipboard file read failed")))

  for wanted in X11TextTypes:
    if haveTargets and firstType(types, [wanted]).len == 0:
      continue
    var text: HelperProcessResult
    if xclipRead(run, executable, wanted, MaxClipboardTextBytes, text):
      result.text = some(ClipboardOutcome(kind: ckText, text: text.output))
      return result
    if displayUnavailable(text, wayland = false):
      return failedSnapshot(cfUnavailable, "X11 display became unavailable")
    if haveTargets or not missingX11Target(text):
      result.text = some(failedOutcome(processFailure(text),
        "X11 clipboard text read failed"))
      return result
  return result

proc readXsel(run: ClipboardProcessRunner; finder: ClipboardExecutableFinder): ClipboardSnapshot =
  let executable = finder("xsel")
  if executable.len == 0:
    return failedSnapshot(cfUnavailable, "xsel is unavailable")
  let text = run(executable, @["--clipboard", "--output"],
    MaxClipboardTextBytes, ClipboardHelperTimeoutMs)
  if text.kind != hprCompleted or text.exitCode != 0:
    let kind = if displayUnavailable(text, wayland = false):
      cfUnavailable
    else:
      processFailure(text)
    return failedSnapshot(kind, "X11 clipboard text is unavailable")
  ClipboardSnapshot(text: some(ClipboardOutcome(kind: ckText, text: text.output)))

proc linuxClipboardSnapshot*(run: ClipboardProcessRunner;
    finder: ClipboardExecutableFinder;
    allowWayland = true; allowX11 = true; allowXsel = true): ClipboardSnapshot
    {.raises: [].} =
  ## Select one backend per read. A connected Wayland helper's data failures
  ## never fall through and mix another clipboard generation into the result.
  ## Listing and fetching are separate helper requests, so an owner can still
  ## change between them; that unavoidable protocol race is not hidden here.
  try:
    if allowWayland and finder("wl-paste").len > 0:
      var listed: HelperProcessResult
      var connected = false
      let snapshot = readWayland(run, finder, listed, connected)
      if connected:
        return snapshot
      if not displayUnavailable(listed, wayland = true):
        return snapshot

    var x11CanFallBackToXsel = not allowX11 or finder("xclip").len == 0
    if allowX11 and finder("xclip").len > 0:
      var listed: HelperProcessResult
      var displayConnected = false
      let snapshot = readX11(run, finder, listed, displayConnected)
      if displayConnected:
        # xclip established a display connection and completed its target
        # probes. An empty/unsupported CLIPBOARD must not be replaced by a
        # potentially different xsel clipboard generation.
        return snapshot
      if not displayUnavailable(listed, wayland = false):
        return snapshot
      x11CanFallBackToXsel = true

    if allowXsel and x11CanFallBackToXsel:
      # Retain the legacy text fallback only when xclip itself was absent or
      # no X display connection could be established.
      return readXsel(run, finder)
    failedSnapshot(cfUnavailable, "no Linux clipboard helper or display is available")
  except CatchableError:
    failedSnapshot(cfRejected, "Linux clipboard read failed")

proc nativeLinuxClipboardBackend*(): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    linuxClipboardSnapshot(runClipboardProcess, findClipboardExecutable)

proc linuxClipboardAvailable*(): bool =
  (getEnv("WAYLAND_DISPLAY").len > 0 or getEnv("DISPLAY").len > 0) and
    (findExe("wl-paste").len > 0 or findExe("xclip").len > 0 or
     findExe("xsel").len > 0)
