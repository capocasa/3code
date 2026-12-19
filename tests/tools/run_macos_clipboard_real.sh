#!/bin/zsh
# Opt-in real macOS pasteboard verification. Run on the Mac itself:
#   zsh tests/tools/run_macos_clipboard_real.sh /path/to/macos_clipboard_probe LOG
# The probe is built from tests/tools/macos_clipboard_probe.nim. The runner
# preserves/restores the current pasteboard on every exit and never installs
# helpers or changes system settings.
set -u
setopt PIPE_FAIL

if [[ $# -ne 2 ]]; then
  print -u2 'usage: run_macos_clipboard_real.sh PROBE LOG'
  exit 2
fi
PROBE=$1
LOG=$2
ROOT=${0:A:h:h:h}
FIXTURE=$ROOT/tests/tools/macos_clipboard_fixture.jxa
BACKUP=$ROOT/tests/tools/macos_clipboard_backup.jxa
TINY=$ROOT/testdata/images/tiny.png

if [[ ! -x $PROBE || ! -f $FIXTURE || ! -f $BACKUP || ! -f $TINY ]]; then
  print -u2 'probe, fixture scripts, or tiny.png is missing'
  exit 2
fi
if [[ $(uname -s) != Darwin ]]; then
  print -u2 'this runner must execute natively on macOS'
  exit 2
fi

WORK=$(mktemp -d /tmp/imgpaste-task8-real.XXXXXX) || exit 2
BACKUP_DIR=$WORK/original-clipboard
mkdir -p "$BACKUP_DIR"
RESTORED=0
FAILED=0
CASES=0

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [[ -d $BACKUP_DIR ]]; then
    CLIP_BACKUP_DIR=$BACKUP_DIR /usr/bin/osascript -l JavaScript "$FIXTURE" restore \
      >"$WORK/restore.out" 2>"$WORK/restore.err"
    if [[ $? -eq 0 ]]; then
      mkdir -p "$WORK/restored-check"
      /usr/bin/osascript -l JavaScript "$BACKUP" "$WORK/restored-check" \
        >"$WORK/restored-backup.out" 2>"$WORK/restored-backup.err"
      if [[ $? -eq 0 ]] && diff -r "$BACKUP_DIR" "$WORK/restored-check" \
          >"$WORK/restore.diff" 2>&1; then
        RESTORED=1
        print "cleanup clipboard-restored-verified=yes"
      else
        print "cleanup clipboard-restored-verified=no"
        cat "$WORK/restored-backup.err" "$WORK/restore.diff"
        FAILED=1
      fi
    else
      print "cleanup clipboard-restored=no"
      cat "$WORK/restore.err"
      FAILED=1
    fi
  fi
  print "cleanup workdir=$WORK"
  rm -r "$WORK"
  if [[ -e $WORK ]]; then
    print "cleanup workdir-removed=no"
    FAILED=1
  else
    print "cleanup workdir-removed=yes"
  fi
  if [[ $FAILED -ne 0 || $RESTORED -ne 1 ]]; then
    print "REAL_MATRIX_STATUS=1" | tee -a "$LOG"
    exit 1
  fi
  print "REAL_MATRIX_STATUS=$rc" | tee -a "$LOG"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

: > "$LOG" || exit 2
print "host=$(uname -s) $(uname -m) $(sw_vers -productVersion)" | tee -a "$LOG"
print "probe=$PROBE" | tee -a "$LOG"
print "pngpaste=$(command -v pngpaste || print absent)" | tee -a "$LOG"
print "workdir=$WORK" | tee -a "$LOG"

# Snapshot temporary names before any backend call. The backend itself must
# not create files; runner-created fixtures are accounted for separately.
find /tmp -maxdepth 1 -name 'imgpaste-task8-*' -print | sort > "$WORK/tmp-baseline"
grep -v -F -x "$WORK" "$WORK/tmp-baseline" > "$WORK/tmp-before"
/usr/bin/osascript -l JavaScript "$BACKUP" "$BACKUP_DIR" \
  >"$WORK/backup.out" 2>"$WORK/backup.err"
if [[ $? -ne 0 ]]; then
  print -u2 'could not back up clipboard; refusing to run cases'
  cat "$WORK/backup.err" >&2
  exit 1
fi
print 'clipboard-backup=ok' | tee -a "$LOG"

run_case() {
  local name=$1
  shift
  CASES=$((CASES + 1))
  print -- "--- case=$CASES name=$name" | tee -a "$LOG"
  "$@" >> "$LOG" 2>&1
  local rc=$?
  print "case=$CASES name=$name exit=$rc" | tee -a "$LOG"
  if [[ $rc -ne 0 ]]; then
    FAILED=1
  fi
  return 0
}

set_fixture() {
  local mode=$1
  shift
  env "$@" /usr/bin/osascript -l JavaScript "$FIXTURE" "$mode"
}

run_case initial-empty set_fixture empty
run_case initial-empty-probe "$PROBE" empty

# Real noninteractive screenshot to the system pasteboard, plus an independent
# file capture used only to establish format and positive dimensions.
run_case real-screencapture /usr/sbin/screencapture -c -S -x
run_case real-screenshot-file /usr/sbin/screencapture -x -S "$WORK/screen.png"
run_case real-screenshot-probe "$PROBE" image "$WORK/screen.png" "$WORK/screen-from-clipboard.png" converted
run_case real-screenshot-cmp-metadata sips -g pixelWidth -g pixelHeight "$WORK/screen.png" "$WORK/screen-from-clipboard.png"

# Raw PNG must survive byte-for-byte, including NUL and non-UTF8 bytes.
run_case raw-png-fixture set_fixture image CLIP_IMAGE="$TINY"
run_case raw-png-probe "$PROBE" image "$TINY" "$WORK/raw.png"
run_case raw-png-cmp cmp "$TINY" "$WORK/raw.png"
run_case raw-png-sha shasum -a 256 "$TINY" "$WORK/raw.png"

# AppKit's normal screenshot representation may be TIFF. Conversion need not
# reproduce compressed bytes, but must produce valid PNG with same dimensions.
/usr/bin/sips -s format tiff "$TINY" --out "$WORK/tiny.tiff" >"$WORK/sips.log" 2>&1
run_case tiff-fixture set_fixture tiff CLIP_IMAGE="$WORK/tiny.tiff"
run_case tiff-probe "$PROBE" image "$TINY" "$WORK/tiff.png" converted
run_case tiff-metadata sips -g pixelWidth -g pixelHeight "$TINY" "$WORK/tiff.png"

TEXT=$'first line\nsecond ✓ line\nthird √ [Image #1]'
run_case unicode-multiline-fixture set_fixture text CLIP_TEXT="$TEXT"
run_case unicode-multiline-probe "$PROBE" text "$TEXT"
run_case empty-text-fixture set_fixture text CLIP_TEXT=''
run_case empty-text-probe "$PROBE" text ''

UNICODE_FILE="$WORK/✓ image #1 'quoted' \\ name.png"
cp "$TINY" "$UNICODE_FILE"
run_case unicode-file-fixture set_fixture file CLIP_FILE="$UNICODE_FILE"
run_case unicode-file-probe "$PROBE" file "$UNICODE_FILE"
run_case url-only-file-fixture set_fixture file-url CLIP_FILE="$UNICODE_FILE"
run_case url-only-file-probe "$PROBE" file "$UNICODE_FILE"

# Acquisition returns a reference, not ownership. Task-5 storage tests prove
# immutable capture; here prove the backend itself leaves no source side effects.
cp "$TINY" "$WORK/disposable.png"
run_case source-reference-fixture set_fixture file CLIP_FILE="$WORK/disposable.png"
run_case source-reference-probe "$PROBE" file "$WORK/disposable.png"
run_case source-reference-unchanged cmp "$TINY" "$WORK/disposable.png"
rm "$WORK/disposable.png"
run_case source-reference-cleanup test ! -e "$WORK/disposable.png"

run_case final-empty-fixture set_fixture empty
run_case final-empty-probe "$PROBE" empty

find /tmp -maxdepth 1 -name 'imgpaste-task8-*' -print | sort > "$WORK/tmp-after-raw"
grep -v -F -x "$WORK" "$WORK/tmp-after-raw" > "$WORK/tmp-after-cases"
# Only this runner's known workdir is excluded; no per-read temporary artifacts.
run_case temporary-resource-cleanup diff -u "$WORK/tmp-before" "$WORK/tmp-after-cases"

print "completed-cases=$CASES" | tee -a "$LOG"
print "failures=$FAILED" | tee -a "$LOG"
if [[ $FAILED -ne 0 ]]; then
  exit 1
fi
exit 0
