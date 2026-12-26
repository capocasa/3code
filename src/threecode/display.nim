## Transcript formatting: markdown, receipts, tool banners, and session lists.
##
## This module formats append-only scrollback content. It may write ordinary
## transcript text, usually while `api.writeTranscriptWithFatPrompt` has temporarily
## captured stdout or while terminal locking is already active, but it does not
## own volatile cursor movement or prompt repainting.
##
## - **Markdown rendering**: headers, fences, tables, bold/italic/code pass
##   through `handleMdLine` which calls `applyInlineMd` and wraps at terminal
##   width. Tables buffer rows and render aligned box-drawing via `renderMdTable`.
## - **Token receipt**: the cyan receipt in scroll history after each turn.
##   All receipts route through `receiptBytes`. Live token-bar policy lives
##   in `fatprompt.nim`.
## - **Tool banners**: per-kind glyph and path header for each tool call result.
## - **Session replay**: the replay emitter lives in `transcript.nim` and
##   reuses these formatters so a replayed item matches the live rendering.
##
## The three-tier colour palette (bold cyan for hints, plain cyan for notes,
## a dim-white for subtle FYI output) is mode-aware: the white family is
## resolved per `ColorMode` at startup (see `util.applyPalette`), so it reads
## on both light and dark backgrounds. SGR `dim` (`\x1b[2m`) is still avoided,
## since it drops below readable contrast on light backgrounds and has no
## clean mode switch.

import std/[critbits, exitprocs, json, os, strformat, strutils, tables, terminal, unicode]
import types, util, config, prompts, session, search, actions, minline,
  toolstream, images, screen
import goal
import workspace
import terminal as termui
import unicodewidth

# `osc8Link`/`fileUrl` moved to `util` so `actions` (which cannot import
# `display` — display imports it) can hyperlink banner paths too.
export util.osc8Link, util.fileUrl

# Three visible tiers, designed to read on both light + dark terminal
# backgrounds:
#   hint/note/warn = regular white   (status, help, validation — not brand)
#   err            = non-bold magenta (never indented)
#   subtle         = dim white        (FYI: skill markers, tool output)
# Bold cyan stays on the startup screen and the live token bar only. The
# white family (`BrightWhiteFg`, `OffWhiteFg`, `GreyFg`) is resolved per
# `ColorMode` in `util.applyPalette`.

template hint*(args: varargs[untyped]) =
  stdout.styledWrite(fgDefault, args, resetStyle)

template hintLn*(args: varargs[untyped]) =
  stdout.styledWrite(fgDefault, args, resetStyle)
  stdout.write "\r\n"

template note*(args: varargs[untyped]) =
  stdout.styledWrite(fgDefault, args, resetStyle)

template noteLn*(args: varargs[untyped]) =
  stdout.styledWrite(fgDefault, args, resetStyle)
  stdout.write "\r\n"

template warn*(args: varargs[untyped]) =
  stdout.styledWrite(fgDefault, args, resetStyle)

template warnLn*(args: varargs[untyped]) =
  stdout.styledWrite(fgDefault, args, resetStyle)
  stdout.write "\r\n"

template err*(args: varargs[untyped]) =
  stdout.styledWrite(fgMagenta, args, resetStyle)

template errLn*(args: varargs[untyped]) =
  stdout.styledWrite(fgMagenta, args, resetStyle)
  stdout.write "\r\n"

## String-returning counterparts of the write templates above. Command
## emitters build their transcript body with these and return it; the
## controller commits the body via the single history path. `styledWrite`
## resolves the same globals (`BrightWhiteFg` and friends) at expansion
## time, so a string built here carries the mode-resolved palette exactly
## like a direct write.
proc styleText*(args: varargs[string, `$`]): string =
  for a in args: result.add a

proc hintS*(args: varargs[string, `$`]): string =
  styleText(args)

proc hintLnS*(args: varargs[string, `$`]): string =
  styleText(args) & "\r\n"

proc noteLnS*(args: varargs[string, `$`]): string =
  styleText(args) & "\r\n"

proc errS*(args: varargs[string, `$`]): string =
  "\x1b[35m" & styleText(args) & ansiResetCode

proc errLnS*(args: varargs[string, `$`]): string =
  errS(args) & "\r\n"

func cmdResponseS*(body: string): string =
  ## String form of `cmdResponse`: default color, flush left, content only.
  result = body
  if not body.endsWith("\n"): result.add "\n"

func cmdErrorS*(body: string): string =
  ## String form of `cmdError`: non-bold magenta, content only.
  result = "\x1b[35m" & body & ansiResetCode
  if not body.endsWith("\n"): result.add "\n"

proc cmdResponse*(body: string) =
  ## System-command response body: default terminal color, no indent, content
  ## lines only. Inter-item spacing is owned by the scrollback engine.
  stdout.write body
  if not body.endsWith("\n"): stdout.write "\n"
  stdout.flushFile

proc cmdError*(body: string) =
  ## Actionable error body from a system command: non-bold magenta, no indent,
  ## content lines only. Spacing is owned by the scrollback engine.
  stdout.styledWrite(fgMagenta, body, resetStyle)
  if not body.endsWith("\n"): stdout.write "\n"
  stdout.flushFile

proc renderHelpS*(): string =
  ## :help body in default terminal color: content lines only, no spacing.
  ## `3code` highlighted bright white; `:command` tokens highlighted
  ## bright white. Inter-item spacing is owned by the scrollback engine.
  for line in HelpText.splitLines:
    var i = 0
    while i < line.len:
      if i + 5 <= line.len and line[i ..< i + 5] == "3code":
        result.add BrightWhiteFg & "3code" & ansiResetCode
        i += 5
      elif line[i] == ':' and i + 1 < line.len and
           line[i + 1] in {'a'..'z', 'A'..'Z', '?', '!'}:
        var j = i + 1
        while j < line.len and line[j] in {'a'..'z', 'A'..'Z', '?', '!'}:
          inc j
        # `:command` tokens in the white family: `BrightWhiteFg` so they
        # participate in light/dark mode switching (plain white is
        # invisible on a light background).
        result.add BrightWhiteFg & line[i ..< j] & Reset
        i = j
      else:
        result.add line[i]
        inc i
    result.add "\n"

proc renderHelp*() =
  stdout.write renderHelpS()
  stdout.flushFile

proc subtleWrite*(outFile: File, body: string) =
  ## FYI tier — grey 244, readable on both backgrounds. Replaces
  ## styledWrite(styleDim, ..., resetStyle) which is invisible on
  ## white terminals.
  outFile.write GreyFg
  outFile.write body
  outFile.write Reset

proc subtleWriteLn*(outFile: File, body: string) =
  outFile.write GreyFg
  outFile.write body
  outFile.write Reset
  outFile.write "\r\n"

# `writeTranscriptWithFatPrompt` lives in `api.nim` now — it owns
# `currentBarLabel`, the cached bar payload that drives repaint after a
# content write.
# `display.nim`'s job here is purely formatting: receipts, banners,
# diff coloring, the welcome screen, etc.

const
  CompactHead = 3
  CompactTail = 0
  ReadHead = 2
  ReadTail = 5

proc toolOutDir*(): string =
  tempDir() / ("3code_out_" & $getCurrentProcessId())

proc dumpToolOutput*(idx: int; body: string; ext = "log"): string =
  ## Write the untruncated tool output to a per-process temp file and
  ## return its `file://` URL, so a truncation hint can carry it as an
  ## OSC 8 hyperlink: a click opens the full output in whatever the
  ## terminal's `file:` handler is ($VISUAL where configured). "" on a
  ## failed write; the caller then emits the plain hint, `:show` still
  ## works. Rewritten (same content) on session replay so a resumed
  ## scrollback keeps its links live.
  try:
    createDir(toolOutDir())
    let path = toolOutDir() / (&"T{idx}.{ext}")
    writeFile(path, body)
    result = fileUrl(path)
  except CatchableError:
    result = ""

proc sweepStaleToolOutDirs*() =
  ## Best-effort removal of tool-output dump dirs from dead 3code
  ## processes (a killed run leaks its `3code_out_<pid>` dir; live
  ## sessions keep their dumps clickable until exit). Mirrors
  ## `sweepStaleBashDirs`.
  let tmp = tempDir()
  for kind, path in walkDir(tmp):
    if kind != pcDir: continue
    let name = path.lastPathPart
    if not name.startsWith("3code_out_"): continue
    let pid = try: parseInt(name["3code_out_".len .. ^1])
              except ValueError: continue
    if pid == getCurrentProcessId(): continue
    if pidAlive(pid): continue
    try: removeDir(path) except CatchableError: discard

