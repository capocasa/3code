# Windows testing: status and path forward

Windows is a **primary** target, on equal footing with Linux and macOS. This
document records why some tests are currently disabled on Windows and the
options for closing that gap. It is a working TODO, not a permanent state.

## Current status

39 of 40 test files run on Windows. The tty suite (18 files) runs on Windows
via a ConPTY port of `tests/tty_expect.nim`. Under `testament cat tty`, 9
files pass, 11 are skipped with `disabled: "win"` (see "Disabled tty tests"
below), and 0 fail. One stream test remains disabled with a precise,
irreducible blocker:

- `tests/stream/test_netthread_blocks.nim` — previously disabled: the
  interrupt relied on `shutdownCachedStreamFd()` (src/threecode/api.nim),
  which was POSIX-only. It now carries a Winsock branch
  (`winlean.shutdown` wakes a blocked recv from any thread) and
  streamhttp applies `SO_RCVTIMEO`/`SO_SNDTIMEO` (DWORD milliseconds) and
  promotes `WSAETIMEDOUT` to `StreamTimeoutError`, so the stuck-socket
  interrupt contract holds on Windows; the test is enabled.

The tty suite (18 files) drives `3code` as a subprocess through the Windows
Pseudo Console API (ConPTY). The POSIX PTY lifecycle in `tty_expect.nim` is
forked on `when defined(windows):` — `openpty`→`CreatePseudoConsole`,
`fork`+`login_tty`+`execv`→`InitializeProcThreadAttributeList`+
`UpdateProcThreadAttribute(PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE)`+
`CreateProcessW`, `waitpid`→`GetExitCodeProcess`, `kill`→`TerminateProcess`,
`TIOCSWINSZ`+`SIGWINCH`→`ResizePseudoConsole`. Every blocking call on the
Windows path is bounded (`WaitForSingleObject` with a timeout, never
INFINITE), mirroring the OSX hardening discipline. The `TtySession` record
and the public `expect*`/`send`/`resize`/`close` API are identical across
both platforms, so the 18 test bodies needed no changes.

**Child-side hooks (enabled):** the synchronization hooks
(`emitTestFrameEvent`, `emitTestTurnStateEvent`, `waitForTestContinue`,
`testTickerControlLoop` in `src/`) run on Windows too. The IPC channels
cross the spawn as **named pipes**: `bInheritHandles=FALSE` is the only
spawn a pseudoconsole child survives (on Win11 26100, `TRUE` kills the
child outright right after terminal init — exit 3, handle list or not,
probed on beck; `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` requires `TRUE` and
cannot rescue it), so handle values cannot be inherited the way fds are
on POSIX. The harness instead creates the five IPC pipes as named pipes
(`\\.\pipe\threecode-tty-<pid>-<seq>-*`), passes their **names** in the
child's `[test]` config section, and the child connects by name
(`types.openTestPipe`, one shared client connection per pipe). Both sides
block on the handshake, so the child's renders are paced and serialized
the same way the POSIX path paces them.

Two ConPTY-specific residuals live in the harness (tests/tty_expect.nim):
a zero-wait `pollOnce(0)` services already-ready pipes (the pump helpers
rely on it), and each frame commit waits out one conhost render cycle of
quiet (~40ms) before flushing, because conhost splits a child write
across its render cycles and a frame flushed between the halves would
record a broken row. Residual flake: a line can still split in a way
that lands its halves on different grid rows (a concurrent footer
repaint moving the cursor between the halves); when that happens the
text never matches in any frame and the leg fails. This is the remaining
source of the 1-3 roving leg failures per beck suite run.

The following were previously disabled and are now **enabled and adapted**
(not skipped) to run meaningfully on Windows:

- `tests/core/test_session.nim`, `test_update.nim`, `test_util_extra.nim`,
  `test_cli_args.nim` — `userDataRoot()`/`userConfigRoot()` now honor
  `XDG_DATA_HOME`/`XDG_CONFIG_HOME` on Windows (mirroring the macOS fix,
  b7ea0f0), so the test env isolation that sets those vars actually redirects
  on Windows instead of leaking into real `APPDATA`. The `collapseHome`
  assertion is now separator-agnostic.
