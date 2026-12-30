## Streaming bash execution using osproc.startProcess.
##
## Runs a shell command with stdout piped for line-by-line reading.
## stderr is merged into stdout (2>&1) so it appears inline as it would
## in a real terminal. Each complete line is forwarded to the `onLine`
## callback for live display. Returns the raw merged output and the
## exit code — clipping and post-processing live in `actions.nim`.

import std/[atomics, os, osproc, strformat, strtabs, strutils, tables, terminal, times]
when defined(posix):
  import std/posix except Time
  import std/termios
else:
  import std/streams
import types, util, shell, sandbox, sessionprocs
import runtime
when defined(windows):
  import registry
  import sandwall
  import sandwall/wall as sandwallWall

when defined(windows):
  var wallWarnShown = false  ## one Windows wall warning per run

var toolWaitTickHook: proc() {.closure.}
  ## The controller's in-turn beat while a tool runs: called once per
  ## poll window of the output wait below. A long tool (a build, a test
  ## run) is a turn's other long blocking phase, so the owner of the live
  ## history gets the same moment it gets from the streaming wait (see
  ## api.nim's `setNetPollTickHook`). POSIX only: the Windows reader has
  ## no poll window, so an aside typed there fires at the tool boundary.
  ## Nil until a frontend installs one.

type
  ToolStartGate* = proc (): tuple[ok: bool; error: string] {.closure.}
    ## Consulted immediately before `runStreamingBash` creates its temp
    ## dir or spawns the shell. The turn loop installs one so a first-turn
    ## tool call can never start before the pending snapshot exists, is
    ## locked and entered. A false result aborts the run with the error.

var toolStartGate: ToolStartGate = nil

proc getToolStartGate*(): ToolStartGate = toolStartGate

proc setToolStartGate*(gate: ToolStartGate) =
  toolStartGate = gate

proc setToolWaitTickHook*(hook: proc() {.closure.}) =
  toolWaitTickHook = hook

proc hookToolWaitTick() =
  if toolWaitTickHook != nil: toolWaitTickHook()

var cachedPosixShell* {.threadvar.}: string
  ## Memoized ambient POSIX-shell resolution (the part of shPath below
  ## the config overrides). Tests reset it to pin `$SHELL`.

const NonPosixShells = ["fish", "nu", "nushell", "elvish", "xonsh",
                        "csh", "tcsh", "powershell", "pwsh", "sh",
                        "dash", "ash", "busybox", "ksh", "mksh"]
  ## `sh`/`dash`/`ash`/`busybox` are excluded even as `$SHELL`: the
  ## tool's contract is bash, and they drop the bash-only constructs
  ## models write. `ksh`/`mksh` are POSIX-but-not-bash-compatible
  ## (no `PIPESTATUS`, no `&>`, different `[[ ]]` semantics).

proc shellUsable(path: string): bool =
  ## The interpreter must exist and actually run a POSIX one-liner:
  ## `$SHELL` can name a login shell whose binary is gone (a chsh
  ## without install, a removed brew formula), and a shell that cannot
  ## parse `echo` would fail every bash call in confusing ways.
  if path.len == 0 or not fileExists(path): return false
  try:
    let (outp, code) = execCmdEx(quoteShell(path) & " -c 'echo 3code-shell-ok'")
    result = code == 0 and outp.strip == "3code-shell-ok"
  except CatchableError:
    result = false

proc posixShellFamily(path: string): bool =
  ## `$SHELL` names the shell 3code was started in, but the tool's
  ## contract is bash: fish, nushell, elvish, xonsh, the csh family,
  ## and the plain-POSIX shells (sh/dash/ash/ksh) parse a different
  ## or reduced language, so they are skipped in favor of the
  ## bash/zsh fallback instead of breaking every command.
  result = path.lastPathPart.toLowerAscii notin NonPosixShells

proc shPath*(): string =
  ## POSIX interpreter for the bash tool. A `bash_path` or `bash`
  ## config value that names an existing file wins, so the same
  ## setting works on every OS. Otherwise the shell 3code was started
  ## in (`$SHELL`, the login shell) when it is a working
  ## bash-compatible shell, then bash, then zsh: the tool's contract
  ## (and every prompt) says bash, while /bin/sh is dash on
  ## Debian/Ubuntu, which drops the bash-only constructs models write
  ## (`PIPESTATUS`, `[[ ]]`, multiline heredocs) in confusing ways
  ## (community thread 15). There is no sh fallback: silently
  ## running a shell that rejects the language the prompts teach is
  ## the bug this order exists to prevent, so a host with no
  ## bash-compatible shell halts with an error instead of degrading.
  when declared(bashPathOverride):
    if bashPathOverride.len > 0 and fileExists(bashPathOverride):
      return bashPathOverride
  when declared(bashSourcePref):
    if bashSourcePref.len > 0 and bashSourcePref != "auto" and
        fileExists(bashSourcePref):
      return bashSourcePref
  if cachedPosixShell.len > 0: return cachedPosixShell
  result = ""
  block:
    let login = getEnv("SHELL")
    if posixShellFamily(login) and shellUsable(login):
      result = login
  if result.len == 0:
    let exe = findExe("bash")
    if exe.len > 0: result = exe
  if result.len == 0:
    for cand in ["/bin/bash", "/usr/bin/bash", "/usr/local/bin/bash",
                 "/opt/homebrew/bin/bash"]:
      if fileExists(cand): result = cand; break
  if result.len == 0:
    let exe = findExe("zsh")
    if exe.len > 0: result = exe
  if result.len == 0:
    for cand in ["/bin/zsh", "/usr/bin/zsh", "/usr/local/bin/zsh",
                 "/opt/homebrew/bin/zsh"]:
      if fileExists(cand): result = cand; break
  if result.len == 0:
    die "no bash-compatible shell found (looked for $SHELL, bash, zsh). " &
        "Install bash (e.g. 'pkg install bash' on Termux, 'apk add bash' " &
        "on Alpine) or set 'bash = <path>' in the config."
  cachedPosixShell = result

when defined(windows):
  var cachedBash* {.threadvar.}: string
  var msysExecGranted = false

  proc bundledGitRoot*(): string =
    ## Root of the 3code-owned PortableGit tree
    ## (`%LOCALAPPDATA%\3code\git`), dropped by the main-channel
    ## installer. Under a private profile like the legacy MSYS2 tree, so
    ## the sandwall account cannot read it without a runtime grant
    ## (see runStreamingBash).
    result = getEnv("LOCALAPPDATA") & r"\3code\git"

  proc bundledGitBash(): string =
    ## The installer's PortableGit tree ships the same two bashes as a
    ## Git for Windows install: `bin\bash.exe`, a launcher that exports
    ## MSYSTEM and builds a PATH carrying the full unix toolset, and
    ## `usr\bin\bash.exe`, the bare MSYS2 shell. Prefer the launcher
    ## (same rationale as gitForWindowsBash); fall back to the bare
    ## shell.
    let root = bundledGitRoot()
    for b in [root / "bin" / "bash.exe", root / "usr" / "bin" / "bash.exe"]:
      if fileExists(b): return b
    return ""

  proc bundledMsys2Root*(): string =
    ## Root of the 3code-owned MSYS2 tree (`%LOCALAPPDATA%\3code\msys64`).
    ## Under a private profile, so the sandwall account cannot read the
    ## tree in it without an explicit grant; callers stamp that at run
    ## time (see runBash) where the invoking user's own path is known.
    result = getEnv("LOCALAPPDATA") & r"\3code\msys64"

  proc bundledMsys2Bash(): string =
    ## The legacy installer dropped an MSYS2 tree into the 3code app dir
    ## (`%LOCALAPPDATA%\3code\msys64`). Installs from that era keep
    ## working; new installs find bash elsewhere.
    result = bundledMsys2Root() & r"\usr\bin\bash.exe"

  proc systemMsys2Bash(): string =
    ## A standalone MSYS2 install. The installer's default root is
    ## `C:\msys64`; `%ProgramFiles%\msys64` covers a non-default drive
    ## letter chosen in the GUI installer.
    for root in [r"C:\msys64", getEnv("ProgramFiles") / "msys64"]:
      let bash = root / "usr" / "bin" / "bash.exe"
      if fileExists(bash): return bash
    return ""

  proc gitForWindowsRoots(): seq[string] =
    ## Candidate roots of a Git for Windows install, most explicit first.
    ## The registry `InstallPath` is what Git's own installer writes, so
    ## it survives a non-standard install dir; the env-var roots cover the
    ## default install without a registry read and the 32-bit-3code-on-
    ## 64-bit case (a 32-bit process sees `ProgramFiles` as the (x86) tree
    ## but `ProgramW6432` as the real one); `%LOCALAPPDATA%\Programs` is
    ## where a per-user Git lands when installed without admin rights.
    try:
      let reg = getUnicodeValue(r"SOFTWARE\GitForWindows", "InstallPath",
                                HKEY_LOCAL_MACHINE)
      if reg.len > 0: result.add reg
    except CatchableError:
      discard
    for name in ["ProgramFiles", "ProgramW6432", "ProgramFiles(x86)"]:
      let root = getEnv(name)
      if root.len > 0: result.add root / "Git"
    let local = getEnv("LOCALAPPDATA")
    if local.len > 0: result.add local / "Programs" / "Git"

  proc gitForWindowsBash(): string =
    ## Git for Windows ships two bashes: `bin\bash.exe`, a launcher that
    ## exports MSYSTEM and builds a PATH carrying the full unix toolset
    ## plus `git.exe`, and `usr\bin\bash.exe`, the bare MSYS2 shell that
    ## resolves nothing without an explicit PATH. Prefer the launcher;
    ## fall back to the bare shell for portable layouts that lack it.
    let roots = gitForWindowsRoots()
    for root in roots:
      let launcher = root / "bin" / "bash.exe"
      if fileExists(launcher): return launcher
    for root in roots:
      let raw = root / "usr" / "bin" / "bash.exe"
      if fileExists(raw): return raw
    return ""

  proc toPosixPath(path: string): string =
    ## Convert a Windows path to the form MSYS2 bash accepts in every
    ## tree, full or stripped. The historical /c/... form needs an
    ## /etc/fstab cygdrive entry ("none / cygdrive binary,posix=0 0")
    ## that a stripped MinGit-style tree lacks: bash then fails with
    ## "No such file or directory" on the script and stdin paths. A
    ## Windows path with forward slashes (C:/Users/foo) is converted
    ## by the msys runtime itself in all layouts, fstab or not.
    result = path.replace('\\', '/')

  proc bundledRootOf*(bashPath: string): string =
    ## The 3code-owned tree (PortableGit or legacy MSYS2) the resolved
    ## bash lives under, or "" for a system-wide install. The sandwall
    ## account cannot traverse the invoking user's private profile, so
    ## the sandbox stamp in runStreamingBash grants read+execute on
    ## exactly this root, in the user's own context.
    for root in [bundledGitRoot(), bundledMsys2Root()]:
      if root.len > 0 and
          bashPath.toLowerAscii.startsWith(root.toLowerAscii & "\\"):
        return root
    return ""

  proc resolveBash*(): string =
    ## Windows bash resolution, run once at startup. Order: an explicit
    ## config override (`bash_path`, or `bash` with a full path)
    ## always wins, then the installer's own PortableGit tree
    ## (`%LOCALAPPDATA%\3code\git`, the version the installer pinned),
    ## then Git for Windows (the standard source: `winget install Git.Git`
    ## and 3code has a shell), then a standalone MSYS2 install, then the
    ## legacy 3code-installed MSYS2 tree (deprioritized: the
    ## release-channel installer still drops it, and old installs are in
    ## the wild). `bash = "auto"` (the default) keeps this order.
    ## Returns "" when none is found; the startup guard then warns and
    ## disables the bash tool.
    if cachedBash.len > 0: return cachedBash
    when declared(bashPathOverride):
      if bashPathOverride.len > 0 and fileExists(bashPathOverride):
        cachedBash = bashPathOverride
        return bashPathOverride
    when declared(bashSourcePref):
      if bashSourcePref.len > 0 and bashSourcePref != "auto" and
          fileExists(bashSourcePref):
        cachedBash = bashSourcePref
        return bashSourcePref
    for cand in [bundledGitBash(), gitForWindowsBash(), systemMsys2Bash(),
                 bundledMsys2Bash()]:
      if cand.len > 0 and fileExists(cand):
        cachedBash = cand
        return cand
    return ""

