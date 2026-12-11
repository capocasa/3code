## Terminal rendering for normal-terminal writes.
##
## This deliberately uses direct terminal operations, not a fullscreen diff.
## Scrollback content is appended once as ordinary terminal output; only the
## volatile fat-prompt region is cleared and repainted around those appends.

import std/[atomics, locks, os, osproc]
import std/terminal as stdterm
import minline
import ./syncoutput

when defined(posix):
  import posix
  import std/termios
else:
  import std/winlean

proc SyncBegin*(): string = syncoutput.SyncBegin()
proc SyncEnd*(): string = syncoutput.SyncEnd()

## Terminal write serialization lock.
##
## Invariant: a thread holding this lock must never join (or otherwise block
## on) a background thread that renders via `renderFooter` (spinner, barTick).
## Those threads need the lock to finish their current frame and exit, so
## joining them while holding it is a guaranteed deadlock: the holder waits
## for the render thread to exit, the render thread waits for the lock the
## holder holds. Any join of such a thread must go through
## `withTerminalLockDroppedForJoin`, which releases the lock around the join.
var terminalLock*: Lock
initLock(terminalLock)
var terminalLockDepth* {.threadvar.}: int

proc acquireTerminalWrite*() =
  ## Enter the single terminal-writer critical section. Reentrant so editor
  ## redraw callbacks can hold the frame while minline performs nested writes.
  if terminalLockDepth == 0:
    acquire terminalLock
  inc terminalLockDepth

proc tryAcquireTerminalWrite*(): bool =
  ## Non-blocking variant of `acquireTerminalWrite` for cross-thread
  ## readers that must never stall on the render path (the draft snapshot,
  ## which can also be driven from a signal-triggered cleanup). Returns
  ## false when the lock is held elsewhere; nothing is acquired then.
  if terminalLockDepth == 0:
    result = tryAcquire(terminalLock)
    if result:
      inc terminalLockDepth
  else:
    result = true
    inc terminalLockDepth

proc releaseTerminalWrite*() =
  ## Leave the terminal-writer critical section acquired by
  ## `acquireTerminalWrite`.
  if terminalLockDepth <= 0:
    return
  dec terminalLockDepth
  if terminalLockDepth == 0:
    release terminalLock

proc releaseTerminalWriteFully*(): int =
  ## Drop the terminal write lock completely regardless of reentrant depth,
  ## returning the depth so it can be restored by `restoreTerminalWriteDepth`.
  ## Used around `joinThread` of a render thread (spinner/barTick): those
  ## threads need the lock to finish their current frame and exit, so joining
  ## them while the caller holds the lock deadlocks (caller waits for the
  ## thread; thread waits for the lock the caller holds). Releasing fully
  ## around the join lets the render thread drain and exit. Returns 0 when
  ## the caller did not hold the lock (no restore needed).
  result = terminalLockDepth
  if result > 0:
    terminalLockDepth = 0
    release terminalLock

proc restoreTerminalWriteDepth*(depth: int) =
  ## Restore a terminal write lock depth previously dropped by
  ## `releaseTerminalWriteFully`. Re-acquires the underlying lock and resets
  ## the reentrant counter so the caller's later `releaseTerminalWrite`
  ## calls stay balanced.
  if depth <= 0: return
  acquire terminalLock
  terminalLockDepth = depth

template withTerminalLockDroppedForJoin*(joinStmt: untyped) =
  ## Run a `joinThread` of a terminal-rendering background thread
  ## (spinner/barTick) with the calling thread's terminal write lock
  ## temporarily fully released, restoring it afterward regardless of how
  ## the join resolves. Those threads need the lock to finish their current
  ## render frame and observe their stop flag; joining them while the caller
  ## holds the lock is a guaranteed deadlock (caller waits for the thread to
  ## exit; thread waits for the lock the caller holds). Scoping the drop
  ## around the join statement makes the restore mandatory by syntax, like
  ## a `withFile` block, so a future caller cannot forget to restore.
  let savedDepth = releaseTerminalWriteFully()
  try:
    joinStmt
  finally:
    restoreTerminalWriteDepth(savedDepth)

