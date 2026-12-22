## Stateful terminal layout engine.
##
## Controllers append transcript bytes and mutate fat-prompt state; this module
## owns the cursor geometry needed to clear/repaint the volatile footer around
## those appends. Scrollback bytes are append-only once emitted.
##
## Layout (bottom → top):
##   editor rows (variable, cursor somewhere within)
##   bar row(s)
##   ticker row (always reserved, even when blank) — volatile breathing room
##   scrollback content …
##
## One blank row separates every pair of scrollback items. The separator is
## owned by a single emission point (`appendTranscript`): it prepends `\r\n`
## before every item after the first and terminates each item's line with
## `\r\n`. The CLI always paints the welcome banner before the first item,
## so a committed item always sits below existing scrollback and the
## separator is unconditional. No item carries its own trailing separator.
## The footer's ticker row is separate volatile breathing room below the
## last item, so the two never stack.
##
## The walk-up from cursor to the top of the volatile region is always derived
## from live state, never cached:
##
##   walkUp(ed) = editorRowsAboveCursor(ed) + paintedFooterRows + viewportHeight
##
## `paintedFooterRows` is the bar+ticker row count of whatever footer is
## currently on screen (zero if none). It changes only on explicit footer
## transitions (renderFooter, appendTranscript's reserve/clear paths). The
## editor's row-above-cursor (`renderRow`) changes on every keystroke, so it
## must be read live — caching it leads to stale walk-ups that walk into
## committed scrollback.

import std/os
import std/strutils except toUpperAscii, toLowerAscii
import runtime
import instance
import minline
import ./terminal as termio
import ./fatprompt/rendering
import ./terminaldbg
import ./util

type
  TerminalEngine* = object
    ## Bar+ticker rows of the footer currently painted on screen. Zero when
    ## no footer chrome is live. Updated by every footer paint/clear path.
    ## The editor's own rows are NOT included here; they are read live from
    ## the editor's `renderRow` at each walk-up.
    paintedFooterRows: int
    ## Visible widths of the committed scrollback rows most recently
    ## written (bounded ring, blank separators included as width 0). The
    ## rebreak window's erase walk derives from this how tall the stale
    ## committed rows are at a candidate width; see `noteCommittedRows`.
    committedRowWidths: seq[int]
    toolViewportRows: seq[string]
    toolViewportBannerRows: int  # leading rows that are banner (white), not output (grey)
    toolViewportAlert: bool  # sandbox ask card up: white banner, magenta prompt
    toolViewportHasGap: bool  # separator row above the viewport, matching committed scrollback spacing
    ## Volatile in-progress assistant content above the footer during live
    ## streaming. Like the tool viewport it is erased and rewritten each
    ## frame; committed lines go to real scrollback via `appendTranscript`.
    liveContentRows: seq[string]
    liveContentHasGap: bool  # separator row above live content, matching committed scrollback spacing
    ## Prompts/commands queued for the next turn, painted pinned at the
    ## bottom of the volatile block (between the tool viewport and the
    ## footer) so appends land above them and the queue stays in sight
    ## while the turn streams. `pinnedEchoItems` holds the raw texts (the
    ## desired state, set by the queue/pop/drain transitions under the
    ## terminal write lock); `paintedPinnedRows` holds the block rows
    ## (per-item separator blank + wrapped rows) currently on screen, the
    ## count every walk-up and erase must agree with. They differ inside
    ## a commit: the erase consumes the painted rows while the repaint
    ## re-emits the desired ones below the new item.
    pinnedEchoItems: seq[string]
    paintedPinnedRows: seq[string]
    pinnedEchoWidth: int  # width the rendered cache was wrapped at
    pinnedEchoRowsCache: seq[string]
    editorRedrawPending: bool
    editorRedrawFooterRows: int
    ## Terminal width at the last paint. A width change means the terminal
    ## reflowed already-painted rows (a wide banner wraps to more rows, a
    ## narrow one to fewer), so the relative walk-up from the stale
    ## `toolViewportRows.len` no longer reaches the reflowed stale content.
    ## On a change the erase inflates to clear the worst case.
    lastPaintedWidth: int
    ## Signature of the last painted composite frame. When a render entry
    ## point is asked to paint bytes identical to the last tick (same footer
    ## bytes, same volatile rows, same editor state, same width, same footer
    ## height), the erase+repaint is skipped entirely: the screen already
    ## shows exactly those bytes. Any path that repaints the screen out of
    ## band (transcript commit, assistant-content start, end turn, modal
    ## chrome) resets the signature via `noteFooterPainted`/`noteNoFooter`
    ## so the next render always paints.
    lastPaintSig: string
    ## On-screen content of the volatile block as last painted: bar + ticker
    ## rows (indices >= 0) and editor visual rows (indices < 0, -1 is the
    ## editor's top row). The viewport/live-content rows have their own
    ## tracked model (`toolViewportRows`/`liveContentRows`) and join the diff
    ## at paint time. The diff painter rewrites only rows whose content
    ## changed, so a ticking footer no longer repaints the whole volatile
    ## block every 80ms.
    lastVolatileRows: seq[string]

var defaultEngine*: TerminalEngine

var engineOutputEnabled* = true
  ## Master gate for terminal painting. When false (library/headless use),
  ## every global wrapper in this module becomes a no-op on stdout while
  ## still mutating `defaultEngine` state so the geometry model stays
  ## consistent if output is re-enabled. Set once at session start; not
  ## meant to be toggled mid-frame.

var headlessTranscriptHook*: proc(bytes: string) {.closure.}
  ## When set (library mode), `appendTranscript` forwards the committed
  ## transcript bytes here instead of painting them. Bytes carry ANSI
  ## styling; stripping is the consumer's job (library.nim owns that).

var mirrorTranscriptHook*: proc(bytes: string) {.closure, gcsafe.}
  ## When set (interactive RPC mirroring), `appendTranscript` also forwards
  ## committed transcript bytes here WITHOUT suppressing terminal painting.

var transcriptTailRows*: proc(width, budget: int): seq[string] {.closure, gcsafe.}
  ## Rebreak window source, set by the interactive controller: renders the
  ## committed transcript tail (rows carrying ANSI styling) re-wrapped at
  ## `width`, newest content last, at most `budget` rows with the topmost
  ## item head-truncated. Called by `paintVolatileRegion`'s width-change
  ## branch under the terminal write lock, after the resize, so formatters
  ## inside the provider read the live terminal width. Nil (library mode,
  ## and on Windows where ConPTY's resize model already full-repaints)
  ## keeps the frozen-rows behavior.

type
  TailJournalRecord* = object
    ## Committed scrollback the session messages cannot re-render (harness
    ## notices, command bodies, wizard status), kept as the rows that were
    ## painted. `atMessagesLen` is the messages-array length at commit time:
    ## the record sits between message `atMessagesLen-1` and message
    ## `atMessagesLen` in commit order, which is how the rebreak window
    ## merges it with the message-backed items. Rows keep their committed
    ## wraps (frozen breaks) — only their content must survive a resize.
    atMessagesLen*: int
    rows*: seq[string]

var tailJournal: seq[TailJournalRecord]
  ## Guarded by the terminal write lock: appended from commit flows that
  ## already hold it, snapshotted by the rebreak provider under it.

const TailJournalMax = 64
const CommittedRowRingMax = 4096

proc noteNonMessageTail*(bytes: string; anchor: int) {.gcsafe.} =
  if not engineOutputEnabled: return
  if bytes.len == 0: return
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      var rec = TailJournalRecord(atMessagesLen: anchor, rows: @[])
      for row in bytes.split("\r\n"):
        rec.rows.add row
      tailJournal.add rec
      if tailJournal.len > TailJournalMax:
        tailJournal = tailJournal[tailJournal.len - TailJournalMax .. ^1]

proc dropTailRecords*(anchor: int) {.gcsafe.} =
  ## Forget the journal records committed at `anchor` — the ephemeral
  ## status line's row set (the short line and its warn variant),
  ## erased from scrollback when the work it described finished — so a
  ## resize or resume cannot resurrect it.
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      var i = tailJournal.len - 1
      while i >= 0:
        if tailJournal[i].atMessagesLen == anchor: tailJournal.delete(i)
        dec i

proc tailJournalSnapshot*(): seq[TailJournalRecord] {.gcsafe.} =
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      result = tailJournal

var
  liveProseAnchor = -1
  liveProseRows: seq[string]
  ## The reply currently streaming: its lines reach scrollback before the
  ## assistant message exists (the message lands at end of stream), so
  ## unlike every other item in the tail they cannot be re-rendered from
  ## the model. A mid-turn repaint (Ctrl-O expanding a finished block)
  ## would otherwise erase prose still on screen. `liveProseAnchor` is the
  ## messages length the rows belong to; once the reply becomes a message
  ## the length moves past it and the snapshot goes empty, so the message
  ## renders those rows instead of a duplicate.

const LiveProseRowsMax = 512

proc noteLiveProseTail*(bytes: string; anchor: int) {.gcsafe.} =
  if not engineOutputEnabled: return
  if bytes.len == 0: return
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      if anchor != liveProseAnchor:
        liveProseAnchor = anchor
        liveProseRows = @[]
      for row in bytes.split("\r\n"):
        liveProseRows.add row
      let overflow = liveProseRows.len - LiveProseRowsMax
      if overflow > 0:
        liveProseRows = liveProseRows[overflow .. ^1]

proc liveProseTailSnapshot*(atMessagesLen: int):
    seq[TailJournalRecord] {.gcsafe.} =
  ## The streaming reply's committed rows as one journal unit (one
  ## separator above the block, none between its lines), or empty when
  ## there is none for the current messages length.
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      if liveProseRows.len == 0 or liveProseAnchor != atMessagesLen:
        return @[]
      result = @[TailJournalRecord(atMessagesLen: atMessagesLen,
                                   rows: liveProseRows)]

proc noteCommittedRows*(e: var TerminalEngine; bytes: string;
                        separator = true) =
  if separator:
    e.committedRowWidths.add 0
  for row in bytes.split("\r\n"):
    e.committedRowWidths.add visibleWidth(row)
  let overflow = e.committedRowWidths.len - CommittedRowRingMax
  if overflow > 0:
    e.committedRowWidths = e.committedRowWidths[overflow .. ^1]

proc unnoteCommittedRows*(count: int) {.gcsafe.} =
  ## Symmetric to `noteCommittedRows`: forget the last `count` tracked
  ## committed widths. Used when a caller physically erases rows it just
  ## committed (the ephemeral status line), so the rebreak window's
  ## erase estimate does not over-walk on the next resize.
  if not engineOutputEnabled or count <= 0: return
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      let k = min(count, defaultEngine.committedRowWidths.len)
      defaultEngine.committedRowWidths.setLen(
        defaultEngine.committedRowWidths.len - k)

