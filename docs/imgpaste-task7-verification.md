# Task 7 verification: Linux clipboard support

Date: 2026-12-18
Worktree: `/home/carlo/p/3code/dev/imgpaste`
Compiler: Nim 2.4.4, Linux amd64, ORC
Helpers: wl-clipboard 2.3.0, xclip 0.13, Sway 1.12, Xvfb

## Result

Implemented Linux clipboard acquisition behind the task-6 `ClipboardBackend`
contract:

- Wayland uses `wl-paste --no-newline --list-types`, then explicit MIME reads.
  Raw PNG/JPEG/GIF/WebP/BMP offers have priority, followed by one local
  `text/uri-list` file reference and ordinary text.
- X11 fallback uses `xclip -selection clipboard -target ... -out` for TARGETS,
  images, URI lists and text. Every request explicitly names CLIPBOARD; PRIMARY
  is never read. Owners without TARGETS are probed in priority order.
- `xsel --clipboard --output` remains a text-only fallback when xclip is absent
  or no X display connection can be established.
- A connected Wayland/X11 backend is not replaced by another backend after an
  empty result or data-read failure. This avoids mixing clipboard generations.
  Listing and fetching are separate helper requests, so a clipboard owner can
  still change between them; that protocol race is documented in the source.
- URI lists support CRLF, comments, blank lines, localhost, strict percent
  decoding and paths containing spaces, `#`, Unicode and literal `+`. Remote
  authorities, malformed escapes, unescaped whitespace and multiple entries are
  rejected. Empty URI offers can fall through to text; malformed explicit
  offers fail closed.
- Helper execution uses direct argument arrays, never a shell. Stdout and
  stderr are drained with nonblocking poll/read. Output is capped while
  arriving (16 MiB image, 512 KiB text, 64 KiB types, 32 KiB URI list, 4 KiB
  diagnostics), with a 2 s monotonic deadline per helper invocation.
  Timeout/oversize paths kill and directly reap the child.
- Empty Wayland (`Nothing is copied`) and unowned/unsupported X11 selections
  are `ckEmpty`, not stale text or a helper crash. Empty text remains `ckText`.
- The existing legacy `clipboardRead()` text behavior is retained. The new
  typed backend is exported as `nativeLinuxClipboardBackend()` for the later
  editor/keybinding integration tasks; task 7 does not wire attachments into
  the editor.

Files:

- `src/threecode/clipboard_linux.nim`: Linux-only implementation, included by
  `clipboard.nim` only when `defined(linux)`.
- `src/threecode/clipboard.nim`: includes that implementation after the common
  task-6 types; no priority/orchestration rules were changed.
- `tests/core/test_linux_clipboard.nim`: deterministic helper/process tests.
- `tests/tools/linux_clipboard_probe.nim`: opt-in real-display probe, not part
  of the default deterministic suite.

## Deterministic verification

The new test initially failed to compile because the Linux API did not exist
(`testresults/imgpaste-task7-red.log`). Intermediate runs exposed real boundary
errors in failure classification, empty-offer fallback, helper reaping and
X11 target handling; those were fixed rather than weakening the assertions.

Final focused `nim c -r` runs against the final source all exited 0:

| Suite | Observed result |
|---|---:|
| `tests/core/test_linux_clipboard.nim` | **20 OK, 0 failed** |
| `tests/core/test_clipboard.nim` | **27 OK, 0 failed** |
| `tests/core/test_pastedpaths.nim` | **12 OK, 0 failed** |
| `tests/core/test_attachment_contracts.nim` | **8 OK, 0 failed** |
| `tests/core/test_attachment_storage.nim` | **12 OK, 0 failed** |
| `tests/core/test_minline.nim` | **252 OK, 0 failed** |

