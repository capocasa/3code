## Session-owned child processes.
##
## Tool shells run in their own session/process group (POSIX: `setsid` or
## the sandbox box, which `setsid()`s before exec) or inside a Job Object
## (Windows), so a background descendant a completed command left behind
## is still identifiable as this session's child. This registry remembers
## those children across tool calls so retirement can stop and reap them
## before it removes a workspace directory: a surviving child holds the
## workspace cwd or open files, which blocks deletion on Windows and
## leaves stray writers behind on POSIX.
##
## Registration happens at spawn (`trackSessionChild`), and the normal
## tool teardown hands a still-populated Windows Job Object over
## (`handOffSessionJob`) instead of closing it. `stopSessionChildren`
## signals every live tracked child (group first on POSIX where the child
## owns its group), waits a bounded grace period, escalates to SIGKILL /
## TerminateJobObject, reaps what it can and reports what is left.

import std/[os, locks, times]
when defined(posix):
  import std/posix except Time
elif defined(windows):
  import std/winlean

type
  SessionChildrenStop* = object
    ## Outcome of stopping the session's children: `stopped` entries were
    ## alive and are gone, `remaining` are still alive (with `error`
    ## saying so).
    ok*: bool
    stopped*: int
    remaining*: int
    error*: string

when defined(posix):
  type
    ChildEntry = object
      pid: int
      ownGroup: bool

  var
    childLock: Lock
    children: seq[ChildEntry]
    childLockReady = false

  proc ensureChildLock() =
    if not childLockReady:
      initLock(childLock)
      childLockReady = true

  proc pidAliveRaw(pid: int): bool =
    if pid <= 0: return false
    if posix.kill(Pid(pid), 0) == 0: return true
    let e = osLastError()
    e.int32 == EPERM.int32

  proc groupAlive(pgid: int): bool =
    if pgid <= 0: return false
    if posix.kill(Pid(-pgid), 0) == 0: return true
    let e = osLastError()
    e.int32 == EPERM.int32

  proc entryAlive(e: ChildEntry): bool =
    if e.ownGroup: groupAlive(e.pid) or pidAliveRaw(e.pid)
    else: pidAliveRaw(e.pid)

  proc pruneLocked() =
    var kept: seq[ChildEntry] = @[]
    for e in children:
      if entryAlive(e): kept.add e
    children = kept

  proc trackSessionChild*(pid: int; processGroup = false) =
    ## Record a freshly spawned tool child. `processGroup` is true when the
    ## child was launched as its own session/process-group leader (POSIX
    ## `setsid` or a box that calls `setsid()`), so the whole tree can be
    ## signalled later. Already-dead entries are dropped as we go, so the
    ## registry only ever holds children that might still be alive.
    if pid <= 0: return
    ensureChildLock()
    withLock childLock:
      pruneLocked()
      for i in 0 ..< children.len:
        if children[i].pid == pid:
          children[i].ownGroup = processGroup
          return
      children.add ChildEntry(pid: pid, ownGroup: processGroup)

  proc untrackSessionChild*(pid: int) =
    ## Drop a child entry whose tree is known to be fully reaped (a plain
    ## non-group child after `waitForExit`): no group to signal later and
    ## a dead pid must not linger where pid reuse could matter.
    if pid <= 0: return
    ensureChildLock()
    withLock childLock:
      for i in countdown(children.len - 1, 0):
        if children[i].pid == pid and not children[i].ownGroup:
          children.delete(i)

  proc trackedSessionChildCount*(): int =
    ensureChildLock()
    withLock childLock:
      pruneLocked()
      result = children.len

  proc signalEntry(e: ChildEntry; sig: cint) =
    if e.ownGroup:
      discard posix.kill(Pid(-e.pid), sig)
    discard posix.kill(Pid(e.pid), sig)

  proc reapEntry(e: ChildEntry) =
    ## Collect a direct child if it is ours to reap; background
    ## descendants reparent to init and are reaped there. ECHILD is fine.
    var status: cint = 0
    discard posix.waitpid(Pid(e.pid), status, WNOHANG)

  proc stopSessionChildren*(graceMs = 1000): SessionChildrenStop =
    ## Stop and reap every tracked session-owned child: SIGTERM to the
    ## child (and its process group when it owns one), a bounded wait of
    ## `graceMs`, then SIGKILL for survivors, then reap and drop the
    ## entries that are gone. `remaining > 0` means the children could
    ## not be stopped and retirement must not proceed.
    ensureChildLock()
    var live: seq[ChildEntry] = @[]
    withLock childLock:
      pruneLocked()
      live = children
    if live.len > 0:
      for e in live:
        signalEntry(e, SIGTERM)
      let deadline = epochTime() + float(graceMs) / 1000.0
      while true:
        var anyAlive = false
        for e in live:
          if entryAlive(e):
            anyAlive = true
            break
        if not anyAlive or epochTime() >= deadline: break
        sleep(10)
      for e in live:
        if entryAlive(e):
          signalEntry(e, SIGKILL)
          reapEntry(e)
      let killDeadline = epochTime() + 2.0
      while true:
        var anyAlive = false
        for e in live:
          if entryAlive(e):
            anyAlive = true
            break
        if not anyAlive or epochTime() >= killDeadline: break
        sleep(10)
      for e in live:
        if not entryAlive(e):
          reapEntry(e)
    var stillAlive: seq[ChildEntry] = @[]
    var stopped = 0
    withLock childLock:
      for e in children:
        if entryAlive(e): stillAlive.add e
        else: inc stopped
      children = stillAlive
    result.stopped = stopped
    result.remaining = stillAlive.len
    result.ok = stillAlive.len == 0
    if not result.ok:
      result.error = "could not stop " & $stillAlive.len &
        " session-owned child process" &
        (if stillAlive.len == 1: "" else: "es")