proc isSkillRead*(act: Action): bool =
  ## True when the action is a `cat`/`head`/`sed`-style read of a skill
  ## file (any path under a registered skills dir). The main loop
  ## suppresses banner + body output for these and prints its own dim
  ## "loaded skill: <name>" marker so the user sees a single, styled
  ## signal rather than a tool transcript.
  let dirs = skillsDirs()
  case act.kind
  of akRead:
    for d in dirs:
      if act.path.startsWith(d): return true
  of akBash:
    for d in dirs:
      if d in act.body: return true
  else: discard
  false

proc skillNameFromAct*(act: Action): string =
  ## Best-effort extraction of the skill name from a skill-read action.
  ## Returns the basename without the `.md` suffix, or "" if we can't
  ## tell. The bash form scans for the first registered skills-dir
  ## prefix in the command body, then takes the path that follows.
  var fname = ""
  case act.kind
  of akRead:
    fname = act.path.extractFilename
  of akBash:
    let dirs = skillsDirs()
    for d in dirs:
      let idx = act.body.find(d)
      if idx < 0: continue
      let after = act.body[idx + d.len .. ^1].strip(chars = {'/'}, trailing = false)
      var endIdx = 0
      while endIdx < after.len and
            after[endIdx] notin {' ', '\t', '\n', ';', '|', '&', '"', '\''}:
        inc endIdx
      fname = after[0 ..< endIdx].extractFilename
      break
  else: discard
  if fname.endsWith(".md"): fname[0 ..< fname.len - 3] else: fname

proc skillLoadedBytes*(act: Action): string =
  ## String form of the skill-loaded marker (subtle grey).
  let name = skillNameFromAct(act)
  if name.len == 0: return
  GreyFg & "· loaded skill: " & name & Reset & "\r\n"

proc printSkillLoaded*(act: Action) =
  let bytes = skillLoadedBytes(act)
  if bytes.len > 0:
    stdout.write bytes
    stdout.flushFile

proc trimBoundaryBlank(lines: var seq[string]) =
  ## Strip blank rows from both ends of a tool-output line list so an item
  ## never brings its own newlines into scrollback. Only the transcript
  ## separator (one place) is allowed to insert the inter-item blank.
  while lines.len > 0 and lines[^1].strip == "":
    lines.setLen lines.len - 1
  var start = 0
  while start < lines.len and lines[start].strip == "":
    inc start
  if start > 0:
    lines = lines[start ..< lines.len]

type
  DiffLinkState = object
    ## Walked while a diff is painted so every row can link into the file
    ## it changed: the target's `file://` URL plus the current a-side and
    ## b-side line numbers. Header rows set the URL, `@@` hunks re-anchor
    ## both counters, content rows advance them (warp, thread 12: patch
    ## output blocks should click into the editor at the right line, like
    ## the r/w/p banners already click into the file).
    url: string
    aLine: int
    bLine: int

proc diffLinkFor(l: string; st: var DiffLinkState): string =
  ## URL one painted diff row links to: the file head for header rows,
  ## `file://...:N` at the row's own line for hunk rows and content rows,
  ## "" when the row stays plain (no path known yet, the no-newline
  ## marker, unparsable shapes). The `:N` suffix (line after the last
  ## colon) is what an editor-wrapping `file:` handler splits on.
  proc stripSideMarker(label: string): string =
    if label.startsWith("a/") or label.startsWith("b/"):
      label[2 ..< label.len]
    else:
      label
  if l.startsWith("--- ") or l.startsWith("+++ "):
    st.url = fileLinkUrl(stripSideMarker(l[4 ..< l.len].strip), "")
    st.aLine = 0
    st.bLine = 0
    return st.url
  if l.startsWith("*** "):
    st.url = fileLinkUrl(l[4 ..< l.len].strip, "")
    st.aLine = 0
    st.bLine = 0
    return st.url
  if l.startsWith("@@"):
    var i = 2
    while i < l.len and l[i] == ' ': inc i
    if i < l.len and l[i] == '-':
      inc i
      var n = 0
      var haveA = false
      while i < l.len and l[i].isDigit:
        n = n * 10 + (ord(l[i]) - ord('0'))
        inc i
        haveA = true
      if haveA: st.aLine = n
      if i < l.len and l[i] == ',':
        inc i
        while i < l.len and l[i].isDigit: inc i
      while i < l.len and l[i] == ' ': inc i
      if i < l.len and l[i] == '+':
        inc i
        var m = 0
        var haveB = false
        while i < l.len and l[i].isDigit:
          m = m * 10 + (ord(l[i]) - ord('0'))
          inc i
          haveB = true
        if haveB: st.bLine = m
    if st.url.len == 0: return ""
    if st.bLine > 0: return st.url & ":" & $st.bLine
    return st.url
  if st.url.len == 0 or l.startsWith("\\"): return ""
  if l.len > 0 and l[0] == '+':
    if st.bLine == 0: st.bLine = 1
    result = st.url & ":" & $st.bLine
    inc st.bLine
  elif l.len > 0 and l[0] == '-':
    if st.aLine == 0: st.aLine = 1
    result = st.url & ":" & $st.aLine
    inc st.aLine
  elif l.len > 0 and l[0] == ' ':
    if st.bLine > 0: result = st.url & ":" & $st.bLine else: result = st.url
    inc st.aLine
    inc st.bLine
  else:
    result = st.url

proc wrappedSubtleBytes(body: string; widthPad = 3;
                        elideLongLines = true): string =
  let termW = try: termui.terminalWidth() except CatchableError: 80
  let bodyW = max(20, termW - widthPad)
  # A logical line wider than the budget keeps a marked head; the full
  # line stays in the buffer and `:show` renders it whole.
  let lineCap = screenLineCols(termW, widthPad)
  for line in body.splitLines:
    let shown = if elideLongLines: shortenScreenLine(line, lineCap) else: line
    for chunk in wrapAnsi(shown, bodyW):
      result.add GreyFg & "  " & chunk & Reset & "\r\n"

proc hiddenHintBytes(hidden: int; idx: int; note: string;
                     lead = "… "): string =
  ## The "… N lines <note> · :show 7 to list or Ctrl-O to expand" row of
  ## a read, diff or bash fold: how much the middle lost and the two
  ## keyboard ways to get it back. `:show N` prints the whole capture as
  ## a fresh scrollback block, Ctrl-O (`show-last`) does the same for the
  ## latest call without leaving the prompt. No tool index (the `:!`
  ## pass before a call exists) means neither applies, so the row stops at
  ## the count.
  let vis = lead & $hidden & " line" & (if hidden == 1: "" else: "s") & note
  let hint =
    if idx > 0: " · :show " & $idx & " to list or Ctrl-O to expand"
    else: ""
  result = GreyFg & "  " & vis & hint & Reset & "\r\n"

proc cmdBannerBody*(command: string; idx: int): string =
  ## The `$` banner body for a bash command: the first `banner_lines`
  ## lines of it, plus a `… +N lines` tail row when more remain. The tail
  ## is an OSC 8 `file://` link over a dump of the full command
  ## (`T<idx>.cmd`, same scheme as the output elision hints), so the rest
  ## of a long command is one click away in the terminal's `file:` handler
  ## ($VISUAL where configured); the plain tail keeps the row honest
  ## where links are unsupported or there is no tool index (`:!` pass).
  let lines = command.strip.splitLines
  if lines.len <= max(1, bannerLinesSetting):
    return command.strip
  result = previewCmdLines(command, bannerLinesSetting)
  let hidden = lines.len - max(1, bannerLinesSetting)
  let note = &"+{hidden} line" & (if hidden == 1: "" else: "s")
  let url = if idx > 0: dumpToolOutput(idx, command, "cmd") else: ""
  let text = if url.len > 0: note & " · " & &"T{idx}.cmd ↗" else: note
  result.add "\n… " & (if url.len > 0: osc8Link(url, text) else: text)

proc subtleRowBytes(l: string; links: var DiffLinkState;
                    linked: bool): string =
  ## One subtle body row: `wrappedSubtleBytes` for the plain case; when
  ## `linked`, the row rides the diff line-walk's OSC 8 file:line link.
  let url = if linked: diffLinkFor(l, links) else: ""
  let termW = try: termui.terminalWidth() except CatchableError: 80
  let bodyW = max(20, termW - 3)
  for chunk in wrapAnsi(shortenScreenLine(l, screenLineCols(termW)), bodyW):
    let row = if url.len > 0: osc8Link(url, chunk) else: chunk
    result.add GreyFg & "  " & row & Reset & "\r\n"