proc noteCommittedRows*(bytes: string; separator = true) {.gcsafe.} =
  ## Track the geometry of committed scrollback rows: the rebreak window's
  ## one-shot erase must cover the rows a reflow terminal grew on a width
  ## change (each committed row re-wraps to ceil(w / newWidth) rows), or the
  ## repaint strands mid-word-broken copies above the window.
  if not engineOutputEnabled: return
  {.cast(gcsafe).}:
    defaultEngine.noteCommittedRows(bytes, separator)

proc reflowedCommittedHeight(e: TerminalEngine; width: int): int =
  if width <= 1: return 0
  for w in e.committedRowWidths:
    result += max(1, (w + width - 1) div width)

# Test-mode geometry audit. Under the PTY harness (frame fd set), every
# footer paint/clear logs the model's footer-row count so a test can fail
# loudly when painted rows and the frame model drift, instead of a later
# walk-up silently erasing into (or stranding rows above) scrollback.
var geometryAuditPath {.threadvar.}: string
var geometryAuditInit {.threadvar.}: bool

proc geometryAuditActive(): bool =
  if not geometryAuditInit:
    geometryAuditInit = true
    if runtime.get("frame_fd").len > 0:
      geometryAuditPath = runtime.get("geometry_audit")
  geometryAuditPath.len > 0

proc geometryAudit(tag: string; rows: int) =
  if not geometryAuditActive(): return
  try:
    let f = open(geometryAuditPath, fmAppend)
    f.writeLine tag & " rows=" & $rows
    f.close()
  except IOError:
    discard


proc termRows(): int =
  ## The live terminal's row count. A PTY-less unit test cannot ask the tty,
  ## so the harness's `[test] term_rows` pins it; the volatile block's fit
  ## budget and the rebreak window's row budget both key off this.
  let pinned = runtime.num("term_rows", 0)
  if pinned > 0: return pinned
  try: termio.terminalHeight() except CatchableError: 0

proc refreshEditorWidth(ed: var minline.LineEditor) =
  let w = try: termio.terminalWidth() except CatchableError: 0
  if w > 0:
    ed.width = w

proc trimTrailingNewlines(s: string): string =
  result = s
  while result.len > 0 and result[^1] in {'\r', '\n'}:
    result.setLen(result.len - 1)

proc editorRowsAboveCursor(ed: var minline.LineEditor): int =
  refreshEditorWidth(ed)
  min(ed.renderRow, max(1, minline.renderedRows(ed)) - 1)

proc freshCaretRowAbove*(ed: minline.LineEditor): int =
  ## The caret's row within the editor counted at the editor's live
  ## width — the rows-above-caret a terminal that reflows on resize
  ## moved the caret through. The resize walk-up needs this alongside
  ## the painted `renderRow` (the pre-resize geometry a non-reflow
  ## terminal still holds); walking a block total instead of these
  ## caret-relative counts stepped past the block top and ate the
  ## committed row above it.
  let width = max(2, ed.width)
  let pw = if ed.promptW > 0: ed.promptW else: minline.visualCols(ed.prompt)
  let cw = if ed.contPromptW > 0: ed.contPromptW else: minline.visualCols(ed.contPrompt)
  let renderedText = ed.line.text & ed.renderSuffix
  let cursorText =
    if ed.renderSuffixCursor: renderedText else: ed.line.text
  let cursorPos =
    if ed.renderSuffixCursor: renderedText.len else: ed.line.position
  let (vrow, _) = minline.drawnCaretVisual(cursorText, cursorPos, pw, cw,
    width)
  min(max(1, minline.renderedRows(ed)) - 1, vrow)

proc clampedFooterRows(e: TerminalEngine; frame: FooterFrame;
                       termW: int): int =
  ## The reserved rows may only be walked up when they are actually live
  ## chrome. After a reserveFooter=false commit (initial-prompt submit,
  ## oneshot clear) the cursor sits flush below the committed item: no gap
  ## row exists yet, and walking up `rows` here would erase the committed
  ## line above. Paint in place instead; the next footer paint creates the
  ## gap in the editor row's place.
  min(frame.rowsAboveEditor(termW), e.paintedFooterRows)

proc viewportGapRows(e: TerminalEngine): int {.inline.} =
  if e.toolViewportHasGap and e.toolViewportRows.len > 0: 1 else: 0

proc liveContentGapRows(e: TerminalEngine): int {.inline.} =
  if e.liveContentHasGap and e.liveContentRows.len > 0: 1 else: 0

proc walkUp(e: var TerminalEngine; ed: var minline.LineEditor): int =
  ## Rows from the cursor to the top of the volatile region (ticker row).
  ## Always derived from live editor + footer state. This is the number of
  ## rows to move up before erasing the volatile region.
  editorRowsAboveCursor(ed) + e.paintedFooterRows +
    e.viewportGapRows + e.toolViewportRows.len +
    e.liveContentGapRows + e.liveContentRows.len +
    e.paintedPinnedRows.len

proc pinnedEchoBlockRows(e: var TerminalEngine; width: int): seq[string] =
  ## The pinned queue's block rows at `width`: one separator blank above
  ## each item, then its wrapped hourglass rows. Cached per width so the
  ## 80ms footer tick does not re-wrap the queue every frame.
  if e.pinnedEchoItems.len == 0: return @[]
  if e.pinnedEchoRowsCache.len == 0 or e.pinnedEchoWidth != width:
    e.pinnedEchoRowsCache = @[]
    for item in e.pinnedEchoItems:
      e.pinnedEchoRowsCache.add ""
      for row in queuedEchoPlainRows(item, width):
        e.pinnedEchoRowsCache.add row
    e.pinnedEchoWidth = width
  e.pinnedEchoRowsCache

proc pinnedEchoBlockBytes(e: var TerminalEngine; width: int): string =
  ## The pinned queue as terminal bytes for the repaint paths that write
  ## the block by hand (transcript commits, endTurn): one separator blank
  ## plus the wrapped rows per item, then one trailing advance so
  ## whatever follows (footer bytes, an erase) starts on the fresh row
  ## below the queue. The FIRST row is written AT the cursor - after an
  ## item `writeTranscriptItem`'s trailing newline already parked there,
  ## and an empty commit or a walk-up enters ON the block top - so
  ## advancing before it would strand a doubled separator above the
  ## queue. Also syncs the painted model to the rows it emits.
  let rows = e.pinnedEchoBlockRows(width)
  for i, row in rows:
    if i > 0:
      result.add "\r\n"
    result.add row
  if rows.len > 0:
    result.add "\r\n"
  e.paintedPinnedRows = rows


proc pinnedEchoSig(e: TerminalEngine): string =
  ## Distinguishes otherwise-identical paints whose pinned queue differs,
  ## so the diff signature never skips a repaint the queue needs.
  $e.pinnedEchoItems.len & "\x1e" & join(e.pinnedEchoItems, "\x1e")

proc setPinnedEchoItems*(e: var TerminalEngine; items: openArray[string]) =
  ## Set the desired pinned queue. Must run under the terminal write lock
  ## (every caller is inside a keystroke or commit critical section): the
  ## change takes effect at the next paint, whose walk-up still counts the
  ## OLD painted rows. Callers that shrink or reorder the queue must
  ## follow up with a block repaint in the same critical section.
  e.pinnedEchoItems = @items
  e.pinnedEchoRowsCache = @[]

proc setPinnedEchoItems*(items: openArray[string]) {.gcsafe.} =
  {.cast(gcsafe).}:
    defaultEngine.setPinnedEchoItems(items)


proc noteFooterPainted(e: var TerminalEngine; footerRowsAboveEditor: int) =
  ## Commit a footer height painted out of band (startup raw paint,
  ## resume registration). Callers that repaint footer/editor bytes
  ## out of band must sync the row model with what they painted (see
  ## `beginEditorRedraw` and `repaintVolatileAfterCommit`); this proc
  ## only records the height, so it wipes the model and lets the next
  ## diff paint rewrite every row.
  e.paintedFooterRows = max(0, footerRowsAboveEditor)
  e.lastPaintSig = ""
  e.lastVolatileRows = @[]
  geometryAudit("footerPainted", e.paintedFooterRows)

proc noteNoFooter(e: var TerminalEngine) =
  e.paintedFooterRows = 0
  e.lastPaintSig = ""
  e.lastVolatileRows = @[]
  geometryAudit("footerCleared", 0)

proc noteFooterPaintedKeepRows(e: var TerminalEngine;
                               footerRowsAboveEditor: int) =
  ## Commit the painted footer height after a diff paint: the row model
  ## the painter just stored stays valid for the next diff, unlike the
  ## out-of-band `noteFooterPainted` which must invalidate it.
  e.paintedFooterRows = max(0, footerRowsAboveEditor)
  e.lastPaintSig = ""
  geometryAudit("footerPainted", e.paintedFooterRows)

proc viewportSig(e: TerminalEngine): string =
  ## The volatile tool-viewport rows as last painted, including the gap
  ## row and banner split, so a skip decision knows the erase would be a
  ## no-op.
  $e.toolViewportHasGap & "\x1f" & $e.toolViewportBannerRows & "\x1f" &
    $e.toolViewportAlert & "\x1f" & join(e.toolViewportRows, "\x1e")

proc editorSig(ed: var minline.LineEditor): string =
  ## Everything the embedded editor repaint depends on: buffer, cursor,
  ## transient suffix, caret mode, prompts, width. A keystroke between two
  ## identical-footer ticks must still repaint, so this joins the skip
  ## signature of every footer paint.
  ed.line.text & "\x1f" & $ed.line.position & "\x1f" & ed.renderSuffix &
    "\x1f" & $ed.renderSuffixCursor & "\x1f" & $ed.pendingCaret & "\x1f" &
    ed.prompt & "\x1f" & ed.contPrompt & "\x1f" & $ed.width & "\x1f" &
    $ed.selAnchor

type
  VolatileRowKind* = enum
    vrkText,       # one painted row, compared by content
    vrkEditorSpan  # the editor's visual rows, compared via minline's own
                   # row model so both sides share the wrap geometry

  VolatileRow* = object
    case kind*: VolatileRowKind
    of vrkText:
      text*: string
    of vrkEditorSpan:
      discard

proc vrText*(text: string): VolatileRow =
  VolatileRow(kind: vrkText, text: text)

const vrEditor* = VolatileRow(kind: vrkEditorSpan)