template withTerminalWriteLock*(body: untyped) =
  ## Serialize all terminal writes. Reentrant for helpers that compose other
  ## terminal operations within one render tick.
  acquireTerminalWrite()
  try:
    body
  finally:
    releaseTerminalWrite()

const StdoutFd = 1.cint
  ## The C runtime's stdout descriptor, which is what every write in this
  ## module and the renderer behind it goes through. Named instead of read
  ## from the stream so a handoff can name it after stdout was repointed.

var handoffTerminalFd: Atomic[int]
  ## The terminal descriptor a window-size query can still reach while
  ## `beginHandoffOutput` has stdout pointed at the handoff buffer, stored
  ## as fd + 1 so the zero-initialized global means "no handoff in flight".

proc terminalWidth*(): int =
  ## The width of the terminal 3code paints on, 0 when it cannot be read.
  ## While a handoff owns stdout (`beginHandoffOutput`), stdout is the
  ## scratch file that buffers our frames, and a regular file answers no
  ## window size; the handoff's saved terminal descriptor answers instead,
  ## so every row wrapped (and replayed) during the handoff is wrapped at
  ## the width the screen really has.
  when defined(posix):
    let handoffFd = handoffTerminalFd.load(moAcquire) - 1
    if handoffFd >= 0:
      let buffered = stdterm.terminalWidthIoctl([handoffFd])
      if buffered > 0: return buffered
  # The OS stdout handle - what the console answers - is untouched by the
  # CRT-level redirect, so the ordinary query keeps working.
  result = try: stdterm.terminalWidth() except CatchableError: 0

proc terminalHeight*(): int =
  ## The height of the terminal 3code paints on, 0 when it cannot be read.
  ## Reads the handoff's saved terminal descriptor while one owns stdout, for
  ## the same reason `terminalWidth` does: the buffer file answers nothing.
  when defined(posix):
    let handoffFd = handoffTerminalFd.load(moAcquire) - 1
    if handoffFd >= 0:
      let buffered = stdterm.terminalHeightIoctl([handoffFd])
      if buffered > 0: return buffered
  result = try: stdterm.terminalHeight() except CatchableError: 0

proc stdoutIsTty*(): bool =
  ## True when 3code paints on a terminal. While a handoff owns stdout that
  ## descriptor is the buffer file, not the tty 3code is still painting
  ## for, so the handoff answers for it.
  if handoffTerminalFd.load(moAcquire) > 0: return true
  stdterm.isatty(stdout)

proc refreshEditorWidth(ed: var minline.LineEditor) =
  let w = try: terminalWidth() except CatchableError: 0
  if w > 0:
    ed.width = w

proc syncWrite*(bytes: string) =
  ## Write one synchronized terminal update.
  withTerminalWriteLock:
    stdout.write SyncBegin()
    stdout.write bytes
    stdout.write SyncEnd()
    stdout.flushFile

proc writeRaw*(bytes: string) =
  ## Direct terminal write owned by the terminal renderer.
  withTerminalWriteLock:
    stdout.write bytes
    stdout.flushFile

when defined(posix):
  proc handoffOpen(path: string): cint =
    open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
  proc handoffDup(fd: cint): cint = dup(fd)
  proc handoffDup2(fd, onto: cint): cint = dup2(fd, onto)
  proc handoffClose(fd: cint) = discard close(fd)
  proc handoffHoldOsStdout() = discard
  proc handoffRestoreOsStdout() = discard
else:
  # The C runtime's own file calls: everything written through stdout goes
  # through the CRT descriptor table, while a child process starts from the
  # OS standard handles - which is exactly the split a handoff needs.
  const
    CrtWritable = 0x0001.cint
    CrtCreate = 0x0100.cint
    CrtTruncate = 0x0200.cint
  proc crtOpen(path: cstring; oflag, mode: cint): cint
    {.importc: "_open", header: "<io.h>".}
  proc crtDup(fd: cint): cint {.importc: "_dup", header: "<io.h>".}
  proc crtDup2(fd, onto: cint): cint {.importc: "_dup2", header: "<io.h>".}
  proc crtClose(fd: cint): cint {.importc: "_close", header: "<io.h>".}
  proc handoffOpen(path: string): cint =
    crtOpen(path.cstring, CrtWritable or CrtCreate or CrtTruncate, 0o600)
  proc handoffDup(fd: cint): cint = crtDup(fd)
  proc handoffDup2(fd, onto: cint): cint = crtDup2(fd, onto)
  proc handoffClose(fd: cint) = discard crtClose(fd)
  var handoffOsStdout: Handle
  proc handoffHoldOsStdout() =
    ## `_dup2` can repoint the OS stdout handle along with the CRT
    ## descriptor; the child must still inherit the console, so the OS handle
    ## goes back right after the redirect.
    handoffOsStdout = getStdHandle(STD_OUTPUT_HANDLE)
  proc handoffRestoreOsStdout() =
    discard setStdHandle(STD_OUTPUT_HANDLE, handoffOsStdout)

