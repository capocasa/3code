## Reusable PTY expect helper for full-binary terminal tests.
##
## The helper starts a real process under a PTY, feeds all output through a
## ttty Grid, and records compact screen snapshots for debugging failures.
##
## Platform lifecycle: on POSIX the child is forked under a real PTY
## (openpty/login_tty/execv); on Windows it is spawned under the Windows
## Pseudo Console API (ConPTY: CreatePseudoConsole + a PROC_THREAD_ATTRIBUTE_
## PSEUDOCONSOLE attribute list + CreateProcessW). The `TtySession` record
## and the public expect*/send/resize/close API are identical across both;
## only the harness internals fork on `when defined(...)`.

import std/[os, re, strformat, strutils, monotimes, unicode, json]
when defined(macosx):
  # `stallSample`: the macOS-only thread-stack diagnosis for a stalled child.
  import std/osproc

proc epochTime(): float =
  ## Harness-relative clock only: all deadlines and frame offsets are monotonic.
  getMonoTime().ticks.float / 1_000_000_000.0
import ttty/grid
import frame_artifact
import stub_helpers
export frame_artifact

when defined(windows):
  import winlean
  # ConPTY and the PROC_THREAD_ATTRIBUTE list are not in Nim's winlean, so
  # declare them directly against kernel32 / the documented constants.
  type
    HPCON* = distinct Handle
    COORD* = object
      x*, y*: int16
    PROC_THREAD_ATTRIBUTE_LIST* = object
    SIZE_T* = uint
  const
    PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE* = 0x00020016'u32
    EXTENDED_STARTUPINFO_PRESENT* = 0x00080000'i32
    STILL_ACTIVE_DW* = 0x00000103'i32
  proc createPseudoConsole(size: COORD; hInput, hOutput: Handle;
      dwFlags: uint32; phPC: ptr HPCON): int32 {.stdcall,
      dynlib: "kernel32", importc: "CreatePseudoConsole".}
  proc resizePseudoConsole(hPC: HPCON; size: COORD): int32 {.stdcall,
      dynlib: "kernel32", importc: "ResizePseudoConsole".}
  proc closePseudoConsole(hPC: HPCON) {.stdcall,
      dynlib: "kernel32", importc: "ClosePseudoConsole".}
  proc initializeProcThreadAttributeList(
      lpAttributeList: pointer; dwAttributeCount: DWORD;
      dwFlags: DWORD; lpSize: ptr SIZE_T): WINBOOL {.stdcall,
      dynlib: "kernel32", importc: "InitializeProcThreadAttributeList".}
  proc deleteProcThreadAttributeList(lpAttributeList: pointer) {.stdcall,
      dynlib: "kernel32", importc: "DeleteProcThreadAttributeList".}
  proc updateProcThreadAttribute(lpAttributeList: pointer;
      dwFlags: DWORD; attribute: uint32; lpValue: pointer; cbSize: SIZE_T;
      lpPreviousValue: pointer; lpReturnSize: ptr SIZE_T): WINBOOL {.stdcall,
      dynlib: "kernel32", importc: "UpdateProcThreadAttribute".}
  type
    STARTUPINFOEX* = object
      startupInfo*: STARTUPINFO
      lpAttributeList*: pointer
  const
    PIPE_UNLIMITED_INSTANCES* = 255'i32
  var gIpcSessionSeq = 0
    ## Session ordinal for the per-session unique IPC pipe names.
else:
  import posix
  var gIpcSessionSeq = 0
    ## Same ordinal on POSIX: names the session-local fallback config.
  import posix/termios

# Platform-conditional fd-like type so the TtySession fields have one name
# across both branches: a POSIX file descriptor (cint) or a Windows HANDLE
# (int). 0 / invalid is the sentinel for "not set" on both.
when defined(windows):
  type FdLike* = Handle
  template fdValid(fd): bool = (fd).int != 0 and (fd).int != -1
else:
  type FdLike* = cint
  template fdValid(fd): bool = (fd).cint > 0

type
  EnvVar* = tuple[key, val: string]

  TtyFrame* = object
    ms*: int
    rows*: seq[string]
    changedRows*: seq[int]
    cursorRow*, cursorCol*: int
    cursorHidden*: bool
    visual*: VisualFrame

  TtySession* = ref object
    # The PTY/conduit handle and the child identifier. POSIX uses a single
    # PTY master fd + a Pid; Windows splits the ConPTY master into separate
    # read/write pipe handles and tracks the child via a process Handle. The
    # field names are kept constant so test bodies that reference them
    # (test_tty_functional's hardKill/discardClose, gated to POSIX) compile
    # on both; on Windows `masterFd` is the read side and `masterWriteFd`
    # the write side of the ConPTY's master pipe pair.
    masterFd*: FdLike
    when defined(windows):
      masterWriteFd*: Handle
      hpc*: HPCON
      hProcess*: Handle
      hThread*: Handle
      dwProcessId*: int32
    else:
      pid*: Pid
    grid*: Grid
    raw*: string
    frames*: seq[TtyFrame]
    checkpoints*: seq[VisualFrame]
    started*: float
    exited*: bool
    exitCode*: int
    keepHistory*: bool
    closed*: bool
    syncDepth*: int
    pendingFrame*: bool
    frameRecordingPaused*: bool
    lastOutputAt*: float
    rawConsumedLen*: int
    frameEventFd*: FdLike
    frameAckFd*: FdLike
    tickerCommandFd*: FdLike
    tickerAckFd*: FdLike
    apiContinueFd*: FdLike
    ## Bytes of an escape sequence cut off at the end of the last PTY
    ## read. ttty's CSI parser drops a truncated sequence and prints its
    ## tail as literal text when the rest arrives in the next chunk — xterm
    ## buffers and completes it. Hold the incomplete prefix here and
    ## prepend it to the next chunk so the grid always sees whole
    ## sequences (model-vs-physical desync class).
    pendingEsc*: string
    ## Cursor visibility as declared by the app's own DECSET/DECRST 25
    ## sequences. NOT a reliable idle signal on its own: beginTurn hides the
    ## cursor, but the streaming repaint and the input thread's keystroke
    ## redraw both re-show it while a turn is live (so buffered typing stays
    ## legible), so the caret sits on the ❯ prompt row mid-turn too.
    ## `turnIdle` (below) is the authoritative signal; this is the fallback
    ## used where the frame channel is inert (ConPTY).
    cursorShown*: bool
    debugLog*: string  ## the child's debug_log sink, when one was armed
    ## The app's own turn state, tracked from the `'b'`/`'i'` events it
    ## writes on the frame channel at `beginTurn` / turn end. The caret is
    ## shown on the prompt row during a running turn too (buffered typing
    ## stays visible), so `cursorShown` cannot distinguish idle from a
    ## quiet mid-turn; this can. Starts true (no turn yet). POSIX only:
    ## the frame channel is inert under ConPTY.
    turnIdle*: bool

const
  DefaultTtyCols* = 120
  DefaultTtyRows* = 40

# Clear the child's environment before re-seeding it. clearenv() is a
# glibc/BSD extension absent from macOS <stdlib.h> (undeclared -> compile
# error under Xcode), so delete each variable via Nim's portable delEnv.
proc clearEnv() =
  for key, val in envPairs():
    delEnv(key)

when defined(posix):
  # openpty and login_tty live in different headers across platforms:
  # openpty is in <pty.h> on glibc, <util.h> on macOS; login_tty is in
  # <utmp.h> on glibc (older glibc declared it in <pty.h>, but current
  # releases moved it), <util.h> on macOS. Import each symbol from its own
  # header so a single-platform header swap doesn't silently misdeclare the
  # other.
  proc openpty(masterFd, slaveFd: ptr cint; name: pointer; termp: pointer;
               winp: pointer): cint {.cdecl, importc: "openpty",
                                      header: (when defined(macosx): "<util.h>"
                                               else: "<pty.h>").}

  proc login_tty(fd: cint): cint {.cdecl, importc: "login_tty",
                                   header: (when defined(macosx): "<util.h>"
                                            else: "<utmp.h>").}

  var TIOCSWINSZ {.importc, header: "<sys/ioctl.h>".}: culong
  const SigWinch = 28.cint
  when defined(linux):
    proc syscall(number: clong): clong {.varargs, importc, header: "<unistd.h>".}
    var SYS_tgkill {.importc, header: "<sys/syscall.h>".}: clong

  proc statusCode(status: cint): int =
    let s = status.int
    if (s and 0x7f) == 0:
      (s shr 8) and 0xff
    elif (s and 0x7f) != 0x7f:
      128 + (s and 0x7f)
    else:
      s

proc argvArray(bin: string, args: openArray[string]): cstringArray =
  var argv = newSeq[string](args.len + 1)
  argv[0] = bin
  for i, arg in args:
    argv[i + 1] = arg
  allocCStringArray(argv)

proc currentRows(s: TtySession): seq[string] =
  for r in 0 ..< s.grid.rows.len:
    result.add rowText(s.grid, r)

proc rememberFrame(s: TtySession) =
  if not s.keepHistory:
    return
  let rows = s.currentRows()
  let visual = VisualFrame(id: $s.frames.len, width: s.grid.width,
    height: s.grid.height, cells: s.grid.rows, cursorRow: s.grid.row,
    cursorCol: s.grid.col, cursorHidden: s.grid.cursorHidden,
    pendingWrap: s.grid.pendingWrap)
  if s.frames.len > 0:
    var prev = s.frames[^1].visual
    prev.id = visual.id
    if firstDifference(prev, visual).len == 0:
      return

  var changed: seq[int]
  if s.frames.len == 0:
    for i in 0 ..< rows.len:
      changed.add i
  else:
    let prev = s.frames[^1].rows
    for i in 0 ..< max(prev.len, rows.len):
      let oldText = if i < prev.len: prev[i] else: ""
      let newText = if i < rows.len: rows[i] else: ""
      if oldText != newText or i >= s.frames[^1].visual.cells.len or
          i >= visual.cells.len or s.frames[^1].visual.cells[i] != visual.cells[i]:
        changed.add i

  s.frames.add TtyFrame(
    ms: int((epochTime() - s.started) * 1000.0),
    rows: rows,
    changedRows: changed,
    cursorRow: s.grid.row,
    cursorCol: s.grid.col,
    cursorHidden: s.grid.cursorHidden, visual: visual)

proc markFrameDirty(s: TtySession) =
  if not s.keepHistory:
    return
  s.pendingFrame = true
  s.lastOutputAt = epochTime()

proc flushFrame*(s: TtySession; force = false) =
  if not s.keepHistory or not s.pendingFrame:
    return
  if not force and s.syncDepth > 0:
    return
  s.rememberFrame()
  s.pendingFrame = false

proc stripCsiWithIntermediates(bytes: string): string =
  ## ttty's lightweight CSI parser does not consume intermediate bytes
  ## such as the space in DECSCUSR (`ESC[ q`) or private parameter
  ## prefixes `<`, `=`, `>` (kitty keyboard push/pop, modifyOtherKeys),
  ## which leaves trailing bytes as visible text. Strip those unsupported
  ## CSI forms before feeding the visual grid; raw bytes are still
  ## retained unchanged on the session.
  var i = 0
  while i < bytes.len:
    if bytes[i] == '\x1b' and i + 1 < bytes.len and bytes[i + 1] == '[':
      var j = i + 2
      var hasIntermediate = false
      while j < bytes.len and bytes[j] notin {'@'..'~'}:
        if bytes[j] in {' '..'/', '<', '=', '>'}:
          hasIntermediate = true
        inc j
      if j < bytes.len and hasIntermediate:
        i = j + 1
      else:
        let stop = if j < bytes.len: j + 1 else: bytes.len
        result.add bytes[i ..< stop]
        i = stop
    else:
      result.add bytes[i]
      inc i

const
  SyncBegin = "\x1b[?2026h"
  SyncEnd = "\x1b[?2026l"