proc diffRowBytes(text, prevText: string; width: int): string =
  ## Rewrite of one volatile row: `\r` + row text + `\x1b[K`. The EL
  ## clears to end of line without touching the next row: padding to the
  ## full width would put the cursor on the last cell, which a following
  ## `\n` (or the terminal's pending wrap) turns into an extra row shift.
  ## A row whose text fills the width skips the EL: in the wrap-pending
  ## state the cursor still rests ON the last cell, and EL erases from
  ## the cursor cell inclusive (xterm's ClearRight), which would blank
  ## the just-written char or caret cell that filled the margin. ttty
  ## models EL as preserving that cell, so only a real terminal shows
  ## the loss.
  if width > 0 and minline.visualCols(text) >= width:
    result = "\r" & text
  else:
    result = "\r" & text & "\x1b[K"

proc viewportTone(banner, alert: bool): string =
  if alert:
    if banner: BrightWhiteFg else: MagentaFg
  else:
    if banner: OffWhiteFg else: GreyFg

proc paintVolatileRegion*(e: var TerminalEngine; width: int;
                          sections: openArray[VolatileRow];
                          edPtr: ptr minline.LineEditor;
                          footerRowsAboveEditor: int;
                          newLiveRows, newViewportRows: seq[string];
                          newLiveGap, newViewportGap: bool;
                          newViewportBannerRows: int;
                          prevPaintedFooterRows = -1;
                          newViewportAlert = false;
                          forceRebreak = false) =
  ## Shared repaint of the whole volatile block (live-content rows, tool
  ## viewport, footer bar+ticker, editor): walk up the currently-painted
  ## block, then rewrite only the rows whose painted content changed. The
  ## fat prompt has diffed via `lastPaintSig` for a long time; this is the
  ## same idea one level down: a ticking footer rewrites the changed bar
  ## row instead of erase-repainting the whole block every 80ms.
  ##
  ## `sections` is the block below the live/viewport content, top-down;
  ## the tracked gap rows above live/viewport content are added here so
  ## callers do not spell them out. The editor's cursor ends at its
  ## tracked visual row, or the block's bottom when there is no editor
  ## span.
  # `forceRebreak` asks for the rebreak window repaint without a width
  # change: Ctrl-O switched a committed bash block to expanded, and only
  # the rows the window covers can be rewritten, so the rebreak renderer
  # re-renders them from the model (expanded block included) and the
  # volatile block is repainted below. The geometry is the resize one -
  # this IS a rewrite of the committed rows above the volatile block at
  # the current width.
  let resized = forceRebreak or (e.lastPaintedWidth > 0 and width > 0 and
    width != e.lastPaintedWidth)

  # The row params arrive as uncounted borrows: every call site passes
  # `e.liveContentRows` / `e.toolViewportRows` straight in, and the
  # compiler ships a bitcopy of the (len, p) header without incref'ing
  # the payload. The resize branch below DESTROYS those same fields,
  # freeing the borrowed payload mid-proc — the `cur` loops then iterate
  # freed memory (usually silently: freed blocks still hold the old
  # strings until the allocator recycles them, and a streaming tool
  # viewport recycles fast), and the tail assignments write the dangling
  # pointer back into the engine, detonating on a later paint. That was
  # the vrText SIGSEGV on resize churn during a live viewport stream.
  # Materialize counted copies before anything destroys the fields.
  var liveRows = @(newLiveRows)
  var viewportRows = @(newViewportRows)

  # The volatile block has to fit on the screen. A taller block cannot be
  # repainted in place: the walk-up clamps at the screen top while the row
  # separators below still advance the cursor, so every repaint scrolls the
  # screen once past the bottom and the rows that change between ticks (the
  # rotating command symbol, the elapsed counter) land in a fresh scroll
  # position each time — a wall of duplicated rows in scrollback. A width
  # resize triggers it as soon as long output lines re-wrap into more rows
  # than the terminal holds (the viewport caps logical lines, not rows).
  # Keep the block's bottom (the footer and the editor the caret lives in)
  # and drop the oldest content rows off the top: the terminal would have
  # scrolled them away anyway.
  var liveGap = newLiveGap
  var viewportGap = newViewportGap
  var bannerRows = newViewportBannerRows
  var pinnedRows = e.pinnedEchoBlockRows(width)
  let termH = termRows()
  var clipped = false
  if termH > 0:
    let edRows = if edPtr != nil: max(1, minline.renderedRows(edPtr[])) else: 0
    let contentRows = liveRows.len + viewportRows.len + pinnedRows.len +
      (if liveRows.len > 0 and liveGap: 1 else: 0) +
      (if viewportRows.len > 0 and viewportGap: 1 else: 0)
    # The editor rows are never dropped: the caret sits in them.
    var drop = min(contentRows + footerRowsAboveEditor + edRows - termH,
      contentRows)
    if drop > 0:
      clipped = true
      proc cutRows(rows: var seq[string]; first, count: int) =
        if count > 0:
          rows = rows[0 ..< first] & rows[first + count .. ^1]
      proc takeTop(rows: var seq[string]; n: var int) =
        let k = min(n, rows.len)
        rows.cutRows(0, k)
        n -= k
      takeTop(liveRows, drop)
      if liveRows.len == 0: liveGap = false
      # Keep the viewport's banner rows (they name the running command):
      # the ancient output rows go first, the banner's tail only if the
      # banner itself no longer fits above the footer.
      if drop > 0 and viewportRows.len > bannerRows:
        let k = min(drop, viewportRows.len - bannerRows)
        viewportRows.cutRows(bannerRows, k)
        drop -= k
      if drop > 0:
        let before = viewportRows.len
        takeTop(viewportRows, drop)
        bannerRows = max(0, bannerRows - (before - viewportRows.len))
      if viewportRows.len == 0:
        viewportGap = false
        bannerRows = 0
      takeTop(pinnedRows, drop)

  # Physical caret row at entry: every paint parks the cursor at the
  # editor's caret (editor top + `renderRow`), the same invariant the
  # commit walk-ups (`walkUp`, `redrawBytes`) count from. `renderRow`
  # is reassigned below once the new row model is built, so capture the
  # entry value first — the walk-up geometry below must start from the
  # caret's actual row, not the block bottom (Up/Down inside a
  # multiline draft leaves the caret mid-block; walking `prevH - 1`
  # from there over-walked into scrollback and ate the row above the
  # prompt).
  let entryCaretRow = if edPtr != nil: edPtr[].renderRow else: -1

  # The terminal reflowed (or froze) the painted rows on a width
  # change; the tracked model no longer matches the screen. Compute the
  # one-shot erase walk here — but emit it at the walk site below, where
  # the ordinary repaint walks to the block top, so the cursor makes one
  # move, not two. The walk reaches the block top in EITHER geometry,
  # counted from the caret: the pre-reflow rows a non-reflow terminal
  # still holds (its caret stayed on the old row) and the fresh rows a
  # reflow terminal moved the caret through. Counting block totals
  # instead (the editor sentinel in `sections` plus the editor's own
  # rows) over-walked one row past the top on every width change and ate
  # the committed row above the prompt.
  var resizeErase = -1
  if resized:
    let prevEdRows = if edPtr != nil:
      max(1, (if edPtr[].prevRowSpans.len > 0: edPtr[].prevRowSpans.len
              else: minline.renderedRows(edPtr[])))
    else: 0
    let prevAbove = e.paintedFooterRows + e.toolViewportRows.len +
      e.viewportGapRows + e.liveContentRows.len + e.liveContentGapRows +
      e.paintedPinnedRows.len +
      (if entryCaretRow >= 0: min(entryCaretRow, prevEdRows - 1)
       else: prevEdRows - 1)
    let newAbove = liveRows.len + viewportRows.len +
      (if liveRows.len > 0 and liveGap: 1 else: 0) +
      (if viewportRows.len > 0 and viewportGap: 1 else: 0) +
      pinnedRows.len +
      (if edPtr != nil: sections.len - 1 + edPtr[].freshCaretRowAbove()
       else: sections.len)
    resizeErase = max(prevAbove, newAbove)
    e.lastVolatileRows = @[]
    e.lastPaintSig = ""
    e.paintedFooterRows = 0
    e.toolViewportRows = @[]
    e.toolViewportAlert = false
    e.toolViewportHasGap = false
    e.liveContentRows = @[]
    e.liveContentHasGap = false
    e.paintedPinnedRows = @[]
  let prevBarCount = (if prevPaintedFooterRows >= 0:
      prevPaintedFooterRows else: e.paintedFooterRows)
  # Previous on-screen block, top-down: the tracked gap rows, live
  # content, viewport, then `lastVolatileRows` (bar+ticker, editor).
  # Volatile repaints never commit, so the new block shifts this one
  # only at the bottom; both share the same block bottom row.
  var prevRows: seq[string]
  if e.liveContentRows.len > 0 and e.liveContentHasGap:
    prevRows.add ""
  prevRows.add e.liveContentRows
  if e.toolViewportRows.len > 0 and e.toolViewportHasGap:
    prevRows.add ""
  # Previous viewport band in `prevRows` (for the alert tone flip).
  let prevVpBandStart = prevRows.len
  let prevViewportRowCount = e.toolViewportRows.len
  prevRows.add e.toolViewportRows
  prevRows.add e.paintedPinnedRows
  prevRows.add e.lastVolatileRows
  let prevEditorRows =
    if e.lastVolatileRows.len > prevBarCount:
      e.lastVolatileRows[prevBarCount ..< e.lastVolatileRows.len]
    else: @[]
  # Physical height of the on-screen block above the cursor: the same
  # walk-up geometry the old full-erase path used, NOT the (possibly
  # wiped) row model. Out-of-band commits clear `liveContentRows` /
  # `lastVolatileRows` while their erase leaves more rows on screen than
  # the post-commit paint produced; counting from the model under-walks
  # and strands those rows (the lingering `○0% ↓13` bar). The model seqs
  # stay the diff's content source; `prevH` is the physical row count.
  # Editor rows come from the editor's own geometry: its painted row
  # spans when they are current (typing), its live wrap otherwise (a
  # wiped model holds none). The painted spans matter when the buffer
  # just shrank (idle cancel clears a multi-row draft before the
  # repaint): the live wrap is already 1 row, but the screen still
  # shows the stale wrapped rows, so the walk-up must still cover them.
  # A *growing* buffer inverts the logic: the keystroke's new row is not
  # on screen yet, so the walk-up must count the painted rows only and
  # let the block-growth scroll below claim the extra row — counting
  # the live wrap here walks one row too far and blanks the committed
  # row above the block (the welcome hint on a shift+enter).
  let physEd =
    if edPtr != nil:
      max(1, (if edPtr[].prevRowSpans.len > 0: edPtr[].prevRowSpans.len
              else: minline.renderedRows(edPtr[])))
    else: 0
  let prevPhysEdRows = max(prevEditorRows.len, physEd)
  var belowCaret = if entryCaretRow >= 0:
    max(0, prevPhysEdRows - 1 - min(entryCaretRow, prevPhysEdRows - 1))
  else: 0
  let walkH =
    (if edPtr != nil: physEd else: 0) +
    max(e.paintedFooterRows, prevBarCount) +
    e.viewportGapRows + e.toolViewportRows.len +
    e.liveContentGapRows + e.liveContentRows.len +
    e.paintedPinnedRows.len
  let physH = max(walkH, prevRows.len - prevEditorRows.len + prevPhysEdRows)
  var prevH = physH
  # New block, top-down.
  var cur: seq[VolatileRow]
  if liveRows.len > 0 and liveGap:
    cur.add vrText("")
  for row in liveRows:
    cur.add vrText(row)
  if viewportRows.len > 0 and viewportGap:
    cur.add vrText("")
  for vi, row in viewportRows:
    # Include the tone in the diff so a color change alone repaints.
    let tone = viewportTone(vi < bannerRows, newViewportAlert)
    cur.add vrText(if row.len > 0: tone & row & Reset else: row)
  # The pinned queue rides at the block's bottom, above the footer: new
  # live/viewport rows stack above it, so streaming growth never buries
  # the waiting prompts.
  for row in pinnedRows:
    cur.add vrText(row)
  cur.add sections
  var newEdModel: seq[string]
  var caretRow = -1
  var caretCol = 0
  if edPtr != nil:
    for i, row in cur:
      if row.kind == vrkEditorSpan:
        newEdModel = edPtr[].renderRowSpans()
        cur.delete(i)
        for _ in newEdModel:
          cur.insert(vrEditor, i)
        caretRow = i + min(max(1, newEdModel.len) - 1, edPtr[].renderRow)
        # The diff painter rewrites whole rows, never the caret column:
        # position the caret exactly like `redrawBytes` does, or the
        # on-screen cursor rests at column 0 between keystrokes (the
        # harness's frames show a blank editor row instead of `❯ █`).
        let renderedText = edPtr[].line.text & edPtr[].renderSuffix
        let cursorText =
          if edPtr[].renderSuffixCursor: renderedText
          else: edPtr[].line.text
        let cursorPos =
          if edPtr[].renderSuffixCursor: renderedText.len
          else: edPtr[].line.position
        let pw = edPtr[].promptW
        let cw = edPtr[].contPromptW
        # The drawn caret, not the physical cursor's deferred-wrap
        # parking spot: at the right margin the caret cell was painted
        # one row below the content, and the hidden physical cursor must
        # rest on that row or the next walk-up under-counts it.
        let (vrow, vcol) = minline.drawnCaretVisual(cursorText, cursorPos,
          pw, cw, max(2, edPtr[].width))
        caretCol = vcol
        caretRow = i + min(max(1, newEdModel.len) - 1, vrow)
        # `renderRow` is the cursor's visual row within the editor, the
        # number the erase paths (walkUp in commits, redrawBytes' own
        # walk-up) count on. `redrawBytes` maintains it; this painter must
        # too or every walk-up after a diff-painted keystroke under-counts
        # by the rows the cursor sits below the editor's top.
        edPtr[].renderRow = min(max(1, newEdModel.len) - 1, vrow)
        # Every volatile paint rewrites the editor rows wholesale through
        # the diff below; the keystroke diff painter (`diffEditorFrame`)
        # compares against these spans, so keep them current here too or
        # the first keystroke after a background tick would compare
        # against a stale buffer shape and rewrite rows it need not.
        edPtr[].prevRowSpans = newEdModel
        break
  let blockH = max(cur.len, 1)
  if clipped:
    # A clipped block needs neither a growth scroll nor a shrink blanker:
    # the rows the old model counted above the screen top were never held
    # by the screen, so the paint anchors on the block as it now fits.
    prevH = blockH
  # Rebreak window: on a width change the committed rows that share the
  # screen with the volatile block are re-rendered at the new width above
  # the block, in this same frame. Committed rows are hard-wrapped at the
  # width they were painted at; without this repaint a reflow terminal
  # re-wraps them itself — mid-word — which is the reported bug. The walk
  # below extends by `windowCover`: the window rows it paints, or the
  # reflowed height of the stale committed rows when that is taller (a
  # shrink grew them), so the erase never strands mid-word copies above
  # the window. An empty render (no content, mid-turn stream, modal)
  # keeps the walk at the volatile-only geometry — the frozen behavior.
  var windowRows: seq[string] = @[]
  var windowCover = 0
  # Windows stays frozen-rows on a width change (ConPTY full-repaints the
  # screen itself), so there the window is replayed only for the Ctrl-O
  # forced rebreak.
  if resized and transcriptTailRows != nil and
      (forceRebreak or not defined(windows)):
    let termH = termRows()
    if termH > blockH + 1:
      windowRows = transcriptTailRows(width, termH - 1 - blockH)
    if windowRows.len > 0:
      windowCover = max(windowRows.len, e.reflowedCommittedHeight(width))
  # The cursor sits at the block's bottom, which the erase always left as
  # a live row. A growing block must claim its extra rows from scrollback
  # first (the old erase created them by clearing rows below the walk-up
  # target); without the scroll the first rewrite of a row at the
  # terminal's bottom edge would push the block instead of replacing it.
  # The resize erase below clears its own rows down, so it never needs
  # the scroll.
  var blockGrew = false
  # Everything before the row loop lands in `lead`, not direct writes: a
  # growth scroll is bare `\r\n`s, and line-buffered stdout flushes on every
  # newline, so the scroll reached the terminal as its own pty write while
  # the rewrite that re-anchors the rows was still buffered. A terminal that
  # painted between those writes showed the scrolled block mid-frame: the
  # editor's drawn caret stranded a row or two up inside the tool viewport
  # (the occasional white caret flash near the $/€/£/¥ banner). One buffered
  # write keeps the frame atomic regardless of read scheduling.
  var lead = ""
  if blockH > prevH and resizeErase < 0:
    if belowCaret > 0:
      # The growth scroll must run at the block's bottom row: a `\r\n`
      # from a mid-block caret merely steps down one existing row (no
      # scroll), and the rewrite below would then push the block at the
      # screen's bottom edge instead of replacing it.
      lead.add "\x1b[" & $belowCaret & "B"
      belowCaret = 0
    for _ in 0 ..< blockH - prevH:
      lead.add "\r\n"
    prevH = blockH
    blockGrew = true
  let anchor = if caretRow >= 0: caretRow else: blockH - 1
  let edTop = if newEdModel.len > 0: blockH - newEdModel.len else: -1
  # Walk up from the caret's entry row to the block's top. After a
  # growth scroll the cursor already sits at the (new) block bottom.
  # On resize this is the single walk: to whichever block top sits
  # higher, then erase down so the row loop repaints from a blank slate.
  let up = if resizeErase >= 0: resizeErase + windowCover
    else: max(0, prevH - 1 - belowCaret)

  if up > 0:
    lead.add "\x1b[" & $up & "A"
  if resizeErase >= 0:
    lead.add "\r\x1b[J"
    # The window rows land between the erase and the block: they are
    # committed scrollback from here on (append-only), so walk-ups and
    # commits below need no window-awareness — the next commit's
    # separator lands directly below the window's last row. Each row is
    # EL-terminated so a shorter re-broken row clears the stale tail of
    # the wider row it replaces (the grid does not reflow).
    for row in windowRows:
      lead.add diffRowBytes(row, "", width)
      lead.add "\r\n"
    if windowCover > 0:
      # The window replaced the newest `windowCover` committed rows on
      # screen with `windowRows.len` rows at the new width; keep the
      # geometry ring in step so the NEXT resize estimates from what is
      # actually on screen.
      let drop = min(e.committedRowWidths.len, windowCover)
      if drop > 0:
        e.committedRowWidths.setLen(e.committedRowWidths.len - drop)
      e.noteCommittedRows(join(windowRows, "\r\n"), separator = false)
  # When the previous block was taller and the shrink is exactly the
  # footer band losing rows (a retry notice's padding rows clearing),
  # absorb it resize-style: erase down from the old top and repaint the
  # shorter block there, so its bottom (and the caret) rise and the
  # vacated rows end up below the block as dead space. Blanking them in
  # place instead would strand them above the block as blank scrollback
  # no walk-up ever covers again. (ED-0 would be shorter, but terminal
  # models that implement it as "drop the rows below" shift anything
  # underneath up into the block.)
  #
  # No other shrink blanks its head here. Every other diff-active
  # shrink (a keystroke joining draft lines, a cancel clearing a wrapped
  # draft) vacates rows at the block's BOTTOM — the editor is the
  # bottom-most band — and the trailing blanker below the row loop
  # erases those; blanking the top instead erased live bar rows, and the
  # row diff then skipped rewriting them (their content matched the
  # model), leaving a blank bar. Out-of-band shrinks (a commit consumed
  # content rows) rewrite the screen themselves and clear the row model,
  # so `prevH` never counts their vacated rows here.
  let staleHead = max(0, prevH - blockH)
  let footerShrink = max(0, max(e.paintedFooterRows, prevBarCount) -
    footerRowsAboveEditor)
  let absorbShrink = staleHead > 0 and resizeErase < 0 and
    staleHead <= footerShrink
  if absorbShrink:
    lead.add "\r\x1b[J"
  # Top-down rewrite: rows compare against the previous block by
  # absolute row. The row loop paints from the walked-up old block top
  # (the shrink path repaints there and blanks the vacated rows below
  # the new bottom), so new row `i` lands on the screen cells the
  # previous block's row `i` held; rows before the previous block ever
  # existed compare against a sentinel. Pairing by the caret's row
  # movement instead (align at cursor rows, shift by `prevH - blockH`)
  # skips a row that shifted up after a shrink: a backspace at column 0
  # joins two draft lines, every row below the caret rises one row, and
  # the risen row's content matched the vacated row below it — the diff
  # left the stale row on screen and the shrink-blanker erased the row
  # that held the moved content.
  var buf = lead & "\r"
  # Editor-row indexing uses the physical editor count: after an
  # out-of-band wipe `prevEditorRows` is empty while the screen still
  # holds the editor's rows, so treating the count as zero would compare
  # the fresh editor rows against stale model rows (or nothing) and skip
  # repainting them.
  let prevEdTop = prevH - prevPhysEdRows
  # A growth scroll relocated the whole block: the previous model rows
  # no longer sit where the absolute-row comparison assumes, so a
  # "row unchanged" skip would leave the screen holding the previous
  # geometry (a blanked gap row with the prompt one row off — the
  # wizard-bootstrap lost-prompt race). Compare everything as missing
  # and rewrite the full block, exactly like the resize path.
  # A clipped block is rewritten whole: the rows above the kept tail were
  # dropped by the clip, so the previous model's row `i` is not this
  # block's row `i` and a "row unchanged" skip would leave stale rows on
  # screen.
  let diffValid = not blockGrew and not absorbShrink and not clipped
  const Missing = "\x01MISSING"
  for i in 0 ..< blockH:
    let text =
      if i < cur.len and cur[i].kind == vrkText: cur[i].text
      elif edTop >= 0 and i >= edTop and i - edTop < newEdModel.len:
        newEdModel[i - edTop]
      else: ""
    var p = Missing
    if diffValid and prevPhysEdRows > 0 and i >= edTop:
      # Current editor row: compare to the previous editor row at the
      # same absolute block row. Rows the model no longer holds (wiped
      # out of band) compare against the sentinel and repaint.
      let k = i - prevEdTop
      p = (if k >= 0 and k < prevEditorRows.len: prevEditorRows[k]
           else: Missing)
    else:
      # Non-editor row: same absolute-row pairing against the previous
      # block's model (sections below the cursor are rewritten each
      # tick; a keystroke that moves the caret never changes them).
      let j = i
      if diffValid and (prevPhysEdRows == 0 or j < prevEdTop) and
          j >= 0 and j < min(prevRows.len, prevH):
        p = prevRows[j]
    # A tone flip (alert on/off) with identical text must repaint:
    # the model rows stay plain, so compare the painted form. `cur`
    # already carries the tone for the new side; `p` stays
    # plain, so wrap the previous side symmetrically.
    let prevPainted =
      if p != Missing and p.len > 0 and i >= prevVpBandStart and
          i < prevVpBandStart + prevViewportRowCount:
        let tone = viewportTone(i - prevVpBandStart < e.toolViewportBannerRows,
                                e.toolViewportAlert)
        tone & p & Reset
      else: p
    if p == Missing or resized or text != prevPainted:
      buf.add diffRowBytes(text, if p == Missing: "" else: prevPainted,
                           width)
    if i < blockH - 1:
      # A pending wrap from a full row below (a viewport bar padded to
      # the width, or a row that filled its last cell) would wrap this
      # newline into a double row advance; `\r` disarms it first.
      buf.add "\r\n"
  # Reposition to the anchor row (editor cursor row or block bottom).
  let down = blockH - 1 - anchor
  if down > 0:
    buf.add "\x1b[" & $down & "A"
  buf.add "\r"
  if caretCol > 0:
    buf.add "\x1b[" & $caretCol & "C"
  if blockH < prevH and not absorbShrink:
    # The block shrank: the rows below the new bottom still hold stale
    # content the row loop never visits (it stops at the new bottom).
    # Blank them explicitly, counting from the new bottom — the anchor
    # (caret row) can sit mid-block, and blanking from there would wipe
    # live editor rows below the caret. (Erase-to-end-of-screen would
    # be shorter, but terminal models that implement ED-0 as "drop the
    # rows below" shift anything underneath — real scrollback in the
    # grid — up into the block and duplicate it.)
    let toBottom = blockH - 1 - anchor
    if toBottom > 0:
      buf.add "\x1b[" & $toBottom & "B"
    for _ in 0 ..< prevH - blockH:
      buf.add "\x1b[B\x1b[2K"
    let backUp = toBottom + (prevH - blockH)
    if backUp > 0:
      buf.add "\x1b[" & $backUp & "A"
  stdout.write buf
  # Store the model for the next diff: bar+ticker and editor rows only
  # (live/viewport rows are tracked by their own seqs).
  e.lastVolatileRows = @[]
  # The sections are footer texts followed by the editor span, so the
  # footer rows sit directly ABOVE the editor rows: their band starts at
  # ``edTop - footerRowsAboveEditor``, not at ``blockH - footerRows...``.
  # The editor grows upward from the block bottom, so counting the band
  # from the bottom stored nothing once the editor passed the footer's
  # height, while paintedFooterRows still claimed the rows: the next
  # paint's prevEditorRows slice then ate the editor's top rows and the
  # row diff compared every editor row against the row one band-height
  # below it. A caret cell moving between same-shaped rows (empty lines)
  # diffed "unchanged" against the old caret row and was never painted,
  # while the row it left was rewritten caret-free: the drawn caret
  # vanished or stranded mid-buffer on Up/Down in a multiline draft.
  let ftStop = if edTop >= 0: edTop else: blockH
  let ftStart = ftStop - footerRowsAboveEditor
  var storedFt = 0
  for i in max(0, ftStart) ..< max(max(0, ftStart), min(ftStop, cur.len)):
    e.lastVolatileRows.add (if cur[i].kind == vrkText: cur[i].text else: "")
    inc storedFt
  while storedFt < footerRowsAboveEditor:
    e.lastVolatileRows.add ""
    inc storedFt
  e.lastVolatileRows.add newEdModel
  e.liveContentRows = liveRows
  e.liveContentHasGap = liveGap
  e.toolViewportRows = viewportRows
  e.toolViewportHasGap = viewportGap
  e.toolViewportBannerRows = bannerRows
  e.toolViewportAlert = newViewportAlert
  e.paintedPinnedRows = pinnedRows