elif defined(windows):
  type
    ChildEntry = object
      pid: int
      job: Handle

  var
    childLock: Lock
    children: seq[ChildEntry]
    childLockReady = false

  const
    JobObjectBasicAccountingInformation = 1'i32

  type
    JobAccounting = object
      totalUserTime: int64
      totalKernelTime: int64
      thisPeriodTotalUserTime: int64
      thisPeriodTotalKernelTime: int64
      totalPageFaultCount: uint32
      totalProcesses: uint32
      activeProcesses: uint32
      totalTerminatedProcesses: uint32

  proc createJobObject(lpJobAttributes, lpName: pointer): Handle {.stdcall,
      dynlib: "kernel32", importc: "CreateJobObjectA".}
  proc terminateJobObject(hJob: Handle, uExitCode: int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "TerminateJobObject".}
  proc queryInformationJobObject(hJob: Handle, infoClass: int32,
      info: pointer, infoLen: int32, retLen: pointer): int32 {.stdcall,
      dynlib: "kernel32", importc: "QueryInformationJobObject".}
  proc openProcess(dwDesiredAccess, bInheritHandle,
      dwProcessId: int32): Handle {.stdcall, dynlib: "kernel32",
      importc: "OpenProcess".}
  proc terminateProcess(hProcess: Handle, uExitCode: int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "TerminateProcess".}
  proc waitForSingleObject(hHandle: Handle, ms: int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "WaitForSingleObject".}
  const
    ProcessTerminate = 0x0001'i32
    WaitObject0 = 0'i32

  proc ensureChildLock() =
    if not childLockReady:
      initLock(childLock)
      childLockReady = true

  proc jobActiveProcesses(job: Handle): int =
    if job == 0: return 0
    var acc: JobAccounting
    if queryInformationJobObject(job,
        JobObjectBasicAccountingInformation, addr acc,
        int32(sizeof(acc)), nil) == 0:
      return -1
    int(acc.activeProcesses)

  proc trackSessionChild*(pid: int; processGroup = false) =
    ## Record a fresh Windows tool child (the Job Object is attached by
    ## `handOffSessionJob` once the run's own watcher stops).
    if pid <= 0: return
    ensureChildLock()
    withLock childLock:
      for e in children:
        if e.pid == pid and e.job == 0: return
      children.add ChildEntry(pid: pid, job: 0)

  proc handOffSessionJob*(job: Handle) =
    ## Keep a Job Object alive for retirement when it still holds
    ## processes (background descendants of a completed tool); close it
    ## right away when it is empty. Keeps the Job Object registry bounded
    ## over a long session.
    if job == 0: return
    ensureChildLock()
    let active = jobActiveProcesses(job)
    if active <= 0:
      discard closeHandle(job)
      return
    withLock childLock:
      # The Job Object covers this run's process tree: drop the plain pid
      # entry so stopping does not double-signal.
      var kept: seq[ChildEntry] = @[]
      for e in children:
        if e.job != 0: kept.add e
      children = kept
      children.add ChildEntry(pid: 0, job: job)

  proc untrackSessionChild*(pid: int) =
    if pid <= 0: return
    ensureChildLock()
    withLock childLock:
      for i in countdown(children.len - 1, 0):
        if children[i].pid == pid and children[i].job == 0:
          children.delete(i)

  proc trackedSessionChildCount*(): int =
    ensureChildLock()
    withLock childLock:
      result = children.len

  proc stopSessionChildren*(graceMs = 1000): SessionChildrenStop =
    ## Stop and reap every tracked session-owned child: terminate the
    ## tracked Job Objects and processes, wait up to `graceMs` for them
    ## to exit, then close every retained handle. A remaining live child
    ## reports an error and blocks retirement.
    ensureChildLock()
    var entries: seq[ChildEntry] = @[]
    withLock childLock:
      entries = children
      children = @[]
    var stopped = 0
    var still = 0
    for e in entries:
      if e.job != 0:
        discard terminateJobObject(e.job, 1'i32)
      elif e.pid > 0:
        let h = openProcess(ProcessTerminate, 0'i32, int32(e.pid))
        if h == 0:
          # The process is already gone (or inaccessible): nothing left to
          # stop for this entry.
          inc stopped
        else:
          discard terminateProcess(h, 1'i32)
          let waited = waitForSingleObject(h, graceMs.int32)
          discard closeHandle(h)
          if waited == WaitObject0: inc stopped
          else: inc still
    for e in entries:
      if e.job != 0:
        let active = jobActiveProcesses(e.job)
        if active > 0:
          inc still
        else:
          inc stopped
        discard closeHandle(e.job)
    result.stopped = stopped
    result.remaining = still
    result.ok = still == 0
    if not result.ok:
      result.error = "could not stop " & $still &
        " session-owned child process" & (if still == 1: "" else: "es")

else:
  proc trackSessionChild*(pid: int; processGroup = false) = discard
  proc untrackSessionChild*(pid: int) = discard
  proc trackedSessionChildCount*(): int = 0
  proc stopSessionChildren*(graceMs = 1000): SessionChildrenStop =
    SessionChildrenStop(ok: true)