proc splitIncompleteEscape*(bytes: string): tuple[complete, pending: string] =
  ## Split `bytes` into the prefix that ends on a whole escape sequence and
  ## a trailing incomplete one. A CSI sequence whose final byte has not
  ## arrived yet must not be fed to the grid: ttty's parser drops the
  ## truncated head and prints the tail as literal text when it arrives in
  ## the next chunk, while a real terminal buffers until the final byte.
  ## A lone trailing ESC is held too (its `[` may be the next chunk's first
  ## byte); anything after ESC that is not `[` is complete by definition.
  if bytes.len == 0:
    return
  var i = 0
  var cut = -1
  while i < bytes.len:
    if bytes[i] == '\x1b':
      if i + 1 >= bytes.len:
        cut = i
        break
      if bytes[i + 1] == '[':
        var j = i + 2
        # A private-marker `?` is part of the sequence; params are digits
        # and `;` (ttty's parser ignores other intermediates, but any byte
        # outside final range still means "not done").
        if j < bytes.len and bytes[j] == '?':
          inc j
        while j < bytes.len and bytes[j] notin {'@'..'~'}:
          inc j
        if j >= bytes.len:
          cut = i
          break
        i = j + 1
        continue
      # Non-CSI escape (OSC, SS3, ESC-key): ttty prints the payload as
      # text anyway; only a trailing lone ESC can extend.
      if i + 2 >= bytes.len and i + 1 < bytes.len:
        cut = i
        break
    inc i
  if cut >= 0:
    result.complete = bytes[0 ..< cut]
    result.pending = bytes[cut ..< bytes.len]
  else:
    result.complete = bytes

proc feedGridChunk*(s: TtySession; chunk: string) =
  ## Feed the grid incrementally, splitting on sync-burst boundaries so
  ## each SyncBegin..SyncEnd render is committed as its own frame with the
  ## grid in the state that burst produced. Feeding the whole chunk at once
  ## would snapshot the final grid for every intermediate SyncEnd, losing
  ## intermediate render states and causing boundary drift when the PTY
  ## delivers multiple bursts in one read(). Incomplete escape sequences
  ## at the chunk tail are buffered in `pendingEsc` and completed by the
  ## next chunk, mirroring a real terminal's escape parser.
  if chunk.len == 0:
    return
  s.raw.add chunk
  # Track cursor show/hide declarations: last one in the chunk wins.
  var scan = 0
  while true:
    let hideAt = chunk.find("\x1b[?25l", scan)
    let showAt = chunk.find("\x1b[?25h", scan)
    if hideAt < 0 and showAt < 0: break
    if hideAt >= 0 and (showAt < 0 or hideAt > showAt):
      s.cursorShown = false
      scan = hideAt + 6
    else:
      s.cursorShown = true
      scan = showAt + 6
  var text =
    if s.pendingEsc.len > 0:
      s.pendingEsc & chunk
    else:
      chunk
  let (bytes, pending) = splitIncompleteEscape(text)
  s.pendingEsc = pending
  var i = 0
  while i < bytes.len:
    let nextBegin = bytes.find(SyncBegin, i)
    let nextEnd = bytes.find(SyncEnd, i)
    if nextBegin < 0 and nextEnd < 0:
      s.grid.feed bytes[i ..< bytes.len].stripCsiWithIntermediates()
      s.markFrameDirty()
      break
    if nextBegin >= 0 and (nextEnd < 0 or nextBegin < nextEnd):
      if nextBegin > i:
        s.grid.feed bytes[i ..< nextBegin].stripCsiWithIntermediates()
        s.markFrameDirty()
      inc s.syncDepth
      i = nextBegin + SyncBegin.len
    else:
      s.grid.feed bytes[i ..< nextEnd].stripCsiWithIntermediates()
      s.markFrameDirty()
      if s.syncDepth > 0:
        dec s.syncDepth
        if s.syncDepth == 0:
          s.flushFrame()
      i = nextEnd + SyncEnd.len

when defined(windows):
  proc pipeBytesAvail(h: Handle): int32 =
    ## Non-blocking check for bytes available on an anonymous pipe read handle.
    ## WaitForSingleObject is unreliable on anonymous pipe handles (they are
    ## not waitable for read-readiness the way console/event handles are), so
    ## we poll with PeekNamedPipe instead — it returns immediately with the
    ## count of unread bytes, or 0 if nothing is ready.
    var avail: int32 = 0
    if peekNamedPipe(h, nil, 0, nil, addr avail, nil):
      return avail
    # PeekNamedPipe fails when the write end is closed (child exited) — treat
    # that as no bytes available; the exit poll picks up the exit separately.
    0

proc readPtyChunk(s: TtySession; waitMs: int): bool =
  when defined(windows):
    # Bounded wait loop: poll PeekNamedPipe for available bytes, sleeping in
    # small increments, never issuing a blocking readFile on an empty pipe
    # (which would hang until the write end closes). A dead child that stops
    # writing drains the poll budget and we return cleanly. The body runs at
    # least once even when waitMs=0 (pollOnce calls readPtyChunk(0) after it
    # has already confirmed bytes are available — a 0ms deadline must not
    # skip that read).
    let deadline = epochTime() + max(0, waitMs).float / 1000.0
    while true:
      let avail = pipeBytesAvail(s.masterFd)
      if avail > 0:
        var buf: array[4096, char]
        var got: int32 = 0
        let toRead = min(avail, buf.len.int32)
        if readFile(s.masterFd, addr buf[0], toRead, addr got, nil) != 0 and got > 0:
          var chunk = newString(got)
          copyMem(chunk[0].addr, buf[0].addr, got)
          s.feedGridChunk(chunk)
          return true
        return false
      if epochTime() >= deadline:
        return false
      sleep(1)
  else:
    var pfd: TPollfd
    pfd.fd = s.masterFd
    pfd.events = POLLIN
    let pr = poll(addr pfd, 1.Tnfds, max(0, waitMs).cint)
    if pr > 0 and (pfd.revents and (POLLIN or POLLHUP or POLLERR)) != 0:
      var buf: array[4096, char]
      let n = posix.read(s.masterFd, addr buf[0], buf.len)
      if n > 0:
        var chunk = newString(n)
        copyMem(chunk[0].addr, buf[0].addr, n)
        s.feedGridChunk(chunk)
        return true

proc childExited(s: TtySession): bool =
  ## Non-blocking exit check. POSIX: waitpid(WNOHANG). Windows:
  ## GetExitCodeProcess (STILL_ACTIVE means not exited). Returns true and
  ## sets s.exitCode/s.exited when the child has exited.
  when defined(windows):
    var code: int32 = 0
    if getExitCodeProcess(s.hProcess, code) != 0 and code != STILL_ACTIVE_DW:
      s.exitCode = code.int
      s.exited = true
      s.flushFrame(force = true)
      return true
    false
  else:
    var status: cint = 0
    let waited = waitpid(s.pid, status, WNOHANG)
    if waited == s.pid:
      s.exited = true
      s.exitCode = statusCode(status)
      s.flushFrame(force = true)
      true
    else:
      false

proc pollOnce*(s: TtySession, waitMs: int; recordIdleFrame = true): bool =
  if s.closed:
    return false

  when defined(windows):
    # Anonymous pipe handles are not waitable for read-readiness, so we poll
    # both the ConPTY output and the frame-event pipe with PeekNamedPipe,
    # sleeping in small increments until the waitMs budget is spent. The
    # frame-event branch mirrors the POSIX path: drain pending PTY bytes,
    # force a frame commit, ack the child, then fall through to exit check.
    let deadline = epochTime() + max(0, waitMs).float / 1000.0
    var sawMaster = false
    var sawFrame = false
    # At least one availability check even when waitMs=0: POSIX poll(0)
    # reports already-ready fds and so must this path — waitForFileContent
    # style pumps drain(0) exactly to service a pending frame ack.
    while not (sawMaster or sawFrame):
      if pipeBytesAvail(s.masterFd) > 0:
        sawMaster = true
      elif s.frameEventFd.int != 0 and s.frameEventFd.int != -1 and
          pipeBytesAvail(s.frameEventFd) > 0:
        sawFrame = true
      elif epochTime() >= deadline:
        break
      else:
        sleep(1)
    if sawMaster:
      result = s.readPtyChunk(0) or result
      # Same conhost-cycle quiet window as the frame-event branch below,
      # for commits that carry no frame event (tool folds, transcript
      # appends): merge a split child write into the chunk that flushes
      # it. Bounded so a continuous byte stream cannot stretch a drain.
      var masterQuiet = epochTime() + 0.040
      let masterStop = epochTime() + 0.060
      while epochTime() < masterQuiet and epochTime() < masterStop:
        if s.readPtyChunk(5):
          masterQuiet = epochTime() + 0.040
    if sawFrame:
      var buf: array[256, char]
      var got: int32 = 0
      discard readFile(s.frameEventFd, addr buf[0], buf.len.int32, addr got, nil)
      # Child exited: frame event pipe is closed, fall through to the exit
      # check below rather than returning early.
      if got > 0:
        # One event byte per child emit (the child blocks on the ack
        # between writes). 'f' is a render boundary (flush a frame);
        # 'b'/'i' are turn-state only and must NOT add a frame, or every
        # golden frame sequence gains spurious frames.
        var sawFrameByte = false
        for i in 0 ..< got:
          case buf[i]
          of 'i': s.turnIdle = true
          of 'b': s.turnIdle = false
          else: sawFrameByte = true
        # Let the pseudoconsole host finish relaying the burst before the
        # frame commits: its render cycle splits a child write across
        # deliveries, and a frame flushed between the halves records a
        # broken row (half a card line, the rest delivered after a tick
        # repaint moved the cursor) that no later frame can repair. One
        # conhost render cycle of quiet is the divider; bytes arriving
        # inside the window extend it.
        var quietUntil = epochTime() + 0.040
        while epochTime() < quietUntil:
          if s.readPtyChunk(5):
            quietUntil = epochTime() + 0.040
        if sawFrameByte:
          s.flushFrame(force = true)
        # Ack every received byte: the child blocks on one ack per emit,
        # and the 'f' (main thread) and 'b'/'i' (turn boundaries) writers
        # are concurrent, so more than one byte can be pending.
        if s.frameAckFd.int != 0 and s.frameAckFd.int != -1:
          for i in 0 ..< got:
            var ch = 'a'
            var written: int32 = 0
            discard writeFile(s.frameAckFd, addr ch, 1, addr written, nil)
        result = true
    if not result and recordIdleFrame:
      s.flushFrame()
    discard s.childExited()
  else:
    var pfds: array[2, TPollfd]
    pfds[0].fd = s.masterFd
    pfds[0].events = POLLIN
    var pollCount = 1.Tnfds
    if s.frameEventFd > 0:
      pfds[1].fd = s.frameEventFd
      pfds[1].events = POLLIN
      pollCount = 2.Tnfds
    let pr = poll(addr pfds[0], pollCount, max(0, waitMs).cint)
    if pr > 0 and (pfds[0].revents and (POLLIN or POLLHUP or POLLERR)) != 0:
      result = s.readPtyChunk(0) or result
    if pr > 0 and pollCount == 2.Tnfds and
        (pfds[1].revents and (POLLIN or POLLHUP or POLLERR)) != 0:
      var buf: array[256, char]
      let n = posix.read(s.frameEventFd, addr buf[0], buf.len)
      # Child exited: frame event pipe is closed, no point draining. Fall
      # through to the waitpid below rather than returning early, so the exit
      # is reaped and `s.exited` is set (an early return here skips reaping
      # and leaves a zombie the caller never observes).
      if n > 0:
        # A read carries one event byte per child emit (the child blocks on
        # the ack between writes). `'f'` is a render boundary (flush a
        # frame); `'b'`/`'i'` are turn-state only and must NOT add a frame,
        # or every golden frame sequence would gain spurious frames.
        var sawFrame = false
        for i in 0 ..< n:
          case buf[i]
          of 'i': s.turnIdle = true
          of 'b': s.turnIdle = false
          else: sawFrame = true
        while s.readPtyChunk(5):
          discard
        if sawFrame:
          s.flushFrame(force = true)
        if s.frameAckFd > 0:
          for i in 0 ..< n:
            var ch = 'a'
            discard posix.write(s.frameAckFd, addr ch, 1)
        result = true
    elif not result and recordIdleFrame:
      s.flushFrame()
    discard s.childExited()

proc freshRaw*(s: TtySession): string =
  ## Raw bytes that arrived since the last successful `expect` match: the
  ## tail of `s.raw` past `rawConsumedLen`. This lets repeated flows match
  ## text that re-appears each iteration (e.g. wizard prompts in a stress
  ## loop) without latching onto stale bytes from a previous iteration.
  if s.rawConsumedLen >= s.raw.len:
    ""
  else:
    s.raw[s.rawConsumedLen ..< s.raw.len]