# Row 0 is the tool banner (command line); the rest is streaming bash
# output. Color them at the write boundary so the semantic rows held in
# `toolViewportRows` stay plain — the unit tests assert the raw text.
proc writeToolViewportRows(e: TerminalEngine) =
  if e.toolViewportRows.len == 0: return
  if e.toolViewportHasGap:
    stdout.write "\r\n"
  for i, row in e.toolViewportRows:
    stdout.write viewportTone(i < e.toolViewportBannerRows, e.toolViewportAlert)
    stdout.write row
    stdout.write Reset
    stdout.write "\r\n"

# Write the live-content rows with a leading separator row when the live
# region sits below committed scrollback, so the gap is present during
# streaming and commit does not push the item down (mirrors
# `writeToolViewportRows`).
proc writeLiveContentRows(e: TerminalEngine) =
  if e.liveContentRows.len == 0: return
  if e.liveContentHasGap:
    stdout.write "\r\n"
  for row in e.liveContentRows:
    stdout.write row
    stdout.write "\r\n"

proc syncWrite*(e: var TerminalEngine; bytes: string) =
  termio.syncWrite(bytes)

proc syncWrite*(bytes: string) {.gcsafe.} =
  if not engineOutputEnabled: return
  {.cast(gcsafe).}:
    defaultEngine.syncWrite(bytes)

