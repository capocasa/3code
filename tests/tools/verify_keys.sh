#!/bin/sh
# Canonical keys.md verification: build, every non-tty fold, the per-file core
# suites and the tty regressions, with one raw log per unit under
# build/verify/ plus a single play-by-play in build/verify/canon_full_run.log.
#
# The point of this script (rather than a hand-typed command list) is that the
# run is reproducible and its evidence is machine-produced: each unit's raw
# output lands in build/verify/canon_<kind>_<name>.log, the summary names the
# category of every unit, and the exit status is 1 if anything failed.
#
#   canon_build.log                the compiler's own output (SuccessX)
#   canon_folds.log                the fold runner's output
#   canon_fold_<group>.log         one log per fold
#   canon_core_<file>.log          per-file core suites (minline, vim, ...)
#   canon_tty_<file>.log           per-file tty suites (PTY regressions)
#   canon_dirsettings_slot.log     the sandbox-policy slot test, called by name
#   canon_full_run.log             everything this script printed, in order
#
# VERIFY_KEYS_FULL_TTY=1 also runs the whole tty category through the project's
# tty runner (tests/tools/parallel_tty.py, 65 files, several minutes).
#
# Environment notes, both load-bearing:
#   TMPDIR must be a clean root OUTSIDE the repository. A temp root inside the
#   tree puts an ancestor `.3code` store in every fixture's cascade, and the
#   tests that assert an empty cascade (the dirsettings sandbox-policy slot,
#   `no .3code/config anywhere`) cannot run there.
#   HOME/XDG must NOT live under /tmp: the built-in policy grants `/tmp/`,
#   which would swallow `~/.ssh` and change what the default text means.
set -u
cd "$(dirname "$0")/../.." || exit 2
root=$(pwd)

outdir=$root/build/verify
mkdir -p "$outdir"
full=$outdir/canon_full_run.log
: > "$full"
say() { printf '%s\n' "$*" | tee -a "$full"; }

# nim: the tree-local toolchain first, since a sandboxed session cannot read
# ~/.nimble. Falls through to whatever `nim` is on PATH.
if [ -x "$root/build/toolchain/nim-2.4.0/bin/nim" ] &&
   "$root/build/toolchain/nim-2.4.0/bin/nim" --version >/dev/null 2>&1; then
  PATH=$root/build/toolchain/nim-2.4.0/bin:$PATH
fi
if ! nim --version >/dev/null 2>&1; then
  say "verify_keys: no runnable nim on PATH and no tree-local toolchain"
  exit 2
fi

unset LD_PRELOAD
tmproot=$(mktemp -d "${TMPDIR:-/tmp}/keys-verify-XXXXXX") || exit 2
export TMPDIR=$tmproot/scratch
export HOME=$root/build/verify/env/home
export XDG_CONFIG_HOME=$HOME/.config
export XDG_DATA_HOME=$HOME/.local/share
export XDG_CACHE_HOME=$HOME/.cache
export XDG_RUNTIME_DIR=$root/build/verify/env/run
mkdir -p "$TMPDIR" "$HOME" "$XDG_RUNTIME_DIR"
# dotnet's first-run configure writes under $HOME and a Landlock grant only
# attaches to a path that already exists: seed those paths so the dotnet
# recipe test does not double as this environment's first-write probe.
mkdir -p "$HOME/.dotnet" "$HOME/.templateengine" "$HOME/.nuget/NuGet" \
         "$HOME/.nuget/packages"

say "verify_keys: tree $root"
say "verify_keys: TMPDIR $TMPDIR (outside the repo; HOME stays in the workspace)"
say "verify_keys: nim $(nim --version | head -1)"

fail=0
ok_count=0
record() { # label, log
  local_ok=$(grep -ac "\[OK\]" "$2")
  ok_count=$((ok_count + local_ok))
  if [ "$1" = "" ]; then :; fi
  if grep -q "\[FAILED\]" "$2"; then
    say "FAIL  $1   ($local_ok ok)   log: ${2#$root/}"
    fail=1
  else
    say "ok    $1   ($local_ok ok)   log: ${2#$root/}"
  fi
}

# 1. the binary the config/CLI folds spawn.
say "verify_keys: build"
if ! sh tests/tools/build_binary.sh 3code src/threecode.nim -d:noNotify \
    --forceBuild > "$outdir/canon_build.log" 2>&1; then
  say "FAIL  build   log: build/verify/canon_build.log"
  tail -5 "$outdir/canon_build.log" | tee -a "$full"
  exit 1
fi
if grep -q "SuccessX" "$outdir/canon_build.log"; then
  say "ok    build   (SuccessX)   log: build/verify/canon_build.log"