proc advanceRawMark*(s: TtySession) =
  s.rawConsumedLen = s.raw.len

proc waitForOutput*(s: TtySession; timeoutMs = 5000; recordFrame = true): bool =
  ## Block until the child produces new output (PTY bytes or a frame event),
  ## or the timeout/deadline hits. This is the deterministic sync primitive:
  ## instead of polling on wall-clock, we wait for the child to actually emit
  ## something. PTY byte arrival is the ground-truth signal that the child
  ## rendered new state; frame events are an additional explicit sync point
  ## the child can emit at boundaries with no visible output.
  ##
  ## `pollOnce` watches both fds: the PTY master fd (bytes the child wrote)
  ## and the frame-event fd (explicit sync signal). Either one wakes us.
  ## Returns false on timeout or child exit. `recordFrame` is retained for
  ## source compatibility; diagnostic capture is always continuous.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  let wasPaused = s.frameRecordingPaused
  if not recordFrame:
    s.frameRecordingPaused = true
  while epochTime() < deadline and not s.exited:
    if s.pollOnce(min(200, max(1, int((deadline - epochTime()) * 1000))),
                  recordIdleFrame = true):
      if not recordFrame:
        s.frameRecordingPaused = wasPaused
      return true
  if not recordFrame:
    s.frameRecordingPaused = wasPaused
  false

proc waitForQuiet*(s: TtySession; quietMs = 120; capMs = 3000;
                     recordFrame = false) =
  ## Block until the child has emitted no PTY bytes for a full `quietMs`
  ## window (or `capMs` elapses as a dead-child safety net). This is the
  ## send-safety primitive: `expect` can match a prompt in the raw stream
  ## while the child's redraw of that same prompt is still in flight, so a
  ## fixed short drain is not enough to guarantee the terminal is settled.
  ## Waiting for a quiet window means a following `send` never types into
  ## an in-flight repaint (which would echo keys at the wrong row, or
  ## before a hidden-input field engaged its mask). Cap expiry is a failure,
  ## not evidence of readiness. Prefer waitUntil for semantic readiness.
  let wasPaused = s.frameRecordingPaused
  if not recordFrame:
    s.frameRecordingPaused = true
  let cap = epochTime() + capMs.float / 1000.0
  var quietStart = epochTime()
  while epochTime() < cap and not s.exited:
    if s.pollOnce(10, recordIdleFrame = true):
      quietStart = epochTime()  # output arrived; restart the quiet window
    elif (epochTime() - quietStart) * 1000.0 >= quietMs.float:
      s.frameRecordingPaused = wasPaused
      s.flushFrame(force = true)
      return
  s.frameRecordingPaused = wasPaused
  doAssert s.exited, "waitForQuiet: quiet window not reached within capMs=" & $capMs
  if recordFrame:
    s.flushFrame(force = true)

proc drain*(s: TtySession; settleMs = 20; recordFrame = true) =
  ## Capture any bytes currently ready on the PTY. When `recordFrame` is true,
  ## every SyncEnd-wrapped render is committed as its own frame as it arrives,
  ## so the frame sequence is the child's deterministic sequence of sync-wrapped
  ## renders regardless of how the settle loop's poll timing slices the bytes.
  ## (Suppressing these commits and force-flushing one merged frame instead meant
  ## a render arriving *during* a drain got folded in while the same render
  ## arriving *between* drains became its own frame — same content, different
  ## partitioning, flaky golden comparison.) The trailing force-flush catches any
  ## pending state not closed by a SyncEnd. `recordFrame` is retained for
  ## compatibility but never suppresses diagnostic capture.
  let wasPaused = s.frameRecordingPaused
  if not recordFrame:
    s.frameRecordingPaused = true
  let deadline = epochTime() + settleMs.float / 1000.0
  while epochTime() < deadline and not s.exited:
    discard s.pollOnce(1, true)
  discard s.pollOnce(0, false)
  s.frameRecordingPaused = wasPaused
  s.flushFrame(force = true)

proc resize*(s: TtySession; cols, rows: int): bool {.discardable.} =
  ## Resize the PTY and send SIGWINCH to the child. POSIX only.
  s.flushFrame(force = true)
  s.grid.width = max(1, cols)
  s.grid.height = max(1, rows)
  # Real terminals clamp the cursor into the new viewport on a height change
  # (and scroll content up to keep the cursor in view). The ttty grid only
  # stores width/height and leaves the cursor row untouched, so without this
  # clamp the child's next relative repaint walks up from a row that has been
  # left below the visible area — the same "wall of chrome" bug a real
  # terminal avoids by repositioning the cursor. Mirror that here.
  if s.grid.row >= s.grid.height:
    s.grid.row = max(0, s.grid.height - 1)
  if s.grid.col >= s.grid.width:
    s.grid.col = max(0, s.grid.width - 1)
  s.markFrameDirty()
  when defined(windows):
    # ResizePseudoConsole replaces the TIOCSWINSZ ioctl; ConPTY signals the
    # size change to the child internally (no SIGWINCH equivalent needed).
    result = resizePseudoConsole(s.hpc,
        COORD(x: cols.int16, y: rows.int16)) == 0
  else:
    var ws = IOctl_WinSize(ws_row: rows.cushort, ws_col: cols.cushort,
                           ws_xpixel: 0, ws_ypixel: 0)
    result = ioctl(s.masterFd, TIOCSWINSZ, addr ws) == 0
    if result and s.pid > 0 and not s.exited:
      discard kill(s.pid, SigWinch)

proc resizeMainThread*(s: TtySession; cols, rows: int): bool {.discardable.} =
  ## Resize the PTY and send SIGWINCH to the child's main thread. Linux-only
  ## tests use this to reproduce API reads interrupted by terminal resize.
  result = s.resize(cols, rows)
  when defined(linux):
    if result and s.pid > 0 and not s.exited:
      discard syscall(SYS_tgkill, s.pid, s.pid, SigWinch)

proc sessionConfigFile(args: seq[string]; env: openArray[EnvVar]): string =
  ## The config file the spawned child will read: a `-c/--config` argument
  ## when given, else `<XDG_CONFIG_HOME>/3code/config` from the child env.
  ## The harness merges the [test] channel keys into that file (the old
  ## old env-var channel); a test that redirects neither gets a
  ## session-local config injected via -c so the real user config is never
  ## touched.
  var i = 0
  while i < args.len:
    if args[i] in ["-c", "--config"] and i + 1 < args.len:
      return absolutePath(args[i + 1])
    if args[i].startsWith("--config="):
      return absolutePath(args[i][9 ..^ 1])
    inc i
  for item in env:
    if item.key == "XDG_CONFIG_HOME" and item.val.len > 0:
      return item.val / "3code" / "config"
  ""