proc compactHeadTailBytes(res: string; idx: int;
                          head = CompactHead; tail = CompactTail;
                          linked = false): string =
  var lines = res.splitLines
  trimBoundaryBlank(lines)
  var links: DiffLinkState
  var header = 0
  if header < lines.len and lines[header].startsWith("$ "):
    result.add wrappedSubtleBytes(lines[header])
    inc header
  var footer = lines.len
  if footer > 0 and lines[footer-1].startsWith("[exit "):
    dec footer
  let bodyLen = footer - header
  let hidden = bodyLen - head - tail
  if hidden <= head + tail + 1:
    for i in header ..< footer:
      result.add subtleRowBytes(lines[i], links, linked)
  else:
    # Walk EVERY body row through the line state (linked or not) so a
    # linked tail row still names its own line after the hidden middle.
    var tailRows = ""
    for i in header ..< footer:
      let rowBytes = subtleRowBytes(lines[i], links, linked)
      if i < header + head: result.add rowBytes
      elif i >= footer - tail: tailRows.add rowBytes
    result.add hiddenHintBytes(hidden, idx, " hidden")
    result.add tailRows
  if footer < lines.len:
    result.add wrappedSubtleBytes(lines[footer])

proc addDiffPainted(outBytes: var string; l: string;
                    links: var DiffLinkState) =
  let termW = try: termui.terminalWidth() except CatchableError: 80
  let bodyW = max(20, termW - 2)
  let url = diffLinkFor(l, links)
  for chunk in wrapAnsi(shortenScreenLine(l, screenLineCols(termW, 2)),
                        bodyW):
    let row =
      if url.len > 0: osc8Link(url, chunk) else: chunk
    if l.len > 0 and l[0] == '+':
      outBytes.add ansiForegroundColorCode(fgGreen) & "  " & row &
        ansiResetCode & "\r\n"
    elif l.len > 0 and l[0] == '-':
      outBytes.add ansiForegroundColorCode(fgRed) & "  " & row &
        ansiResetCode & "\r\n"
    else:
      outBytes.add GreyFg & "  " & row & Reset & "\r\n"

proc dumpLinkRowBytes*(idx: int; body: string; ext = "log"): string =
  ## The bare `T<n>.<ext> ↗` row: dump + link, no elision note. Shared by
  ## the diff hint, the live-follow fold (its body already flowed to
  ## scrollback, so the fold pins only the banner plus this link), and
  ## nothing else. 0 idx (the `:!` pass before a tool index exists) gets
  ## nothing.
  if idx <= 0: return ""
  let url = dumpToolOutput(idx, body, ext)
  if url.len == 0: return ""
  GreyFg & "  " & osc8Link(url, &"T{idx}.{ext} ↗") & Reset & "\r\n"

proc toolFollowLineBytes*(line: string): string =
  ## One flowed live-follow line: same grey wrap the transcript body uses,
  ## so lines that streamed into scrollback match the folded item's rows.
  wrappedSubtleBytes(line)

const SandboxChangeIcon* = util.SandboxChangeIcon
  ## Re-exported from util so sandbox-state strings share one glyph.

proc sandboxAskRow*(row: string): string =
  ## The interactive question, distinct from the white command above it.
  if row.len == 0: return ""
  MagentaFg & row & Reset

proc sandboxChangeBytes*(diff: tuple[removed, added: seq[string]];
                         rerun = false): string =
  ## The scrollback item for any sandbox policy change: the icon alone -
  ## the diff IS the message (the command names the rule it touches; an
  ## edit's span is its own receipt). First diff row rides the icon
  ## line, the rest continue beneath it, patch syntax without color.
  var rows: seq[string]
  for l in diff.removed:
    rows.add "-" & l
  for l in diff.added:
    rows.add "+" & l
  if rows.len == 0: return SandboxChangeIcon & "\r\n"
  result = SandboxChangeIcon & " " & rows[0] & "\r\n"
  for l in rows[1 .. ^1]:
    result.add "  " & l & "\r\n"
  if rerun:
    result.add "\r\n" & OffWhiteFg & "  command rerun" & Reset & "\r\n"
    when defined(windows):
      result.add "  Applying sandbox rule. This may take a while...\r\n"

proc toolFollowFlushBytes*(lines: openArray[string]): string =
  ## The `:show N` flush: everything the capped viewport was holding,
  ## committed to scrollback in order when the follow starts.
  for l in lines:
    result.add wrappedSubtleBytes(l)

proc diffDumpHintBytes(idx: int; diff: string): string =
  ## The `T5.diff ↗` row (#60): a patch's full diff always lands in the
  ## log dir as its own file, linked, so even a diff that fit in the
  ## transcript un-truncated is one click from something you can feed
  ## to `git apply` / `patch -R`. Nothing without a usable tool index
  ## (the `:!` shell pass, `idx = 0`).
  dumpLinkRowBytes(idx, diff, "diff")

proc diffHunks(lines: seq[string]): seq[(int, int)] =
  ## Painted-line spans of the `@@` hunks in a diff. Rows before the
  ## first `@@` are the file header; a diff with no `@@` row has none.
  var starts: seq[int]
  for i, l in lines:
    if l.startsWith("@@"): starts.add i
  for k, s in starts:
    let e = if k + 1 < starts.len: starts[k + 1] else: lines.len
    result.add (s, e)

proc diffBytes(diff: string; idx = 0; skipFirst = false): string =
  ## `skipFirst` drops the diff's first non-blank line from the painted
  ## body (the patch banner already shows it) but never from the dump,
  ## so `T<idx>.diff` stays a complete, appliable patch.
  const DiffHead = 15
  const DiffTail = 20
  var lines = diff.splitLines
  while lines.len > 0 and lines[^1].strip == "":
    lines.setLen lines.len - 1
  if lines.len == 0:
    return ""
  var painted = lines
  if skipFirst:
    var k = 0
    while k < painted.len and painted[k].strip == "": inc k
    if k < painted.len: painted.delete(k)
  let whole = lines.join("\n")
  var links: DiffLinkState
  var headEnd = painted.len
  var tailStart = painted.len
  if painted.len > DiffHead + DiffTail + 2:
    # Fold between whole hunks (#78): a line-count cut lands inside a
    # hunk, so the row after the fold resumed mid-hunk with no `@@`
    # header and the next hunk looked like a new diff. Show only whole
    # hunks on each side; the header rows ride the head. A diff with no
    # seam to fold on (one hunk, or none) keeps the line count.
    let hunks = diffHunks(painted)
    headEnd = DiffHead
    tailStart = painted.len - DiffTail
    if hunks.len >= 2:
      var headHunks = 0
      headEnd = hunks[0][0]
      for (s, e) in hunks:
        if e <= DiffHead:
          headEnd = e
          inc headHunks
        else:
          break
      var tailHunks = 0
      tailStart = painted.len
      for k in countdown(hunks.len - 1, 0):
        if painted.len - hunks[k][0] <= DiffTail:
          tailStart = hunks[k][0]
          inc tailHunks
        else:
          break
      if headHunks == 0 and tailHunks == 0:
        headEnd = DiffHead
        tailStart = painted.len - DiffTail
  if tailStart <= headEnd:
    for l in painted:
      result.addDiffPainted(l, links)
    result.add diffDumpHintBytes(idx, whole)
    return
  for i in 0 ..< headEnd:
    result.addDiffPainted(painted[i], links)
  result.add hiddenHintBytes(tailStart - headEnd, idx, " hidden")
  for i in tailStart ..< painted.len:
    result.addDiffPainted(painted[i], links)

proc firstDiffLine(diff: string): string =
  for line in diff.splitLines:
    if line.strip.len > 0:
      return line
  ""

proc planStatusGlyph(status: string): string =
  case status
  of "completed": "✓"
  of "in_progress": "~"
  else: "○"

proc planResultBytes*(plan: seq[PlanItem]): string =
  ## One item per line, glyph-prefixed. The single renderer for plan
  ## output - used by `planTranscriptBytes` (live transcript) and `showTool`
  ## so a plan looks identical whether it just ran or was scrolled back to.
  for item in plan:
    result.add GreyFg & "  " & planStatusGlyph(item.status) & " " &
      item.text & Reset & "\r\n"

proc planTranscriptBytes(act: Action): string =
  result.add "≡ ──────────\r\n"
  result.add planResultBytes(act.plan)

proc clearTranscriptBytes(act: Action): string =
  result.add "═════════════════════════════════════════\r\n"
  result.add "↻ " & act.body.strip & "\r\n"

proc contextLabel*(promptTokens, window: int): string =
  ## "○ 12%" / "◔ 25%" / … / "● 92%". Empty when there's no useful
  ## number (no window). Always shows a bullet with a percentage, defaulting
  ## to 0% while `promptTokens` is still zero (first turn in flight).
  if window <= 0: return ""
  let pct = int(promptTokens.float / window.float * 100.0)
  let glyph =
    if pct < 20: "○"
    elif pct < 40: "◔"
    elif pct < 60: "◑"
    elif pct < 80: "◕"
    else: "●"
  &"{glyph}{pct}%"

type MarkdownState* = ref object
  ## Per-line markdown rendering state. Shared between the streaming
  ## path (api.nim feeds chunks line by line as they arrive over SSE)
  ## and the replay path (display.nim feeds the stored full content).
  ## Both call `handleMdLine` per line and `finishMd` at end so the
  ## visible output is byte-identical regardless of who fed the lines.
  ## `ref` so nested closures inside the handlers can mutate it.
  firstEmit*: bool
  tableBuf*: seq[string]
  codeBuf*: seq[string]
  inCode*: bool