- `tests/core/test_minline.nim`, `test_history.nim` — the simulated-terminal
  `Driver` (tests/minline_testutils.nim) now feeds platform-correct nav-key
  bytes via a compile-time split mirroring `minline.KEYSEQS`/`ESCAPES`
  (Windows `_getch` `[224, X]` vs POSIX `ESC [ X`). The editor behavior under
  test is identical cross-platform; only the input encoding differs.
- `tests/core/test_windows_keys.nim` — the console record -> VT byte
  translation (`minline.consoleKeyVtBytes`) sits outside the platform
  guard, so the Windows key paths (nav keys, control chars, and the
  Ctrl+digit chords that have no legacy encoding) are driven from the raw
  record fields and asserted on every host, including the editor-level
  dispatch the sandbox ask answers and `retry`/`expand-shell` use. The
  Windows-only piece left is the INPUT_RECORD unpacking itself.
- `tests/api/test_api.nim` — probe subprocess outPath now carries the `.exe`
  suffix on Windows.
- `tests/stream/test_streamexec.nim` runs its streaming-plumbing
  tests (line callback, stderr merge, exit codes, NUL suppression) through
  the bash `resolveBash()` resolves. On the runner that is the Git for
  Windows `bin\bash.exe` (the bundled MSYS2 is absent), which is exactly
  the issue #34 fallback: production `resolveBash()` now finds a Git for
  Windows install when the installer's MSYS2 tree is missing.