proc newTtySession*(bin: string; args: openArray[string] = [];
                    cwd = ""; env: openArray[EnvVar] = [];
                    conf: openArray[ConfPair] = [];
                    cols = DefaultTtyCols; rows = DefaultTtyRows;
                    keepHistory = true; slaveNoOpost = false): TtySession =
  ## Start `bin` under a real PTY (POSIX) or Pseudo Console (Windows) with an
  ## isolated environment.
  ##
  ## `env` is the complete child environment, except TERM is defaulted to
  ## xterm-256color when not provided. Pass an absolute `bin` path unless the
  ## supplied env intentionally includes PATH for execv callers. Entries
  ## whose key carries a section prefix — `test.stub_responses`,
  ## `settings.debug_log`, `plugins.sync_ms` — are NOT environment: they
  ## merge into the child's config file (the former env-var knobs
  ## travel this way now).
  ##
  ## `conf` is the same mechanism for callers that prefer it explicitly.
  inc gIpcSessionSeq
  var envVars: seq[EnvVar] = @[]
  var testConf: seq[ConfPair] = @conf
  var settingsConf: seq[ConfPair] = @[]
  var pluginsConf: seq[ConfPair] = @[]
  for item in env:
    # A dotted key with an empty value means unset (the env-list
    # semantics these entries came from); the config schema rejects
    # empty values, so skip them. Plain env vars may legitimately be "".
    if item.val == "" and item.key.find('.') >= 0:
      continue
    if item.key.startsWith("test."):
      testConf.add (item.key[5 ..^ 1], item.val)
    elif item.key.startsWith("settings."):
      settingsConf.add (item.key[9 ..^ 1], item.val)
    elif item.key.startsWith("plugins."):
      pluginsConf.add (item.key[8 ..^ 1], item.val)
    else:
      envVars.add item
  # TTY_EXPECT_DEBUG_LOG: arm the child's own trace sink (its `debugOut`
  # lines, `--debug`) for every session; a failure dump then carries the
  # trace tail next to the frames and the stall sample. Through the env,
  # not the config: a config carrying the key would make a first-run
  # session (no config anywhere) look configured.
  var debugLogPath = ""
  if getEnv("TTY_EXPECT_DEBUG_LOG") != "":
    # Unique per test process: getTempDir is shared across the parallel
    # test binaries and O_APPEND mixes two apps' logs into one tail.
    debugLogPath = getTempDir() / ("tty_expect_debug_" & $getCurrentProcessId() &
      "_" & $gIpcSessionSeq & ".log")
    envVars.add ("THREECODE_DEBUG_LOG", debugLogPath)
  var childArgs: seq[string] = @args
  if debugLogPath.len > 0 and
      (childArgs.len == 0 or childArgs[0] notin ["a", "attach", "d", "detach",
        "o", "orchestrator", "p", "provider", "sb", "box", "sandbox", "wall",
        "setup", "unsetup"]):
    childArgs.add "--debug"  # the trace itself is gated on this flag
  var cfgPath = sessionConfigFile(childArgs, envVars)
  if cfgPath == "":
    # Neither -c nor an XDG redirect: never touch the real user config —
    # spin a session-local one carrying only the [test] channel and pass
    # it via -c (appended: `--headless`/`--gui` must stay the first arg).
    cfgPath = tempDir() / "3code-tty-conf" /
      ($getCurrentProcessId() & "-" & $gIpcSessionSeq) / "config"
    childArgs.add @["-c", cfgPath]
  when defined(windows):
    # Five IPC pipes mirroring the POSIX pipe pairs, as NAMED pipes:
    #   frame            : child writes 'f' to signal a render boundary
    #   ack              : parent acks each frame event
    #   tick             : parent drives one spinner frame
    #   tickack          : child acks a spinner frame
    #   apic             : parent releases a blocked stub response
    # The child-side handlers in src/ (emitTestFrameEvent and friends)
    # connect to these by the pipe NAMES in the env vars below. Anonymous
    # pipes cannot bridge the spawn: bInheritHandles=TRUE kills a
    # pseudoconsole child outright on Win11 26100 (exit 3, handle list or
    # not - reproduced on beck), and FALSE inherits nothing, so there is no
    # way to hand over anonymous ends. A named pipe server end stays in this
    # process, the child opens \\.\pipe\... by name, and both sides block
    # on the handshake, pacing the child's renders the same way the POSIX
    # path does.
    inc gIpcSessionSeq
    proc makeIpcPipe(name: string; childWrites: bool): Handle =
      ## Server end held here: inbound (child writes) for child->parent
      ## channels, outbound for parent->child channels. One server instance;
      ## the child's CreateFile connects to the listening instance as soon
      ## as it runs. Before that, PeekNamedPipe fails (PIPE_LISTENING) and
      ## the harness's existing availability checks read that as no bytes.
      let access = (if childWrites: PIPE_ACCESS_INBOUND
                    else: PIPE_ACCESS_OUTBOUND)
      # dwPipeMode 0 = byte-type/byte-read/wait, the pipe equivalent of the
      # POSIX anonymous pipes the handshake was designed around.
      result = createNamedPipe(newWideCString(name), access,
          0'i32, PIPE_UNLIMITED_INSTANCES, 0, 0, 0, nil)
      doAssert result != INVALID_HANDLE_VALUE,
        "CreateNamedPipe failed: " & $getLastError()
    let pfx = "\\\\.\\pipe\\threecode-tty-" & $getCurrentProcessId() & "-" &
      $gIpcSessionSeq & "-"
    let frameName = pfx & "frame"
    let ackName = pfx & "ack"
    let tickName = pfx & "tick"
    let tickackName = pfx & "tickack"
    let apicName = pfx & "apic"

    # Create the ConPTY pipes non-inheritable (bInheritHandle=0): the child is
    # spawned with bInheritHandles=FALSE, and CreatePseudoConsole duplicates
    # these handles into the conhost itself, so neither end needs to be
    # inheritable. This matches the proven conpty_smoke and avoids a subtle
    # failure where inheritable slave ends produce no captured output.
    var pttyInRead, pttyInWrite, pttyOutRead, pttyOutWrite: Handle
    var sa = SECURITY_ATTRIBUTES(nLength: sizeof(SECURITY_ATTRIBUTES).int32,
                                 bInheritHandle: 0)
    doAssert createPipe(pttyInRead, pttyInWrite, sa, 0) != 0
    doAssert createPipe(pttyOutRead, pttyOutWrite, sa, 0) != 0
    # The ConPTY master side keeps pttyInWrite (to send input to the child)
    # and pttyOutRead (to read child output); the slave ends (pttyInRead,
    # pttyOutWrite) are handed to the pseudoconsole.

    var hpc: HPCON
    doAssert createPseudoConsole(
        COORD(x: cols.int16, y: rows.int16),
        pttyInRead, pttyOutWrite, 0, addr hpc) == 0
    # Close the PTY-slave ends now: CreatePseudoConsole duplicates them into
    # the conhost, so our copies are unneeded. Closing them here lets a read
    # on the master (pttyOutRead) see EOF when the conhost exits, and matches
    # the canonical CreatePseudoConsole sample.
    discard closeHandle(pttyInRead)
    discard closeHandle(pttyOutWrite)

    let frameEventFd = makeIpcPipe(frameName, childWrites = true)
    let frameAckFd = makeIpcPipe(ackName, childWrites = false)
    let tickerCommandFd = makeIpcPipe(tickName, childWrites = false)
    let tickerAckFd = makeIpcPipe(tickackName, childWrites = true)
    let apiContinueFd = makeIpcPipe(apicName, childWrites = false)

    result = TtySession(
      masterFd: pttyOutRead,
      masterWriteFd: pttyInWrite,
      hpc: hpc,
      grid: newGrid(),
      started: epochTime(),
      keepHistory: keepHistory,
      cursorShown: true,
      turnIdle: true,
      exitCode: -1,
      frameEventFd: frameEventFd,
      frameAckFd: frameAckFd,
      tickerCommandFd: tickerCommandFd,
      tickerAckFd: tickerAckFd,
      apiContinueFd: apiContinueFd)
    result.debugLog = debugLogPath

    # The ConPTY is created at cols x rows above, but the grid still has
    # newGrid()'s default size; without this the model parses 120-col
    # output on a narrower grid and every absolute move / long-row paint
    # wraps to the wrong cells (selection attributes silently lost).
    # The POSIX branch does the same via result.resize below.
    discard result.resize(cols, rows)

    # Build the STARTUPINFOEX with a PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE
    # attribute so CreateProcess attaches the child to this pseudoconsole.
    var attrSize: SIZE_T = 0
    discard initializeProcThreadAttributeList(nil, 1, 0, addr attrSize)
    var attrList = cast[pointer](alloc0(attrSize))
    doAssert initializeProcThreadAttributeList(attrList, 1, 0, addr attrSize) != 0
    doAssert updateProcThreadAttribute(attrList, 0,
        PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, cast[pointer](hpc.Handle),
        sizeof(HPCON).SIZE_T, nil, nil) != 0

    # STARTF_USESTDHANDLES with all three std handles set to INVALID_HANDLE_VALUE
    # is REQUIRED for a ConPTY child. Without it the child inherits the parent's
    # *console* handles (console handles bypass bInheritHandles=FALSE), so its
    # stdout writes land on the parent's console instead of the pseudoconsole —
    # the conhost then only relays its own init bytes, never the child's output.
    # Setting the std handles invalid forces the child to attach to the
    # pseudoconsole, and the conhost relays the child's stdout to our pipe.
    const STARTF_USESTDHANDLES = 0x100'i32
    var si = STARTUPINFOEX(startupInfo: STARTUPINFO(
        cb: sizeof(STARTUPINFOEX).int32,
        dwFlags: STARTF_USESTDHANDLES,
        hStdInput: Handle(-1), hStdOutput: Handle(-1), hStdError: Handle(-1)))
    si.lpAttributeList = attrList
    # The child's environment: re-seed from `env` (TERM defaulted), plus the
    # IPC pipe handles as integers. The child reads these to find its pipes.
    # Unlike the POSIX fork path (which wipes the parent env then re-seeds),
    # the Windows child needs the parent's system variables for DLL
    # resolution — without SystemRoot/windir the loader cannot find system
    # DLLs and the child dies with STATUS_DLL_INIT_FAILED (0xC0000142).
    # Start from the caller's `env` (test isolation), then inherit any
    # system vars that DLL resolution or the runtime needs if the caller
    # did not override them.
    # An empty `env` means "inherit the parent environment entirely" — leave
    # envBlock empty so createProcessW gets a NULL lpEnvironment (and the
    # IPC FD vars are skipped). Otherwise build a double-null-terminated
    # UTF-16 block from `env` plus inherited system vars and the IPC FDs.
    var envBlock = ""
    if envVars.len > 0:
      var hasTerm = false
      for item in envVars:
        if item.key == "TERM":
          hasTerm = true
        envBlock.add item.key & "=" & item.val & "\0"
      if not hasTerm:
        envBlock.add "TERM=xterm-256color\0"
      # Inherit critical Windows system vars the loader/runtime depend on.
      # These are safe to carry (they identify the OS install, not test state);
      # the test's own isolation uses XDG_DATA_HOME etc., not these.
      for sysKey in ["SystemRoot", "windir", "TEMP", "TMP", "COMSPEC",
                     "PATHEXT", "APPDATA", "LOCALAPPDATA", "PROGRAMDATA",
                     "USERPROFILE"]:
        var present = false
        for item in envVars:
          if item.key.cmpIgnoreCase(sysKey) == 0:
            present = true
            break
        if not present:
          let sysVal = getEnv(sysKey)
          if sysVal.len > 0:
            envBlock.add sysKey & "=" & sysVal & "\0"
      # PATH must be present for the child to resolve DLLs via the standard
      # search path; inherit it unless the caller explicitly set one.
      var hasPath = false
      for item in envVars:
        if item.key.cmpIgnoreCase("PATH") == 0:
          hasPath = true
          break
      if not hasPath and getEnv("PATH").len > 0:
        envBlock.add "PATH=" & getEnv("PATH") & "\0"
      envBlock.add "\0"

    # The IPC channel ids (pipe names here, fd numbers on POSIX) reach the
    # child through the [test] config section, not the environment.
    testConf.add ("frame_fd", frameName)
    testConf.add ("frame_ack_fd", ackName)
    testConf.add ("ticker_fd", tickName)
    testConf.add ("ticker_ack_fd", tickackName)
    testConf.add ("api_continue_fd", apicName)
    mergeChildConf(cfgPath, test = testConf,
                   settings = settingsConf, plugins = pluginsConf)

    var pi: PROCESS_INFORMATION
    # Pass lpApplicationName=NULL and put the full program path as the first
    # token of lpCommandLine, matching the canonical CreatePseudoConsole
    # sample. Passing a non-NULL lpApplicationName alongside the pseudoconsole
    # attribute leaves the child's stdout attached but unrelayed by conhost
    # (the harness saw only conhost mode-set bytes, never the child's own
    # output); NULL + cmdline-only makes conhost relay the child's stdout.
    var cmd = bin.quoteShell()
    for a in childArgs:
      cmd.add " " & a.quoteShell()
    let cmdW = newWideCString(cmd)
    # Keep the wide objects alive across the createProcessW call.
    let appW: WideCString = nil
    # An empty env block means "inherit the parent's environment entirely"
    # (lpEnvironment = NULL): pass no env pointer and drop the
    # CREATE_UNICODE_ENVIRONMENT flag. This is also the cleanest test of
    # whether a constructed env block is the cause of a 0xC0000142 child.
    var envPtr: WideCString = nil
    var envObj: WideCStringObj
    var createFlags = EXTENDED_STARTUPINFO_PRESENT
    if envBlock.len > 0:
      envObj = newWideCString(envBlock)
      envPtr = envObj
      createFlags = createFlags or CREATE_UNICODE_ENVIRONMENT
    # The child's working directory defaults to the parent's (NULL
    # lpCurrentDirectory) when cwd is empty; the child then finds DLLs via
    # the exe directory (always first in the search order) just as it does
    # when launched standalone.
    var cwdW: WideCStringObj
    var cwdPtr: WideCString = nil
    if cwd.len > 0:
      cwdW = newWideCString(cwd)
      cwdPtr = cwdW
    # bInheritHandles MUST be FALSE for a ConPTY child. The canonical
    # CreatePseudoConsole sample passes FALSE; on Win11 26100 TRUE kills the
    # child outright (exit 3 right after terminal init, handle list or not -
    # probed on beck; the console-handle import that comes with inheritance
    # conflicts with the pseudoconsole attachment). The IPC channel crosses
    # the spawn through named pipe names in the env instead.
    let ok = createProcessW(appW, cmdW, nil, nil, 0,
        createFlags, envPtr, cwdPtr, si.startupInfo, pi)
    deleteProcThreadAttributeList(attrList)
    dealloc(attrList)
    doAssert ok != 0, "CreateProcessW failed: " & $getLastError()
    result.hProcess = pi.hProcess
    result.hThread = pi.hThread
    result.dwProcessId = pi.dwProcessId
    # Close the child-side IPC pipe ends in the parent; the child has its
    # own duplicates via inheritance. Closing here ensures the parent's read
    # on the master returns EOF when the child exits (no lingering write
    # end). The PTY-slave ends (pttyInRead/pttyOutWrite) were already closed
    # right after CreatePseudoConsole above.
    # The IPC pipe ends in the TtySession record are this process's server
    # ends (not child duplicates like the anonymous-pipe layout had) - they
    # stay open for the whole session and are closed by closeTtySession,
    # like the POSIX fds.
    result.rememberFrame()
  else:
    var masterFd, slaveFd: cint
    doAssert openpty(addr masterFd, addr slaveFd, nil, nil, nil) == 0
    var framePipe: array[2, cint]
    doAssert pipe(framePipe) == 0
    discard fcntl(framePipe[1], F_SETFD, 0)
    var ackPipe: array[2, cint]
    doAssert pipe(ackPipe) == 0
    discard fcntl(ackPipe[0], F_SETFD, 0)
    var tickerPipe: array[2, cint]
    doAssert pipe(tickerPipe) == 0
    discard fcntl(tickerPipe[0], F_SETFD, 0)
    var tickerAckPipe: array[2, cint]
    doAssert pipe(tickerAckPipe) == 0
    discard fcntl(tickerAckPipe[1], F_SETFD, 0)
    var apiContinuePipe: array[2, cint]
    doAssert pipe(apiContinuePipe) == 0
    discard fcntl(apiContinuePipe[0], F_SETFD, 0)

    # The IPC channel ids reach the child through the [test] config
    # section (fd numbers here, pipe names on Windows), written before
    # the fork so the child's first config read already sees them.
    testConf.add ("frame_fd", $framePipe[1])
    testConf.add ("frame_ack_fd", $ackPipe[0])
    testConf.add ("ticker_fd", $tickerPipe[0])
    testConf.add ("ticker_ack_fd", $tickerAckPipe[1])
    testConf.add ("api_continue_fd", $apiContinuePipe[0])
    mergeChildConf(cfgPath, test = testConf,
                   settings = settingsConf, plugins = pluginsConf)

    result = TtySession(
      masterFd: masterFd,
      frameEventFd: framePipe[0],
      frameAckFd: ackPipe[1],
      tickerCommandFd: tickerPipe[1],
      tickerAckFd: tickerAckPipe[0],
      apiContinueFd: apiContinuePipe[1],
      grid: newGrid(),
      started: epochTime(),
      keepHistory: keepHistory,
      cursorShown: true,
      turnIdle: true,
      exitCode: -1)
    discard result.resize(cols, rows)
    result.debugLog = debugLogPath

    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      discard close(masterFd)
      discard close(framePipe[0])
      discard close(ackPipe[1])
      discard close(tickerPipe[1])
      discard close(tickerAckPipe[0])
      discard close(apiContinuePipe[1])
      discard login_tty(slaveFd)
      # Optionally hand the child a tty with OPOST off, the state a crashed
      # CLI or `stty -opost` leaves behind: ONLCR is inert, so any bare
      # `\n` the child writes keeps the previous column. Tests for output
      # discipline (gh #54) start the child exactly there.
      if slaveNoOpost:
        var mode: Termios
        if tcGetAttr(0.cint, addr mode) == 0:
          mode.c_oflag = mode.c_oflag and not Cflag(OPOST)
          discard tcSetAttr(0.cint, TCSANOW, addr mode)
      clearEnv()

      var hasTerm = false
      for item in envVars:
        if item.key == "TERM":
          hasTerm = true
        putEnv(item.key, item.val)
      if not hasTerm:
        putEnv("TERM", "xterm-256color")
      if cwd.len > 0:
        setCurrentDir(cwd)

      let argv = argvArray(bin, childArgs)
      discard execv(bin.cstring, argv)
      quit 127

    result.pid = pid
    discard close(slaveFd)
    discard close(framePipe[1])
    discard close(ackPipe[0])
    discard close(tickerPipe[0])
    discard close(tickerAckPipe[1])
    discard close(apiContinuePipe[0])
    result.rememberFrame()

proc send*(s: TtySession; text: string) =
  if text.len == 0:
    return
  # Bounded write: if the child has deadlocked and stopped reading stdin,
  # the PTY input buffer fills and a plain write() blocks forever, hanging
  # the whole testament category. Poll for writability first; a child that
  # can't drain within a short window is treated as dead and the test fails
  # its next assertion cleanly instead of hanging.
  if not s.exited:
    when defined(windows):
      # Bounded write: anonymous pipe writes complete synchronously for small
      # buffers (keystrokes), but a child that has deadlocked and stopped
      # reading can fill the pipe buffer and block forever. We rely on the
      # child's ConPTY host thread to drain; the settle below times out if it
      # doesn't, failing the next assertion cleanly instead of hanging.
      #
      # One key per write, drained before the next one goes out. ConPTY
      # turns whatever a single write carries into a batch of console input
      # records, and the app's paste latch (minline.consolePasteRun) calls a
      # batch a clipboard paste: the trailing Enter of a line written in one
      # go becomes a line break instead of a submit. Waiting for the child
      # to paint each key keeps that queue shallow, so a line typed here
      # arrives the way a keyboard delivers it. Frame commits stay paused,
      # as in the printable settle below: the per-key repaints are otherwise
      # non-deterministic in count.
      let wasPaused = s.frameRecordingPaused
      s.frameRecordingPaused = true
      var written: int32 = 0
      var i = 0
      while i < text.len:
        if s.exited: break
        # A whole escape sequence is one key: its bytes must stay in one
        # write (a lone ESC is the Escape key, and the rest of the sequence
        # would arrive as typed text), and the console turns the sequence
        # into a single modified key event.
        var n = 1
        if text[i] == '\x1b' and i + 1 < text.len:
          var j = i + 1
          if text[j] in {'[', 'O'}:
            inc j
            while j < text.len and text[j] notin {'@'..'~'}: inc j
            if j < text.len: inc j
          else:
            inc j
          n = j - i
        discard writeFile(s.masterWriteFd, text[i].unsafeAddr, n.int32,
                          addr written, nil)
        i += n
        # Wait for the child to react (its repaint for this key), then for
        # that repaint to finish: only then is the key off the console
        # queue, so the next one cannot pile up behind it. A quiet-window
        # check alone is not enough on a loaded runner: the child can take
        # longer than the window to start painting, and the backlog that
        # builds meanwhile is exactly what the paste latch looks for.
        discard s.waitForOutput(300, recordFrame = false)
        let consumeDeadline = epochTime() + 1.0
        while epochTime() < consumeDeadline and not s.exited:
          if not s.pollOnce(10, recordIdleFrame = false):
            break
      s.frameRecordingPaused = wasPaused
    else:
      var wfd: TPollfd
      wfd.fd = s.masterFd
      wfd.events = POLLOUT
      let canWrite = poll(addr wfd, 1.Tnfds, 2000.cint) > 0
      if canWrite:
        discard posix.write(s.masterFd, text[0].unsafeAddr, text.len)
  var printable = ""
  var inEsc = false
  for ch in text:
    if inEsc:
      if ch in {'@'..'~'}:
        inEsc = false
    elif ch == '\x1b':
      inEsc = true
    elif ch >= ' ' and ch != '\x7f':
      printable.add ch
  let deadline = epochTime() + 1.0
  if printable.len > 0:
    # Pause SyncEnd-driven frame commits for the whole send: the child's
    # per-keystroke editor repaints are non-deterministic in count (the PTY
    # driver may batch or split the bytes), so capturing them as frames
    # introduces drift. Recording stays paused through the settle below so
    # late repaints still in flight (and any submit render from a trailing
    # \n in the same send) are fed to the grid but never committed as
    # intermediate frames; only the final settled state is committed.
    s.frameRecordingPaused = true
    while epochTime() < deadline and
        printable notin s.currentRows().join("\n") and printable notin s.raw:
      discard s.pollOnce(20, recordIdleFrame = false)
  else:
    # Control sequence (Ctrl-C, ESC, \n submit): no printable echo to wait
    # for. Block for the first output byte (up to 1s). Recording stays
    # unpaused so the child's sync-wrapped commit render is captured as
    # frames during the settle below.
    discard s.waitForOutput(1000)
    # Drain until the child goes quiet: a control sequence like Ctrl-C can
    # trigger multiple sync-wrapped render bursts (interrupt notice, prompt
    # repaint) with small inter-burst gaps. Poll with a short wait and keep
    # going while bytes keep arriving; only stop when a poll returns nothing.
    # 1s cap is a dead-child safety net, not pacing.
    let ctrlSettleDeadline = epochTime() + 1.0
    while epochTime() < ctrlSettleDeadline and not s.exited:
      if not s.pollOnce(10, recordIdleFrame = false):
        # One more poll at 0ms to catch a final byte that arrived in the
        # gap, then stop.
        discard s.pollOnce(0, recordIdleFrame = false)
        break
    s.flushFrame(force = true)
    return
  # Printable settle: pause SyncEnd-driven frame commits so per-keystroke
  # repaints are fed to the grid but never committed as intermediate frames;
  # only the final settled state is committed. Late repaints in flight (and
  # any submit render from a trailing \n in the same send) land here too.
  let settleDeadline = epochTime() + 0.05
  while epochTime() < settleDeadline and not s.exited:
    if not s.pollOnce(5, recordIdleFrame = false):
      break
  s.frameRecordingPaused = false
  s.flushFrame(force = true)

proc advanceTicker*(s: TtySession) =
  ## Deterministically advance one live spinner/ticker frame in the child.
  ## The ack read is bounded: a child that already exited (ticker thread
  ## gone) or is starved under CI load can't service the ack, and an
  ## unbounded read would hang the whole testament category. We poll the
  ## ack fd with a timeout; on timeout we just proceed — a missing spinner
  ## frame surfaces as a failed assertion downstream, not an infinite hang.
  if not fdValid(s.tickerCommandFd) or not fdValid(s.tickerAckFd):
    return
  if s.exited:
    return
  when defined(windows):
    var ch = 't'
    var written: int32 = 0
    discard writeFile(s.tickerCommandFd, addr ch, 1, addr written, nil)
    # Bounded ack wait: poll PeekNamedPipe for the ack byte (anonymous pipe
    # handles are not waitable), never blocking indefinitely.
    let ackDeadline = epochTime() + 2.0
    while epochTime() < ackDeadline:
      if pipeBytesAvail(s.tickerAckFd) > 0:
        var ack: array[1, char]
        var got: int32 = 0
        discard readFile(s.tickerAckFd, addr ack[0], 1, addr got, nil)
        break
      sleep(1)
  else:
    var ch = 't'
    discard posix.write(s.tickerCommandFd, addr ch, 1)
    var pfd: TPollfd
    pfd.fd = s.tickerAckFd
    pfd.events = POLLIN
    if poll(addr pfd, 1.Tnfds, 2000.cint) > 0:
      var ack: array[1, char]
      discard posix.read(s.tickerAckFd, addr ack[0], 1)
  s.drain(20, recordFrame = true)

proc continueStubApi*(s: TtySession) =
  ## Release a stub response blocked on waitForTestContinue.
  if not fdValid(s.apiContinueFd):
    return
  var ch = 'c'
  when defined(windows):
    var written: int32 = 0
    discard writeFile(s.apiContinueFd, addr ch, 1, addr written, nil)
  else:
    discard posix.write(s.apiContinueFd, addr ch, 1)

proc ctrlC*(s: TtySession) =
  ## Send the user-interrupt keystroke. The interrupt-on-empty-prompt key
  ## contract is: Ctrl-C (0x03) interrupts only when the prompt is empty,
  ## ESC (0x1b) always interrupts. On POSIX this sends 0x03. Under the
  ## ConPTY harness conhost consumes 0x03 from the input pipe without
  ## forwarding it AND without raising `CTRL_C_EVENT`, so Windows sends a
  ## bare ESC (0x1b) instead: conhost forwards it verbatim and it is the
  ## unconditional interrupt key, exercising the same
  ## `InputCancelled` → `requestTurnInterrupt` path that surfaces
  ## "interrupted by user".
  when defined(windows):
    s.send "\x1b"
  else:
    s.send "\x03"

proc ctrlD*(s: TtySession) =
  s.send "\x04"

proc signal*(s: TtySession; sig: cint) =
  ## POSIX-only: Windows has no signal API; ConPTY tests use ctrlC/ctrlD
  ## (byte-level input) instead. The `sig` argument is a POSIX signal number.
  when defined(posix):
    if s.pid > 0 and not s.exited:
      discard kill(s.pid, sig)

proc screenText*(s: TtySession): string =
  for row in s.currentRows():
    result.add row
    result.add "\n"

proc historyText*(s: TtySession): string =
  for frame in s.frames:
    for row in frame.rows:
      result.add row
      result.add "\n"

proc cleanRaw*(raw: string): string =
  var i = 0
  while i < raw.len:
    if raw[i] == '\x1b':
      inc i
      if i < raw.len and raw[i] == '[':
        inc i
        while i < raw.len and raw[i] notin {'@'..'~'}:
          inc i
        if i < raw.len:
          inc i
      else:
        if i < raw.len:
          inc i
    elif raw[i] == '\r':
      inc i
    else:
      result.add raw[i]
      inc i

proc cleanRaw*(s: TtySession): string =
  cleanRaw(s.raw)

proc collapsedText*(raw: string): string =
  ## cleanRaw with whitespace runs collapsed to single spaces, for the
  ## fragmented-paint fallback in expectInHistory. Under ConPTY the
  ## child's render pipeline is unpaced (the frame-ack hooks are
  ## posix-gated in src/), so a multi-line paint - the ask card - can
  ## interleave with the bar tick's cursor moves: every character is
  ## written, but a logical line may arrive split across escape
  ## sequences and blank repaints, at rows a real terminal shows
  ## scrambled. The strict match stays first; this sees the
  ## fragmented-but-complete paint so content assertions do not flap
  ## on where the fragments landed.
  let clean = cleanRaw(raw)
  var prevSpace = false
  for ch in clean:
    if ch in {' ', '\t', '\v', '\r', '\n'}:
      if not prevSpace: result.add ' '
      prevSpace = true
    else:
      result.add ch
      prevSpace = false

proc collapsedText*(s: TtySession): string =
  collapsedText(s.raw)

proc countInHistory*(s: TtySession; text: string): int =
  ## Occurrences of `text` in the committed history. Pairs with
  ## `expectNewInHistory`: a recurring status line ("interrupted by
  ## user") must be awaited as a NEW occurrence, or an earlier turn's
  ## copy satisfies the wait instantly and the test races ahead of the
  ## app (the gui_join_freeze OSX failure).
  s.historyText().count(text) + s.cleanRaw().count(text)

proc rows*(s: TtySession): seq[string] =
  s.currentRows()

proc rowContaining*(s: TtySession; text: string): int =
  for i, row in s.currentRows():
    if text in row:
      return i
  -1

proc dumpTailFrames*(s: TtySession; n = 5): string =
  ## The last `n` frames, non-empty rows only: the child's most recent
  ## output. A wrong-exit-code failure's reason (an unhandled exception
  ## or `3code: internal error` line) is painted there, and without this
  ## dump the assert names only the code, never the cause.
  let start = max(0, s.frames.len - max(1, n))
  for i in start ..< s.frames.len:
    let frame = s.frames[i]
    result.add &"frame {i} @{frame.ms}ms changed={frame.changedRows}\n"
    for row in frame.rows:
      if row.len > 0:
        result.add row & "\n"

proc stallSample*(s: TtySession): string =
  ## Opt-in stall diagnosis (TTY_EXPECT_SAMPLE=1, macOS): when an expect
  ## deadline expires with the child still alive, `sample` its call stacks
  ## before the failure unwinds and kills it. The frame dump shows what
  ## the screen froze on; this shows which call each thread is parked in.
  ## Only the call graph's first (main thread) block is kept, capped so
  ## it survives parallel_tty's failure tail, which keeps a message's
  ## last 40 lines (the dump closes the message, after the frames).
  when defined(macosx):
    if getEnv("TTY_EXPECT_SAMPLE") == "" or s.exited: return ""
    let path = getTempDir() / ("tty_expect_sample_" & $s.pid & ".txt")
    defer:
      try: removeFile(path) except OSError: discard
    let (outp, code) = execCmdEx("sample " & $s.pid & " 1 -mayDie -f " &
      path.quoteShell, options = {poStdErrToStdOut})
    if code != 0:
      return "\nsample (" & $code & "): " & outp.strip & "\n"
    result.add "\n----- sample (main thread call graph, leaf last) -----\n"
    var inGraph = false
    var threads = 0
    var stack: seq[string]
    for line in readFile(path).splitLines():
      if line.startsWith("Call graph:"):
        inGraph = true
        continue
      if not inGraph: continue
      if line.startsWith("Total number in stack"): break
      # Header: `    2631 Thread_1234567   DispatchQueue_1: ...`.
      if line.strip.match(re"\d+ Thread_\d+"):
        inc threads
        if threads > 1: break
      if line.strip.len > 0:
        stack.add line.strip
    # The leaf frames name the stall; keep the tail of the stack.
    if stack.len > 14:
      result.add "...\n"
      stack = stack[^14 .. ^1]
    for line in stack:
      result.add line & "\n"
    result.add "------------------------------------------\n"
  else:
    discard

proc debugLogTail(s: TtySession): string =
  ## Last lines of the child's debug_log (armed by TTY_EXPECT_DEBUG_LOG):
  ## the app's own trace of what it decided, next to what it painted.
  if s.debugLog.len == 0 or not fileExists(s.debugLog): return ""
  let lines = readFile(s.debugLog).splitLines()
  result.add "\n----- child debug log (last 60) -----\n"
  for line in lines[max(0, lines.len - 60) ..< lines.len]:
    result.add line & "\n"
  result.add "-------------------------------------\n"

proc dumpFramesAround*(s: TtySession; text: string; radius = 2): string =
  var hits: seq[int]
  for i, frame in s.frames:
    for row in frame.rows:
      if text in row:
        hits.add i
        break

  if hits.len == 0:
    result = s.dumpTailFrames(radius * 2 + 1) & s.debugLogTail() &
      s.stallSample()
    return

  var ranges: seq[tuple[first, last: int]]
  for hit in hits:
    let first = max(0, hit - radius)
    let last = min(s.frames.high, hit + radius)
    if ranges.len > 0 and first <= ranges[^1].last + 1:
      ranges[^1].last = max(ranges[^1].last, last)
    else:
      ranges.add (first, last)

  proc frameRows(i: int): string =
    let frame = s.frames[i]
    result.add &"frame {i} @{frame.ms}ms changed={frame.changedRows}\n"
    for rowIdx, row in frame.rows:
      if row.len > 0:
        let mark = if rowIdx in frame.changedRows: "*" else: " "
        result.add &"{mark}{rowIdx:02d}: {row}\n"
  var framesDump = ""
  for r in ranges:
    for i in r.first .. r.last:
      framesDump.add frameRows(i)
  # Frames last: parallel_tty keeps a failure message's last 40 lines,
  # and the painted screen is the one dump nothing else can replace.
  result.add s.debugLogTail() & s.stallSample() & "\n----- frames around -----\n" &
    framesDump

proc framesText*(s: TtySession): string =
  for i, frame in s.frames:
    let cursorState =
      if frame.cursorHidden: "hidden"
      else: &"visible@({frame.cursorRow},{frame.cursorCol})"
    result.add &"===== frame {i:04d} @{frame.ms}ms changed={frame.changedRows} cursor={cursorState} =====\n"
    for row in frame.visual.displayRows():
      result.add row & "\n"

proc writeFrameArtifact*(s: TtySession; path: string) =
  let dir = path.splitPath.head
  if dir.len > 0:
    createDir(dir)
  writeFile(path, s.framesText())
  writeFile(path & ".raw", s.raw)
  var structured = ""
  for frame in s.frames:
    var visual = frame.visual
    visual.ms = frame.ms
    structured.add $visual.frameJson() & "\n"
  writeFile(path & ".jsonl", structured)

proc checkpoint*(s: TtySession; id: string): VisualFrame =
  ## Explicit semantic snapshot; never controls continuous recording.
  doAssert id.len > 0, "checkpoint requires a semantic ID"
  for frame in s.checkpoints:
    doAssert frame.id != id, "duplicate checkpoint: " & id
  result = VisualFrame(id: id, width: s.grid.width, height: s.grid.height,
    cells: s.grid.rows, cursorRow: s.grid.row, cursorCol: s.grid.col,
    cursorHidden: s.grid.cursorHidden, pendingWrap: s.grid.pendingWrap)
  s.checkpoints.add result

proc writeCheckpoints*(s: TtySession; path: string) =
  var data = ""
  for frame in s.checkpoints:
    data.add $frame.frameJson() & "\n"
  writeFile(path, data)

proc expectCheckpoints*(s: TtySession; expectedPath, actualPath: string) =
  s.writeCheckpoints(actualPath)
  doAssert fileExists(expectedPath), "missing checkpoints: " & expectedPath
  let difference = compareArtifacts(readFile(expectedPath), readFile(actualPath))
  doAssert difference.len == 0, difference

proc waitUntil*(s: TtySession; ready: proc(s: TtySession): bool {.closure.};
                timeoutMs = 5000) =
  ## Observe live state/events instead of guessing a settling sleep.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while true:
    s.drain(0)
    if ready(s): return
    doAssert not s.exited, "waitUntil: child exited before readiness"
    let remaining = int((deadline - epochTime()) * 1000)
    doAssert remaining > 0, "waitUntil: readiness deadline expired\n" &
      s.dumpFramesAround("")
    discard s.waitForOutput(min(remaining, 50))

proc writeRawArtifact*(s: TtySession; path: string) =
  ## Write the session's raw PTY-master bytes UNMODIFIED (every `\r`
  ## preserved). `cleanRaw` strips `\r` for human-readable fixtures, which
  ## destroys the ONLCR doubling (`\r\n` -> `\r\r\n`) a real terminal's line
  ## discipline produces — the exact signal a model-vs-physical desync
  ## leaves in the byte stream. Conformance replay against a real terminal
  ## needs the faithful bytes, not the cleaned ones.
  let dir = path.splitPath.head
  if dir.len > 0:
    createDir(dir)
  writeFile(path, s.raw)

proc normalizeElapsed(row: string): string =
  var i = 0
  while i < row.len:
    if row[i].isDigit:
      let start = i
      while i < row.len and row[i].isDigit:
        inc i
      if i < row.len and row[i] == 's':
        let beforeOk = start == 0 or row[start - 1] in {' ', '\t', '(', '['}
        let afterOk = i + 1 >= row.len or row[i + 1] in {' ', '\t', ')', ']'}
        if beforeOk and afterOk:
          result.add repeat("0", i - start) & "s"
          inc i
        else:
          result.add row[start ..< i]
      else:
        result.add row[start ..< i]
    else:
      result.add row[i]
      inc i

proc normalizeSpinnerGlyphs(row: string): string =
  ## Replace any animated spinner phase glyph at the start of a row with the
  ## canonical solid `⣿`. The phase is timing-dependent (which animation
  ## frame the capture landed on) and must never break a golden comparison,
  ## so this collapses all phases unconditionally — not only when an elapsed
  ## token happens to trail the glyph.
  result = row
  for glyph in ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]:
    if result.strip(leading = true, trailing = false).startsWith(glyph):
      let pos = result.find(glyph)
      if pos >= 0:
        result = result[0 ..< pos] & "⣿" & result[pos + glyph.len .. ^1]
      return