type HandoffOutput* = object
  ## The screen handed to a child process (an external editor). While one is
  ## in flight stdout points at a scratch file, so every byte any thread
  ## paints lands in the buffer instead of on the child's screen, and
  ## `finishHandoffOutput` replays them in order once the screen is ours
  ## again: the renderers' state model never saw a skipped frame, so the
  ## replay puts the screen exactly where the model already thinks it is.
  active*: bool
  savedFd*: cint
    ## The terminal's own descriptor, for the child to run with (posix) and
    ## for `finishHandoffOutput` to restore.
  fd: cint
  path: string

proc handoffScratchPath(): string =
  getTempDir() / ("3code-handoff-" & $getCurrentProcessId() & ".out")

proc beginHandoffOutput*(preBytes: string): HandoffOutput =
  ## Take the screen away from the renderer: write `preBytes` (the terminal
  ## modes the handoff switches off), flush the frame in flight, then point
  ## stdout at a scratch file. Run the child with `savedFd` (posix) and call
  ## `finishHandoffOutput` after it exits. `active` is false when the buffer
  ## cannot be set up, in which case the caller runs its child as before and
  ## the screen is left to the two of them.
  result = HandoffOutput(savedFd: -1, fd: -1)
  withTerminalWriteLock:
    if preBytes.len > 0:
      stdout.write preBytes
    stdout.flushFile
    let path = handoffScratchPath()
    let fd = handoffOpen(path)
    if fd < 0: return
    let saved = handoffDup(StdoutFd)
    if saved < 0:
      handoffClose(fd)
      removeFile(path)
      return
    handoffHoldOsStdout()
    if handoffDup2(fd, StdoutFd) < 0:
      handoffClose(fd)
      handoffClose(saved)
      removeFile(path)
      return
    handoffRestoreOsStdout()
    handoffTerminalFd.store(int(saved) + 1, moRelease)
    result = HandoffOutput(active: true, savedFd: saved, fd: fd, path: path)

proc finishHandoffOutput*(h: var HandoffOutput; postBytes: string) =
  ## Give stdout back to the terminal and replay everything the renderers
  ## painted while the child owned the screen, in order, as one write.
  ## `postBytes` (the modes the handoff switched off) follows the replay.
  if not h.active:
    if postBytes.len > 0: writeRaw(postBytes)
    return
  withTerminalWriteLock:
    # Everything still in the stream's own buffer belongs to the handoff.
    stdout.flushFile
    discard handoffDup2(h.savedFd, StdoutFd)
    handoffRestoreOsStdout()
    handoffClose(h.fd)
    handoffTerminalFd.store(0, moRelease)
    let buffered = try: readFile(h.path) except CatchableError: ""
    removeFile(h.path)
    handoffClose(h.savedFd)
    if buffered.len > 0:
      stdout.write buffered
    if postBytes.len > 0:
      stdout.write postBytes
    stdout.flushFile
    h = HandoffOutput(savedFd: -1, fd: -1)

proc ensureOutputProcessing*() =
  ## Own the tty's output discipline instead of inheriting it. A parent
  ## shell, multiplexer, or a previously crashed CLI can leave `OPOST`
  ## disabled, which disables `ONLCR` with it: every bare `\n` 3code
  ## writes then keeps the previous row's column, so wrapped output
  ## drifts right and becomes unreadable. Turn both back on before the
  ## first paint; every later termios restore hands that state back, so
  ## the shell the user returns to is readable too.
  when defined(posix):
    for f in [stdout, stdin]:
      let fd = f.getFileHandle()
      if not stdterm.isatty(f): continue
      var mode: Termios
      if fd.tcGetAttr(addr mode) != 0: continue
      let wanted = mode.c_oflag or Cflag(OPOST) or Cflag(ONLCR)
      if wanted == mode.c_oflag: continue
      var patched = mode
      patched.c_oflag = wanted
      discard fd.tcSetAttr(TCSANOW, addr patched)