proc writeRaw*(e: var TerminalEngine; bytes: string) =
  termio.writeRaw(bytes)

proc writeRaw*(bytes: string) {.gcsafe.} =
  if not engineOutputEnabled: return
  {.cast(gcsafe).}:
    defaultEngine.writeRaw(bytes)

proc beginEditorRedraw*(e: var TerminalEngine; ed: var minline.LineEditor;
                        ready: bool; frame: FooterFrame) =
  let termW = try: termio.terminalWidth() except CatchableError: 0
  let rows = e.clampedFooterRows(frame, termW)
  termio.beginEditorRedraw(ed, ready, frame.footerFrameBytes(termW),
                           rows)
  e.editorRedrawPending = true
  e.editorRedrawFooterRows = rows
  # The upcoming editor redraw rewrites the clamped footer rows and the
  # editor rows wholesale (`\x1b[J` + fresh bytes). Sync the diff model
  # with exactly what lands on screen so the next volatile repaint can
  # still diff (wiping it would full-repaint the block on every
  # keystroke). Rows the clamp did not cover keep their old content; the
  # erase below clears them, so mirror that with blanks.
  e.lastVolatileRows = @[]
  let texts = footerRowTexts(frame, termW)
  for i in 0 ..< rows:
    e.lastVolatileRows.add (if i < texts.len: texts[i] else: "")
  let spans = ed.renderRowSpans()
  e.lastVolatileRows.add spans
  ed.prevRowSpans = spans

proc diffEditorFrame*(e: var TerminalEngine; ed: var minline.LineEditor;
                      frame: FooterFrame) =
  ## Repaint one editor keystroke through the row-diffing volatile painter
  ## instead of beginEditorRedraw's erase-and-repaint: a typing burst into a
  ## long wrapped prompt rewrites only the rows whose cells changed, so the
  ## editor block no longer blanks and redraws wholesale per keystroke (the
  ## visible flicker on long prompts). The footer rows are clamped to the
  ## live chrome exactly like beginEditorRedraw: a reserveFooter=false
  ## commit leaves no reserved rows to walk into.
  termio.withTerminalWriteLock:
    let termW = try: termio.terminalWidth() except CatchableError: 0
    refreshEditorWidth(ed)
    let rows = e.clampedFooterRows(frame, termW)
    let sig = "T\x1f" & $rows & "\x1f" & frame.footerFrameBytes(termW) &
      "\x1f" & e.viewportSig() & "\x1f" & editorSig(ed) & "\x1f" &
      e.pinnedEchoSig() & "\x1f" & $termW
    if sig == e.lastPaintSig:
      return
    stdout.write termio.SyncBegin()
    var vrows: seq[VolatileRow]
    let texts = footerRowTexts(frame, termW)
    for i in 0 ..< rows:
      vrows.add vrText(if i < texts.len: texts[i] else: "")
    vrows.add vrEditor
    e.paintVolatileRegion(termW, vrows, addr ed, rows,
      e.liveContentRows, e.toolViewportRows,
      e.liveContentHasGap, e.toolViewportHasGap,
      e.toolViewportBannerRows, newViewportAlert = e.toolViewportAlert)
    e.noteFooterPaintedKeepRows(rows)
    e.lastPaintSig = sig
    stdout.write termio.SyncEnd()
    stdout.flushFile
    e.lastPaintedWidth = termW

proc invalidatePaintModel*(e: var TerminalEngine) =
  ## Drop the diff model so the next paint rewrites every volatile row
  ## instead of skipping unchanged ones. Used when the screen changed out
  ## of band (resume from a background suspend: the shell's job-control
  ## output scrolled or overwrote the block while the process was
  ## stopped).
  e.lastPaintSig = ""
  e.lastVolatileRows = @[]

proc invalidatePaintModel*() =
  if not engineOutputEnabled: return
  defaultEngine.invalidatePaintModel()

proc diffEditorFrame*(ed: var minline.LineEditor; frame: FooterFrame) =
  if not engineOutputEnabled: return
  defaultEngine.diffEditorFrame(ed, frame)