const PartialLineFlushMs = 700

var shellDiagPrefix {.threadvar.}: string
  ## Wrapper-script path as the shell knows it; set for the duration of one
  ## bash command, see `stripShellDiagPrefix`.

proc stripShellDiagPrefix*(line, prefix: string): string =
  ## Drop the shell's own lead-in on diagnostics about the wrapper script.
  ## Bash spells it `<wrapper>: line N: ` (`C:/.../Temp/3code_bash_123/
  ## cmd.sh: line 4: cd: /x: No such file or directory`); zsh, the macOS
  ## `$SHELL`, spells it `<wrapper>:N: ` for a plain command and
  ## `<wrapper>:<func>:N: ` when the failing call sits in a builtin
  ## (`cmd.sh:cd:3: no such file or directory: /x`). The wrapper is a temp
  ## file, so either form reads like a project file and buries the
  ## message. `command_not_found_handle` covers only bash's not-found
  ## message, so the rest is stripped here; the message text and the exit
  ## status stay exactly as the shell reported them (zsh also orders its
  ## words differently, `foo: permission denied` vs bash's
  ## `/x: Permission denied`, and that stays as reported).
  if prefix.len == 0 or not line.startsWith(prefix):
    return line
  var i = prefix.len
  # `<wrapper>: line N: ` (bash) or `<wrapper>:[func:]N: ` (zsh).
  if line[i ..< min(line.len, i + 6)] == ": line":
    i += 6
  elif i < line.len and line[i] == ':':
    inc i
    # zsh's optional function/builtin name: a word ending in ':' before
    # the digits. Only taken when what follows the word is `<digits>: `,
    # so a plain `<wrapper>:4: …` (digits right away) skips it.
    var j = i
    while j < line.len and line[j] notin {':', ' ', '\t'}: inc j
    if j > i and j < line.len and line[j] == ':':
      var k = j + 1
      let firstDigit = k
      while k < line.len and line[k] in {'0'..'9'}: inc k
      if k > firstDigit and k + 1 < line.len and line[k] == ':' and
          line[k + 1] == ' ':
        i = j + 1
  else:
    return line
  while i < line.len and line[i] == ' ': inc i
  let firstDigit = i
  while i < line.len and line[i] in {'0'..'9'}: inc i
  if i == firstDigit or i + 2 > line.len or line[i] != ':' or
      line[i + 1] != ' ':
    return line
  line[i + 2 .. ^1]

type
  LineAcc = object
    ## One physical output line under terminal semantics: `phys` is the
    ## on-screen text, `col` the cursor's column within it. A bare `\r`
    ## (curl's classic progress meter, spinner rewrites) moves the column
    ## home and lets following chars overwrite the line in place instead of
    ## appending — stripping `\r` used to concatenate every meter snapshot
    ## into one unbounded mega-line that outgrew the viewport and flickered.
    ## Tool output that is itself terminal frames (a nested TUI under a
    ## pipe) also carries cursor controls, and the rows this accumulator
    ## emits are painted into the fat prompt at computed positions: a
    ## literal CUU/EL painted mid-row moved the real cursor and stacked
    ## duplicated bars/prompts up the screen. Vertical moves therefore end
    ## the line, EL clears it, CUB/CUF move within it, and everything else
    ## that would move or query the terminal is dropped (SGR colors are
    ## kept: they are inert when repainted). `pend` holds an escape split
    ## across read chunks.
    phys: string
    col: int
    pend: string

proc feedLineChar(a: var LineAcc; ch: char) =
  if a.col > a.phys.len:
    a.phys.add repeat(' ', a.col - a.phys.len)
  if a.col < a.phys.len:
    a.phys[a.col] = ch
  else:
    a.phys.add ch
  inc a.col

proc accFirstParam(params: string; default: int): int =
  ## First numeric parameter of a CSI sequence (`""`/private-marked →
  ## `default`), per ECMA-48: a 0 parameter means the default count.
  var i = 0
  var n = 0
  var seen = false
  while i < params.len and params[i] in {'0'..'9'}:
    n = n * 10 + (ord(params[i]) - ord('0'))
    seen = true
    inc i
  if not seen or n == 0: default else: n

proc accEraseLine(a: var LineAcc; mode: int) =
  case mode
  of 1:
    if a.phys.len > 0:
      a.phys.delete(0 .. min(a.col, a.phys.len - 1))
    a.col = 0
  of 2:
    a.phys.setLen(0)
    a.col = 0
  else:
    a.phys.setLen(min(a.col, a.phys.len))

proc emitCompleteLine(rawOut: var string; acc: var LineAcc;
                      onLine: proc(line: string);
                      partialShown: var bool; partialText: var string;
                      suppress: var bool) =
  let text = stripShellDiagPrefix(acc.phys, shellDiagPrefix)
  rawOut.add text & "\n"
  if onLine != nil and not suppress and
      not (partialShown and partialText == acc.phys):
    onLine(text)
  acc = LineAcc()
  partialShown = false
  partialText.setLen(0)

proc flushAccLine(rawOut: var string; acc: var LineAcc;
                  onLine: proc(line: string);
                  partialShown: var bool; partialText: var string;
                  suppress: var bool) =
  ## The logical cursor left this line (vertical move, screen clear): what
  ## accumulated is a complete line. An empty accumulator needs no row.
  if acc.phys.len > 0:
    emitCompleteLine(rawOut, acc, onLine, partialShown, partialText, suppress)
  else:
    acc.col = 0

proc feedEscape(rawOut: var string; acc: var LineAcc; buf: string; i: int;
                onLine: proc(line: string);
                partialShown: var bool; partialText: var string;
                suppress: var bool): int =
  ## Interpret one escape sequence starting at `buf[i] == '\x1b'` against
  ## the single-line model. Returns bytes consumed, or 0 when the sequence
  ## is split across chunks (caller stashes the tail in `pend`). A sequence
  ## longer than 64 bytes without a final byte is malformed garbage: drop
  ## just the ESC and let the rest read as text.
  if i + 1 >= buf.len:
    return 0
  case buf[i + 1]
  of '[':
    var j = i + 2
    while j < buf.len and
        buf[j] in {'0'..'9', ';', ':', '?', '<', '=', '>', ' ', '!', '"',
                   '\'', '$', '}'}:
      inc j
    if j >= buf.len:
      return if buf.len - i > 64: 1 else: 0
    let final = buf[j]
    let params = buf[i + 2 ..< j]
    case final
    of 'm':
      # Color is inert when the row is repainted; keep it on a growing
      # line, drop it mid-overwrite (inserting bytes there would shift
      # the overwrite column). `col` is a byte index into phys, so the
      # appended bytes advance it or the next char overwrites them.
      if acc.col >= acc.phys.len:
        acc.phys.add buf[i ..< j + 1]
        acc.col = acc.phys.len
    of 'K':
      accEraseLine(acc, accFirstParam(params, 0))
    of 'C':
      acc.col += accFirstParam(params, 1)
    of 'D':
      acc.col = max(0, acc.col - accFirstParam(params, 1))
    of 'A', 'B', 'E', 'F', 'H', 'f', 'd', 'J', 'r':
      # Vertical or absolute positioning: the current line ends here.
      flushAccLine(rawOut, acc, onLine, partialShown, partialText, suppress)
    else:
      discard
    result = j - i + 1
  of ']':
    # OSC (terminal queries, title): drop through BEL or ST.
    let limit = min(buf.len, i + 512)
    var j = i + 2
    while j < limit:
      if buf[j] == '\x07':
        return j - i + 1
      if buf[j] == '\x1b' and j + 1 < buf.len and buf[j + 1] == '\\':
        return j - i + 2
      inc j
    if j >= buf.len:
      return 0
    result = 2
  else:
    # Two-byte escapes. RI (reverse index) is a vertical move; the rest
    # (charset designation consumes one more byte) cannot affect a line.
    if buf[i + 1] == 'M':
      flushAccLine(rawOut, acc, onLine, partialShown, partialText, suppress)
    if buf[i + 1] in {'(', ')', '*', '+'} and i + 2 < buf.len:
      result = 3
    else:
      result = 2