Total: **331 passing checks, 0 failures**. Logs are in Git-ignored
`testresults/imgpaste-task7-definitive-*.log`; the counts and exit statuses
above were observed from those runs. After a final diagnostic-classification
review, the Linux suite was rerun as `testresults/imgpaste-task7-release-linux.log`
and directly as `testresults/imgpaste-task7-release-linux-direct.log`; both
exited 0 with the same 20/20 result, including proof that a connected helper's
`exec cat: No such file or directory` failure does not fall through to X11.

The Linux suite visibly passed all of these names:

```text
Wayland image reads are binary-safe and use explicit PNG and no-newline arguments
Wayland image has priority over file references and text from its type snapshot
a standard URI-list file reference preserves spaces and takes priority over text
URI-list comments, CRLF, localhost and literal plus signs are handled
empty URI-lists fall through to text while malformed and multiple entries fail closed
an empty Wayland URI offer still reaches current text
ordinary Wayland text preserves empty text, newlines and Unicode
unsupported Wayland offerings produce an explicit empty snapshot
X11 fallback reads CLIPBOARD TARGETS, PNG, URI-list and UTF8 text without PRIMARY
X11 probes older owners without TARGETS and treats an unowned selection as empty
empty Wayland clipboard is empty rather than a rejected helper read
an empty image offer falls through to file or text within the same backend
X11 STRING is a text fallback and xsel is clipboard-only text fallback
an unavailable Wayland display falls back to X11 but a live Wayland failure does not mix generations
missing helpers and unavailable displays are explicit and recoverable
helper output is bounded before allocation and execution has a real deadline
an X11 offer that disappears after TARGETS fails closed instead of becoming text
nonzero helper exits are rejected rather than parsed as clipboard data
fake executable arguments preserve spaces and metacharacters without a shell
real subprocess adapter enforces output limits and kills a blocked helper
```

The process tests include a real 100 ms blocked-helper timeout, an 8 KiB output
against a 1 KiB cap, 64 KiB stderr against the 4 KiB diagnostic cap, early
stdout/stderr closure, metacharacters/spaces in direct arguments, and
`waitpid(..., WNOHANG) == -1` with `ECHILD` proving the timed-out child was
reaped. Simulated helper failures test backend logic; the real subprocess cases
test actual deadline/output/reaping behavior.

Windows and macOS cross-target `nim check` of `test_clipboard.nim` both exited
0 (`testresults/imgpaste-task7-definitive-check-{windows,macos}.log`). These
are semantic compile checks only, not native Windows/macOS validation.
`git diff --check` exited 0 and trailing-whitespace searches on the new
source/test/runner files returned no matches. During the feedback rerun the
Linux, clipboard and path suites were repeated with exit 0 (20, 27 and 12
checks), followed by contracts, storage and minline with exit 0 (8, 12 and 252
checks): the same **331 checks, 0 failures** against the current source.

## Real Wayland and X11 verification

The confirmed run below used a private headless Sway socket and explicit private
Xvfb `:190`, with a minimal `xwayland disable` Sway config. Both private server
PIDs were confirmed stopped afterward. This is real compositor/X-server
clipboard verification, not ttty or a simulated terminal. An earlier draft's
shared-display socket incident is documented separately below; that draft is
not used as evidence for the confirmed result.

## Confirmed feedback rerun: real Sway and Xvfb, every exit status

A fresh probe was compiled from the current source and the reproducible runner
`tests/tools/run_linux_clipboard_real.sh` executed a private headless Sway
socket and explicit private Xvfb `:190`. The complete console log is Git-ignored
`testresults/imgpaste-task7-real-confirmed-final.log`. The runner itself exited
**0**, printed **24 distinct `case=N ... exit=0` lines**, and a separate grep
count found **24 status lines and zero nonzero statuses**. Both private server
PIDs stopped, and the before/after manifest of pre-existing host X sockets and
locks was identical (`cleanup preexisting-host-x-entries-unchanged=yes`).

Observed setup and PNG evidence:

