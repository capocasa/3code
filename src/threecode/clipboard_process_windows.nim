## Shared bounded Windows helper-process support for native clipboard backends.
## Included by clipboard.nim after its common types on Windows.

import std/[monotimes, times]
import std/winlean

const
  ClipboardHelperTimeoutMs* = 2_000
  MaxClipboardErrorBytes* = 4 * 1024
  ErrorBrokenPipe = 109'i32
  ErrorNoData = 232'i32
  ErrorHandleEof = 38'i32
  ErrorInvalidHandle = 6'i32

type
  HelperProcessKind* = enum
    hprCompleted
    hprUnavailable
    hprTimeout
    hprTooLarge

  HelperProcessResult* = object
    ## `started` is false only when the executable could not be created.
    started*: bool
    case kind*: HelperProcessKind
    of hprCompleted:
      exitCode*: int
      output*: string
      error*: string
    of hprUnavailable, hprTimeout, hprTooLarge:
      discard

  ClipboardProcessRunner* = proc(executable: string; args: seq[string];
    maxOutputBytes: int; timeoutMs: int): HelperProcessResult
    {.closure, gcsafe, raises: [].}

  ClipboardExecutableFinder* = proc(name: string): string
    {.closure, gcsafe, raises: [].}

proc failedSnapshot(kind: ClipboardFailureKind; message: string): ClipboardSnapshot =
  ClipboardSnapshot(failure: some(ClipboardFailure(kind: kind, message: message)))

proc emptyOutcome(): ClipboardOutcome =
  ClipboardOutcome(kind: ckEmpty)

proc failedOutcome(kind: ClipboardFailureKind; message: string): ClipboardOutcome =
  ClipboardOutcome(kind: ckFailure,
    failure: ClipboardFailure(kind: kind, message: message))

proc processFailure(processResult: HelperProcessResult): ClipboardFailureKind =
  case processResult.kind
  of hprTimeout: cfTimeout
  of hprTooLarge: cfMalformed
  of hprUnavailable: cfUnavailable
  of hprCompleted: cfRejected

proc runChecked(run: ClipboardProcessRunner; executable: string;
    args: seq[string]; maxBytes: int;
    processResult: var HelperProcessResult): bool =
  processResult = run(executable, args, maxBytes, ClipboardHelperTimeoutMs)
  processResult.kind == hprCompleted and processResult.exitCode == 0

proc findClipboardExecutable(name: string): string {.gcsafe, raises: [].} =
  try: findExe(name) except CatchableError: ""

proc appendPipeBytes(handle: Handle; destination: var string; maxBytes: int;
    discardOverflow: bool; overflow: var bool; open: var bool) {.gcsafe.} =
  ## Anonymous pipes are polled with PeekNamedPipe before ReadFile. This drains
  ## stdout and stderr without a blocking read and bounds allocation as bytes
  ## arrive. ERROR_BROKEN_PIPE is normal EOF, not a clipboard failure.
  var available = int32(0)
  if not peekNamedPipe(handle, nil, 0, nil, addr available, nil):
    let error = getLastError()
    if error in [ErrorBrokenPipe, ErrorNoData, ErrorHandleEof, ErrorInvalidHandle]:
      open = false
      return
    raiseOSError(error.OSErrorCode)
  if available == 0:
    return
  var buffer: array[8192, char]
  while available > 0 and open:
    let wanted = min(available.int, buffer.len)
    var count = int32(0)
    if winlean.readFile(handle, addr buffer[0], wanted.int32,
        addr count, nil) == 0:
      let error = getLastError()
      if error in [ErrorBrokenPipe, ErrorNoData, ErrorHandleEof, ErrorInvalidHandle]:
        open = false
        return
      raiseOSError(error.OSErrorCode)
    if count == 0:
      open = false
      return
    if not discardOverflow and destination.len + count.int > maxBytes:
      overflow = true
      open = false
      return
    if destination.len < maxBytes:
      let copied = min(count.int, maxBytes - destination.len)
      let oldLength = destination.len
      destination.setLen(oldLength + copied)
      copyMem(addr destination[oldLength], addr buffer[0], copied)
    if not peekNamedPipe(handle, nil, 0, nil, addr available, nil):
      let error = getLastError()
      if error in [ErrorBrokenPipe, ErrorNoData, ErrorHandleEof, ErrorInvalidHandle]:
        open = false
        return
      raiseOSError(error.OSErrorCode)

proc stopAndReap(process: Process; running: bool) {.gcsafe, raises: [].} =
  ## Use only osproc's documented lifecycle. In particular, never reopen a PID
  ## after peekExitCode may have closed the owned handle and recycled the ID.
  if running:
    try: kill(process) except CatchableError: discard
  try: discard waitForExit(process, 1_000) except CatchableError: discard

proc runClipboardProcess*(executable: string; args: seq[string];
    maxOutputBytes: int; timeoutMs: int): HelperProcessResult
    {.gcsafe, raises: [].} =
  if executable.len == 0 or maxOutputBytes < 0 or timeoutMs < 0:
    return HelperProcessResult(kind: hprUnavailable)
  var process: Process
  try:
    process = startProcess(executable, args = args, options = {poDaemon})
  except CatchableError:
    return HelperProcessResult(kind: hprUnavailable)

  var output = newStringOfCap(min(maxOutputBytes, 64 * 1024))
  var error = newStringOfCap(256)
  var stdoutOpen = true
  var stderrOpen = true
  var outputOverflow = false
  var failureKind = hprUnavailable
  var failed = false
  var exitCode = -1
  var running = true
  let started = true
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)

  template stop(kind: HelperProcessKind) =
    failed = true
    failureKind = kind
    if running:
      stopAndReap(process, running)

  try:
    while stdoutOpen or stderrOpen or running:
      if not failed and getMonoTime() >= deadline:
        stop(hprTimeout)
        break
      if stdoutOpen:
        appendPipeBytes(Handle(outputHandle(process)), output, maxOutputBytes,
          false, outputOverflow, stdoutOpen)
        if outputOverflow:
          stop(hprTooLarge)
          break
      if stderrOpen:
        # Diagnostics are truncated and drained, never allowed to apply the
        # stdout cap or block a verbose helper on a full stderr pipe.
        var ignoredOverflow = false
        appendPipeBytes(Handle(errorHandle(process)), error, MaxClipboardErrorBytes,
          true, ignoredOverflow, stderrOpen)
      exitCode = peekExitCode(process)
      if exitCode >= 0:
        running = false
        # The process handle is closed by peekExitCode. Drain data already
        # written to the pipes. If a descendant inherited a pipe and keeps it
        # open, the unchanged deadline still bounds the whole operation.
        if not stdoutOpen and not stderrOpen:
          break
      if running or stdoutOpen or stderrOpen:
        sleep(2)
    if failed:
      stopAndReap(process, running)
  except CatchableError:
    if not failed:
      failed = true
      failureKind = hprUnavailable
    stopAndReap(process, running)
  finally:
    try: close(process) except CatchableError: discard

  if failed:
    HelperProcessResult(started: started, kind: failureKind)
  else:
    HelperProcessResult(started: started, kind: hprCompleted, exitCode: exitCode,
      output: output, error: error)