proc feedOutputChunk(rawOut: var string; acc: var LineAcc; chunk: string;
                     onLine: proc(line: string);
                     partialShown: var bool; partialText: var string;
                     suppress: var bool) =
  var buf = chunk
  if acc.pend.len > 0:
    buf = acc.pend & chunk
    acc.pend.setLen(0)
  var i = 0
  while i < buf.len:
    let ch = buf[i]
    if ch == '\x00':
      suppress = true
    elif ch == '\n':
      emitCompleteLine(rawOut, acc, onLine, partialShown, partialText, suppress)
    elif ch == '\r':
      acc.col = 0
    elif ch == '\b':
      acc.col = max(0, acc.col - 1)
    elif ch == '\x1b':
      let used = feedEscape(rawOut, acc, buf, i, onLine, partialShown,
                            partialText, suppress)
      if used == 0:
        acc.pend = buf[i ..< buf.len]
        return
      i += used
      continue
    elif ch < ' ' and ch != '\t':
      discard
    else:
      feedLineChar(acc, ch)
    inc i

proc emitPartialLine(acc: LineAcc; onLine: proc(line: string);
                     partialShown: var bool; partialText: var string;
                     suppress: var bool) =
  if onLine != nil and not suppress and acc.phys.len > 0 and
      (not partialShown or partialText != acc.phys):
    onLine(stripShellDiagPrefix(acc.phys, shellDiagPrefix))
    partialShown = true
    partialText = acc.phys

proc emitFinalPartial(rawOut: var string; acc: var LineAcc;
                      onLine: proc(line: string);
                      partialShown: var bool; partialText: var string;
                      suppress: var bool) =
  if acc.phys.len == 0:
    return
  emitCompleteLine(rawOut, acc, onLine, partialShown, partialText, suppress)

when defined(posix):
  proc readChunk(buf: var array[4096, char]; n: int): string =
    result = newString(n)
    if n > 0:
      copyMem(addr result[0], addr buf[0], n)

  proc readAvailableOutput(p: Process, rawOut: var string;
                           acc: var LineAcc;
                           onLine: proc(line: string)) =
    var partialShown = false
    var partialText = ""
    var suppress = false
    var lastActivity = epochTime()
    var processExited = false
    let fd = cint(p.outputHandle)

    while true:
      var pfd: TPollfd
      pfd.fd = fd
      pfd.events = POLLIN or POLLHUP or POLLERR
      let r = poll(addr pfd, 1.Tnfds, 100.cint)
      if r > 0 and (pfd.revents and POLLIN) != 0:
        var buf: array[4096, char]
        let n = posix.read(fd, addr buf[0], buf.len)
        if n > 0:
          feedOutputChunk(rawOut, acc, readChunk(buf, n.int),
                          onLine, partialShown, partialText, suppress)
          lastActivity = epochTime()
        else:
          processExited = true
      elif p.peekExitCode != -1:
        processExited = true

      hookToolWaitTick()

      if acc.phys.len > 0 and
          (epochTime() - lastActivity) * 1000 >= PartialLineFlushMs.float:
        emitPartialLine(acc, onLine, partialShown, partialText, suppress)

      if processExited:
        while true:
          var pfdDrain: TPollfd
          pfdDrain.fd = fd
          pfdDrain.events = POLLIN
          let rd = poll(addr pfdDrain, 1.Tnfds, 0.cint)
          if rd <= 0 or (pfdDrain.revents and POLLIN) == 0:
            break
          var buf: array[4096, char]
          let n = posix.read(fd, addr buf[0], buf.len)
          if n <= 0:
            break
          feedOutputChunk(rawOut, acc, readChunk(buf, n.int),
                          onLine, partialShown, partialText, suppress)
        break

    emitFinalPartial(rawOut, acc, onLine, partialShown, partialText, suppress)

when defined(posix):
  var
    toolCancelStop: Atomic[bool]
    toolCancelHit: Atomic[bool]
    toolCancelPid: Atomic[int]
    toolStdinWatcherEnabled: Atomic[bool]
    toolCancelThread: Thread[void]
    toolCancelActive: bool
    toolCancelOrig: Termios
    toolCancelOrigValid: bool
    # Native bash timeout. We don't depend on an external `timeout`/`gtimeout`
    # binary (absent on stock macOS, which broke every tool call there). A
    # watchdog thread sleeps `cap` seconds, then signals the process group and
    # sets this flag so the read loop bails and the caller maps it to exit 124
    # (GNU timeout's convention).
    toolTimedOut: Atomic[bool]
    toolTimeoutStop: Atomic[bool]
    toolTimeoutThread: Thread[void]
    toolTimeoutCap: Atomic[int]
    toolCancelRequested: Atomic[bool]
      ## A user cancel landed on the running tool. `cancelActiveTool`
      ## only records it and sends SIGTERM (it also runs from signal
      ## context, where spawning a killer thread is not safe); the run's
      ## watcher thread escalates to SIGKILL after the grace window.

  const ToolCancelKillGraceS = 1.5
    ## How long a cancelled command gets to act on SIGTERM before the
    ## process tree is killed outright. A shell waiting on a foreground
    ## child defers SIGTERM until that child exits, and plenty of
    ## long-running tools (dev servers, builds, wrappers) install their
    ## own TERM handler: without the escalation the turn stayed parked
    ## until the command finished on its own, which surfaced
    ## "interrupted by user" only after the command was complete.

  toolStdinWatcherEnabled.store(true, moRelaxed)

  proc signalToolProcessTree(pid: int; signal: cint) {.gcsafe.} =
    ## Streamed tools run in their own process group when `setsid` is
    ## available. Signal the group first so wrappers such as `timeout` and
    ## their child shell do not leave the visible tool stuck after Ctrl-C.
    if pid <= 0: return
    discard posix.kill(Pid(-pid), signal)
    discard posix.kill(Pid(pid), signal)

  proc cancelActiveTool*() {.gcsafe.} =
    let pid = toolCancelPid.load(moRelaxed)
    if pid <= 0: return
    # Flag before the signal: a watcher that observes the TERM already
    # knows the escalation is owed.
    toolCancelRequested.store(true, moRelaxed)
    signalToolProcessTree(pid, SIGTERM)

  proc setToolStdinWatcherEnabled*(enabled: bool) {.gcsafe.} =
    toolStdinWatcherEnabled.store(enabled, moRelease)

  proc toolStdinWatcherOn*(): bool {.gcsafe.} =
    toolStdinWatcherEnabled.load(moAcquire)

  proc restoreToolCancelTermios() =
    if toolCancelOrigValid:
      discard tcSetAttr(0.cint, TCSANOW, addr toolCancelOrig)
      toolCancelOrigValid = false

  proc drainToolCancelInput() =
    if isatty(0.cint) == 0: return
    while true:
      var pfd: TPollfd
      pfd.fd = 0.cint
      pfd.events = POLLIN
      let r = poll(addr pfd, 1.Tnfds, 0.cint)
      if r <= 0 or (pfd.revents and POLLIN) == 0:
        break
      var buf: array[64, char]
      let n = posix.read(0.cint, addr buf[0], buf.len)
      if n <= 0:
        break
      {.cast(gcsafe).}:
        # Same stdin-sharing contract as the turn's cancel watcher: bytes
        # that are not the tool-cancel keys belong to the prompt editor.
        discard stashTypedBytes(addr buf, n.int, {0x03'u8, 0x1b'u8})

  proc isAlive(pid: Pid): bool {.inline.} =
    ## Check if a process is still alive using kill(pid, 0).
    posix.kill(pid, 0) == 0

  proc toolCancelLoop() {.thread, nimcall.} =
    while not toolCancelStop.load(moRelaxed):
      var pfd: TPollfd
      pfd.fd = 0.cint
      pfd.events = POLLIN
      let r = poll(addr pfd, 1.Tnfds, 100.cint)
      if r > 0 and (pfd.revents and POLLIN) != 0:
        var buf: array[64, char]
        let n = posix.read(0.cint, addr buf[0], buf.len)
        if n > 0:
          {.cast(gcsafe).}:
            if stashTypedBytes(addr buf, n.int, {0x03'u8, 0x1b'u8}):
              toolCancelHit.store(true, moRelaxed)
              cancelActiveTool()
              let pid = toolCancelPid.load(moRelaxed)
              if pid > 0:
                for _ in 0..<20:
                  if not isAlive(Pid(pid)): break
                  sleep(100)
                if isAlive(Pid(pid)):
                  signalToolProcessTree(pid, SIGKILL)
              return

  proc toolTimeoutLoop() {.thread, nimcall.} =
    let deadline = epochTime() + toolTimeoutCap.load(moRelaxed).float
    var cancelKillAt = 0.0
    var escalated = false
    while not toolTimeoutStop.load(moRelaxed):
      # A cancelled command that ignored SIGTERM keeps this loop's owner
      # blocked in waitForExit; SIGKILL the tree once the grace window
      # has passed. One shot: SIGKILL cannot be handled, so a second
      # attempt only buys a pid-reuse hazard (the caller reaps and
      # stops this watcher as soon as the child dies).
      let pid = toolCancelPid.load(moRelaxed)
      if pid > 0 and not escalated and toolCancelRequested.load(moRelaxed):
        if cancelKillAt == 0.0:
          cancelKillAt = epochTime() + ToolCancelKillGraceS
        elif epochTime() >= cancelKillAt:
          escalated = true
          # A child reaped in the meantime leaves the pid invalid.
          if isAlive(Pid(pid)): signalToolProcessTree(pid, SIGKILL)
      if epochTime() >= deadline:
        if pid > 0:
          toolTimedOut.store(true, moRelaxed)
          signalToolProcessTree(pid, SIGTERM)
          sleep(200)
          signalToolProcessTree(pid, SIGKILL)
        return
      sleep(100)

  proc startToolTimeoutWatcher(cap: int) =
    toolTimeoutCap.store(cap, moRelaxed)
    toolTimedOut.store(false, moRelaxed)
    toolTimeoutStop.store(false, moRelaxed)
    createThread(toolTimeoutThread, toolTimeoutLoop)

  proc stopToolTimeoutWatcher(): bool =
    result = toolTimedOut.load(moRelaxed)
    toolTimeoutStop.store(true, moRelaxed)
    try: joinThread(toolTimeoutThread) except CatchableError: discard

  proc startToolCancelWatcher(pid: int) =
    # Reset the per-run flags before publishing the pid, so a cancel
    # that observes this run's pid sets a request this run's watcher
    # honors (one that lands earlier is dropped by cancelActiveTool's
    # pid guard instead of being erased here).
    toolCancelHit.store(false, moRelaxed)
    toolCancelRequested.store(false, moRelaxed)
    toolCancelPid.store(pid, moRelaxed)
    if not toolStdinWatcherEnabled.load(moAcquire): return
    if toolCancelActive: return
    if isatty(0.cint) == 0: return
    var t: Termios
    if tcGetAttr(0.cint, addr t) != 0: return
    toolCancelOrig = t
    toolCancelOrigValid = true
    t.c_lflag = t.c_lflag and not Cflag(ICANON or ECHO or ISIG)
    t.c_cc[VMIN] = 0.char
    t.c_cc[VTIME] = 0.char
    if tcSetAttr(0.cint, TCSANOW, addr t) != 0:
      toolCancelOrigValid = false
      return
    toolCancelStop.store(false, moRelaxed)
    createThread(toolCancelThread, toolCancelLoop)
    toolCancelActive = true

  proc stopToolCancelWatcher(): bool =
    result = toolCancelHit.load(moRelaxed)
    if toolCancelActive:
      toolCancelStop.store(true, moRelaxed)
      joinThread(toolCancelThread)
      toolCancelActive = false
      drainToolCancelInput()
      restoreToolCancelTermios()
      result = result or toolCancelHit.load(moRelaxed)
    toolCancelPid.store(0, moRelaxed)