proc beginEditorRedraw*(ed: var minline.LineEditor; ready: bool;
                        frame: FooterFrame) =
  if not engineOutputEnabled: return
  defaultEngine.beginEditorRedraw(ed, ready, frame)

proc finishEditorRedraw*(e: var TerminalEngine; ed: var minline.LineEditor) =
  # Runs on the input thread (the editor-ready hook) while the gui tick
  # reads the same engine fields under the terminal write lock; the note
  # procs inside also free the tracked volatile-row seq, which a gui tick
  # must never observe mid-swap. Take the same lock (reentrant with the
  # note wrappers' own).
  termio.withTerminalWriteLock:
    if e.editorRedrawPending:
      if e.editorRedrawFooterRows > 0:
        # beginEditorRedraw already synced the row model with the bytes
        # this redraw paints; keep it.
        e.noteFooterPaintedKeepRows(e.editorRedrawFooterRows)
      elif e.paintedFooterRows > 0:
        # A bare editor redraw (no footer bytes) must not wipe a nonzero
        # painted-footer count left by the ffNone commit path: that path
        # reserves the one-row gap below the last item as live chrome, and
        # the count is what makes the next commit's walk-up erase it.
        discard
      else:
        e.noteNoFooter()
      e.editorRedrawPending = false
      e.editorRedrawFooterRows = 0
    termio.finishEditorRedraw()

proc finishEditorRedraw*(ed: var minline.LineEditor) =
  if not engineOutputEnabled: return
  defaultEngine.finishEditorRedraw(ed)

proc renderFooter*(e: var TerminalEngine; frame: FooterFrame; inputRunning: bool;
                   editor: ptr minline.LineEditor;
                   termW = 0; forceRebreak = false) {.gcsafe.} =
  ## Replace the volatile footer and repaint the editor in one synchronized
  ## frame. The walk-up is derived from the currently-painted footer height
  ## (e.paintedFooterRows) and the editor's live renderRow, so it always
  ## matches reality regardless of what changed since the last paint.
  ## `forceRebreak` re-renders the committed rows on screen above the
  ## volatile block at the current width (Ctrl-O expanding a block), so the
  ## diff signature is ignored and the editor path is required.
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      let width = if termW > 0: termW else:
        try: termio.terminalWidth() except CatchableError: 0
      let bytes = frame.footerFrameBytes(width)
      let footerRowsAboveEditor = frame.rowsAboveEditor(width)
      if not (inputRunning and editor != nil):
        let sig = "F\x1f" & $footerRowsAboveEditor & "\x1f" & bytes &
          "\x1f\x1f\x1f" & e.pinnedEchoSig() & "\x1f" & $width
        if sig == e.lastPaintSig:
          return
        stdout.write termio.SyncBegin()
        stdout.write bytes
        # Gap-only ffNone has empty bytes but still reserves one row. Keep
        # the row model honest so the next walk-up does not under-count.
        if frame.kind == ffClear:
          e.noteNoFooter()
        else:
          e.noteFooterPainted(footerRowsAboveEditor)
        e.lastPaintSig = sig
        stdout.write termio.SyncEnd()
        stdout.flushFile
        e.lastPaintedWidth = width
        return
      let edPtr = editor
      refreshEditorWidth(edPtr[])
      let sig = "F\x1f" & $footerRowsAboveEditor & "\x1f" &
        e.viewportSig() & "\x1f" & bytes & "\x1f" & editorSig(edPtr[]) &
        "\x1f" & e.pinnedEchoSig() & "\x1f" & $width
      if sig == e.lastPaintSig and not forceRebreak:
        return
      stdout.write termio.SyncBegin()
      # The diff painter rewrites only rows whose content changed: a
      # ticking bar no longer erase-repaints the whole volatile block
      # every 80ms, so streaming live content and the tool viewport
      # survive a footer-only repaint untouched.
      let prevFooterRows = e.paintedFooterRows
      var vrows: seq[VolatileRow]
      for row in footerRowTexts(frame, width):
        vrows.add vrText(row)
      vrows.add vrEditor
      e.paintVolatileRegion(width, vrows, edPtr, footerRowsAboveEditor,
        e.liveContentRows, e.toolViewportRows,
        e.liveContentHasGap, e.toolViewportHasGap,
        e.toolViewportBannerRows,
        prevPaintedFooterRows = prevFooterRows,
        newViewportAlert = e.toolViewportAlert,
        forceRebreak = forceRebreak)
      if frame.kind == ffClear:
        e.noteNoFooter()
      else:
        e.noteFooterPaintedKeepRows(footerRowsAboveEditor)
      e.lastPaintSig = sig
      stdout.write termio.SyncEnd()
      stdout.flushFile
      e.lastPaintedWidth = width

proc renderFooter*(frame: FooterFrame; inputRunning: bool;
                   editor: ptr minline.LineEditor;
                   termW = 0; forceRebreak = false) {.gcsafe.} =
  if not engineOutputEnabled: return
  {.cast(gcsafe).}:
    defaultEngine.renderFooter(frame, inputRunning, editor, termW,
                               forceRebreak = forceRebreak)

proc renderToolViewport*(e: var TerminalEngine; rows: openArray[string];
                         frame: FooterFrame; inputRunning: bool;
                         editor: ptr minline.LineEditor;
                         termW = 0; bannerRows = 1; alert = false) {.gcsafe.} =
  ## Replace the volatile bash viewport and repaint footer/editor in one
  ## synchronized frame. The viewport is live chrome: it is not transcript
  ## scrollback, and the controller commits final output separately.
  ## `bannerRows` is the count of leading rows that are banner (white),
  ## not output (grey). `alert` gives the sandbox ask card a bright white
  ## banner and a magenta prompt.
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      let width = if termW > 0: termW else:
        try: termio.terminalWidth() except CatchableError: 0
      let bytes = frame.footerFrameBytes(width)
      let footerRowsAboveEditor = frame.rowsAboveEditor(width)
      if not (inputRunning and editor != nil):
        # No editor below: paint without a walk-up. Do NOT touch
        # `lastPaintedWidth` here — a resize must stay pending for the
        # full repaint path below, whose inflated one-shot erase is the
        # only thing that clears the reflowed stale rows. Consuming the
        # width change here made the next full repaint fall short and
        # left stale banner fragments stacking in scrollback.
        let sig = "V\x1f" & join(rows, "\x1e") &
          "\x1f" & $bannerRows & "\x1f" & $alert & "\x1f" & bytes & "\x1f\x1f" &
          e.pinnedEchoSig() & "\x1f" & $width
        if sig == e.lastPaintSig:
          return
        stdout.write termio.SyncBegin()
        e.toolViewportHasGap = true
        e.toolViewportRows = @rows
        e.toolViewportBannerRows = bannerRows
        e.toolViewportAlert = alert
        e.writeToolViewportRows()
        if bytes.len > 0:
          stdout.write bytes
        e.noteNoFooter()
        e.lastPaintSig = sig
        stdout.write termio.SyncEnd()
        stdout.flushFile
        return
      refreshEditorWidth(editor[])
      let sig = "V\x1f" & join(rows, "\x1e") &
        "\x1f" & $bannerRows & "\x1f" & $alert & "\x1f" & bytes & "\x1f" &
        editorSig(editor[]) & "\x1f" & e.pinnedEchoSig() & "\x1f" & $width
      if sig == e.lastPaintSig:
        return
      stdout.write termio.SyncBegin()
      let prevFooterRows = e.paintedFooterRows
      let newGap = true
      var vrows: seq[VolatileRow]
      for row in footerRowTexts(frame, width):
        vrows.add vrText(row)
      vrows.add vrEditor
      e.paintVolatileRegion(width, vrows, editor, footerRowsAboveEditor,
        e.liveContentRows, @rows,
        e.liveContentHasGap, newGap, bannerRows,
        prevPaintedFooterRows = prevFooterRows,
        newViewportAlert = alert)
      if frame.kind == ffClear:
        e.noteNoFooter()
      else:
        e.noteFooterPaintedKeepRows(footerRowsAboveEditor)
      e.lastPaintSig = sig
      e.lastPaintedWidth = width
      stdout.write termio.SyncEnd()
      stdout.flushFile

proc renderToolViewport*(rows: openArray[string]; frame: FooterFrame;
                         inputRunning: bool; editor: ptr minline.LineEditor;
                         termW = 0; bannerRows = 1; alert = false) {.gcsafe.} =
  if not engineOutputEnabled: return
  {.cast(gcsafe).}:
    defaultEngine.renderToolViewport(rows, frame, inputRunning, editor, termW,
                                     bannerRows, alert)

proc clearToolViewport*(e: var TerminalEngine; frame: FooterFrame;
                        inputRunning: bool; editor: ptr minline.LineEditor;
                        termW = 0) {.gcsafe.} =
  if e.toolViewportRows.len == 0:
    e.renderFooter(frame, inputRunning, editor, termW)
  else:
    e.renderToolViewport([], frame, inputRunning, editor, termW)

proc clearToolViewport*(frame: FooterFrame; inputRunning: bool;
                        editor: ptr minline.LineEditor; termW = 0)
    {.gcsafe.} =
  if not engineOutputEnabled: return
  {.cast(gcsafe).}:
    defaultEngine.clearToolViewport(frame, inputRunning, editor, termW)

proc renderLiveContent*(e: var TerminalEngine; rows: openArray[string];
                        frame: FooterFrame; inputRunning: bool;
                        editor: ptr minline.LineEditor;
                        termW = 0) {.gcsafe.} =
  ## Replace the volatile in-progress assistant content (plus the footer)
  ## in one synchronized frame. The partial content rows are live chrome,
  ## erased and rewritten on each streaming chunk; committed lines are sent
  ## to real scrollback via `appendTranscript`. Mirrors `renderToolViewport`
  ## but draws below committed scrollback, above the token bar.
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      let width = if termW > 0: termW else:
        try: termio.terminalWidth() except CatchableError: 0
      let bytes = frame.footerFrameBytes(width)
      let footerRowsAboveEditor = frame.rowsAboveEditor(width)
      if not (inputRunning and editor != nil):
        let sig = "L\x1f" &
          join(rows, "\x1e") & "\x1f" & bytes & "\x1f\x1f" &
          e.pinnedEchoSig() & "\x1f" & $width
        if sig == e.lastPaintSig:
          return
        stdout.write termio.SyncBegin()
        e.liveContentHasGap = true
        e.liveContentRows = @rows
        e.writeLiveContentRows()
        if bytes.len > 0:
          stdout.write bytes
        e.noteNoFooter()
        e.lastPaintSig = sig
        e.lastPaintedWidth = width
        stdout.write termio.SyncEnd()
        stdout.flushFile
        return
      refreshEditorWidth(editor[])
      let sig = "L\x1f" & join(rows, "\x1e") &
        "\x1f" & bytes & "\x1f" & editorSig(editor[]) & "\x1f" &
        e.pinnedEchoSig() & "\x1f" & $width
      if sig == e.lastPaintSig:
        return
      stdout.write termio.SyncBegin()
      let prevFooterRows = e.paintedFooterRows
      var vrows: seq[VolatileRow]
      for row in footerRowTexts(frame, width):
        vrows.add vrText(row)
      vrows.add vrEditor
      e.paintVolatileRegion(width, vrows, editor, footerRowsAboveEditor,
        @rows, e.toolViewportRows,
        true, e.toolViewportHasGap,
        e.toolViewportBannerRows,
        prevPaintedFooterRows = prevFooterRows,
        newViewportAlert = e.toolViewportAlert)
      if frame.kind == ffClear:
        e.noteNoFooter()
      else:
        e.noteFooterPaintedKeepRows(footerRowsAboveEditor)
      e.lastPaintSig = sig
      e.lastPaintedWidth = width
      stdout.write termio.SyncEnd()
      stdout.flushFile