```text
preexisting-host-x-entries=1
wayland-ready=1 socket=/tmp/imgpaste-task7-confirmed.6T94JB/wayland/runtime/wayland-1 sway-pid=951856
x11-ready=1 display=:190 xvfb-pid=951863 args=Xvfb :190 -screen 0 1280x720x24 -nolisten tcp
png-fixture bytes=312 sha256=553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6
```

All 24 observed case results were:

```text
case=1 name=wayland-initial-empty exit=0
case=2 name=wayland-binary-png exit=0
case=3 name=wayland-png-capture-sha256 exit=0
case=4 name=wayland-png-capture-cmp exit=0
case=5 name=wayland-helper-png-sha256 exit=0
case=6 name=wayland-helper-png-cmp exit=0
case=7 name=wayland-unicode-multiline-text exit=0
case=8 name=wayland-uri-list-path-with-spaces exit=0
case=9 name=wayland-cleared-empty exit=0
case=10 name=x11-initial-empty exit=0
case=11 name=x11-target-list exit=0
case=12 name=x11-binary-png exit=0
case=13 name=x11-png-capture-sha256 exit=0
case=14 name=x11-png-capture-cmp exit=0
case=15 name=x11-helper-png-sha256 exit=0
case=16 name=x11-helper-png-cmp exit=0
case=17 name=x11-uri-list-path-with-spaces exit=0
case=18 name=x11-unicode-multiline-text exit=0
case=19 name=x11-primary-independent-value exit=0
case=20 name=x11-clipboard-independent-value exit=0
case=21 name=x11-explicit-clipboard-backend exit=0
case=22 name=wayland-unavailable-to-x11-fallback exit=0
case=23 name=missing-helpers exit=0
case=24 name=unavailable-displays exit=0
completed-cases=24
cleanup sway-stopped pid=951856
cleanup xvfb-stopped pid=951863
cleanup preexisting-host-x-entries-unchanged=yes
real-matrix-status=0
RUNNER_EXIT=0
```

Binary PNG transfer was checked twice on each backend: the probe optionally
writes the exact bytes returned by `acquireClipboard`, and independent
`wl-paste`/`xclip` output was captured separately. `cmp` against
`testdata/images/tiny.png` exited 0 in cases 4, 6, 14 and 16. All four SHA-256
values, plus the original fixture, were exactly:

```text
553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6
png-sha256-match wayland=553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6 x11=553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6 expected=553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6
```

The explicit selection check first established different independent values,
then read through the actual backend:

```text
--- case=19 name=x11-primary-independent-value
PRIMARY-MUST-NOT-BE-READ
case=19 name=x11-primary-independent-value exit=0
--- case=20 name=x11-clipboard-independent-value
CLIPBOARD-EXPLICIT
case=20 name=x11-clipboard-independent-value exit=0
--- case=21 name=x11-explicit-clipboard-backend
text ok bytes=18 value="CLIPBOARD-EXPLICIT"
case=21 name=x11-explicit-clipboard-backend exit=0
```

Wayland and X11 URI-list cases returned the real paths
`/tmp/imgpaste-task7-confirmed.6T94JB/{wayland,x11}/files/clipboard image #1.png`.
Multiline Unicode text returned exactly `first line\nsecond ✓ line` on both
backends. Wayland-unavailable fallback returned `CLIPBOARD-FALLBACK`; missing
helpers and nonexistent displays both returned explicit `unavailable ok`.

### Real-runner safety correction discovered during feedback

An earlier draft used bare `Xvfb -displayfd`. On this host it selected `:0`
despite `/tmp/.X0-lock` and removed the existing desktop Xwayland socket when
the test server exited. That earlier aggregate run is **not** claimed as
isolated verification. The host Xwayland process remained present, but its
socket was absent afterward; no repair or reclamation was attempted, and no
further shared-display run was made. Mount/user namespace isolation was unavailable
(`unshare` and `bwrap` both denied permission).