else
  say "FAIL  build: no SuccessX in the log"
  fail=1
fi

# 2. the non-tty folds, through the project's own runner (sequential: one
#    timing test asserts a 3s budget, and this host is shared).
say "verify_keys: non-tty folds (run_core_units.py)"
if ! python3 tests/tools/run_core_units.py -j 1 \
    config core:ui core:cli core:sandbox > "$outdir/canon_folds.log" 2>&1; then
  fail=1
fi
for u in config core_cli core_sandbox core_ui; do
  src=$root/build/fold_$u.run.log
  [ -f "$src" ] && cp "$src" "$outdir/canon_fold_$u.log"
done
grep -E "^(PASS|FAIL):" "$outdir/canon_folds.log" | while read -r l; do
  say "      $l"
done
grep -qE "^FAIL:" "$outdir/canon_folds.log" && fail=1
for u in config core_cli core_sandbox core_ui; do
  f=$outdir/canon_fold_$u.log
  [ -f "$f" ] && ok_count=$((ok_count + $(grep -ac "\[OK\]" "$f")))
done

# 3a. per-file core suites.
say "verify_keys: per-file core suites"
for t in tests/core/test_ctrlx_digits.nim tests/core/test_minline.nim \
         tests/core/test_vim.nim tests/core/test_windows_keys.nim \
         tests/core/test_sandbox_ask.nim; do
  name=$(basename "$t" .nim)
  log=$outdir/canon_core_$name.log
  if nim c -r --hints:off -d:testing \
       --nimcache:"$root/build/nc_$name" --out:"$root/build/bin_$name" \
       "$t" > "$log" 2>&1; then
    record "$name" "$log"
  else
    say "FAIL  $name   log: ${log#$root/}"
    grep "\[FAILED\]" "$log" | head -3 | tee -a "$full"
    fail=1
  fi
done

# 3b. per-file tty suites: every PTY regression that touches a key.
say "verify_keys: per-file tty suites"
for t in tests/tty/test_ask_escape_interrupt.nim \
         tests/tty/test_ask_answer_no_preload.nim \
         tests/tty/test_ask_matrix.nim \
         tests/tty/test_ask_matrix_tools.nim \
         tests/tty/test_429_typing_during_backoff.nim \
         tests/tty/test_pause_no_indicator.nim \
         tests/tty/test_selection.nim \
         tests/tty/test_shell_and_editor.nim; do
  name=$(basename "$t" .nim)
  log=$outdir/canon_tty_$name.log
  if nim c -r --hints:off -d:testing \
       --nimcache:"$root/build/nc_$name" --out:"$root/build/bin_$name" \
       "$t" > "$log" 2>&1; then
    record "$name" "$log"
  else
    say "FAIL  $name   log: ${log#$root/}"
    grep "\[FAILED\]" "$log" | head -3 | tee -a "$full"
    fail=1
  fi
done

# 3c. optional: the whole tty category through the project's tty runner.
if [ "${VERIFY_KEYS_FULL_TTY:-0}" = 1 ]; then
  say "verify_keys: full tty category (parallel_tty.py)"
  if python3 tests/tools/parallel_tty.py -j 5 --timeout 120 \
      > "$outdir/canon_tty_full.log" 2>&1; then
    say "ok    tty category   log: build/verify/canon_tty_full.log"
  else
    say "FAIL  tty category   log: build/verify/canon_tty_full.log"
    grep -E "^\[run\] FAIL" "$outdir/canon_tty_full.log" | tee -a "$full"
    fail=1
  fi
fi

# 4. the dirsettings sandbox-policy slot test, called out by name: it is the
#    one this work was opened for, and it only runs on a clean cascade.
slot=$outdir/canon_dirsettings_slot.log
grep -A2 "Suite] dirsettings: sandbox policy selection" \
  "$outdir/canon_fold_config.log" > "$slot" 2>/dev/null
if grep -q "\[OK\] the store sandbox file is the repo policy slot" \
   "$outdir/canon_fold_config.log"; then
  say "ok    dirsettings: the store sandbox file is the repo policy slot"
  grep "\[OK\] the store sandbox file is the repo policy slot" \
    "$outdir/canon_fold_config.log" | sed 's/^/      /' | tee -a "$full"
else
  say "FAIL  dirsettings: the store sandbox file is the repo policy slot did not pass"
  grep "repo policy slot" "$outdir/canon_fold_config.log" | tee -a "$full"
  fail=1
fi

rm -rf "$tmproot"
say "verify_keys: [OK] lines recorded: $ok_count across build + folds + core + tty"
say "verify_keys: $(date +%Y%m%d-%H%M%S) -> $([ $fail = 0 ] && echo PASS || echo FAIL)"
exit $fail