proc normalizeTtyRunRoots(row: string): string =
  ## Collapse the per-run output root to `<tty-run>`, including any repo-root
  ## prefix, so frames are identical regardless of which worktree or clone
  ## the suite runs from. Skill and prompt paths materialize under the
  ## test's isolated XDG_DATA_HOME, which nests under that absolute root.
  const marker = "tests/testdata/output/tty/"
  result = row
  var start = result.find(marker)
  while start >= 0:
    let runStart = start + marker.len
    let dataPos = result.find("/data/", runStart)
    if dataPos < 0:
      break
    # The marker sits inside an absolute path. Drop the repo-root prefix
    # before `tests/` so the normalized frame does not embed the cwd.
    var prefixEnd = start
    while prefixEnd > 0 and result[prefixEnd - 1] != ' ':
      dec prefixEnd
    result = result[0 ..< prefixEnd] & "<tty-run>" & result[dataPos .. ^1]
    start = result.find(marker, prefixEnd + "<tty-run>".len)

proc normalizeFrameRows*(rows: openArray[string]): seq[string] =
  for row in rows:
    result.add row.normalizeElapsed().normalizeSpinnerGlyphs().
      strip(leading = false, trailing = true)

proc drawnCaretCount*(s: TtySession; row: int): int =
  ## Live-grid variant: reverse-video cells on a grid row (the drawn
  ## caret). The physical cursor stays hidden for the whole session, so
  ## this (not grid.row/grid.col) is how tests locate the caret.
  if row < 0 or row >= s.grid.rows.len: return 0
  for cell in s.grid.rows[row]:
    if cell.attrs.hasAttr(saReverse):
      inc result