proc initMarkdownState*(firstEmit = true): MarkdownState =
  MarkdownState(firstEmit: firstEmit)

proc handleMdLine*(s: MarkdownState, l: string, outFile: File): bool {.discardable.} =
  ## Route one input line through markdown handlers (headers, fences,
  ## tables, paragraphs). Returns true if anything was written to
  ## `outFile` this call (table rows and code-block bodies buffer
  ## silently until flushed). State accumulates across calls.
  proc emitLine(l: string) =
    let termW = try: termui.terminalWidth() except CatchableError: 80
    let bodyW = max(20, termW - 2)
    let chunks = wrapAnsi(applyInlineMd(l), bodyW)
    var k = 0
    for chunk in chunks:
      let prefix = if s.firstEmit and k == 0: "" else: "  "
      outFile.write(prefix & chunk & "\n")
      inc k
    s.firstEmit = false
  proc emitHeader(text: string) =
    let termW = try: termui.terminalWidth() except CatchableError: 80
    let bodyW = max(20, termW - 2)
    let chunks = wrapAnsi(text, bodyW)
    var k = 0
    for chunk in chunks:
      let prefix = if s.firstEmit and k == 0: "" else: "  "
      outFile.styledWrite(styleBright, prefix & chunk & "\n", resetStyle)
      inc k
    s.firstEmit = false
  proc flushTable(): bool =
    if s.tableBuf.len == 0: return false
    if s.firstEmit:
      outFile.write "\n"
      s.firstEmit = false
    if s.tableBuf.len < 2:
      for r in s.tableBuf: emitLine(r)
    else:
      let termW = try: termui.terminalWidth() except CatchableError: 80
      let rendered = renderMdTable(s.tableBuf, maxWidth = termW)
      outFile.write(rendered)
    s.tableBuf.setLen 0
    true
  if s.inCode:
    if isMdFenceLine(l):
      # close the fence: flush the buffered body, exit code mode
      var emitted = false
      for cl in s.codeBuf:
        if s.firstEmit:
          outFile.write "\n"
          s.firstEmit = false
        subtleWrite(outFile, "  ┃ ")
        outFile.write(cl & "\n")
        emitted = true
      s.codeBuf.setLen 0
      s.inCode = false
      return emitted
    s.codeBuf.add l
    return false
  if isMdFenceLine(l):
    let flushed = flushTable()
    s.inCode = true
    return flushed
  if isMdTableRow(l):
    s.tableBuf.add l
    return false
  let flushed = flushTable()
  let (isHdr, hdrText) = detectMdHeader(l)
  if isHdr:
    emitHeader(hdrText)
  else:
    emitLine(l)
  result = true or flushed

proc finishMd*(s: MarkdownState, outFile: File): bool {.discardable.} =
  ## Flush any pending code block or table buffer at end of content.
  ## Returns true if anything was written.
  result = false
  if s.codeBuf.len > 0:
    for cl in s.codeBuf:
      if s.firstEmit:
        outFile.write "\n"
        s.firstEmit = false
      subtleWrite(outFile, "  ┃ ")
      outFile.write(cl & "\n")
    s.codeBuf.setLen 0
    result = true
  if s.tableBuf.len > 0:
    if s.firstEmit:
      outFile.write "\n"
      s.firstEmit = false
    if s.tableBuf.len < 2:
      var nested = initMarkdownState(s.firstEmit)
      for r in s.tableBuf: handleMdLine(nested, r, outFile)
      s.firstEmit = nested.firstEmit
    else:
      let termW = try: termui.terminalWidth() except CatchableError: 80
      let rendered = renderMdTable(s.tableBuf, maxWidth = termW)
      outFile.write(rendered)
    s.tableBuf.setLen 0
    result = true

template AssistantTextStyle*: string = BrightWhiteFg
  ## Active assistant-text SGR (the white-family color for LLM output).
  ## A template so it re-reads the mode-resolved `BrightWhiteFg` var at
  ## each use instead of snapshotting it at compile time.

proc assistantTextBytes*(bytes: string; style = AssistantTextStyle): string =
  if bytes.len == 0:
    return ""
  var body = bytes
  var tail = ""
  while body.len > 0 and body[^1] in {'\r', '\n'}:
    tail.insert($body[^1], 0)
    body.setLen(body.len - 1)
  let styled = body
    .replace(Reset, Reset & style)
    .replace("\x1b[22m", "\x1b[22m" & style)
  style & styled & Reset & tail

proc captureMarkdownBytes(s: MarkdownState; line = ""; finish = false): string =
  let path = tempDir() / "3code_assistant_md_" & $getCurrentProcessId()
  let f = open(path, fmWrite)
  defer: close(f)
  if finish:
    discard finishMd(s, f)
  else:
    discard handleMdLine(s, line, f)
  f.flushFile
  defer:
    try: removeFile(path) except OSError: discard
  result = readFile(path)

proc assistantBulletBytes*(): string =
  AssistantTextStyle & "● " & Reset

proc writeAssistantBullet*(outFile: File = stdout) =
  outFile.write assistantBulletBytes()

proc stripCheckpointMarkers*(content: string): string =
  ## Remove dmail `[checkpoint N]` lines for display. The markers stay in
  ## the message content (the model reads them, and the session file
  ## keeps them), but painting them puts harness bookkeeping on screen
  ## and, worse, teaches the model to echo the marker itself (a marker in
  ## the visible stream gets parroted back as content). Stripping is
  ## line-based: a line whose only text is one marker drops entirely.
  ## Multiple markers on one line (an echoed batch) all drop, keeping any
  ## surrounding text.
  result = content
  while true:
    let start = result.find("[checkpoint ")
    if start < 0: break
    let close = result.find(']', start)
    if close < 0: break
    let numStr = result[start + 12 ..< close]
    if numStr.len == 0 or not numStr.allCharsInSet({'0'..'9'}): break
    # Drop the marker and one adjacent newline so no blank row remains.
    if close + 1 < result.len and result[close + 1] == '\n':
      result.delete(start .. close + 1)
    elif start > 0 and result[start - 1] == '\n':
      result.delete(start - 1 .. close)
    else:
      result.delete(start .. close)

const CheckpointOpen* = "[checkpoint "
  ## The dmail marker tag prefix. Shared by the commit-side cut below and
  ## the live stream's partial-marker holdback so the two never disagree
  ## about what counts as "still growing into a marker".

proc cutPartialTrailingMarker*(content: string): string =
  ## Drop a trailing INCOMPLETE marker from already-final content: any
  ## proper suffix that could still grow into `[checkpoint N]`, down to a
  ## bare `[`. A stream that ends mid-marker never paints the tail (the
  ## live partial painter holds back exactly these suffixes), so the
  ## end-of-turn commit must not paint it either; `stripCheckpointMarkers`
  ## only matches complete markers, and a truncated tag would otherwise
  ## render as a stray `● [` row. Field shape (session 20260907T182657):
  ## hundreds of echoed marker lines, stream cut at the output cap, tail
  ## `[`. Prose like `[checkpoints]` never matches: `s` breaks the prefix
  ## and the digit run alike.
  result = content
  block scan:
    var i = result.len
    while i > 0:
      dec i
      if result[i] != '[': continue
      let tail = result[i .. ^1]
      if tail.len <= CheckpointOpen.len:
        # A prefix of the open (`[`, `[c`, ..., `[checkpoint ` inclusive);
        # it can still grow into a marker, so the live painter held it
        # back and the commit must not paint it either.
        if CheckpointOpen.startsWith(tail):
          result.setLen(i)
          break scan
      elif tail.startsWith(CheckpointOpen):
        let digits = tail[CheckpointOpen.len .. ^1]
        if digits.len > 0 and digits.allCharsInSet({'0'..'9'}):
          result.setLen(i)
        break scan
  # Trailing whitespace after the cut would otherwise paint a blank row.
  var last = result.len
  while last > 0 and result[last - 1] in {' ', '\t', '\r', '\n'}: dec last
  result.setLen(last)