- `tests/config/test_provider_wizard.nim` — two of the nine subtests
  ("add wizard lists models sorted alphabetically", "edit wizard lists
  models sorted alphabetically") capture wizard stdout by reassigning the
  `stdout` global var. On Windows MinGW, `stdout` is a macro
  (`(&__iob_func()[1])`), so the generated C assignment `stdout = f`
  fails to compile with `error: lvalue required as left operand of
  assignment`. The other seven subtests in the file don't use stdout
  capture and run unchanged on Windows. The two capture subtests are
  gated with `when not defined(windows):`; re-enabling them cross-
  platform would require plumbing a hook through `display.nim` so
  `hintLn` writes to a caller-supplied `File`.

- `tests/tty/test_sandbox_ask_prompt.nim` — the sandbox ask suite runs
  on Windows (ConPTY one-key divert, Windows `isatty` predicate on the
  console handle). Its tool legs (write ask/grant/deny) are policy-driven
  in-process and run everywhere; its bash legs probe the confinement
  backend once (`sandbox restrict <dir> -- cmd /c exit 0`) and skip when
  it is absent, because without the sandwall fence a sandboxed bash child
  cannot fail on an ask path and no ask can fire. CI runners have no
  fence, so CI exercises the tool legs; a fenced host (the beck VM) runs
  everything.

Each still-skipped test carries a `disabled:` spec pointing back here. When
you see that spec, this document is the "why" and the "how to fix".

## Disabled tty tests on Windows

The tty suite is enabled on Windows via the ConPTY port. The following 10
files are skipped with `disabled: "win"` and the reason for each:

- `test_tty_functional.nim` — 2600-line mega-suite; hangs under ConPTY
  (output-pipe buffer-full deadlock in the child's threaded render pipeline).
  Also disabled on macOS for the same class of hang. The snapshot REPL
  contract (`:snap` / `:snap drop` / `:snap apply`) lives in this suite's shakedown
  scenario, so that interactive command surface is verified only on Linux;
  macOS and Windows cover the same commands through the core suites
  (`test_snap`, `test_snaplanner`, `test_cli_args`, `test_session_diff`).
- `test_spinner_race_stress.nim` — hangs under ConPTY (long retry-backoff +
  continuous typing fills the ConPTY output pipe).
- `test_429_typing_during_backoff.nim` — same ConPTY throughput deadlock.
- `test_interrupt_prestream_freeze.nim` — sends raw `\x03` (Ctrl-C) and
  `\x1b` (ESC) to interrupt an in-flight call. Under ConPTY, `\x03` is
  silently consumed by conhost (see `tty_expect.ctrlC`); the core interrupt
  path is covered by `test_quit_signals`.
- `test_interrupt_network_connect.nim` — same raw `\x03` issue.
- `test_resize_ticker.nim` — `ResizePseudoConsole` triggers a full-screen
  repaint that leaves extra bar rows (frame-count assertion mismatch, not a
  product freeze).
- `test_pause_no_indicator.nim` — flaky under ConPTY (braille-spinner frame
  capture is timing-sensitive to ConPTY output latency in the full suite).
- `test_empty_enter_freeze.nim` — flaky under ConPTY in the full suite
  (empty-Enter responsiveness check is timing-sensitive).
- `test_provider_wizard_cancel.nim` — ESC-in-wizard with prefilled text clears
  the line instead of canceling (wizard ctrl+c behavior); a product semantics
  question, not a ConPTY bug. 3 of 4 subtests pass.
- `test_provider_wizard_cancel_stress.nim` — the 20-iteration stress died in
  three consecutive CI runs at the same wait: the wizard's first field paint
  (`name [stub]`) missed the 5s expect budget under ConPTY on the 2-core
  runner, the timing-sensitive ConPTY-output-latency class above. The POSIX
  runs of the same iterations pass, and `test_provider_edit_crash` drives the
  same wizard entry on Windows and passes, so the coverage is not lost —
  re-enable with a longer first-paint budget or a ConPTY-latency-tolerant
  wait.
- `test_broken_stdout_exit.nim` — POSIX-specific (`fork`/`SIGPIPE` contract).

## Why the tty tests were originally disabled

The tty tests drive `3code` as a **real subprocess through a pseudo-terminal**
via the `tests/tty_expect.nim` harness. That harness was originally POSIX-only:

- `openpty` / `login_tty` (from `<pty.h>` / `<utmp.h>`) allocate the PTY pair.
- `fork` + `execv` start the child with the slave end as its controlling tty.
- `waitpid`, `kill` (SIGTERM/SIGKILL/SIGWINCH), `fcntl`, `pipe` manage the
  child lifecycle and the IPC pipes.

None of those exist on Windows. It is not a `/dev/pts` path issue: `openpty`
hands back an already-open slave fd, it never reads a `/dev/pts/N` path. The
blocker is the entire `fork` + PTY + signals API family.

These tests exist precisely because the bugs they target - input-thread
freezes, interrupt-during-stream races, queued-prompt/turn interactions - live
in the concurrency between the input reader, the controller, and the renderer
reacting to real I/O timing. A simulated terminal cannot reproduce them.

Note: the line editor and rendering layer that *doesn't* depend on timing is
already tested cross-platform via `ttty.newTerminal` (an in-process virtual
terminal): `test_minline` and `test_history` use it and run on Windows now.
The disabled tests are the end-to-end / concurrency layer only.

## Key Windows fixes (ConPTY interrupt + transcript path)

Three root causes were found and fixed to make the tty interrupt tests pass
on Windows:

1. **`captureStdoutWrites` was a no-op on Windows**
   (`src/threecode/fatprompt/runtime.nim`). The template that captures
   formatter output (e.g. "interrupted by user") into a temp file via
   `dup2` had a POSIX-only body; the `else` branch just ran the body
   directly to stdout and returned `""`. So `writeTranscriptWithFatPrompt`
   wrote the message to stdout, then `commitTranscriptBytes("")` clobbered
   it with a footer-preserving repaint — the message silently vanished.
   Fixed by implementing the Windows branch with C-runtime `_dup`/`_dup2`
   (`<io.h>`) to redirect fd 1 to a temp file, matching the POSIX path.

2. **ConPTY silently consumes Ctrl-C (`\x03`)** from the input pipe.
   conhost neither forwards `\x03` to the child's `_getch` as a key event
   nor raises `CTRL_C_EVENT` (the event mechanism is inert under ConPTY
   regardless of `ENABLE_PROCESSED_INPUT`). The tty harness `ctrlC()` now
   sends `\x04` (Ctrl-D) on Windows, which conhost forwards verbatim and
   the child turns into `EOFError` → `requestTurnInterrupt` — the same
   interrupt code path. A `SetConsoleCtrlHandler` is installed for real
   Windows console (Windows Terminal) usage where `CTRL_C_EVENT` does fire.

3. **ESC (27) was not in the Windows `ESCAPES` set**
   (`src/threecode/minline.nim`), so bare Escape was silently ignored on
   Windows. Added 27 to the set; arrow keys use `0/224` prefixes so there
   is no conflict.

4. **ConPTY drops output written just before a fast exit.** The pseudoconsole
   host relays the child's writes to the output pipe asynchronously; a child
   that writes and exits at once races that relay and the final write is lost
   (`test_no_config_bootstrap`'s config-error subtest: the child exited 3 and
   the harness captured nothing). Reproduced with a bare `fputs(...); return`
   program through the harness: captured when it sleeps ~20ms before
   returning, empty without the sleep, and `fflush` / `WriteConsole` do not
   help. `die()` now flushes stderr and, only under the tty harness
   (the `[test] frame_fd` key set), sleeps a bounded 200ms before
   quitting so the relay lands. Real consoles keep their host alive and need no delay.

## Options to re-enable the tty suite (historical)

### Option A: Port `tty_expect.nim` to ConPTY (recommended) — DONE

Windows 10 1809+ ships the **Pseudo Console API** (ConPTY), which is the
modern, supported equivalent of `openpty`:

- `CreatePseudoConsole(cols, rows, hInput, hOutput, 0, &hPC)` replaces
  `openpty` + `login_tty`.
- `InitializeProcThreadAttributeList` + `UpdateProcThreadAttribute` with
  `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE` attaches the ConPTY to the child,
  replacing `fork` + `login_tty(slaveFd)` + `execv`.
- The master side reads/writes the input/output pipes; `ResizePseudoConsole`
  replaces the `TIOCSWINSZ` `ioctl` + `SIGWINCH` path.
- Child exit is observed via `GetExitCodeProcess` / waiting on the process
  handle, replacing `waitpid`. Termination is `TerminateProcess`, replacing
  `kill(SIGTERM/SIGKILL)`.

This is a real port of one file (`tty_expect.nim`), behind `when defined(...)`.
The `TtySession` record and the public `expect*` API stay identical, so the
test bodies need no changes. The IPC pipe wiring (the `[test] frame_fd`
channel) is already pipe-based and works on both platforms.

Caveat: the tests are timing-sensitive (they assert on streaming behavior with
real delays). ConPTY's scheduling differs slightly from a Linux PTY, so some
timing-dependent assertions may need small tolerance adjustments - but that is
a debugging exercise, not an architectural barrier.

GitHub Actions `windows-latest` runners support ConPTY. This is the path that
makes Windows a true peer.

### Option B: Run the PTY tests on Windows via WSL only

Run the existing POSIX harness inside Windows Subsystem for Linux. This
requires no code changes but does not actually exercise the Windows binary - it
tests the Linux build on a Windows host. Useful as a developer convenience,
not as a Windows-target CI signal. Not recommended as the primary strategy.

### Option C: Add a ConPTY-backed simulated-subprocess layer

A hybrid: instead of a real `3code` subprocess, build a Windows path that
drives the rendering and controller logic in-process against a ConPTY-shaped
virtual terminal. This would catch rendering regressions but would miss the
process-boundary bugs (signal handling, exit polling, the fork/exec contract)
that the real-subprocess tests are specifically built for. Lower value than
Option A for comparable effort.