proc drawnCaretCount*(frame: TtyFrame; row: int): int =
  ## Reverse-video cells on a row: the editor's drawn caret. The physical
  ## cursor stays hidden for the whole session, so this (not
  ## cursorRow/cursorCol) is how tests locate the caret. The caret cell is
  ## the app's only reverse-video usage.
  if row < 0 or row >= frame.visual.cells.len: return 0
  for cell in frame.visual.cells[row]:
    if cell.attrs.hasAttr(saReverse):
      inc result

proc drawnCaretCol*(s: TtySession; row: int): int =
  ## Live-grid variant: column of the row's drawn caret cell, or -1.
  if row < 0 or row >= s.grid.rows.len: return -1
  for c, cell in s.grid.rows[row]:
    if cell.attrs.hasAttr(saReverse):
      return c
  -1

proc drawnCaretCol*(frame: TtyFrame; row: int): int =
  ## Column of the row's drawn caret cell, or -1 when the row has none.
  result = -1
  if row < 0 or row >= frame.visual.cells.len: return
  for c, cell in frame.visual.cells[row]:
    if cell.attrs.hasAttr(saReverse):
      return c

proc frameRowsWithCursor(frame: TtyFrame): seq[string] =
  if frame.visual.cells.len > 0:
    return frame.visual.displayRows()
  result = frame.rows
  if frame.cursorHidden or frame.cursorRow < 0 or frame.cursorRow >= result.len:
    return
  var text = result[frame.cursorRow]
  let col = max(0, frame.cursorCol)
  var bytePos = 0
  var cells = 0
  while bytePos < text.len and cells < col:
    bytePos += max(1, runeLenAt(text, bytePos))
    inc cells
  if cells < col:
    text.add repeat(" ", col - cells)
    text.add "█"
  elif bytePos < text.len:
    let next = bytePos + max(1, runeLenAt(text, bytePos))
    text = text[0 ..< bytePos] & "█" & text[next .. ^1]
  else:
    text.add "█"
  result[frame.cursorRow] = text