var externalEditorHook*: proc(command: string): int {.gcsafe.}
  ## The interactive runtime's handoff: parks the input thread, returns
  ## stdin to cooked mode and runs the editor as the terminal's only
  ## reader. nil in headless and test contexts, where a plain shell run is
  ## all an editor needs.

proc editorCommand*(path: string): string =
  ## The shell command opening `path` in $VISUAL/$EDITOR (vi / notepad
  ## fallback). The editor string goes through the shell unquoted like git
  ## does, so `VISUAL="code -w"` reaches it as flags; a path with spaces in
  ## $VISUAL must be quoted by the user.
  let editor = getEnv("VISUAL", getEnv("EDITOR",
    when defined(windows): "notepad" else: "vi"))
  editor & " " & quoteShell(path)

proc runExternalEditor*(path: string): int =
  ## Open `path` in $VISUAL/$EDITOR and block until it exits; returns its
  ## exit status.
  let command = editorCommand(path)
  if externalEditorHook != nil:
    externalEditorHook(command)
  else:
    execShellCmd(command)

proc setSteadyCursor*() =
  ## Use a steady block cursor while 3code is active.
  writeRaw("\x1b[2 q")

proc restoreCursorStyle*() {.noconv.} =
  try:
    writeRaw("\x1b[0 q")
  except IOError:
    discard

proc beginEditorRedraw*(ed: var minline.LineEditor; ready: bool;
                        footerBarBytes: string;
                        footerRowsAboveEditor = 1) =
  ## Start an atomic live-editor redraw frame. The caller must finish with
  ## `finishEditorRedraw` after minline has emitted the editor bytes. The
  ## physical cursor is hidden for the whole session (the caret is drawn
  ## inside the editor rows), so no visibility toggling happens here.
  acquireTerminalWrite()
  refreshEditorWidth(ed)
  stdout.write SyncBegin()
  stdout.write "\r"
  ed.redrawWrappedExternally = true
  # `footerRowsAboveEditor` is the source of truth for reserved chrome above
  # the editor (gap-only prompt-only startup counts as 1 even with empty
  # footer bytes; bar/spinner add their rows). Do not key walk-up on byte
  # length alone — that ignored the startup gap and let later overwrites
  # land one row too high once a bar appeared.
  let footerRows = max(0, footerRowsAboveEditor)
  if footerRows > 0:
    let rows = ed.renderRow + footerRows
    if rows > 0:
      stdout.write "\x1b[" & $rows & "A"
  elif ready and ed.renderRow > 0:
    # A previously-painted multi-row editor sits above us: walk up to its
    # top row and redraw in place. Net cursor movement is zero (up N, then
    # the trailing newline steps back down N), so this never orphans a line.
    stdout.write "\x1b[" & $(ed.renderRow + 1) & "A"
  # Only advance to a fresh row when we had reserved chrome above us
  # (gap/bar, or a previously-walked-up editor). On the very first paint
  # with no reserved footer rows the editor is already on the current row
  # — a bare newline would strand the `❯ ` that `paintInitialPrompt`/a
  # finished wizard just wrote on a blank line. Redraw in place instead.
  stdout.write "\x1b[J"
  if footerBarBytes.len > 0:
    stdout.write footerBarBytes
  else:
    # Gap-only or bare editor: clear the current row. When footerRows > 0
    # the following \r\n leaves that blank as the reserved gap above the
    # editor (ffNone rowsAboveEditor == 1 with empty bytes).
    stdout.write "\r\x1b[2K"
  if footerBarBytes.len > 0 or footerRows > 0 or (ready and ed.renderRow > 0):
    stdout.write "\r\n"
  ed.renderRow = 0

proc finishEditorRedraw*() =
  ## Finish the live-editor redraw frame opened by `beginEditorRedraw`.
  try:
    stdout.write SyncEnd()
    stdout.flushFile()
  finally:
    releaseTerminalWrite()