proc renderLiveContent*(rows: openArray[string]; frame: FooterFrame;
                        inputRunning: bool; editor: ptr minline.LineEditor;
                        termW = 0) {.gcsafe.} =
  if not engineOutputEnabled: return
  {.cast(gcsafe).}:
    defaultEngine.renderLiveContent(rows, frame, inputRunning, editor, termW)

proc clearLiveContent*(e: var TerminalEngine) {.gcsafe.} =
  ## Drop the tracked volatile live-content rows without painting. Called
  ## after a line is committed to real scrollback so the next partial starts
  ## fresh and the walk-up no longer counts the just-committed rows.
  {.cast(gcsafe).}:
    # Mutates shared engine state: serialize with the render threads that
    # read/replace `liveContentRows` under the same lock.
    termio.withTerminalWriteLock:
      e.liveContentRows = @[]
      e.liveContentHasGap = false

proc clearLiveContent*() {.gcsafe.} =
  {.cast(gcsafe).}:
    defaultEngine.clearLiveContent()

proc repaintLiveContent*(e: var TerminalEngine; frame: FooterFrame;
                         inputRunning: bool;
                         editor: ptr minline.LineEditor;
                         termW = 0) {.gcsafe.} =
  ## Repaint the currently-tracked live content rows together with a new
  ## footer frame, in one synchronized frame. Unlike `renderLiveContent`
  ## (which the controller calls with fresh rows on each chunk), this reads
  ## the rows already stored in `e.liveContentRows` and only swaps the
  ## footer. It is the GUI thread's spinner animation path: when content is
  ## streaming the spinner must keep rotating, but the footer repaint must
  ## not erase the volatile partial the controller wrote. Painting the
  ## stored rows + the animated footer as one composite (the same shape
  ## `renderLiveContent` produces) keeps the partial intact.
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      let width = if termW > 0: termW else:
        try: termio.terminalWidth() except CatchableError: 0
      let bytes = frame.footerFrameBytes(width)
      let footerRowsAboveEditor = frame.rowsAboveEditor(width)
      if not (inputRunning and editor != nil):
        let sig = "R\x1f" & $e.liveContentHasGap & "\x1f" & bytes &
          "\x1f\x1f" & e.pinnedEchoSig() & "\x1f" & $width
        if sig == e.lastPaintSig:
          return
        stdout.write termio.SyncBegin()
        e.writeLiveContentRows()
        if bytes.len > 0:
          stdout.write bytes
        e.noteNoFooter()
        e.lastPaintSig = sig
        e.lastPaintedWidth = width
        stdout.write termio.SyncEnd()
        stdout.flushFile
        return
      refreshEditorWidth(editor[])
      let sig = "R\x1f" & $e.liveContentHasGap & "\x1f" & bytes &
        "\x1f" & editorSig(editor[]) & "\x1f" & e.pinnedEchoSig() &
        "\x1f" & $width
      if sig == e.lastPaintSig:
        return
      stdout.write termio.SyncBegin()
      let prevFooterRows = e.paintedFooterRows
      var vrows: seq[VolatileRow]
      for row in footerRowTexts(frame, width):
        vrows.add vrText(row)
      vrows.add vrEditor
      e.paintVolatileRegion(width, vrows, editor, footerRowsAboveEditor,
        e.liveContentRows, e.toolViewportRows,
        e.liveContentHasGap, e.toolViewportHasGap,
        e.toolViewportBannerRows,
        prevPaintedFooterRows = prevFooterRows,
        newViewportAlert = e.toolViewportAlert)
      if frame.kind == ffClear:
        e.noteNoFooter()
      else:
        e.noteFooterPaintedKeepRows(footerRowsAboveEditor)
      e.lastPaintSig = sig
      e.lastPaintedWidth = width
      stdout.write termio.SyncEnd()
      stdout.flushFile

proc repaintLiveContent*(frame: FooterFrame; inputRunning: bool;
                         editor: ptr minline.LineEditor;
                         termW = 0) {.gcsafe.} =
  if not engineOutputEnabled: return
  {.cast(gcsafe).}:
    defaultEngine.repaintLiveContent(frame, inputRunning, editor, termW)

proc liveContentRowCount*(e: TerminalEngine): int {.gcsafe.} =
  e.liveContentRows.len

proc liveContentRowCount*(): int {.gcsafe.} =
  ## Locked read: callers check this outside their own render critical
  ## section (the guiLoop spinner branch picks repaintLiveContent vs
  ## renderFooter from it) while render threads replace the seq under the
  ## same lock; an unlocked read races the seq header swap.
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      result = defaultEngine.liveContentRows.len

proc paintedFooterRowCount*(e: TerminalEngine): int {.gcsafe.} =
  e.paintedFooterRows

proc paintedFooterRowCount*(): int {.gcsafe.} =
  {.cast(gcsafe).}:
    defaultEngine.paintedFooterRows

proc noteFooterPainted*(footerRowsAboveEditor: int) {.gcsafe.} =
  ## Register the currently-painted footer height without repainting.
  ## Used by the prompt-only startup path, which paints the gap+prompt via
  ## raw bytes before the input thread is up, so the first walk-up still
  ## knows the reserved gap row is live chrome.
  {.cast(gcsafe).}:
    # Both note procs drop the tracked volatile-row model (freeing the
    # seq's strings), which the render threads copy under the terminal
    # write lock; the wizard's noteNoFooter runs on the input thread, so
    # the mutation itself must take the same lock (mirrors clearLiveContent
    # and updateToolViewportSymbol in the heap-corruption fix).
    termio.withTerminalWriteLock:
      defaultEngine.noteFooterPainted(footerRowsAboveEditor)

proc noteNoFooter*() {.gcsafe.} =
  ## Register that no footer rows are live chrome right now. Used by the
  ## modal wizard, which paints its field prompts flush at the cursor with
  ## none of the persistent prompt's reserved gap row; leaving the stale
  ## count in place makes the next transcript commit erase a scrollback row.
  {.cast(gcsafe).}:
    termio.withTerminalWriteLock:
      defaultEngine.noteNoFooter()

# Commit the transcript blob as real scrollback, with the one blank
# separator row owned here (see `appendTranscript` for the contract). The
# CLI always paints the welcome banner before the first commit, so the
# separator is unconditional. `flushWithPrevious` skips it for a blob
# that continues the item above it (a receipt joining the streamed
# answer it caps).
proc writeTranscriptItem(e: var TerminalEngine; transcript: string;
                         flushWithPrevious = false) =
  if transcript.len == 0: return
  if not flushWithPrevious:
    stdout.write "\r\n"
  stdout.write transcript
  stdout.write "\r\n"
  e.noteCommittedRows(transcript, separator = not flushWithPrevious)

proc repaintVolatileAfterCommit(e: var TerminalEngine;
                                edPtr: ptr minline.LineEditor;
                                footerBytes: string;
                                footerRowsAboveEditor: var int;
                                restoreEditor: bool;
                                reserveFooter: bool) =
  ## Second half of a transcript commit: the erase consumed the volatile
  ## region, the item is committed scrollback; now rebuild the live chrome
  ## below it. `edPtr` is nil (or restoreEditor false) when no editor is
  ## being restored (submit path, wizard).
  if not reserveFooter:
    # The commit's erase consumed the painted pinned rows and nothing
    # repaints them (wizard teardown); the desired set survives for the
    # next block paint to restore.
    e.paintedPinnedRows = @[]
    e.noteNoFooter()
    return
  let editing = edPtr != nil and restoreEditor
  if editing and footerRowsAboveEditor == 0 and footerBytes.len == 0:
    # Defensive: ffNone's rowsAboveEditor is 1 (the reserved gap). If a
    # caller still hands us 0, force the gap into both the bytes and the
    # row model so the next walk-up cannot leave a stray blank scrollback
    # row (the extra-line bug).
    stdout.write "\r\n"
    stdout.write "\x1b[1A"
    footerRowsAboveEditor = 1
  # The pinned queue is rebuilt directly below the committed item: every
  # append lands above the waiting prompts and the queue stays glued to
  # the bottom until its items run. `pinnedEchoBlockBytes` starts its
  # first row AT the cursor (after an item the trailing newline already
  # parked on the fresh row; the empty commit enters on the block top)
  # and parks below the queue where the footer bytes paint from.
  stdout.write e.pinnedEchoBlockBytes(
    try: termio.terminalWidth() except CatchableError: 0)
  if footerBytes.len > 0:
    # The row model and the emitted bytes must agree on the footer's
    # height: the bar+ticker bytes are exactly footerRowsAboveEditor rows
    # by construction (see `rowsAboveEditor`). If that invariant ever
    # breaks the walk-up lands on committed scrollback, so say so here
    # where the two numbers meet rather than at the erase.
    stdout.write footerBytes
    # One trailing advance past the footer's last row: the editor paints
    # on the row below it.
    stdout.write "\r\n"
  elif editing:
    # No footer to preserve (ffNone): the gap row the editor normally
    # sits below is the previous footer's volatile ticker row, and the
    # erase just consumed it. Paint one blank row so the prompt keeps
    # its one-row distance from the last committed item, matching the
    # bar+prompt `endTurn` gap.
    stdout.write "\r\n"
  if editing:
    edPtr[].renderRow = 0
    # Already inside SyncBegin at every call site: a nested 2026 frame
    # would emit a doubled ?2026l, which 2026-honoring terminals (foot,
    # ghostty) can batch/drop differently than the row model expects.
    stdout.write edPtr[].redrawBytes(synchronized = false)
    edPtr[].prevRowSpans = edPtr[].renderRowSpans()
    e.noteFooterPainted(footerRowsAboveEditor)
    # Do NOT sync the diff model here: the submit path clears the
    # editor buffer right after this repaint, and the next volatile
    # paint would compare its fresh editor rows against the stale spans
    # captured now and skip repainting them. The wiped model forces a
    # full rewrite of the chrome rows once, which is exactly what the
    # screen needs after a commit.
  elif footerBytes.len > 0:
    e.noteFooterPainted(max(1, footerRowsAboveEditor))
  else:
    e.noteNoFooter()