proc renderAssistantContentBytes*(content: string;
    bullet = assistantBulletBytes(); style = AssistantTextStyle): string =
  ## String form of `renderAssistantContent`: the assistant item body
  ## (bullet + styled markdown) without touching a File. Used by the
  ## controller's transcript path, which owns when the bytes hit the
  ## terminal. `bullet` swaps the first-row marker (the goal-check item
  ## leads with its own glyph) while keeping every other byte of the
  ## walk identical - one codepath for all response-shaped scrollback.
  ##
  ## Reproduces the LIVE streaming commit shape (`feedContent` /
  ## `finishContent` in fatprompt/runtime.nim) line for line: every
  ## committed source line becomes one transcript item, consecutive items
  ## are separated by one blank row, interior blank source lines coalesce
  ## into a single extra blank row, and leading/trailing blanks are
  ## dropped. Keeping the two shapes in one place is what makes a resumed
  ## replay byte-identical to how the reply rendered live; the walk below
  ## must mirror feedContent's rules exactly.
  # Complete markers stripped, then a truncated trailing marker cut: the
  # live painter held that tail back, so the commit must not paint it.
  let content = cutPartialTrailingMarker(stripCheckpointMarkers(content))
  if content.strip.len == 0: return
  var st = initMarkdownState()
  # Accumulate the exact byte sequence the live stream commits, one
  # `\r\n + body + \r\n` transcript item per committed source line
  # (`commitPendingLine`) and one empty item per deferred paragraph break
  # (`commitBlankLine`). One leading and trailing `\r\n` are trimmed
  # because the transcript emitter re-adds them around the whole body.
  var commits: seq[string] = @[]
  var pendingBlank = false
  for line in content.splitLines:
    if line.strip.len == 0:
      # Leading blanks fall while `firstEmit` still holds (the stream
      # strips them before the first real content); interior blanks
      # defer, coalesced, until the next committed line.
      if not st.firstEmit:
        pendingBlank = true
      continue
    let wasFirst = st.firstEmit
    let body = captureMarkdownBytes(st, line)
    if body.strip.len == 0:
      # Buffered table/code row: nothing commits for this source line,
      # so a deferred blank stays pending (the stream's blank flushes
      # only when real bytes commit).
      continue
    if pendingBlank and commits.len > 0:
      commits.add ""
      pendingBlank = false
    if wasFirst:
      commits.add bullet & assistantTextBytes(body, style)
    else:
      commits.add assistantTextBytes(body, style)
  let finish = captureMarkdownBytes(st, finish = true)
  if finish.strip.len > 0:
    if pendingBlank and commits.len > 0:
      commits.add ""
    commits.add assistantTextBytes(finish)
  if commits.len == 0: return
  for c in commits:
    # Trim each commit's tail exactly as the transcript emitter trims an
    # item before writing it (`trimTrailingNewlines`): the markdown body
    # carries its own `\n` line ending, and keeping it would stack an
    # extra blank row onto every join.
    var body = c
    while body.len > 0 and body[^1] in {'\r', '\n'}:
      body.setLen(body.len - 1)
    # Consecutive commits join flush (one `\r\n`), mirroring the live
    # stream's `flushWithPrevious` commit (#58: a single newline is a line
    # break, not a paragraph). An empty commit is the deferred paragraph
    # break: its `\r\n` lands between two body rows, so it renders
    # exactly one blank row.
    result.add "\r\n"
    if body.len > 0:
      result.add body
  while result.len > 0 and result[^1] in {'\r', '\n'}:
    result.setLen(result.len - 1)
  if result.startsWith("\r\n"): result.delete(0..1)

const ReasoningIcon* = "✻"
  ## Leads a reasoning item in scrollback: a narrow, non-combining glyph
  ## so it costs one column of the marker row.

proc renderReasoningBytes*(reasoning: string): string =
  ## String form of the reasoning scrollback item: the item body, plain
  ## text - reasoning is scratch prose and routinely carries unbalanced
  ## fences and tables, so it gets no markdown walk - in the muted tier,
  ## led by `ReasoningIcon` with a two-space continuation indent and every
  ## row wrapped to the terminal width so the resize rebreak window
  ## re-wraps it like any other item.
  ##
  ## Reproduces the LIVE reasoning stream's commit shape exactly, the same
  ## contract `renderAssistantContentBytes` keeps with the reply stream:
  ## one commit per source line, consecutive commits join flush with one
  ## `\r\n`, interior blank source lines coalesce into a single blank row,
  ## and leading/trailing blanks are dropped. Keeping both surfaces on
  ## this one walk is what makes a resumed replay of the session log's
  ## `reasoning` record byte-identical to how it streamed live.
  if reasoning.strip.len == 0: return
  let termW = try: termui.terminalWidth() except CatchableError: 80
  let bodyW = max(20, termW - 2)
  var rows: seq[string] = @[]
  var pendingBlank = false
  for line in reasoning.splitLines:
    if line.strip.len == 0:
      # Leading blanks fall (nothing has committed yet); interior blanks
      # defer, coalesced, until the next committed line.
      if rows.len > 0: pendingBlank = true
      continue
    if pendingBlank:
      rows.add ""
      pendingBlank = false
    for chunk in wrapAnsi(line, bodyW):
      if rows.len == 0:
        rows.add ReasoningIcon & " " & chunk
      else:
        rows.add "  " & chunk
  for row in rows:
    # The deferred paragraph break is an unstyled empty commit, exactly as
    # the live stream commits a blank: no SGR on an empty row.
    if row.len > 0:
      result.add GreyFg & row & Reset
    result.add "\r\n"
  while result.len > 0 and result[^1] in {'\r', '\n'}:
    result.setLen(result.len - 1)

proc toolIcon*(kind: ActionKind): string =
  case kind
  of akBash: "$"
  of akRead: "r"
  of akWrite: "w"
  of akPatch, akApplyPatch: "p"
  of akPlan: "▸"
  of akWebSearch: "⌕"
  of akWebFetch: "⇊"
  of akScreenshot: "◫"
  of akClear: "⟳"
  of akDMail: "✉"
  of akPlugin: "◆"
  of akError: "✕"

proc toolBannerBytes*(banner: string; kind: ActionKind; code: int;
                      elapsedS = -1; command = ""; idx = 0): string =
  ## `command` (bash only) swaps the single-line preview for the
  ## multiline `cmdBannerBody`: `banner_lines` lines plus the linked
  ## `+N lines` tail when the command is longer.
  let icon = if kind == akBash and code > 0: "Ø" else: toolIcon(kind)
  let suffix = if elapsedS >= 1: GreyFg & &"  ({elapsedS}s)" & Reset else: ""
  let termW = try: termui.terminalWidth() except CatchableError: 80
  let body =
    if kind == akBash and command.len > 0: cmdBannerBody(command, idx)
    else: banner
  let rows = bannerWrapRows(icon & " ", body, termW, bannerMaxRows())
  for i, row in rows:
    result.add OffWhiteFg & row & Reset
    if i == rows.high:
      result.add suffix
    result.add "\r\n"

proc isCancelNoticeLine(line: string): bool =
  ## True when `line` is exactly the cancel notice streamexec appends
  ## to a killed run's output (ANSI colour stripped). Display-side
  ## only: the notice stays in the model-facing tool result.
  ## `onTurnInterrupted` is the single documented on-screen renderer,
  ## so `toolResultBytes` drops a trailing copy for cancelled runs.
  var s = line.strip()
  # strip SGR sequences ([...m)
  var outp = ""
  var i = 0
  while i < s.len:
    if s[i] == '\x1b' and i + 1 < s.len and s[i + 1] == '[':
      inc i, 2
      while i < s.len and s[i] notin {'A'..'Z', 'a'..'z'}:
        inc i
      inc i
    else:
      outp.add s[i]
      inc i
  outp.strip() == InterruptedByUserMsg

proc toolResultBytes*(kind: ActionKind; res: string; code: int; idx: int;
                      diff = ""; expanded = false): string =
  if kind == akBash:
    var res = res
    if code == 130:
      var ls = res.splitLines
      trimBoundaryBlank(ls)
      if ls.len > 0 and isCancelNoticeLine(ls[^1]):
        ls.setLen(ls.len - 1)
        res = ls.join("\n")
    var lines = res.splitLines
    trimBoundaryBlank(lines)
    if expanded:
      # The block the user switched open (Ctrl-O): every line, styled
      # exactly like the regular fold, with no elision hint row. The
      # block keeps its rows and its banner; only the middle is back.
      for l in lines:
        result.add wrappedSubtleBytes(l)
    elif lines.len <= StreamMaxLines:
      for l in lines:
        result.add wrappedSubtleBytes(l)
    else:
      let tailLen = max(0, StreamMaxLines - 1)
      let hidden = lines.len - tailLen
      result.add hiddenHintBytes(hidden, idx, " omitted", lead = "... ")
      for i in lines.len - tailLen ..< lines.len:
        result.add wrappedSubtleBytes(lines[i])
  elif kind == akRead and isImageReceipt(res):
    result.add wrappedSubtleBytes(imageReadBanner(res))
  elif kind == akScreenshot and isScreenshotReceipt(res):
    result.add wrappedSubtleBytes(screenshotBanner(res))
  elif kind == akRead:
    var lines = res.splitLines
    while lines.len > 0 and lines[^1].startsWith("... [") and
          lines[^1].endsWith("] ..."):
      lines.setLen(lines.len - 1)
    result.add compactHeadTailBytes(lines.join("\n"), idx, ReadHead, ReadTail)
  elif kind == akWrite:
    result.add compactHeadTailBytes(diff, idx, ReadHead, ReadTail,
                                    linked = true)
  elif kind in {akWebSearch, akWebFetch}:
    result.add compactHeadTailBytes(res, idx)
  else:
    if code == 0:
      result.add wrappedSubtleBytes(res)
    else:
      let nl = res.find('\n')
      let head = if nl < 0: res else: res[0 ..< nl]
      result.add wrappedSubtleBytes(head)
  if diff.len > 0 and kind notin {akWrite, akRead}:
    result.add diffBytes(diff, idx)