proc allRowsEmpty(rows: openArray[string]): bool =
  result = true
  for row in rows:
    if row.len > 0:
      return false

proc isPromptRow(row: string): bool =
  row.strip(leading = true).startsWith("❯")

proc onlyPromptDiffers(prev, cur: seq[string]): bool =
  if prev.len != cur.len: return false
  var found = false
  for i in 0 ..< cur.len:
    if prev[i] != cur[i]:
      if found or not isPromptRow(cur[i]): return false
      found = true
  found

proc promptDifferingRow(prev, cur: seq[string]): string =
  for i in 0 ..< cur.len:
    if prev[i] != cur[i]: return cur[i]
  ""

proc isTypingPrefix(prev, cur, nextRows: seq[string]): bool =
  ## True when `cur` is an intermediate typing state: it differs from `prev`
  ## only in the prompt row, the next frame also differs only in the prompt
  ## row, and the prompt text grows from cur toward next (cur's prompt is a
  ## prefix of next's prompt). These transient per-keystroke repaints are
  ## non-deterministic in count; collapse them to the final typed state.
  if not onlyPromptDiffers(prev, cur): return false
  if not onlyPromptDiffers(cur, nextRows): return false
  let curPrompt = promptDifferingRow(prev, cur).strip(leading = true)
  let nxtPrompt = promptDifferingRow(cur, nextRows).strip(leading = true)
  nxtPrompt.startsWith(curPrompt) and curPrompt.len < nxtPrompt.len

proc meaningfulFrameText*(s: TtySession): string =
  ## Full-frame visual recording suitable for expected-frame review. Every changed
  ## screen state is preserved; adjacent duplicate normalized states are compressed.
  ## Intermediate typing repaints (partial prompt text that grows toward the next
  ## frame) are collapsed to the final typed state, since their count varies with
  ## PTY byte scheduling and is not a content change.
  var lastRows: seq[string]
  var i = 0
  let n = s.frames.len
  while i < n:
    let rows = normalizeFrameRows(s.frames[i].frameRowsWithCursor())
    inc i
    if rows.allRowsEmpty:
      continue
    if rows == lastRows:
      continue
    if i < n:
      let nextRows = normalizeFrameRows(s.frames[i].frameRowsWithCursor())
      if isTypingPrefix(lastRows, rows, nextRows):
        continue
    result.add &"===== frame {i - 1} =====\n"
    for row in rows:
      result.add row
      result.add "\n"
    lastRows = rows

proc normalizeFrameSeparators(text: string): string =
  ## Expected fixtures may use hand-friendly arbitrary frame labels. Only the
  ## separator boundary matters for comparison.
  for line in text.splitLines(keepEol = true):
    if line.startsWith("=====") and line.strip.endsWith("====="):
      result.add "===== frame =====\n"
    else:
      result.add line

proc normalizeVersionBanner(text: string): string =
  ## Replace version strings like `v0.5.0-main-6e809ef1-unstaged` with a
  ## stable placeholder so fixture comparison doesn't break on every commit.
  var inBanner = false
  for line in text.splitLines(keepEol = true):
    if "3code v" in line and "the economical coding agent" in line:
      let prefix = "3code v"
      let suffix = "   the economical coding agent"
      let startPos = line.find(prefix)
      let endPos = line.find(suffix, startPos + prefix.len)
      if startPos >= 0 and endPos > startPos:
        result.add line[0..<startPos] & prefix & "VERSION" & suffix & line[endPos+suffix.len..^1]
      else:
        result.add line
    else:
      result.add line

proc normalizeSessionIds(text: string): string =
  ## Replace session-id timestamps (`20260904T004815`) with a stable
  ## placeholder so fixture comparison doesn't break on capture time.
  ## Applied symmetrically like `normalizeVersionBanner`: `:session` prints
  ## the live id and `● resumed <id>` carries it too.
  const Placeholder = "<session-id>"
  var i = 0
  while i < text.len:
    # 8 digits + 'T' + 6 digits, starting at a word boundary
    if i + 15 <= text.len and text[i] in {'0'..'9'} and
        (i == 0 or text[i - 1] notin {'0'..'9'}):
      var ok = true
      for j in i + 1 ..< i + 15:
        let isDigit = text[j] in {'0'..'9'}
        if (j == i + 8 and text[j] != 'T') or (j != i + 8 and not isDigit):
          ok = false
          break
      if ok and (i + 15 >= text.len or text[i + 15] notin {'0'..'9'}):
        result.add Placeholder
        inc i, 15
        continue
    result.add text[i]
    inc i

proc normalizeSpinnerPhases(text: string): string =
  ## Text-level pass over a whole recording: collapse animated spinner phase
  ## glyphs to the canonical `⣿` on every row. Applied symmetrically to both
  ## the fixture and the actual in `expectMeaningfulFrameArtifact`, so a raw
  ## phase captured into either side (the multiline fixture predates
  ## per-row spinner normalization and carries raw `⠋`/`⠙`/`⠹` phases) cannot
  ## break the comparison. The phase is timing noise, not content.
  for line in text.splitLines(keepEol = true):
    result.add line.normalizeSpinnerGlyphs()

proc normalizeWrappedPathTail(text: string): string =
  ## Compatibility pass: physical row boundaries must never be rewritten.
  text

proc writeMeaningfulFrameArtifact*(s: TtySession; path: string) =
  let dir = path.splitPath.head
  if dir.len > 0:
    createDir(dir)
  writeFile(path, s.meaningfulFrameText())

proc expectMeaningfulFrameArtifact*(s: TtySession; expectedPath,
                                    actualPath: string) =
  let actual = s.meaningfulFrameText()
  let dir = actualPath.splitPath.head
  if dir.len > 0:
    createDir(dir)
  writeFile(actualPath, actual)
  doAssert fileExists(expectedPath),
    "missing expected full-frame artifact: " & expectedPath & "\nactual written to: " &
      actualPath
  let expected = readFile(expectedPath)
  doAssert actual.normalizeVersionBanner.normalizeSessionIds.
      normalizeSpinnerPhases.normalizeFrameSeparators.
      normalizeWrappedPathTail ==
      expected.normalizeVersionBanner.normalizeSessionIds.
      normalizeSpinnerPhases.normalizeFrameSeparators.
      normalizeWrappedPathTail,
    "full-frame recording differed from expected frames\nexpected: " & expectedPath &
      "\nactual: " & actualPath

proc expectFinalFrameArtifact*(s: TtySession; expectedPath, actualPath: string) =
  ## Legacy text fixtures specify the final semantic state, not the scheduling
  ## of diagnostic redraws. Keep structured checkpoints alongside this lossy
  ## text assertion; new visual contracts should use expectCheckpoints.
  s.waitForQuiet()
  discard s.checkpoint(expectedPath.extractFilename & "/final")
  s.writeCheckpoints(actualPath & ".jsonl")
  s.writeMeaningfulFrameArtifact(actualPath)
  proc finalFrame(text: string): string =
    for line in text.splitLines:
      if line.startsWith("===== "):
        result.setLen(0)
      else:
        result.add line & "\n"
    result = result.strip(leading = false)
  let actual = finalFrame(s.meaningfulFrameText())
  var expected = finalFrame(readFile(expectedPath))
  # Historical fixtures predate visible end-of-input cursors. The final
  # prompt is the only compatibility insertion; internal cursor cells and
  # physical row boundaries are not erased or joined.
  if expected.endsWith("❯"):
    expected.add " █"
  doAssert actual.normalizeVersionBanner.normalizeSessionIds ==
      expected.normalizeVersionBanner.normalizeSessionIds,
    "final frame differs\nexpected: " & expectedPath & "\nactual: " & actualPath &
      "\nEXPECTED:\n" & expected & "\nACTUAL:\n" & actual

proc waitForText*(s: TtySession; text: string; timeoutMs = 5000): bool =
  ## Poll for text, then a short quiet window before the next keystroke.
  ## Live GUI redraw cadence is 80ms; longer readiness needs waitUntil.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    s.drain(0, recordFrame = false)
    if text in s.screenText() or text in cleanRaw(s.freshRaw()):
      s.advanceRawMark()
      # Allow prompt initialization to finish before the next keystroke.
      # Stay below the live GUI's 80ms cadence; 120ms can never settle it.
      # The prompt can arrive at the very end of the budget; give the
      # quiet window its own 40ms rather than a sub-window cap that
      # waitForQuiet can never satisfy (Windows startup jitter).
      s.waitForQuiet(quietMs = 40, capMs = max(40,
        int((deadline - epochTime()) * 1000)))
      return true
    if s.exited:
      # The child process has exited, but on Windows the ConPTY conhost is a
      # separate process that may still be flushing the child's final output
      # to the pipe — bytes can arrive well after the child's exit code is
      # observable, and the conhost lags the child. Keep draining for the
      # remaining expect budget rather than giving up on the first quiet
      # window; without this the last render is lost and the assertion fails
      # on output the child actually produced.
      while epochTime() < deadline:
        s.drain(30, recordFrame = false)
        if text in s.screenText() or text in cleanRaw(s.freshRaw()):
          s.advanceRawMark()
          return true
      return false
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  false

proc expect*(s: TtySession; text: string; timeoutMs = 5000): bool {.discardable.} =
  doAssert s.waitForText(text, timeoutMs),
    "expected text not found (" & (if s.exited: "child exited" else: "deadline expired") &
    "): " & text & "\n" & s.dumpFramesAround(text)
  true

proc expectNo*(s: TtySession; text: string; settleMs = 250): bool {.discardable.} =
  let deadline = epochTime() + settleMs.float / 1000.0
  while true:
    s.drain(0, recordFrame = false)
    doAssert text notin s.screenText() and text notin s.cleanRaw(),
      "unexpected text found: " & text & "\n" & s.dumpFramesAround(text)
    if epochTime() >= deadline: break
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  true

proc cursorRowHasText(s: TtySession; text: string): bool =
  ## Check the live grid (not a stale frame) for text on the caret row.
  ## The caret is the drawn reverse-video cell (the physical cursor stays
  ## hidden all session), and typing lands at the caret, so the caret's
  ## row is where echoed text must appear. The child's token-bar repaint
  ## can erase the prompt row after typing, so a committed frame may not
  ## capture the echoed text; checking the live grid catches it if it is
  ## currently visible, and checking fresh raw bytes catches it if it was
  ## echoed but later erased.
  let rows = s.currentRows()
  var caretRow = -1
  for i in 0 ..< s.grid.rows.len:
    if s.drawnCaretCount(i) == 1:
      caretRow = i
      break
  if caretRow >= 0 and caretRow < rows.len and text in rows[caretRow]:
    return true
  # The text may have been echoed (in raw) but erased from the grid by
  # a token-bar repaint. If it's in the fresh raw bytes, the editor was
  # alive and processing input.
  text in cleanRaw(s.freshRaw())

proc expectTypedAtPrompt*(s: TtySession; text: string;
                           timeoutMs = 5000): bool {.discardable.} =
  ## Verify typed text is live at the prompt: caret visible and the text
  ## present on the cursor row. Catches the regression where an interrupt
  ## leaves the prompt painted but the editor dead — `send` writes bytes to
  ## the pty but nothing repaints, so the text never appears on the cursor row.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline and not s.exited:
    s.drain(0, recordFrame = false)
    if s.cursorRowHasText(text):
      return true
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  doAssert false, "typed text not live at prompt: " & text & "\n" &
    s.dumpFramesAround(text)

proc expectNoticeRow*(s: TtySession; needle: string;
                      timeoutMs = 15_000): bool {.discardable.} =
  ## Wait until `needle` is visible on the live screen, driving the gui
  ## frame handshake so notice-row content (painted only by the gui
  ## thread, which test-frame mode gates behind the ticker) reaches the
  ## pty deterministically instead of by wall-clock luck. Use this for
  ## retry notices and other live-row waits; scrollback waits keep
  ## `expectInHistory`.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline and not s.exited:
    if needle in s.screenText(): return true
    s.advanceTicker()
    s.drain(100, recordFrame = true)
  doAssert false, "expected notice row not on screen: " & needle & "\n" &
    s.dumpFramesAround(needle)