proc commitTranscriptItem(e: var TerminalEngine; transcript: string;
                          inputRunning: bool;
                          edPtr: ptr minline.LineEditor;
                          footerBytes: string;
                          footerRowsAboveEditor: int;
                          compactRowsAboveFooter: int;
                          restoreEditor: bool;
                          reserveFooter: bool;
                          flushWithPrevious = false;
                          clearEditor = false) =
  ## The single commit-repaint path for both anchored and floating state:
  ## walk from the cursor to the top of the volatile region, erase it,
  ## commit the item as scrollback, rebuild the chrome. One proc owns the
  ## geometry rules (full-region walk-up, no-footer gap row) so a rule
  ## change cannot land in only one of two near-identical copies.
  let editing = inputRunning and edPtr != nil
  if editing:
    # Probe BEFORE SyncBegin: the DSR reply must not be swallowed by a
    # terminal that buffers synchronized-output frames. The input thread
    # is parked across this commit (restoreEditor=false on submit), so
    # stdin is the controller's to query.
    terminaldbg.probeDetail("commit",
      max(0, e.walkUp(edPtr[]) + max(0, compactRowsAboveFooter)),
      editorRowsAboveCursor(edPtr[]), e.paintedFooterRows,
      e.toolViewportRows.len + e.viewportGapRows,
      e.liveContentRows.len + e.liveContentGapRows)
  stdout.write termio.SyncBegin()
  if editing:
    stdout.write "\r"
  let up =
    if editing:
      max(0, e.walkUp(edPtr[]) + max(0, compactRowsAboveFooter))
    else:
      # Floating (non-editing) commits must also consume registered footer
      # chrome: the resume-with-usage startup paint registers its bar rows
      # while no editor exists yet, and a commit that ignored them would
      # leave the bar stranded in scrollback as a duplicated line.
      e.paintedFooterRows + e.paintedPinnedRows.len +
        max(0, e.toolViewportRows.len + max(0, compactRowsAboveFooter))
  if up > 0:
    stdout.write "\x1b[" & $up & "A"
  stdout.write "\r\x1b[J"
  if clearEditor and editing:
    # The walk-up above read the editor's pre-submit geometry; only now,
    # with the volatile region erased, may the model drop it. A caller
    # resetting the editor before the commit makes `walkUp` count 0
    # editor rows while the terminal still shows the multi-row command:
    # the erase starts inside the editor and strands its top rows (and
    # the bar) above the committed echo as stale scrollback.
    edPtr[].clearEditorDraft()
    edPtr[].renderSuffix = ""
    edPtr[].renderSuffixCursor = false
    edPtr[].renderRow = 0
    edPtr[].echoRows = 0
    edPtr[].prevRowSpans = @[]
  e.toolViewportRows = @[]
  e.toolViewportAlert = false
  # The erase just consumed the volatile live-content rows (the streaming
  # partial this commit writes to scrollback). Clear them inside the same
  # write-lock critical section, not in the controller's later
  # `clearLiveContent` call: a guiLoop spinner repaint firing in that window
  # would read the stale row count and over-walk its own erase into the
  # just-committed scrollback above (erasing the echo/welcome lines).
  e.liveContentRows = @[]
  e.liveContentHasGap = false
  e.writeTranscriptItem(transcript, flushWithPrevious)
  let restoreTo = if editing: edPtr else: nil
  var newFooterRows = footerRowsAboveEditor
  e.repaintVolatileAfterCommit(restoreTo, footerBytes,
                               newFooterRows,
                               restoreEditor, reserveFooter)
  stdout.write termio.SyncEnd()
  stdout.flushFile

proc appendTranscript*(e: var TerminalEngine; transcriptBytes: string;
                       liveAnchored: bool;
                       inputRunning: bool;
                       editor: ptr minline.LineEditor;
                       oldFooter, newFooter: FooterFrame;
                       compactRowsAboveFooter = 0;
                       restoreEditor = true;
                       reserveFooter = true;
                       flushWithPrevious = false;
                       clearEditor = false) =
  ## Append transcript bytes as real scrollback while preserving or clearing
  ## the volatile footer. One blank row separates every pair of items, owned
  ## by one place: here. Before every item after the first, `\r\n` is
  ## prepended (one blank row); content is bare (trailing \r/\n trimmed
  ## before the write — append-only-safe) and terminated with a single `\r\n`
  ## so the cursor advances past it. The footer's ticker row is separate
  ## volatile breathing room below the last item, so the two never stack.
  termio.withTerminalWriteLock:
    let termW = try: termio.terminalWidth() except CatchableError: 0
    let footerBytes = newFooter.footerFrameBytes(termW)
    let footerRowsAboveEditor = newFooter.rowsAboveEditor(termW)
    let transcript = trimTrailingNewlines(transcriptBytes)
    if liveAnchored and editor == nil: return
    e.commitTranscriptItem(transcript, inputRunning, editor,
                           footerBytes, footerRowsAboveEditor,
                           compactRowsAboveFooter,
                           restoreEditor, reserveFooter, flushWithPrevious,
                           clearEditor)

proc prepareAssistantContentStart*(e: var TerminalEngine;
                                   inputRunning: bool;
                                   editor: ptr minline.LineEditor;
                                   oldFooter: FooterFrame;
                                   hadBufferedSubmit: bool;
                                   flush = true) =
  ## Clear volatile footer chrome so live assistant content can begin as
  ## ordinary transcript output. Walk-up is derived from live state.
  termio.withTerminalWriteLock:
    let termW = try: termio.terminalWidth() except CatchableError: 0
    if inputRunning and editor != nil:
      refreshEditorWidth(editor[])
      terminaldbg.probeErase("assistantContentStart", max(0, e.walkUp(editor[])))
      let up = max(0, e.walkUp(editor[]))
      stdout.write termio.SyncBegin()
      stdout.write "\r"
      if up > 0:
        stdout.write "\x1b[" & $up & "A"
      stdout.write "\x1b[J"
      if up > 0:
        # Park the physical cursor back on the editor's caret row. Every
        # volatile paint enters from there; one that enters from the erased
        # block top walks up `blockH - 1` from it and lands `physEd - 1`
        # rows above the block top when the editor holds a multi-row
        # buffered draft (history recall / typing during the turn): the
        # tail rows of the just-committed prompt echo get erased.
        stdout.write "\x1b[" & $up & "B"
      # Keep the painted-chrome count, drop the row contents: the next
      # paint rebuilds chrome + editor at this anchor, and a zero count
      # would fabricate a phantom growth scroll of the chrome rows. The
      # pinned rows' painted count stays for the same reason: the rebuild
      # rewrites the whole block ([live][pinned][chrome][editor]) in
      # place, and dropping their count made it anchor short and strand
      # blank rows above the queue.
      e.noteFooterPainted(e.paintedFooterRows)
      stdout.write termio.SyncEnd()
      if flush:
        stdout.flushFile
    elif oldFooter.kind != ffNone and not hadBufferedSubmit:
      stdout.write termio.SyncBegin()
      stdout.write oldFooter.footerFrameBytes(termW)
      e.noteNoFooter()
      stdout.write termio.SyncEnd()
      if flush:
        stdout.flushFile
    elif flush:
      stdout.flushFile

proc prepareAssistantContentStart*(inputRunning: bool;
                                   editor: ptr minline.LineEditor;
                                   oldFooter: FooterFrame;
                                   hadBufferedSubmit: bool;
                                   flush = true) =
  if not engineOutputEnabled: return
  defaultEngine.prepareAssistantContentStart(
    inputRunning, editor, oldFooter, hadBufferedSubmit, flush)

proc endTurn*(e: var TerminalEngine; inputRunning: bool;
              editor: ptr minline.LineEditor; oldFooter: FooterFrame;
              bytes: string) =
  ## Render the transition from running turn to idle prompt. The visual
  ## transition bytes are produced by the fat-prompt renderer; cursor
  ## geometry uses the engine's live footer state. The pinned queue is
  ## re-emitted below the walk-up erase (its rows were consumed like the
  ## rest of the volatile block) so the waiting prompts survive the
  ## transition; `bytes` then erases and repaints downward from below
  ## them, leaving the queue glued above the idle chrome.
  termio.withTerminalWriteLock:
    let termW = try: termio.terminalWidth() except CatchableError: 0
    stdout.write termio.SyncBegin()
    if inputRunning and editor != nil:
      refreshEditorWidth(editor[])
      let up = max(0, e.walkUp(editor[]))
      stdout.write "\r"
      if up > 0:
        stdout.write "\x1b[" & $up & "A"
      stdout.write e.pinnedEchoBlockBytes(termW)
    stdout.write bytes
    e.noteNoFooter()
    stdout.write termio.SyncEnd()
    stdout.flushFile

proc endTurn*(inputRunning: bool; editor: ptr minline.LineEditor;
              oldFooter: FooterFrame; bytes: string) =
  if not engineOutputEnabled: return
  defaultEngine.endTurn(inputRunning, editor, oldFooter, bytes)

proc appendTranscript*(transcriptBytes: string;
                       liveAnchored: bool;
                       inputRunning: bool;
                       editor: ptr minline.LineEditor;
                       oldFooter, newFooter: FooterFrame;
                       compactRowsAboveFooter = 0;
                       restoreEditor = true;
                       reserveFooter = true;
                       flushWithPrevious = false;
                       clearEditor = false) =
  if inWorkerThread():
    if transcriptBytes.len > 0:
      bridgePushEvent(currentInstanceBridge(), iekTranscript, transcriptBytes)
    return
  if not engineOutputEnabled:
    if headlessTranscriptHook != nil and transcriptBytes.len > 0:
      headlessTranscriptHook(transcriptBytes)
    return
  if mirrorTranscriptHook != nil and transcriptBytes.len > 0:
    mirrorTranscriptHook(transcriptBytes)
  defaultEngine.appendTranscript(
    transcriptBytes,
    liveAnchored,
    inputRunning,
    editor,
    oldFooter,
    newFooter,
    compactRowsAboveFooter,
    restoreEditor,
    reserveFooter,
    flushWithPrevious,
    clearEditor)