proc fullToolResultBytes*(kind: ActionKind; res: string; code: int;
                           diff = ""): string =
  ## The untruncated rendering `:show` prints: same styling as the live
  ## transcript but no head/tail compaction, so the middle the scrollback
  ## elided is finally visible. Nothing is dumped here - this IS the full
  ## output - but the painted diff rows keep their per-line hyperlinks.
  var res = res
  if kind == akBash and code == 130:
    var ls = res.splitLines
    trimBoundaryBlank(ls)
    if ls.len > 0 and isCancelNoticeLine(ls[^1]):
      ls.setLen(ls.len - 1)
      res = ls.join("\n")
  if kind == akWrite and diff.len > 0:
    var links: DiffLinkState
    for l in diff.splitLines:
      result.addDiffPainted(l, links)
    return
  var lines = res.splitLines
  if kind == akRead:
    while lines.len > 0 and lines[^1].startsWith("... [") and
          lines[^1].endsWith("] ..."):
      lines.setLen lines.len - 1
  trimBoundaryBlank(lines)
  # The reveal path: a line the screen shortener elided prints whole.
  for l in lines:
    result.add wrappedSubtleBytes(l, elideLongLines = false)

proc toolTranscriptBytes*(banner: string; kind: ActionKind; res: string;
                          code: int; idx: int; diff = "";
                          elapsedS = -1; command = "";
                          expanded = false): string =
  result.add toolBannerBytes(banner, kind, code, elapsedS, command, idx)
  result.add toolResultBytes(kind, res, code, idx, diff, expanded)

proc toolTranscriptBytes*(act: Action; res: string; code: int; idx: int;
                          diff = ""; elapsedS = -1;
                          expanded = false): string =
  case act.kind
  of akWrite:
    result.add toolBannerBytes(bannerFor(act), act.kind, code, elapsedS)
    if code == 0 and diff.len > 0:
      result.add compactHeadTailBytes(diff, idx, ReadHead, ReadTail,
                                      linked = true)
    else:
      result.add toolResultBytes(act.kind, res, code, idx, diff = "")
  of akPatch, akApplyPatch:
    let first = firstDiffLine(diff)
    let banner = if first.len > 0: first else: bannerFor(act)
    result.add toolBannerBytes(banner, act.kind, code, elapsedS)
    if code != 0:
      result.add toolResultBytes(act.kind, res, code, idx, diff = "")
    elif diff.len > 0:
      result.add diffBytes(diff, idx, skipFirst = true)
    else:
      result.add toolResultBytes(act.kind, res, code, idx, diff = "")
  of akPlan:
    result.add planTranscriptBytes(act)
  of akClear:
    result.add clearTranscriptBytes(act)
  of akError:
    result.add "✕ unknown tool: " & act.path & "\r\n"
  else:
    result.add toolTranscriptBytes(
      bannerFor(act), act.kind, res, code, idx, diff, elapsedS,
      command = act.body, expanded = expanded)

proc tokenLineLabel*(usage: Usage, window: int, elapsedS = -1): string =
  ## Pure label string for the bar / receipt: "○N%  ↑fresh  ↻cached
  ## ↓completion  33s/2:08/1:12:21" (no styling, no leading spaces — caller wraps
  ## it in cyan-bright for the bar or cyan for the receipt). Empty
  ## when there's no usage to report. ↑ is the raw fresh count (prompt
  ## minus cached — `↻` carries the cached share, so the slots sum to
  ## the provider's bill); it rounds to "12.3k" only here, at display.
  if usage.totalTokens <= 0: return ""
  let fresh = max(0, usage.promptTokens - usage.cachedTokens)
  let ctx = contextLabel(usage.promptTokens, window)
  var parts: seq[string]
  if ctx.len > 0: parts.add ctx
  let ts1 = tokenSlot("↑", fresh)
  if ts1.len > 0: parts.add ts1
  let ts2 = tokenSlot("↻", usage.cachedTokens)
  if ts2.len > 0: parts.add ts2
  let ts3 = tokenSlot("↓", usage.completionTokens)
  if ts3.len > 0: parts.add ts3
  if elapsedS >= 0: parts.add clockDuration(elapsedS)
  result = parts.join("  ")

proc goalVerdictStyle*(verdict: GoalVerdictKind): tuple[glyph, color: string] =
  ## The verdict's own marker and color: a green `✓` when satisfied, a
  ## red `✗` for anything not satisfied - FEEDBACK and an unreadable
  ## verdict alike, since a check without a verdict is a failed check,
  ## never a pass - and a dim `⊘` for the user's cancel, which is no
  ## verdict at all, just the mode ending. The mark and the quote's
  ## indent line share this one color.
  case verdict
  of gvkSatisfied: ("✓", VerdictOkFg)
  of gvkCancelled: ("⊘", GreyFg)
  of gvkAbort: ("⊘", VerdictFailFg)
  else: ("✗", VerdictFailFg)

proc goalStepBytes*(step: GoalStep): string =
  ## A verifier step in scrollback: a quote block led by the verdict's
  ## own icon - green `✓` satisfied, red `✗` anything else (FEEDBACK, an
  ## unreadable verdict, a failed check alike, since a check without a
  ## verdict is a failed check) - and cut by an indent line in the same
  ## green or red:
  ##
  ##   ✓ │ lorem ipsum dolor sit amet
  ##     │ consectetur adipiscing elit
  ##
  ## The prose is a quote of the verifier's words rather than a reply,
  ## but it is markdown like any other model prose and gets the same
  ## walk (`handleMdLine`), painted bright white so it still reads as an
  ## LLM reply. Continuation rows indent two spaces, aligned under the
  ## icon's separating space. The verdict line is already stripped from
  ## the prose; a bare verdict paints its icon alone.
  let (glyph, color) = goalVerdictStyle(step.verdict)
  let prose = step.prose.strip
  if prose.len == 0:
    if step.verdict != gvkNone:
      result.add color & glyph & Reset
    return
  var st = initMarkdownState()
  var md = ""
  for line in prose.splitLines:
    if line.strip.len == 0: continue
    md.add captureMarkdownBytes(st, line)
  md.add captureMarkdownBytes(st, finish = true)
  var rows: seq[string]
  for raw in md.split('\n'):
    # A header's terminator lands after its row's newline
    # (`styledWrite(styleBright, row & "\n", resetStyle)`), so the
    # next row starts with a bare reset; our own row ending replaces it.
    var row = raw
    while row.startsWith(Reset): row = row[Reset.len .. ^1]
    if row.len > 0: rows.add row
  if rows.len == 0:
    # Prose that is nothing but fence or table markers renders no row;
    # paint the words plain rather than an empty verdict block.
    let termW = try: termui.terminalWidth() except CatchableError: 80
    let bodyW = max(20, termW - 2)
    var first = true
    for line in prose.splitLines:
      if line.strip.len == 0: continue
      for chunk in wrapAnsi(line, bodyW):
        rows.add(if first: chunk else: "  " & chunk)
        first = false
  for i, row in rows:
    # The markdown walk indents every row after the first two spaces;
    # that width belongs to the icon, so strip it and stand the indent
    # line there instead, keeping any deeper markdown indent.
    let body = if row.startsWith("  "): row[2 .. ^1] else: row
    let lead = if i == 0: color & glyph & Reset & " " else: "  "
    result.add lead & color & VerdictBar & Reset & " " & AssistantTextStyle &
      body.replace(Reset, Reset & AssistantTextStyle) & Reset & "\r\n"

const
  BtwQuestionIcon* = "?"
    ## Leads the aside's question in scrollback (the `:btw` line itself,
    ## minus the command), the way `⚑` leads a goal kickoff.
  BtwIcon* = "!"
  ## Leads the aside's answer: `?` asked, `!` answers.

proc btwAnswerBytes*(answer: string): string =
  ## A `:btw` side answer in scrollback: the aside's `!` icon in the dim
  ## tier leading a dim quote block indented two spaces - the same
  ## shape as a verifier step (`goalStepBytes`) but all-dim, because
  ## the aside is not a reply, never enters the context, and lands
  ## whenever its worker finishes:
  ##
  ##   ! the model's
  ##     side answer
  ##
  ## Continuation rows pad to the icon plus its separating space.
  if answer.strip.len == 0: return
  let termW = try: termui.terminalWidth() except CatchableError: 80
  let bodyW = max(20, termW - 6)
  let pad = spaces(BtwIcon.len + 2)
  var first = true
  for line in answer.strip.splitLines:
    if line.strip.len == 0: continue
    for chunk in wrapAnsi(line, bodyW):
      if first:
        result.add GreyFg & BtwIcon & Reset & GreyFg & "  "
        first = false
      else:
        result.add GreyFg & pad
      result.add chunk & Reset & "\r\n"