proc expectInHistory*(s: TtySession; text: string; timeoutMs = 5000): bool {.discardable.} =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    s.drain(0, recordFrame = false)
    if text in s.historyText() or text in s.cleanRaw():
      return true
    # Fragmented-paint fallback (collapsedText): the exact-bytes match
    # stays authoritative; the collapsed comparison only rescues a
    # paint whose characters all arrived but split by interleaved
    # cursor moves.
    let want = collapsedText(text)
    if want.len > 0 and want in s.collapsedText():
      return true
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  doAssert false, "expected history text not found: " & text & "\n" &
    s.dumpFramesAround(text) &
    "\n[reason] expected history text not found: " & text

proc expectNeverInHistory*(s: TtySession; text: string) =
  s.drain(20, recordFrame = false)
  doAssert text notin s.historyText() and text notin s.cleanRaw(),
    "unexpected history text found: " & text & "\n" & s.dumpFramesAround(text)

proc expectNewInHistory*(s: TtySession; text: string; before: int;
                         timeoutMs = 5000): bool {.discardable.} =
  ## Wait until `text` appears in history MORE than `before` times.
  ## `before` is a `countInHistory` snapshot taken before the action that
  ## should produce a fresh occurrence. A plain `expectInHistory` matches
  ## any earlier occurrence of a recurring line ("interrupted by user")
  ## and returns instantly, letting the test race ahead of the app.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    s.drain(0, recordFrame = false)
    if s.countInHistory(text) > before:
      return true
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  doAssert false, "expected new history text not found: " & text & "\n" &
    s.dumpFramesAround(text) &
    "\n[reason] expected new history text not found: " & text

proc expectExit*(s: TtySession; code: int; timeoutMs = 5000): bool {.discardable.} =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    s.drain(0, recordFrame = false)
    if s.exited:
      doAssert s.exitCode == code, &"expected exit code {code}, got {s.exitCode}\n" &
        s.dumpTailFrames()
      return true
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  doAssert false, &"expected process exit code {code}, still running"

proc expectAlive*(s: TtySession;
    msg = "REGRESSION (premature exit): the REPL exited mid-session. " &
           "This is the 'fix premature exit' bug class. " &
           "The process must stay alive across every interaction.") =
  s.drain(0, recordFrame = false)
  if s.exited:
    doAssert false, msg & "\nexit code: " & $s.exitCode & "\n" &
      s.dumpFramesAround("")

proc expectIdleCaret*(s: TtySession; timeoutMs = 5000) =
  ## Wait for the turn to fully end. The drawn caret must sit on the live
  ## `❯` prompt row AND the app must have declared the turn idle.
  ##
  ## The caret check alone is NOT enough: the caret is drawn on the
  ## prompt row during a running turn too (so buffered typing is legible),
  ## so it passes mid-turn while a follow-up model call is still in flight.
  ## A following Ctrl-D is then swallowed as inert (`inputTurnActive`), and
  ## the child never quits (the OSX `test_resume_replay_bytes` "still
  ## running" flake). The app's own `'i'`/`'b'` turn-state events over the
  ## frame channel are the authoritative signal on every host now that the
  ## ConPTY child inherits the channel's handles; a session started without
  ## the IPC env (channel absent) keeps `turnIdle` at its initial true, so
  ## this degrades to the drawn-caret check exactly as before. The physical
  ## cursor stays hidden for the whole session, so cursor visibility is no
  ## longer an idle signal at all.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline and not s.exited:
    s.drain(0)
    let idle = s.turnIdle
    # Exactly one drawn caret cell somewhere in the editor block: on a
    # multiline draft it sits on a continuation row, not the `❯` row.
    if idle:
      var carets = 0
      for i in 0 ..< s.grid.rows.len:
        inc carets, s.drawnCaretCount(i)
      if carets == 1:
        return
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  doAssert false, "turn did not reach idle (drawn caret not on prompt):\n" &
    s.dumpFramesAround("")

proc expectPromptLive*(s: TtySession; timeoutMs = 5000): bool {.discardable.} =
  ## Assert the prompt is present AND the process is still alive. Catches the
  ## regression where a turn repaints the prompt but the child has already died.
  discard s.expect("\u276f", timeoutMs)
  s.expectAlive()
  true

proc countIn*(s: TtySession; text: string;
              where = "history"): int =
  ## Count non-overlapping occurrences of `text` in the chosen view.
  ## `where` is "screen" (live grid), "history" (recorded frames), or
  ## "raw" (cleaned raw byte stream).
  let hay =
    case where
    of "screen": s.screenText()
    of "raw": s.cleanRaw()
    else: s.historyText()
  if text.len == 0:
    return 0
  var i = 0
  while i <= hay.len - text.len:
    if hay[i ..< i + text.len] == text:
      inc result
      i += text.len
    else:
      inc i

proc expectCount*(s: TtySession; text: string; n: int;
                  where = "history";
                  timeoutMs = 5000): bool {.discardable.} =
  var last = -1
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    s.drain(0, recordFrame = false)
    last = s.countIn(text, where)
    if last == n:
      return true
    if s.exited:
      s.drain(20, recordFrame = false)
      last = s.countIn(text, where)
      if last == n: return true
      break
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  doAssert false, &"REGRESSION (duplicate or swallow): expected count {n} of " &
    &"{text} in {where}, got {last}. This is the 'prompt echoed twice / " &
    &"line swallowed' bug class. \n" & s.dumpFramesAround(text)

proc expectOnScreen*(s: TtySession; text: string;
                     timeoutMs = 5000): bool {.discardable.} =
  ## Like `expect` but matches ONLY the live screen grid, never cleanRaw().
  ## Use this to assert text is actually painted on the terminal, not merely
  ## present in the byte stream that scrolled past.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    s.drain(0, recordFrame = false)
    if text in s.screenText():
      return true
    if s.exited:
      s.drain(20, recordFrame = false)
      if text in s.screenText(): return true
      break
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  doAssert false, "REGRESSION (render-then-overwrite): expected text not " &
    "found on the live grid: " & text & ". This is the bug class where a " &
    "frame flashes correctly then gets overwritten; the bytes were in the " &
    "raw stream but are no longer visible. \n" & s.dumpFramesAround(text)

proc framePresenceRuns*(s: TtySession; needle: string): int =
  ## Count contiguous runs of frames whose rows contain an exact
  ## (whitespace-stripped) match for `needle`. One run means the row
  ## committed once and was never erased; zero means it never appeared;
  ## more than one means it flickered out and back in (the overwrite bug).
  ## No gap tolerance: frames commit only at SyncEnd boundaries (plus
  ## quiet-point forced flushes), so a committed scrollback row that is
  ## absent from any committed frame was erased on screen too — a
  ## transient clear a real terminal never shows.
  var wasPresent = false
  for frame in s.frames:
    var present = false
    for row in frame.rows:
      if row.strip == needle:
        present = true
        break
    if present and not wasPresent:
      inc result
    wasPresent = present

proc expectRowAppearsOnce*(s: TtySession; text: string): bool {.discardable.} =
  ## Assert a row exactly equal to `text` (after stripping whitespace)
  ## appears in exactly one contiguous run of recorded frames — i.e. it
  ## commits once and is never erased and re-committed. Catches the
  ## scrollback-overwrite regression where a committed row flickers out and
  ## back in, including a clear that lasts a single frame. Drain all the
  ## frames you care about before calling this.
  let runs = s.framePresenceRuns(text)
  doAssert runs == 1, &"REGRESSION (scrollback overwrite): expected row to " &
    &"appear once (one contiguous run), appeared {runs} times: {text}. This " &
    &"is the bug class where a committed row flickers out and back in. \n" &
    s.dumpFramesAround(text)
  true

proc tokenBarRows(s: TtySession): seq[string] =
  ## Return rows that look like the compact token/status bar: a token slot
  ## plus a trailing turn clock in clockDuration form (`33s`, `2:08`,
  ## `1:12:21`, `2d 3:04:05`).
  for row in s.currentRows():
    if ("↑" in row or "↓" in row or "↻" in row) and
        row.strip(leading = false, trailing = true).contains(
          re" (\d+s|\d+(:\d{2}){0,2}|\d+d \d+(:\d{2}){0,2})$"):
      result.add row

proc expectTokenBar*(s: TtySession; parts: openArray[string];
                     timeoutMs = 5000): bool {.discardable.} =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline and not s.exited:
    s.drain(0, recordFrame = false)
    for row in s.tokenBarRows():
      var foundAll = true
      for part in parts:
        if part notin row:
          foundAll = false
          break
      if foundAll:
        return true
    let remaining = max(1, int((deadline - epochTime()) * 1000))
    discard s.waitForOutput(remaining, recordFrame = false)
  doAssert false, "expected token bar parts not found: " & @parts.join(", ") &
    "\n" & s.screenText()

proc close*(s: TtySession) =
  if s.closed:
    return
  s.drain(20, recordFrame = false)
  # Stream well-formedness gate: the grid's DEC 2026 validator flags
  # nested/unmatched sync frames (the foot/ghostty line-math bug class).
  # Everything the session fed the grid is checked, so every tty test is
  # a malformed-sync net by construction.
  s.grid.checkStreamClosed()
  doAssert s.grid.violations.len == 0,
    "terminal stream violations: " & s.grid.violations.join("; ")
  when defined(windows):
    if not s.exited:
      # TerminateProcess replaces kill(SIGTERM). Bounded wait on the process
      # handle (never INFINITE) — a stuck child must not hang the category.
      discard terminateProcess(s.hProcess, 1)
      discard waitForSingleObject(s.hProcess, 500)
      discard s.childExited()
      if not s.exited:
        # Forced reap window: poll GetExitCodeProcess for a short time.
        let reapDeadline = epochTime() + 2.0
        while epochTime() < reapDeadline and not s.exited:
          discard s.childExited()
          sleep(10)
    # Close the pseudoconsole first so the ConPTY host thread exits cleanly,
    # then the pipe handles and the process/thread handles.
    closePseudoConsole(s.hpc)
    discard closeHandle(s.masterFd)
    if s.masterWriteFd.int != 0 and s.masterWriteFd.int != -1:
      discard closeHandle(s.masterWriteFd)
    if fdValid(s.frameEventFd):
      discard closeHandle(s.frameEventFd); s.frameEventFd = 0
    if fdValid(s.frameAckFd):
      discard closeHandle(s.frameAckFd); s.frameAckFd = 0
    if fdValid(s.tickerCommandFd):
      discard closeHandle(s.tickerCommandFd); s.tickerCommandFd = 0
    if fdValid(s.tickerAckFd):
      discard closeHandle(s.tickerAckFd); s.tickerAckFd = 0
    if fdValid(s.apiContinueFd):
      discard closeHandle(s.apiContinueFd); s.apiContinueFd = 0
    if s.hProcess.int != 0 and s.hProcess.int != -1:
      discard closeHandle(s.hProcess)
    if s.hThread.int != 0 and s.hThread.int != -1:
      discard closeHandle(s.hThread)
  else:
    if not s.exited:
      discard kill(s.pid, SIGTERM)
      let deadline = epochTime() + 0.5
      while epochTime() < deadline and not s.exited:
        discard s.pollOnce(20)
      if not s.exited:
        discard kill(s.pid, SIGKILL)
        discard s.pollOnce(20)
      if not s.exited:
        # Bounded reap: a blocking waitpid(0) hangs forever if the child is
        # stuck (e.g. uninterruptible I/O on the PTY under CI load). Poll with
        # WNOHANG for a short window; if still unreaped, leave it — the runner
        # reaps orphans at job end, and an infinite block here hangs the whole
        # testament category.
        var status: cint = 0
        let reapDeadline = epochTime() + 2.0
        while epochTime() < reapDeadline:
          if waitpid(s.pid, status, WNOHANG) == s.pid:
            s.exited = true
            s.exitCode = statusCode(status)
            break
          sleep(10)
    discard close(s.masterFd)
    if s.frameEventFd > 0:
      discard close(s.frameEventFd)
      s.frameEventFd = 0
    if s.frameAckFd > 0:
      discard close(s.frameAckFd)
      s.frameAckFd = 0
    if s.tickerCommandFd > 0:
      discard close(s.tickerCommandFd)
      s.tickerCommandFd = 0
    if s.tickerAckFd > 0:
      discard close(s.tickerAckFd)
      s.tickerAckFd = 0
    if s.apiContinueFd > 0:
      discard close(s.apiContinueFd)
      s.apiContinueFd = 0
  s.closed = true