The final runner therefore never uses `-displayfd`. It selects an explicit
high display (`:190`–`:230`) only after checking lock, socket and
connectivity; verifies `/proc/PID/cmdline` and the resulting socket; and
compares pre-existing host X entries before/after cleanup. The confirmed
`:190` run left that manifest unchanged. This host-specific Xvfb behavior is a
new constraint for any future real-X11 test runner.

## Commands

Run from `/home/carlo/p/3code/dev/imgpaste`.

```sh
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task7-release-linux \
  tests/core/test_linux_clipboard.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task7-definitive-clipboard \
  tests/core/test_clipboard.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task7-definitive-paths \
  tests/core/test_pastedpaths.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task7-definitive-contracts \
  tests/core/test_attachment_contracts.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task7-definitive-storage \
  tests/core/test_attachment_storage.nim
```

`test_minline.nim` used the same isolated source/test paths, `-d:ssl
-d:testPlainHttp`, all locked dependency `--path` flags recorded in
`docs/imgpaste-task1-baseline.md`, and nimcache
`/tmp/imgpaste-nimcache/task7-definitive-minline`.

The confirmed feedback probe build and complete real run were:

```sh
nim c --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task7-feedback-probe \
  --out:/tmp/imgpaste-task7-probe-feedback \
  tests/tools/linux_clipboard_probe.nim

bash tests/tools/run_linux_clipboard_real.sh \
  /tmp/imgpaste-task7-probe-feedback \
  "$PWD/testresults/imgpaste-task7-real-confirmed-final.log"
# observed runner exit: 0
```

The runner records each case and its exit status, exact returned text, PNG
captures and SHA-256/`cmp` checks, independent PRIMARY and CLIPBOARD values,
server cleanup, and the pre-existing host-X manifest comparison. It exits
nonzero on any failed case or cleanup/host-manifest discrepancy.

The runner creates the private Sway config with `xwayland disable` and one
1280x720 headless output, starts both servers, and stops them on every exit.
The probe accepts `image FIXTURE [CAPTURE]`, `file PATH`, `text EXACT_TEXT`,
`empty`, or `unavailable`; its environment selectively sets the private
`XDG_RUNTIME_DIR`/`WAYLAND_DISPLAY` or `DISPLAY` and `PATH`.

## Verification limits and new constraints

- The earlier `-displayfd` draft removed the host Xwayland `:0` socket; the
  socket remained absent when last checked and was not repaired during this
  task. The final high-display run did not alter the pre-existing host-X
  manifest. Treat real X11 runner isolation on this host as an outstanding
  environment constraint, not as evidence that the host desktop is unchanged.
- Real `xsel` was not exercised because `xsel` is not installed on this host.
  Its exact CLIPBOARD-only arguments and fallback selection are covered by the
  injected helper tests; real Wayland and xclip paths were exercised.
- No real clipboard owner without TARGETS was available. That compatibility
  path and unowned X11 behavior are covered deterministically; unowned X11 was
  also exercised on private Xvfb.
- Helper protocols do not provide an atomic list-and-fetch transaction. The
  backend selects one backend per read and fails closed on disappeared explicit
  offers, but an owner can still change between helper invocations.
- This is clipboard acquisition only. Editor attachment insertion, Ctrl-V/Alt-V
  bindings, draft capture/editing, submission and user-visible failure status
  remain tasks 10–16. No real-terminal editor paste was claimed or tested.
- No native Windows (`beck`), macOS (`stefani`), WSL2, SSH, full-suite, or
  full visual shakedown run was performed. Cross-OS `nim check` is not native
  validation.
- Nim 2.4.4 `osproc.waitForExit(timeout)` retries after SIGKILL without
  breaking on this platform. The adapter therefore uses direct `waitpid` for
  failure cleanup; using the timed convenience wait there could hang.
- `.3code/cyber` was not edited.