proc btwCancelledBytes*(): string =
  ## The aside's record when an "interrupted by user" dropped it: the
  ## answer's icon over the main loop's own interrupt wording, so the
  ## `?` line never hangs without a reply.
  GreyFg & BtwIcon & Reset & "  " & GreyFg & InterruptedByUserMsg & Reset &
    "\r\n"

proc receiptBytes*(label: string): string =
  ## The single canonical styling for a token receipt row (two-space
  ## indent, cyan fg). Every receipt in the app, live or replay, goes
  ## through here so there is exactly one color for receipts. Returns
  ## "" for an empty label.
  if label.len == 0: return ""
  CyanFg & "  " & label & Reset

proc profileLinesS*(p: Profile; bold = false): string =
  ## String form of `showProfile`: provider/model/reasoning rows with
  ## bright-white values and default (or bold cyan) labels. A local/LAN
  ## provider's model row carries the id verbatim: the server owns the
  ## spelling (`shortModel` would print an id it never serves).
  if p.name == "": return
  let dot = p.name.find('.')
  let provider = if dot < 0: p.name else: p.name[0 ..< dot]
  let labelOn = if bold: "\x1b[36m\x1b[1m" else: ""
  let pad = if bold: "  " else: ""
  result.add labelOn & pad & "provider  " & ansiResetCode &
    BrightWhiteFg & provider & ansiResetCode & "\r\n"
  result.add labelOn & pad & "model     " & ansiResetCode &
    BrightWhiteFg & (if isLocalUrl(p.url): p.model
                     else: shortModel(p.model)) & ansiResetCode & "\r\n"
  if p.reasoning != "":
    result.add labelOn & pad & "reasoning " & ansiResetCode &
      BrightWhiteFg & p.reasoning & ansiResetCode & "\r\n"
  if p.tier != "":
    result.add labelOn & pad & "tier      " & ansiResetCode &
      BrightWhiteFg & p.tier & ansiResetCode & "\r\n"
  # Same conditional style as the reasoning row: present exactly while a
  # dedicated verifier model is enabled, so the intro block always says
  # which model judges goal mode (absent = the session model does, the
  # default).
  if verifierEnabled and verifierModelSpec != "":
    let vdot = verifierModelSpec.rfind('.')
    let vmodel = if vdot < 0: verifierModelSpec
                 else: verifierModelSpec[vdot + 1 .. ^1]
    result.add labelOn & pad & "verifier  " & ansiResetCode &
      BrightWhiteFg & shortModel(vmodel) & ansiResetCode & "\r\n"
  if privateMode:
    result.add labelOn & pad & "private   " & ansiResetCode &
      BrightWhiteFg & (if privateAllowed(p): "allowed" else: "NOT allowed") &
      ansiResetCode & "\r\n"

proc showProfile*(p: Profile; bold = false) =
  let s = profileLinesS(p, bold)
  if s.len > 0:
    stdout.write s
    stdout.flushFile

# Track up-navigation so "down past last" can return to blank line.
var navigatedUp*: bool = false
var origDown, origUp: proc(ed: var LineEditor) {.closure.}

proc installEditorTweaks*() =
  # The default Up/Down bindings move by visual row and fall through to
  # history navigation at the boundary. Wrap those command callbacks so
  # the UI can tell whether the user has moved into history. Make sure
  # KEYMAP is populated (including cmd:* entries from applyShortcuts)
  # before we try to wrap its entries. welcome() runs before the first
  # readLineWith, so initKeyTables alone is not enough.
  initKeyTables()
  applyShortcuts(configuredShortcuts)
  # Arrow keys still go through KEYMAP["up"]/"down"] (handleEscape
  # fallback) and CommandProcsAll (SEQCMDS). Wrap all three so history
  # navigation is tracked regardless of which path fires.
  origUp = KEYMAP["up"]
  origDown = KEYMAP["down"]
  let wrapUp = proc(ed: var LineEditor) =
    origUp(ed)
    navigatedUp = true
  let wrapDown = proc(ed: var LineEditor) =
    origDown(ed)
    if navigatedUp:
      navigatedUp = false
  KEYMAP["up"] = wrapUp
  KEYMAP["down"] = wrapDown
  KEYMAP["cmd:up"] = wrapUp
  KEYMAP["cmd:down"] = wrapDown
  # CommandProcs is the source applyShortcuts copies into each thread's
  # CommandProcsAll / KEYMAP["cmd:*"], so wrapping it here survives the
  # input thread's later applyShortcuts.
  CommandProcs["up"] = wrapUp
  CommandProcs["down"] = wrapDown
  CommandProcsAll["up"] = wrapUp
  CommandProcsAll["down"] = wrapDown
  # also reset the flag when the line is cleared
  let origClear = KEYMAP["cmd:clear"]
  let wrapClear = proc(ed: var LineEditor) =
    origClear(ed)
    navigatedUp = false
  KEYMAP["cmd:clear"] = wrapClear
  CommandProcs["clear"] = wrapClear
  CommandProcsAll["clear"] = wrapClear

proc welcome*(p: Profile; quiet = false): minline.LineEditor =
  ## `quiet` skips the banner and profile rows: an attached viewer promoted
  ## in place already has the conversation on screen and only needs the
  ## editor initialized.
  termui.ensureOutputProcessing()
  termui.setSteadyCursor()
  addExitProc(termui.restoreCursorStyle)
  if not quiet:
    stdout.write "\n"
    stdout.styledWriteLine fgCyan, styleBright, "  ╭─╮"
    stdout.styledWrite fgCyan, styleBright, "   ─┤  ", resetStyle, styleBright, "3code ", resetStyle, fgCyan, styleBright, "v" & Version, resetStyle
    subtleWriteLn(stdout, "   the economical coding agent")
    stdout.styledWriteLine fgCyan, styleBright, "  ╰─╯"
    stdout.write "\n"
    if p.name != "":
      showProfile(p, bold = true)
      stdout.write "\n"
      stdout.styledWrite fgCyan, styleBright, "  type a prompt. ", resetStyle
      subtleWriteLn(stdout, ":help for commands. :q or Ctrl-D to exit.")
    stdout.flushFile
  installEditorTweaks()
  result = minline.initEditor(historyFile = historyFile())
  # This is the conversation editor. Modal wizard reads temporarily disable
  # attachment acquisition while they reuse it for names, URLs, and keys.
  result.attachmentsEnabled = true

proc printKnownGood*() =
  ## List every `(provider, variant)` combo in `KnownGoodCombos` along
  ## with its model + version tags. Powers `--good` / `3code good` so a
  ## user can survey the curated catalog without configuring anything.
  echo "known-good provider/variant combos:"
  echo ""
  var maxId = 0
  for c in KnownGoodCombos:
    let id = c.provider & "." & c.model
    if id.len > maxId: maxId = id.len
  for c in KnownGoodCombos:
    let id = c.provider & "." & c.model
    let v =
      if c.version.len > 0 and c.variant.len > 0: c.version & "." & c.variant
      elif c.version.len > 0: c.version
      else: c.variant
    let tag = if v.len > 0: c.family & " " & v else: c.family
    # Same "(vision)" suffix the :model picker paints, so the listing
    # answers "which of these can see images" without a second command.
    let vis = if c.vision: "  (vision)" else: ""
    echo "  ", id.alignLeft(maxId), "  ", tag, vis
  echo ""
  echo "local servers (not known-good; you pick the model, no api key or flag):"
  echo localPresetsLine()
  echo "  " & localDefaultsLine()
  echo "add one with `3code provider add ollama` or `:provider add ollama`."
  echo ""
  echo "pass any of these to --model or :model, e.g. 3code --model ",
       KnownGoodCombos[0].provider, ".", KnownGoodCombos[0].model
  echo "other combos require --experimental. (vision) = can see images " &
       "(@img.png, read on image files)."

const SessionListCap* = 20
  ## Newest sessions shown by `printSessionList` / `-l` / `:sessions`.
  ## Paths arrive newest-first from `listSessionPaths`, so the cap is a
  ## simple slice. Listing is directory-scoped by design; the full set
  ## lives under `sessionDir()` and `privateSessionDir()` for anyone who
  ## needs it.

