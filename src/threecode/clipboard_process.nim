## Shared bounded POSIX helper-process support for native clipboard backends.
## Included by clipboard.nim after its common types on POSIX platforms.

import std/[monotimes, posix, times]

const
  ClipboardHelperTimeoutMs* = 2_000
  MaxClipboardErrorBytes* = 4 * 1024

type
  HelperProcessKind* = enum
    hprCompleted
    hprUnavailable  ## Executable was not found or could not be started.
    hprTimeout
    hprTooLarge

  HelperProcessResult* = object
    ## Binary stdout is kept separate from bounded diagnostic stderr.
    ## `started` distinguishes exec/start failure from a running helper whose
    ## pipes or exit status failed. Platform selectors must not treat the
    ## latter as an unavailable backend and mix another clipboard generation.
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

proc reapProcess(process: Process) {.gcsafe, raises: [].} =
  ## Direct waitpid avoids osproc timeout-retry behavior on some Nim/host
  ## combinations. Failure cleanup must not leave a zombie helper behind.
  var status = cint(0)
  while true:
    let pid = waitpid(process.processID.Pid, status, 0)
    if pid == process.processID.Pid:
      break
    if pid < 0 and errno != EINTR:
      break

proc runClipboardProcess*(executable: string; args: seq[string];
    maxOutputBytes: int; timeoutMs: int): HelperProcessResult
    {.gcsafe, raises: [].} =
  ## Direct exec without a shell. Poll and drain both pipes with nonblocking
  ## reads, cap output as it arrives, and kill/reap at the monotonic deadline.
  if executable.len == 0 or maxOutputBytes < 0 or timeoutMs < 0:
    return HelperProcessResult(kind: hprUnavailable)
  var process: Process
  try:
    process = startProcess(executable, args = args, options = {poUsePath})
  except CatchableError:
    return HelperProcessResult(kind: hprUnavailable)

  var output = newStringOfCap(min(maxOutputBytes, 64 * 1024))
  var error = newStringOfCap(256)
  var stdoutOpen = true
  var stderrOpen = true
  var failureKind = hprUnavailable
  var failed = false
  var exitCode = -1
  let started = true
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  var buffer: array[8192, char]

  template stop(kind: HelperProcessKind) =
    failed = true
    failureKind = kind
    try: kill(process) except CatchableError: discard

  try:
    discard fcntl(outputHandle(process), F_SETFL,
      fcntl(outputHandle(process), F_GETFL) or O_NONBLOCK)
    discard fcntl(errorHandle(process), F_SETFL,
      fcntl(errorHandle(process), F_GETFL) or O_NONBLOCK)
    while stdoutOpen or stderrOpen:
      if not failed and getMonoTime() >= deadline:
        stop(hprTimeout)
      if failed:
        break
      var descriptors = [TPollfd(
        fd: if stdoutOpen: outputHandle(process) else: -1,
        events: POLLIN, revents: cshort(0)),
        TPollfd(fd: if stderrOpen: errorHandle(process) else: -1,
          events: POLLIN, revents: cshort(0))]
      let waitMs = max(0, min(50,
        inMilliseconds(deadline - getMonoTime()).int))
      let ready = poll(addr descriptors[0], Tnfds(2), waitMs.cint)
      if ready < 0:
        if errno == EINTR:
          continue
        stop(hprUnavailable)
        break

      for index in 0 .. 1:
        let fd = descriptors[index].fd
        let isOutput = index == 0
        if (isOutput and not stdoutOpen) or (not isOutput and not stderrOpen):
          continue
        if (descriptors[index].revents and (POLLIN or POLLHUP or POLLERR)) == 0:
          continue
        while true:
          if not failed and getMonoTime() >= deadline:
            stop(hprTimeout)
            break
          let count = posix.read(fd, addr buffer[0], buffer.len)
          if count > 0:
            if isOutput:
              if output.len + count > maxOutputBytes:
                stop(hprTooLarge)
                break
              let oldLength = output.len
              output.setLen(oldLength + count)
              copyMem(addr output[oldLength], addr buffer[0], count)
            else:
              let remaining = MaxClipboardErrorBytes - error.len
              if remaining > 0:
                let copied = min(count, remaining)
                let oldLength = error.len
                error.setLen(oldLength + copied)
                copyMem(addr error[oldLength], addr buffer[0], copied)
          elif count == 0:
            if isOutput: stdoutOpen = false else: stderrOpen = false
            break
          else:
            if errno == EINTR:
              continue
            if errno == EAGAIN:
              break
            if isOutput: stdoutOpen = false else: stderrOpen = false
            break
        if failed:
          break

    if failed:
      reapProcess(process)
    else:
      # Pipe EOF does not prove process exit; bounded peeking handles helpers
      # that close stdout/stderr before exiting.
      while exitCode < 0:
        exitCode = peekExitCode(process)
        if exitCode >= 0:
          break
        if getMonoTime() >= deadline:
          stop(hprTimeout)
          reapProcess(process)
          break
        sleep(2)
  except CatchableError:
    if not failed:
      failed = true
      failureKind = hprUnavailable
      try: kill(process) except CatchableError: discard
    reapProcess(process)
  finally:
    try: close(process) except CatchableError: discard

  if failed:
    HelperProcessResult(started: started, kind: failureKind)
  else:
    HelperProcessResult(started: started, kind: hprCompleted, exitCode: exitCode,
      output: output, error: error)