else:
  # Windows tool cancel/timeout. POSIX signals the tool's process group;
  # the Windows equivalent is a Job Object the child is assigned to right
  # after spawn: TerminateJobObject kills the whole tree (bash + every
  # native descendant holding the output pipe open) in one call, and the
  # same handle is the timeout watchdog's lever. The cancel trigger is the
  # input thread (ESC / Ctrl-C during a turn raise InputCancelled ->
  # requestTurnInterrupt -> cancelActiveTool); POSIX additionally peeks
  # raw stdin for 0x03/0x1b, which the Windows console path delivers
  # through the editor instead.
  import std/winlean
  const
    PROCESS_TERMINATE = 0x0001'i32
    PROCESS_SET_QUOTA = 0x0100'i32
  proc createJobObject(lpJobAttributes, lpName: pointer): Handle {.stdcall,
      dynlib: "kernel32", importc: "CreateJobObjectA".}
  proc assignProcessToJobObject(hJob, hProcess: Handle): int32 {.stdcall,
      dynlib: "kernel32", importc: "AssignProcessToJobObject".}
  proc terminateJobObject(hJob: Handle, uExitCode: int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "TerminateJobObject".}
  proc openProcess(dwDesiredAccess, bInheritHandle,
      dwProcessId: int32): Handle {.stdcall, dynlib: "kernel32",
      importc: "OpenProcess".}

  var
    toolJobHandle: Handle = 0
    toolSandwallRun = false
    toolCancelHit: Atomic[bool]
    toolTimedOut: Atomic[bool]
    toolTimeoutStop: Atomic[bool]
    toolTimeoutThread: Thread[void]
    toolTimeoutCap: Atomic[int]

  var toolCancelPending: Atomic[bool]
    ## A cancel that landed before the run armed its kill lever (the
    ## sandboxed path spends ~1s stamping ACLs before spawn; the plain
    ## path arms right after startProcess). cancelActiveTool drops it
    ## when neither lever exists yet; startToolCancelWatcher replays
    ## it once armed, so a cancel during setup still stops the run.

  proc cancelActiveTool*() {.gcsafe.} =
    # Both levers: the startProcess job (plain path) and the sandwall
    # job (in-process CPLW path). toolSandwallRun routes the kill; a
    # terminated sandwall job wakes a caller blocked in waitForExit.
    if toolJobHandle == 0 and not toolSandwallRun:
      toolCancelPending.store(true, moRelaxed)
      return
    toolCancelPending.store(false, moRelaxed)
    toolCancelHit.store(true, moRelaxed)
    if toolSandwallRun:
      interruptActiveRun()
    if toolJobHandle != 0:
      discard terminateJobObject(toolJobHandle, 1'i32)

  proc setToolStdinWatcherEnabled*(enabled: bool) = discard

  proc toolStdinWatcherOn*(): bool = false

  proc startToolCancelWatcher(pid: int) =
    # Arm the job for the freshly spawned tool process. The process handle
    # can be dropped once assigned: the job holds its own reference.
    # A cancel that landed during this run's setup (before either lever
    # existed) is replayed here: on the sandboxed path the lever is
    # sandwall's active job, which exists only after spawnSandboxed
    # assigns it, so the replay must wait for the run itself - the
    # sandboxed caller re-checks after runSandboxed returns via
    # stopToolCancelWatcher, and the plain path replays below once its
    # job is armed. The plain-path replay is the load-bearing one for
    # a cancel between startProcess and this watcher.
    toolCancelHit.store(false, moRelaxed)
    if toolJobHandle != 0:
      discard closeHandle(toolJobHandle)
      toolJobHandle = 0
    # pid=0 is the sandboxed path: no startProcess job to arm, and the
    # pending latch belongs to the caller (see the sandboxed replay in
    # runStreamingBash). Returning here without touching it keeps the
    # latch alive until sandwall's job exists.
    if pid == 0: return
    let hProc = openProcess(PROCESS_TERMINATE or PROCESS_SET_QUOTA, 0,
                            pid.int32)
    if hProc == 0: return
    let job = createJobObject(nil, nil)
    if job != 0 and assignProcessToJobObject(job, hProc) != 0:
      toolJobHandle = job
    else:
      if job != 0: discard closeHandle(job)
    discard closeHandle(hProc)
    if toolCancelPending.exchange(false, moAcquire) and toolJobHandle != 0:
      toolCancelHit.store(true, moRelaxed)
      discard terminateJobObject(toolJobHandle, 1'i32)

  proc stopToolCancelWatcher(): bool =
    result = toolCancelHit.load(moRelaxed) or
             toolCancelPending.exchange(false, moAcquire)
    if toolJobHandle != 0:
      # A cancel that raced the watcher arming (or a cancel-in-flight)
      # must not leave a live child for waitForExit to block on: kill
      # before releasing the job handle. A normal finish hands a still
      # populated job to the session child registry so retirement can
      # stop background descendants before removing a workspace.
      if result:
        discard terminateJobObject(toolJobHandle, 1'i32)
        discard closeHandle(toolJobHandle)
      else:
        handOffSessionJob(toolJobHandle)
      toolJobHandle = 0

  proc toolTimeoutLoop() {.thread, nimcall.} =
    let deadline = epochTime() + toolTimeoutCap.load(moRelaxed).float
    while not toolTimeoutStop.load(moRelaxed):
      if epochTime() >= deadline:
        if toolJobHandle != 0 or toolSandwallRun:
          toolTimedOut.store(true, moRelaxed)
          if toolSandwallRun:
            interruptActiveRun()
          if toolJobHandle != 0:
            discard terminateJobObject(toolJobHandle, 1'i32)
        return
      sleep(200)

  proc startToolTimeoutWatcher(cap: int) =
    toolTimeoutCap.store(cap, moRelaxed)
    toolTimedOut.store(false, moRelaxed)
    toolTimeoutStop.store(false, moRelaxed)
    createThread(toolTimeoutThread, toolTimeoutLoop)

  proc stopToolTimeoutWatcher(): bool =
    result = toolTimedOut.load(moRelaxed)
    toolTimeoutStop.store(true, moRelaxed)
    try: joinThread(toolTimeoutThread) except CatchableError: discard

proc sweepStaleBashDirs*() =
  ## Best-effort removal of per-run bash wrapper dirs (`cmd.sh` + `stdin`)
  ## from dead 3code processes. Each run removes its own dir in a
  ## `finally`; only a killed process leaks one, so a box that survived
  ## many kills grows a permanent `3code_bash_*` crust in temp. Mirrors
  ## `sweepStaleWallDirs`, which covers the POSIX proxy dirs only.
  let tmp = tempDir()
  for kind, path in walkDir(tmp):
    if kind != pcDir: continue
    let name = path.lastPathPart
    if not name.startsWith("3code_bash_"): continue
    let rest = name["3code_bash_".len .. ^1]
    let pid = try: parseInt(rest.split('_')[0]) except ValueError: continue
    if pid == getCurrentProcessId(): continue
    if pidAlive(pid): continue
    try: removeDir(path) except CatchableError: discard

proc localFileSig(path: string): (Time, int) =
  try: (getLastModificationTime(path), getFileSize(path).int)
  except CatchableError: (Time(), 0)

when sandbox.DenyShimOnLinux:
  proc collectDenyLog(denyDir: string): seq[sandbox.DenyEvent] =
    ## The deny shim's reports from `<denyDir>/deny.log`, parsed into
    ## structured events. Read by the unsandboxed parent after the child
    ## exits, so a child that hid its stderr (`2>/dev/null`, DEVNULL in a
    ## subprocess) still leaves the denials on record.
    let logFile = denyDir / "deny.log"
    if not fileExists(logFile): return @[]
    for line in readFile(logFile).splitLines():
      let (ok, ev) = sandbox.parseShimDenyLine(line)
      if ok: result.add ev

when defined(macosx):
  import std/locks

  const
    SeatbeltQuery =
      "processID == 0 AND sender == \"Sandbox\" AND eventMessage CONTAINS \"deny(\""
    MaxSeatbeltEvents = 512

  var
    seatbeltLock: Lock
    seatbeltFd: cint = -1
    seatbeltPid: Atomic[int]
    seatbeltThread: Thread[void]
    seatbeltThreadStarted = false
    seatbeltAlive: Atomic[bool]
    seatbeltReady: Atomic[bool]
    seatbeltStop: Atomic[bool]
    seatbeltCapturing = false
    seatbeltEvents: seq[sandbox.DenyEvent]
    seatbeltLastEventAt: float = 0.0

  # `spawn.h` declarations for the detached `log stream` launch: Nim's
  # posix module carries the types but none of the calls, and the flag is
  # a Darwin extension (POSIX_SPAWN_CLOEXEC_DEFAULT: every descriptor the
  # caller did not name in the file actions is closed in the child).
  var POSIX_SPAWN_CLOEXEC_DEFAULT {.importc: "POSIX_SPAWN_CLOEXEC_DEFAULT",
    header: "<spawn.h>".}: cint
  proc posix_spawn_file_actions_init(s: var Tposix_spawn_file_actions): cint
    {.importc, header: "<spawn.h>".}
  proc posix_spawn_file_actions_destroy(s: var Tposix_spawn_file_actions): cint
    {.importc, header: "<spawn.h>".}
  proc posix_spawn_file_actions_adddup2(s: var Tposix_spawn_file_actions;
    fd, newfd: cint): cint {.importc, header: "<spawn.h>".}
  proc posix_spawnattr_init(a: var Tposix_spawnattr): cint
    {.importc, header: "<spawn.h>".}
  proc posix_spawnattr_destroy(a: var Tposix_spawnattr): cint
    {.importc, header: "<spawn.h>".}
  proc posix_spawnattr_setflags(a: var Tposix_spawnattr; flags: cint): cint
    {.importc, header: "<spawn.h>".}
  proc posix_spawn(pid: var Pid; path: cstring;
    actions: var Tposix_spawn_file_actions; attrp: var Tposix_spawnattr;
    argv, envp: cstringArray): cint {.importc, header: "<spawn.h>".}

  initLock(seatbeltLock)

  proc spawnSeatbeltStream(outFd: var cint): Pid =
    ## Start `/usr/bin/log stream` with POSIX_SPAWN_CLOEXEC_DEFAULT: the
    ## child inherits nothing but the pipe we hand it. Without that flag a
    ## background helper started by a *library* consumer outlives the
    ## command and keeps whatever descriptors the process had open (a
    ## duplicate of its stdout, sockets) alive after the consumer exits,
    ## which hangs whatever reads the consumer's output to EOF.
    var pipeFds: array[2, cint]
    if posix.pipe(pipeFds) != 0: return Pid(-1)
    let devNull = posix.open("/dev/null", O_RDWR)
    discard fcntl(pipeFds[0], F_SETFD, FD_CLOEXEC)
    var fops: Tposix_spawn_file_actions
    var attr: Tposix_spawnattr
    var ok = false
    var fopsReady = false
    var attrReady = false
    var pid = Pid(-1)
    defer:
      if fopsReady: discard posix_spawn_file_actions_destroy(fops)
      if attrReady: discard posix_spawnattr_destroy(attr)
      if devNull >= 0: discard posix.close(devNull)
      if not ok:
        discard posix.close(pipeFds[0])
        discard posix.close(pipeFds[1])
    if posix_spawn_file_actions_init(fops) != 0'i32: return Pid(-1)
    fopsReady = true
    if posix_spawnattr_init(attr) != 0'i32: return Pid(-1)
    attrReady = true
    if posix_spawn_file_actions_adddup2(fops, pipeFds[1], 1) != 0'i32: return Pid(-1)
    if posix_spawn_file_actions_adddup2(fops, pipeFds[1], 2) != 0'i32: return Pid(-1)
    if devNull >= 0 and
        posix_spawn_file_actions_adddup2(fops, devNull, 0) != 0'i32:
      return Pid(-1)
    if posix_spawnattr_setflags(attr, POSIX_SPAWN_CLOEXEC_DEFAULT) != 0'i32:
      return Pid(-1)
    let argv = allocCStringArray(["/usr/bin/log", "stream", "--predicate",
                                 SeatbeltQuery, "--style", "compact"])
    defer: deallocCStringArray(argv)
    var envSeq: seq[string] = @[]
    for k, v in envPairs(): envSeq.add k & "=" & v
    let envp = allocCStringArray(envSeq)
    defer: deallocCStringArray(envp)
    if posix_spawn(pid, "/usr/bin/log", fops, attr, argv, envp) != 0'i32:
      return Pid(-1)
    ok = true
    discard posix.close(pipeFds[1])
    outFd = pipeFds[0]
    pid

  proc seatbeltReaderLoop() {.thread, nimcall.} =
    ## Continuously drain `/usr/bin/log stream` so the pipe buffer never
    ## fills while 3code sits idle or runs long commands. Lines arriving
    ## during an active sandboxed bash run are parsed into `seatbeltEvents`;
    ## everything else is discarded.
    {.cast(gcsafe).}:
      let fd = seatbeltFd
      var buf: array[4096, char]
      var lineBuf = ""
      while not seatbeltStop.load(moAcquire):
        var pfd: TPollfd
        pfd.fd = fd
        pfd.events = POLLIN
        let r = poll(addr pfd, 1.Tnfds, 100.cint)
        if r < 0:
          if errno == EINTR: continue
          break
        if r == 0:
          continue
        if (pfd.revents and POLLIN) != 0:
          let n = posix.read(fd, addr buf[0], buf.len)
          if n <= 0: break
          let base = lineBuf.len
          lineBuf.setLen(base + n.int)
          copyMem(addr lineBuf[base], addr buf[0], n.int)
          var start = 0
          while true:
            let nl = lineBuf.find('\n', start)
            if nl < 0: break
            let line = lineBuf[start ..< nl]
            start = nl + 1
            if not seatbeltReady.load(moRelaxed):
              seatbeltReady.store(true, moRelease)
            let (ok, ev) = sandbox.parseSeatbeltDenyLine(line)
            if ok:
              seatbeltLock.acquire()
              if seatbeltCapturing and seatbeltEvents.len < MaxSeatbeltEvents:
                seatbeltEvents.add ev
                seatbeltLastEventAt = epochTime()
              seatbeltLock.release()
          if start > 0:
            if start >= lineBuf.len:
              lineBuf.setLen(0)
            else:
              lineBuf = lineBuf[start ..^ 1]
          elif lineBuf.len > 65536:
            lineBuf.setLen(0)
        elif (pfd.revents and (POLLHUP or POLLERR or POLLNVAL)) != 0:
          break
      seatbeltAlive.store(false, moRelease)

  proc stopSeatbeltStream*() {.gcsafe.} =
    ## Terminate the background `log stream` child. Async-signal-safe and
    ## idempotent so `cleanup()` can call it from signal handlers too.
    seatbeltStop.store(true, moRelease)
    let pid = seatbeltPid.exchange(0, moAcquireRelease)
    if pid > 0:
      discard posix.kill(Pid(pid), SIGTERM)

  proc ensureSeatbeltStream(): bool =
    ## Start (or restart if dead) the persistent `/usr/bin/log stream`
    ## reader, waiting briefly on first launch until `log stream` prints
    ## its filter header and is attached to logd. Unlike `log show` (which
    ## scans the unified log archive and regularly exceeds 2s on macOS),
    ## `log stream` delivers kernel Sandbox denials within ~1-5ms.
    if seatbeltAlive.load(moAcquire) and seatbeltReady.load(moAcquire):
      return true
    if seatbeltThreadStarted and not seatbeltAlive.load(moAcquire):
      let pid = seatbeltPid.exchange(0, moAcquireRelease)
      if pid > 0:
        discard posix.kill(Pid(pid), SIGTERM)
      try: joinThread(seatbeltThread)
      except CatchableError: discard
      seatbeltThreadStarted = false
      if seatbeltFd >= 0:
        discard posix.close(seatbeltFd)
        seatbeltFd = -1
      if pid > 0:
        var status: cint
        discard posix.waitpid(Pid(pid), status, 0)
    if not seatbeltThreadStarted:
      var outFd: cint = -1
      let newPid = spawnSeatbeltStream(outFd)
      if newPid <= 0:
        if outFd >= 0: discard posix.close(outFd)
        return false
      seatbeltFd = outFd
      seatbeltPid.store(int(newPid), moRelease)
      seatbeltStop.store(false, moRelease)
      seatbeltReady.store(false, moRelease)
      seatbeltAlive.store(true, moRelease)
      try:
        createThread(seatbeltThread, seatbeltReaderLoop)
      except CatchableError:
        discard posix.kill(newPid, SIGTERM)
        discard posix.close(outFd)
        seatbeltFd = -1
        seatbeltPid.store(0, moAcquireRelease)
        seatbeltAlive.store(false, moRelease)
        return false
      seatbeltThreadStarted = true
    let deadline = epochTime() + 2.0
    while epochTime() < deadline:
      if seatbeltReady.load(moAcquire): return true
      if not seatbeltAlive.load(moAcquire): return false
      sleep(10)
    seatbeltReady.load(moAcquire)

  proc seatbeltBeginCapture(): bool =
    ## Arm the Seatbelt log capture before spawning a sandboxed bash
    ## child. Clears any events left over from earlier runs.
    if not ensureSeatbeltStream(): return false
    seatbeltLock.acquire()
    seatbeltEvents.setLen(0)
    seatbeltLastEventAt = 0.0
    seatbeltCapturing = true
    seatbeltLock.release()
    true

  proc seatbeltEndCapture(expectEvents: bool): seq[sandbox.DenyEvent] =
    ## Collect Seatbelt denials observed during the finished command.
    ## Kernel -> logd -> `log stream` delivery takes ~1-5ms after child
    ## exit; wait briefly for any in-flight event to arrive, then stop
    ## capturing and return the collected events.
    let firstWait = if expectEvents: 0.15 else: 0.02
    let maxWait = if expectEvents: 0.35 else: 0.06
    let quietAfter = 0.03
    let startWait = epochTime()
    while true:
      let nowT = epochTime()
      let elapsed = nowT - startWait
      seatbeltLock.acquire()
      let count = seatbeltEvents.len
      let lastAt = seatbeltLastEventAt
      seatbeltLock.release()
      if count == 0:
        if elapsed >= firstWait: break
      else:
        if (nowT - lastAt) >= quietAfter or elapsed >= maxWait: break
      sleep(10)
    seatbeltLock.acquire()
    seatbeltCapturing = false
    result = seatbeltEvents
    seatbeltEvents.setLen(0)
    seatbeltLock.release()

  proc seatbeltCancelCapture() =
    seatbeltLock.acquire()
    seatbeltCapturing = false
    seatbeltEvents.setLen(0)
    seatbeltLock.release()

proc parsePipeStatusFailed*(text: string): bool =
  ## Whether an upstream stage (before the final command) of a shell
  ## pipeline exited with a real failure (non-zero, excluding 141 =
  ## 128 + SIGPIPE, which is normal for `cmd | head`).
  var codes: seq[int]
  for tok in text.splitWhitespace:
    try:
      codes.add parseInt(tok)
    except ValueError:
      discard
  if codes.len < 2:
    return false
  for i in 0 ..< codes.len - 1:
    if codes[i] != 0 and codes[i] != 141:
      return true
  false

proc pipeStatusFooter*(pipeStatusPath: string; isZsh: bool): string =
  ## Shell epilogue capturing the last pipeline's exit statuses without
  ## altering `$?`, stdout/stderr, or failing under `set -eu` / custom `IFS`.
  let target =
    when defined(windows): toPosixPath(pipeStatusPath)
    else: pipeStatusPath
  let q = target.quoteShellPosix
  # `2>/dev/null` first: redirections apply left to right, so a refused
  # `>` is reported by the shell after the silence is already in place.
  if isZsh:
    "_tc_rc=$? _tc_ps=\"${(j: :)pipestatus}\"\n" &
    "printf '%s\\n' \"$_tc_ps\" 2>/dev/null > " & q & " || true\n" &
    "exit $_tc_rc\n"
  else:
    "_tc_rc=$? _tc_p=(\"${PIPESTATUS[@]:-}\")\n" &
    "printf '%s ' \"${_tc_p[@]}\" 2>/dev/null > " & q & " || true\n" &
    "exit $_tc_rc\n"

proc runStreamingBash*(act: Action, cache: ReadCache,
                       onLine: proc(line: string) = nil,
                       denyEvents: ptr seq[sandbox.DenyEvent] = nil,
                       unclippedOut: ptr string = nil,
                       onSetup: proc(active: bool) = nil,
                       allowedConnects: ptr int = nil,
                       upstreamFailed: ptr bool = nil):
    tuple[rawOut: string, code: int, cap: int] =
  # When the OS sandbox backend is unavailable, bash runs unconfined
  # here; that is announced once at startup (see main), not refused.
  if toolStartGate != nil:
    let gate = toolStartGate()
    if not gate.ok:
      return ("error: " & gate.error, 1, bashTimeoutSecs(0))
  let cmd = act.body.strip
  let (readPath, fullRead) = bashReadPath(cmd)

  if cache != nil and readPath != "" and fullRead:
    let p = resolvePath(readPath)
    if fileExists(p) and cache.state.hasKey(p) and localFileSig(p) == cache.state[p]:
      return (&"[unchanged since prior read of {p} — wasted call; refer to the earlier read instead. Do not re-read to verify; patch/write would have failed if the change had not applied.]", 0, bashTimeoutSecs(0))

  var bashRunSeq {.global.}: int
  inc bashRunSeq
  let tmp = tempDir() / ("3code_bash_" & $getCurrentProcessId() & "_" &
    $epochTime().int64 & "_" & $bashRunSeq)
  createDir(tmp)
  let scriptPath = tmp / "cmd.sh"
  let stdinPath = tmp / "stdin"
  # Fenced-command bookkeeping the shell writes back for the parent: the
  # pipeline status footer, plus (on Linux) the deny shim's log, which the
  # shim derives from its own loaded path, no env var. It lives inside
  # the per-run temp dir, which box exposes read-only, so the directory
  # holding it is handed to box as an explicit writable path: the tool's
  # own bookkeeping is not the user's to allow. Without the grant a
  # policy that leaves temp read-only (ask /, allow ./) fails the footer's
  # write: the shell prints the refusal into the command's output, and the
  # denied write is a tier-3 deny event that pops an ask card for the
  # tool's own bookkeeping in place of the real one.
  when sandbox.DenyShimOnLinux:
    let denyDir = tmp / "deny"
    createDir(denyDir)
    writeFile(denyDir / "deny.log", "")
    let pipeStatusPath = denyDir / "pipestatus"
    # box grants write to the [deny] dir itself.
    let bookkeepingDir = ""
  else:
    # Sibling of tmp, not a child: Seatbelt emits read-only write-denies
    # after the writable allows (last match wins), so a bookkeeping dir
    # under the `--ro tmp` path would be write-denied there.
    let statusDir = tmp & "_status"
    createDir(statusDir)
    let pipeStatusPath = statusDir / "pipestatus"
    let bookkeepingDir = statusDir
  var collectedEvents: seq[sandbox.DenyEvent]
  var wallCapturing = false
  var allowedConnCount = 0
  var pipeFailed = false
  if allowedConnects != nil: allowedConnects[] = 0
  if upstreamFailed != nil: upstreamFailed[] = false
  when defined(macosx):
    var macCapturing = false

  let isZsh =
    when defined(posix): shPath().lastPathPart.toLowerAscii == "zsh"
    else: false
  let script = """export PAGER=cat GIT_PAGER=cat PSQL_PAGER=cat MYSQL_PAGER=cat
export LESS= TERM=dumb CI=1 NO_COLOR=1 GIT_TERMINAL_PROMPT=0
export DEBIAN_FRONTEND=noninteractive
""" & cmd & "\n" & pipeStatusFooter(pipeStatusPath, isZsh)
  writeFile(scriptPath, script)
  writeFile(stdinPath, act.stdin)
  # Exact string the shell is handed for the wrapper: it echoes it back as the
  # lead-in of its own diagnostics (see stripShellDiagPrefix).
  shellDiagPrefix = when defined(windows): toPosixPath(scriptPath)
                     else: scriptPath
  defer: shellDiagPrefix.setLen(0)

  let cap = bashTimeoutSecs(act.timeoutSecs)
  var childOwnGroup = false
  var p =
    when defined(posix):
      let shell = shPath()
      let wrapped = &"exec \"{shell}\" \"{scriptPath}\" <\"{stdinPath}\" 2>&1"
      # Sandbox: when the global sandbox is active, re-exec *this* binary
      # as `3code sandbox restrict ...` so it forks, setsid()s, applies the
      # OS-native restriction (Landlock/Seatbelt), and exec()s the shell.
      # box calls
      # setsid() itself before exec, so the shell process is its own
      # session/group leader and the cancel/timeout signal-the-pgroup path
      # still works: we signal box's pid (== the shell's pid after exec),
      # the group leader. The backend is compiled in, so `procboxExe` is
      # just our own path and is always set when `active`; the unconfined
      # setsid fallback below only runs when the sandbox is off entirely.
      if sandboxEnabled and sandbox.active and sandbox.procboxExe.len > 0:
        # The box subprocess loads the policy files itself (--policy), so
        # every launch enforces the freshest file contents; no mtime
        # plumbing needed here. The script + stdin live in a temp dir
        # under getTempDir(); expose it read-only (sh only reads the
        # script, it never writes there). The policy force-read-only and
        # Landlock writability warning live in box.nim.
        discard sandbox.reloadIfChanged(getCurrentDir())
        # A file only: when neither repo nor user policy exists, the
        # built-in default is materialized under tempDir() (which the
        # default itself leaves writable), never into the user config.
        let policy = sandbox.defaultPolicyFilePath(getCurrentDir())
        var args = @["sandbox"]
        args.add ["--policy", policy]
        args.add "restrict"
        # No explicit writable paths beyond the bookkeeping dir: those come
        # from the policy inside box (a fully-locked policy simply yields
        # none, which box accepts). The script temp dir is read-only; the
        # shell only reads the script, and writes nothing but the
        # bookkeeping file below. Must precede `--ro`, which turns every
        # later positional into a read-only path.
        if bookkeepingDir.len > 0:
          args.add bookkeepingDir
        args.add ["--ro", tmp]
        # The box child recomputes the policy-file guards itself, but it
        # cannot know which stores the user config selected (its own
        # dirconfig default is "project"): carry the authority paths —
        # user config plus, under dirconfig=user, the cascade's store
        # configs — over argv so a fenced command cannot write
        # `sandbox = off` into the files the next session will obey.
        for p in sandbox.authorityGuardPaths(getCurrentDir()):
          args.add ["--deny", p]
        args.add "--"
        args.add shell
        args.add "-c"
        args.add wrapped
        # Network wall: host rules in the policy mean the box child is
        # fenced; route its traffic through the per-run proxy. The
        # script temp dir also holds the proxy's unix socket, which
        # must sit under a writable rule: the bare `+` of the default
        # policy is the project dir, NOT tmp, so add tmp writable when
        # fencing (only then - the read-only default stands otherwise).
        var env: StringTableRef = nil
        when defined(posix):
          sandbox.moveWallSock(tmp)
          let proxied = sandbox.ensureWallProxy(getCurrentDir())
          var wallConf = ""
          var denyDirForConf = ""
          when sandbox.DenyShimOnLinux:
            denyDirForConf = denyDir
          if proxied:
            sandbox.beginHostDenyCapture()
            wallCapturing = true
            # box args: swap the --ro tmp for a writable tmp so the
            # bridge can connect() the unix socket inside the netns.
            # The wall coordinates reach the box child and the ssh
            # ProxyCommand through the [wall] config file, not env vars.
            wallConf = sandbox.writeWallConf(tmp, $int(sandbox.wallProxyPort()),
                                             sandbox.proxySockPath(),
                                             denyDir = denyDirForConf)
            args = @[]
            args.add "sandbox"
            args.add ["--config", wallConf]
            args.add ["--policy", policy]
            args.add "restrict"
            args.add tmp
            if bookkeepingDir.len > 0:
              args.add bookkeepingDir
            for p in sandbox.authorityGuardPaths(getCurrentDir()):
              args.add ["--deny", p]
            args.add "--"
            args.add shell
            args.add "-c"
            args.add wrapped
            env = newStringTable()  # case-sensitive on posix; env names differ by case
            for k, v in envPairs(): env[k] = v
            for (k, v) in sandbox.wallEnv(sandbox.procboxExe,
                $int(sandbox.wallProxyPort()),
                getEnv("GIT_SSH_COMMAND", ""), wallConf):
              env[k] = v
          else:
            env = newStringTable()
            for k, v in envPairs(): env[k] = v
            when sandbox.DenyShimOnLinux:
              # No wall: still hand box the [deny] section so the shim
              # runs. `--ro tmp` stays: box grants write to the deny
              # dir alone.
              wallConf = sandbox.writeWallConf(tmp, "", "", denyDir = denyDir)
              args.insert("--config", 1)
              args.insert(wallConf, 2)
          # ssh ignores the proxy env vars; give the child an ssh that
          # tunnels through the wall when proxied, and in any case the
          # -F config that repairs the pw_dir defaults uid 65534
          # breaks (aliases, keys, known_hosts; see installSshShim).
          let shimDir = sandbox.installSshShim(tmp, sandbox.procboxExe, proxied,
                                               wallConf)
          if shimDir.len > 0:
            env["PATH"] = shimDir & ":" & env.getOrDefault("PATH")
        when defined(macosx):
          # Children keep the inherited TMPDIR ($DARWIN_USER_TEMP_DIR,
          # /var/folders/...): the default policy grants `allow $usertmp`,
          # which resolves to that same directory, and the box child
          # resolves `$usertmp` from the same inherited TMPDIR, so parent
          # and child agree. Overwriting TMPDIR here would make `$usertmp`
          # resolve differently on the two sides of the fence.
          macCapturing = seatbeltBeginCapture()
        childOwnGroup = true
        startProcess(sandbox.procboxExe, args = args, env = env,
                     options = {poStdErrToStdOut, poUsePath})
      else:
        # Unconfined path: sandbox off or no working backend.
        let setsidExe = findExe("setsid")
        if setsidExe.len > 0:
          childOwnGroup = true
          startProcess(setsidExe, args = [shell, "-c", wrapped],
                       options = {poStdErrToStdOut, poUsePath})
        else:
          # macOS has no setsid binary; Nim's poDaemon maps to
          # POSIX_SPAWN_SETPGROUP with pgroup 0, giving the shell its
          # own process group so grandchildren remain killable.
          childOwnGroup = true
          startProcess(shell, args = ["-c", wrapped],
                       options = {poStdErrToStdOut, poUsePath, poDaemon})
    else:
      let b = resolveBash()
      if b == "":
        return ("bash tool disabled: no bash found. Install Git for " &
                "Windows: https://git-scm.com/download/win", 127, cap)
      # On Windows, we use bash -c with the script file path.
      # We set MSYSTEM, HOME, and PATH using putenv so that bash
      # can find its tools and the user's home directory.
      # We don't pass env to startProcess because that would replace
      # the entire environment (including SYSTEMROOT, WINDIR, etc.)
      # which would cause bash to fail.
      putenv("MSYSTEM", "MSYS")
      # Keep HOME pointing at the real user profile (trailing slash stripped
      # so MSYS bash maps `C:\Users\admin` -> `/c/Users/admin` cleanly).
      # Redirecting HOME into the per-run `tmp` broke `~` expansion in bash
      # (`cd ~/proj`, `ls ~/proj`, `~/.tool` all resolved into the empty
      # temp dir holding only cmd.sh/stdin). HISTFILE is discarded so bash
      # never writes history there.
      let realHome = getHomeDir().strip(leading = false, chars = {'\\', '/'})
      if realHome.len > 0:
        putenv("HOME", realHome)
      putenv("HISTFILE", "/dev/null")
      putenv("HISTSIZE", "0")
      putenv("CHERE_INVOKING", "1")
      putenv("CYGWIN", "nodosfilewarning")
      # Prepend the directory holding the resolved bash so a bare MSYS2
      # `usr\bin` bash (the bundled trees' fallback, a standalone MSYS2,
      # or a `bash_path` override) finds its unix tools. Git's
      # `bin\bash.exe` launcher ignores this and builds its own PATH, so
      # the same line is correct for both.
      let bashBin = b.parentDir
      let curPath = getEnv("PATH")
      if not curPath.startsWith(bashBin & ";") and curPath != bashBin:
        putenv("PATH", bashBin & ";" & curPath)
      # bash stats /tmp at startup and warns "could not find /tmp,
      # please create!" when it is missing. A full Git for Windows
      # install ships <root>\tmp; a stripped MinGit-style tree does
      # not, and without /etc/fstab the msys runtime falls back to
      # the root-relative dir. Create it once per tree (idempotent,
      # no-op when present). A system-wide install under Program
      # Files may deny the write; the warning is cosmetic there, so
      # ignore the failure.
      var msysRoot = bundledRootOf(b)
      if msysRoot.len == 0:
        # A system-wide tree: the msys root is the bash dir's
        # great-grandparent (usr\bin\bash.exe -> root) or
        # grandparent (bin\bash.exe -> root).
        var d = b.parentDir
        for _ in 1..2:
          if d.parentDir.len == 0: break
          d = d.parentDir
        msysRoot = d
      if msysRoot.len > 0:
        try:
          createDir(msysRoot / "tmp")
        except CatchableError: discard
      let posixScript = toPosixPath(scriptPath)
      let posixStdin = toPosixPath(stdinPath)
      # Use bash -c to source the script and exit
      let bashCmd = &"source \"{posixScript}\" <\"{posixStdin}\" 2>&1; exit"
      # A fenced Windows child runs a preamble before the script: the
      # wall proxy published in its own registry (see the fenced block
      # below). Every other build runs the plain script.
      var childCmd = bashCmd
      when defined(windows):
        # Windows cannot confine this process; restrict only stamps
        # ACLs. Re-execing 3code.exe just to call restrict+CPLW pays a
        # full Nim+SSL init per command. Call boxMain in-process and
        # capture the named-pipe pump instead.
        if sandboxEnabled and sandbox.active and sandbox.procboxExe.len > 0:
          discard sandbox.reloadIfChanged(getCurrentDir())
          # The sandbox account cannot read the invoking user's profile, and
          # its different SID makes every project repo look like "dubious
          # ownership" to git. Keep HOME at the real user profile above so
          # `~` resolves normally in bash, and point git alone at a seeded
          # global config in `tmp` via GIT_CONFIG_GLOBAL: git skips
          # `~/.gitconfig` (avoiding EACCES on an ungranted profile), keeps
          # the user's real identity/aliases, and trusts worktrees under the
          # sandbox trust boundary.
          let prevGitGlobal = getEnv("GIT_CONFIG_GLOBAL")
          let hadGitGlobal = existsEnv("GIT_CONFIG_GLOBAL")
          let gitConfigPath = tmp / ".gitconfig"
          try:
            let gc = getHomeDir() / ".gitconfig"
            if fileExists(gc): copyFile(gc, gitConfigPath)
            var f = open(gitConfigPath, fmAppend)
            f.write("\n[safe]\n\tdirectory = *\n")
            f.close()
            putenv("GIT_CONFIG_GLOBAL", gitConfigPath)
          except CatchableError: discard
          defer:
            if hadGitGlobal: putenv("GIT_CONFIG_GLOBAL", prevGitGlobal)
            else: delEnv("GIT_CONFIG_GLOBAL")
          var fenced = false
          if sandbox.wallProxyNeeded(sandbox.current):
            # The cached startup resolution (enum when the token is
            # elevated, behavioral probe otherwise). fenceStatus alone
            # reads as not-installed for a standard user whose engine
            # enum is denied, which used to print the OPEN-network
            # warning on healthy fences and airgap bash behind it.
            let fenceInstalled = sandbox.netFenceState() == sandbox.nfsInstalled
            if fenceInstalled:
              try:
                fenced = sandbox.ensureWallProxy(getCurrentDir())
              except CatchableError:
                fenced = false
            elif sandboxWallWarn and not wallWarnShown:
              wallWarnShown = true
              stderr.writeLine("3code sandbox: WARNING: host rules are " &
                "present but the WFP fence is not installed. The child " &
                "will have OPEN network access. Run '3code setup' once.")
          if fenced:
            sandbox.beginHostDenyCapture()
            wallCapturing = true
            # box runs in-process here: hand it the wall coordinates
            # through the runtime store directly (the POSIX child gets
            # them via a [wall] config file). The proxy vars below are
            # for the grandchildren (curl, git), not for 3code.
            runtime.put("wall_port", $int(sandbox.wallProxyPort()))
            for (k, v) in sandbox.wallEnv(sandbox.procboxExe,
                $int(sandbox.wallProxyPort()),
                getEnv("GIT_SSH_COMMAND", ""), ""):
              putenv(k, v)
            # schannel-based tools (curl.exe, git over https, PowerShell)
            # hand certificate validation to crypt32, whose CRL/OCSP
            # fetch reads the proxy from Windows configuration and
            # ignores every env var above; unproxied behind the WFP fence
            # that fetch dies CRYPT_E_REVOCATION_OFFLINE and https fails
            # outright. Publish the wall proxy in the child's own HKCU,
            # which the profile-loaded logon makes writable.
            childCmd = sandwallWall.wallProxyRegPreamble(
              sandbox.wallProxyPort()) & bashCmd
          let resolved = sandbox.resolve(
            sandbox.canonicalRules(sandbox.current), includeBaseline = false)
          var writable = resolved.writable
          var readonly: seq[string] = @[]
          var readonlySelf: seq[string] = @[]
          var denied = resolved.denied
          # Authority guards (user config carrying API keys and sandbox=off
          # switches, plus ancestor store configs) must stay denied on Windows
          # just like POSIX's `--deny` args - never stamped RX.
          var authKeys: seq[string] = @[]
          for ap in sandbox.authorityGuardPaths(getCurrentDir()):
            let an = sandbox.resolveRawPath(ap)
            if an.len > 0:
              authKeys.add an.toLowerAscii
              denied.add an
          for ro in resolved.readonly:
            if sandbox.resolveRawPath(ro).toLowerAscii notin authKeys:
              readonly.add ro
          for ro in resolved.readonlySelf:
            if sandbox.resolveRawPath(ro).toLowerAscii notin authKeys:
              readonlySelf.add ro
          if fenced: writable.add tmp else: readonly.add tmp
          if bookkeepingDir.len > 0: writable.add bookkeepingDir
          # Ensure the bundled bash tree (PortableGit or legacy MSYS2) is
          # readable/executable by the shared `sandwall` user once per process,
          # rather than stamping 10k+ files per slot group.
          let msysRoot = bundledRootOf(b)
          if not msysExecGranted and msysRoot.len > 0 and dirExists(msysRoot):
            try:
              discard sandwallWall.grantExecute(msysRoot)
              msysExecGranted = true
            except CatchableError: discard
          let relay = sandbox.winRelayFile()
          if relay.len > 0:
            setRelayExe(relay)
          sandwallWall.beginCapture()
          var inProcCode = 127
          var cancelledIn = false
          var timedOutIn = false
          startToolCancelWatcher(0)
          toolSandwallRun = true
          startToolTimeoutWatcher(cap)
          # A cancel that landed during this run's setup (before
          # toolSandwallRun was set) is latched in toolCancelPending;
          # replay it now that the sandwall lever is armed. The replay
          # must be consumed here, not in startToolCancelWatcher: that
          # proc's plain-path branch exchanges it unconditionally, and
          # on this path pid=0 arms no job, so the exchange would eat
          # the latch before sandwall's job exists. Guard the discard
          # so the exchange below is the sole consumer on this path.
          if toolCancelPending.exchange(false, moAcquire):
            toolCancelHit.store(true, moRelaxed)
            interruptActiveRun()
          try:
            if onSetup != nil: onSetup(true)
            try:
              when defined(providerStub):
                # Hold the first setup until the ConPTY driver cancels it.
                if runtime.on("hold_sandbox_setup"):
                  runtime.put("hold_sandbox_setup", "0")
                  let deadline = epochTime() + 5
                  while not toolCancelHit.load(moAcquire) and epochTime() < deadline:
                    sleep(10)
              if not toolCancelHit.load(moAcquire):
                restrict(writable, read = readonly, denied = denied,
                         writableSelf = resolved.writableSelf,
                         readSelf = readonlySelf,
                         deniedSelf = resolved.deniedSelf,
                         includeBaseline = false)
              else:
                if wallCapturing:
                  sandbox.cancelHostDenyCapture()
                  wallCapturing = false
                discard sandwallWall.endCapture()
                return (InterruptedByUserMsg, 130, cap)
            finally:
              if onSetup != nil: onSetup(false)
            # Sandwall unwinds its relay and temporary deny rules only
            # through spawnSandboxedAndWait. On setup cancellation run
            # an empty shell instead of handing it the user's command.
            if toolCancelHit.load(moAcquire):
              childCmd = "exit 130"
            inProcCode = int(spawnSandboxedAndWait([b, "-c", childCmd]))
          except CatchableError as e:
            if wallCapturing:
              sandbox.cancelHostDenyCapture()
              wallCapturing = false
            discard sandwallWall.endCapture()
            return ("3code sandbox: " & e.msg, 127, cap)
          finally:
            cancelledIn = stopToolCancelWatcher()
            timedOutIn = stopToolTimeoutWatcher()
            toolSandwallRun = false
            clearInterrupt()
            if wallCapturing:
              if not cancelledIn and not timedOutIn:
                let hostCap = sandbox.endHostDenyCapture()
                allowedConnCount = hostCap.allowedCount
                for he in hostCap.events:
                  collectedEvents.add sandbox.DenyEvent(
                    op: sandbox.doConnect, call: he.proto,
                    host: he.host, port: he.port, err: "403 Forbidden")
              else:
                sandbox.cancelHostDenyCapture()
              wallCapturing = false
          let captured = sandwallWall.endCapture()
          var rawIn = ""
          var accIn = LineAcc()
          var partialShownIn = false
          var partialTextIn = ""
          var suppressIn = false
          for ch in captured:
            if ch == '\x00':
              suppressIn = true
              continue
            if ch == '\n':
              emitCompleteLine(rawIn, accIn, onLine, partialShownIn,
                               partialTextIn, suppressIn)
            else:
              feedLineChar(accIn, ch)
          emitFinalPartial(rawIn, accIn, onLine, partialShownIn,
                           partialTextIn, suppressIn)
          if not cancelledIn and not timedOutIn and fileExists(pipeStatusPath):
            try: pipeFailed = parsePipeStatusFailed(readFile(pipeStatusPath))
            except CatchableError: discard
          if denyEvents != nil: denyEvents[] = collectedEvents
          if allowedConnects != nil: allowedConnects[] = allowedConnCount
          if upstreamFailed != nil: upstreamFailed[] = pipeFailed
          if unclippedOut != nil: unclippedOut[] = rawIn
          try: removeDir(tmp) except CatchableError: discard
          if bookkeepingDir.len > 0:
            try: removeDir(bookkeepingDir) except CatchableError: discard
          if cancelledIn:
            if rawIn.len > 0 and not rawIn.endsWith("\n"):
              rawIn.add "\n"
            rawIn.add ansiForegroundColorCode(fgMagenta) & InterruptedByUserMsg & ansiResetCode
            return (rawIn, 130, cap)
          if timedOutIn:
            if rawIn.len > 0 and not rawIn.endsWith("\n"):
              rawIn.add "\n"
            return (rawIn, 124, cap)
          return (rawIn, inProcCode, cap)
        else:
          if sandboxEnabled and sandboxWallWarn and not wallWarnShown and
              sandbox.active and sandbox.wallProxyNeeded(sandbox.current):
            wallWarnShown = true
            if sandbox.setupNeedsUpgrade():
              stderr.writeLine("3code: policy has host rules but the " &
                "Windows sandbox setup needs an upgrade; bash runs unfenced. " &
                "Run `3code setup` again as admin to upgrade. " &
                "(disable this warning: [settings] sandbox_wall_warn = off)")
            else:
              stderr.writeLine("3code: policy has host rules but the " &
                "Windows sandbox is not set up; bash runs unfenced. " &
                "Run `3code setup` once as admin. " &
                "(disable this warning: [settings] sandbox_wall_warn = off)")
          startProcess(b, args = ["-c", bashCmd],
                       options = {poStdErrToStdOut, poUsePath})
      else:
        startProcess(b, args = ["-c", bashCmd],
                     options = {poStdErrToStdOut, poUsePath})
  when defined(posix):
    trackSessionChild(p.processID, childOwnGroup)
  else:
    trackSessionChild(p.processID)
  startToolCancelWatcher(p.processID)
  startToolTimeoutWatcher(cap)
  var cancelled = false
  var timedOut = false
  var code = 0

  var rawOut = ""
  try:
    var acc = LineAcc()
    when defined(posix):
      readAvailableOutput(p, rawOut, acc, onLine)
    else:
      let outStream = p.outputStream
      var partialShown = false
      var partialText = ""
      var suppress = false
      while true:
        var ch: char
        if outStream.readData(addr ch, 1) != 1: break
        feedOutputChunk(rawOut, acc, $ch, onLine,
                        partialShown, partialText, suppress)
      emitFinalPartial(rawOut, acc, onLine, partialShown, partialText, suppress)
  finally:
    cancelled = stopToolCancelWatcher()
    timedOut = stopToolTimeoutWatcher()
    code = p.waitForExit()
    p.close()
    when defined(posix):
      if not childOwnGroup:
        untrackSessionChild(p.processID)
    if not cancelled and not timedOut and fileExists(pipeStatusPath):
      try: pipeFailed = parsePipeStatusFailed(readFile(pipeStatusPath))
      except CatchableError: discard
    if sandboxEnabled and sandbox.active and not cancelled and not timedOut:
      when sandbox.DenyShimOnLinux:
        collectedEvents = collectDenyLog(denyDir)
      when defined(macosx):
        if macCapturing:
          let expectEvents = code != 0 or pipeFailed or (not sandbox.denialShaped(rawOut) and
            ('|' in cmd or ';' in cmd or "2>" in cmd or "||" in cmd))
          collectedEvents = seatbeltEndCapture(expectEvents)
          macCapturing = false
    if wallCapturing:
      if not cancelled and not timedOut:
        let hostCap = sandbox.endHostDenyCapture()
        allowedConnCount = hostCap.allowedCount
        for he in hostCap.events:
          collectedEvents.add sandbox.DenyEvent(
            op: sandbox.doConnect, call: he.proto,
            host: he.host, port: he.port, err: "403 Forbidden")
      else:
        sandbox.cancelHostDenyCapture()
      wallCapturing = false
    when defined(macosx):
      if macCapturing:
        seatbeltCancelCapture()
        macCapturing = false
    if denyEvents != nil: denyEvents[] = collectedEvents
    if allowedConnects != nil: allowedConnects[] = allowedConnCount
    if upstreamFailed != nil: upstreamFailed[] = pipeFailed
    if unclippedOut != nil: unclippedOut[] = rawOut
    try: removeDir(tmp) except CatchableError: discard
    if bookkeepingDir.len > 0:
      try: removeDir(bookkeepingDir) except CatchableError: discard

  if cancelled:
    if rawOut.len > 0 and not rawOut.endsWith("\n"):
      rawOut.add "\n"
    rawOut.add ansiForegroundColorCode(fgMagenta) & InterruptedByUserMsg & ansiResetCode
    return (rawOut, 130, cap)
  if timedOut:
    if rawOut.len > 0 and not rawOut.endsWith("\n"):
      rawOut.add "\n"
    return (rawOut, 124, cap)

  return (rawOut, code, cap)