proc printSessionListS*(paths: seq[string], currentPath: string,
                        showCwd: bool, skip = 0, moreCmd = ""): string =
  ## String form of the `:sessions` / `-l` listing. `skip` paginates (the
  ## caller derives it from `--page`); only the displayed slice is ever
  ## previewed. `moreCmd` names the way to get the next page: the CLI
  ## passes a --page hint, `:sessions` passes nothing and keeps the
  ## where-they-live hint instead.
  let first = min(skip, paths.len)
  let lastEx = min(skip + SessionListCap, paths.len)
  let shown = paths[first ..< lastEx]
  for p in shown:
    let id = sessionIdFromPath(p)
    let preview = previewSession(p)
    let mark = if currentPath == p: "*" else: " "
    # Private sessions sit in their own directory; say so, so the listing
    # explains why `--resume <id>` finds them next to the plain ones.
    let priv = if isPrivateSessionPath(p): " private" else: ""
    # The `:rename` label, quoted so its extent is visible next to the id
    # and the first-message snippet. Unnamed sessions list exactly as before.
    let nameStr =
      if preview.name.len > 0: " \"" & preview.name & "\"" else: ""
    let snip =
      if preview.firstUser.len == 0: ""
      elif preview.firstUser.len > 50: "  " & preview.firstUser[0 ..< 47] & "..."
      else: "  " & preview.firstUser
    let cwdStr =
      if showCwd and preview.cwd != "": "  " & collapseHome(preview.cwd)
      else: ""
    result.add &"  {mark} " & id & nameStr &
      &"   ({preview.msgCount} msg" & (if preview.msgCount == 1: "" else: "s") & priv & ")" &
      cwdStr & snip & "\r\n"
  if paths.len > lastEx:
    if moreCmd.len > 0:
      result.add &"  …  {lastEx} of {paths.len}  ({moreCmd})\r\n"
    else:
      let dir = collapseHome(sessionDir())
      result.add &"  …  {lastEx} of {paths.len}  (more in {dir})\r\n"

proc printSessionList*(paths: seq[string], currentPath: string, showCwd: bool,
                       skip = 0, moreCmd = "") =
  stdout.write printSessionListS(paths, currentPath, showCwd, skip, moreCmd)
  stdout.flushFile

proc printSnapListS*(snaps: seq[SnapSummary], currentName: string,
                     skip = 0, moreCmd = ""): string =
  ## String form of `3code snap -l`: this tree's snapshot store, shaped
  ## like the session listing above (mark, name, quoted title, then the
  ## parenthesized detail column) so the two read as one family.
  let first = min(skip, snaps.len)
  let lastEx = min(skip + SessionListCap, snaps.len)
  for s in snaps[first ..< lastEx]:
    let mark = if currentName.len > 0 and s.name == currentName: "*" else: " "
    let titleStr = if s.title.len > 0: " \"" & s.title & "\"" else: ""
    result.add &"  {mark} " & s.name & titleStr &
      &"   (created {formatSnapAge(s.createdAt)} ago)\r\n"
  if snaps.len > lastEx:
    result.add &"  …  {lastEx} of {snaps.len} snapshot" &
      (if snaps.len == 1: "" else: "s")
    if moreCmd.len > 0: result.add &"  ({moreCmd})"
    result.add "\r\n"

proc printSnapList*(snaps: seq[SnapSummary], currentName: string,
                    skip = 0, moreCmd = "") =
  stdout.write printSnapListS(snaps, currentName, skip, moreCmd)
  stdout.flushFile

proc printSearchListS*(hits: seq[SearchHit], total: int, showCwd: bool,
                       skip = 0, moreCmd = ""): string =
  ## String form of the `-f` / `--find` result page: session id, match
  ## count, cwd (only when the search spanned directories), and a snippet
  ## around the first match with 3log formatting stripped. Like the list,
  ## only the displayed page pays for snippet extraction.
  let first = min(skip, hits.len)
  let lastEx = min(skip + SessionListCap, hits.len)
  for h in hits[first ..< lastEx]:
    let id = sessionIdFromPath(h.path)
    let priv = if isPrivateSessionPath(h.path): " private" else: ""
    let nameStr = if h.name.len > 0: " \"" & h.name & "\"" else: ""
    let cwdStr =
      if showCwd:
        var c = collapseHome(h.cwd)
        if c.len > 26: c = "…" & c[c.len - 25 .. ^1]
        c
      else: ""
    let snip = hitSnippet(h, if showCwd: 48 else: 72)
    result.add &"  {id}{priv}{nameStr}  {align($h.score, 3)}×" &
      (if cwdStr.len > 0: "  " & cwdStr else: "") &
      "  " & snip & "\r\n"
  if total > lastEx:
    result.add &"  …  {lastEx} of {total} session" & (if total == 1: "" else: "s")
    if moreCmd.len > 0: result.add &"  ({moreCmd})"
    result.add "\r\n"

proc printSearchList*(hits: seq[SearchHit], total: int, showCwd: bool,
                      skip = 0, moreCmd = "") =
  stdout.write printSearchListS(hits, total, showCwd, skip, moreCmd)
  stdout.flushFile

proc showToolS*(arg: string, toolLog: seq[ToolRecord]): string =
  ## String form of the `:show` body (same byte builders as the live path).
  if toolLog.len == 0:
    return hintLnS("no tool calls yet")
  var asked = toolLog.len
  if arg != "":
    try: asked = parseInt(arg)
    except ValueError:
      return errLnS("show: not a number: " & arg)
  # A negative N counts back from the latest call: bare `:show` names the
  # latest, `-1` the call before it, `-2` the one before that.
  let n = if asked < 0: toolLog.len + asked else: asked
  if n < 1:
    return errLnS(if asked < 0: &"show: {asked} is past T1"
                  else: &"show: T{asked} out of range (1..{toolLog.len})")
  if n > toolLog.len:
    return errLnS(&"show: T{n} out of range (1..{toolLog.len})")
  let rec = toolLog[n-1]
  result = &"── T{n}  " & rec.banner & "\r\n"
  if rec.kind == akRead and isImageReceipt(rec.output):
    # The detail view shows the whole receipt (source format, delivered
    # size) — still one line, never the base64.
    result.add wrappedSubtleBytes(rec.output)
  elif rec.kind == akPlan and rec.plan.len > 0:
    result.add planResultBytes(rec.plan)
  else:
    # `:show` exists to reveal what the transcript elided, so this is the
    # untruncated renderer, never the compact head/tail one (the old bug:
    # `:show N` re-printed the same truncated body with the same hint).
    result.add fullToolResultBytes(rec.kind, rec.output, rec.code)

proc resolveBashCmd*(arg: string; toolLog: seq[ToolRecord]):
    tuple[idx: int, err: string] =
  ## Shared `:cmd` resolution: the index of the bash tool call `arg`
  ## selects ("" = the last bash call), or -1 plus a user-facing error.
  var bashIdx: seq[int]
  for i, rec in toolLog:
    if rec.kind == akBash and rec.command.len > 0: bashIdx.add i
  if bashIdx.len == 0:
    return (-1, hintLnS("no bash commands yet"))
  if arg == "":
    return (bashIdx[^1], "")
  var n = -1
  try: n = parseInt(arg)
  except ValueError:
    return (-1, errLnS("cmd: not a number: " & arg))
  if n < 1 or n > toolLog.len:
    return (-1, errLnS(&"cmd: T{n} out of range (1..{toolLog.len})"))
  if n - 1 notin bashIdx:
    return (-1, errLnS(&"cmd: T{n} is not a bash command"))
  (n - 1, "")

proc showCmdS*(arg: string; toolLog: seq[ToolRecord]): string =
  ## String form of the `:cmd` body: the FULL command text of a bash tool
  ## call, the multiline command the banner only previews. Same shape as
  ## `:show` (header row, dimmed body), so the two commands read as a pair.
  let (sel, err) = resolveBashCmd(arg, toolLog)
  if err.len > 0: return err
  let rec = toolLog[sel]
  result = &"── T{sel+1}  " & rec.banner & "\r\n"
  for l in rec.command.splitLines:
    result.add wrappedSubtleBytes(l)

proc showTool*(arg: string, toolLog: seq[ToolRecord]) =
  stdout.write showToolS(arg, toolLog)
  stdout.flushFile

proc listToolsS*(toolLog: seq[ToolRecord]): string =
  ## String form of the `:log` body.
  if toolLog.len == 0:
    return hintLnS("no tool calls yet")
  for i, rec in toolLog:
    let tag = &"T{i+1}"
    let lines = rec.output.splitLines.len
    let mark = if rec.code == 0: "✓" else: "✗"
    let colorOn = if rec.code == 0: "\x1b[32m" else: ""
    result.add &"  {tag:>4}  " & colorOn & mark & ansiResetCode & " " &
      rec.banner &
      &"   ({lines} line" & (if lines == 1: "" else: "s") & ")" & "\r\n"

proc listTools*(toolLog: seq[ToolRecord]) =
  stdout.write listToolsS(toolLog)
  stdout.flushFile
