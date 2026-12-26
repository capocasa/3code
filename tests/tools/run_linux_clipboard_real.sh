#!/usr/bin/env bash
# Exercise the real Linux clipboard backend on private Sway and Xvfb servers.
# Usage: tests/tools/run_linux_clipboard_real.sh /tmp/probe [logfile]
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
PROBE=${1:?"usage: $0 /path/to/linux_clipboard_probe [logfile]"}
LOG=${2:-"$ROOT/testresults/imgpaste-task7-real-confirmed.log"}
WORK=$(mktemp -d /tmp/imgpaste-task7-confirmed.XXXXXX)
SWAY_PID=
XVFB_PID=
X_DISPLAY=
STATUS=0
CASE=0

host_x_manifest() {
  find /tmp/.X11-unix -maxdepth 1 -type s -printf '%p %i\n' 2>/dev/null | sort
  find /tmp -maxdepth 1 -name '.X*-lock' -printf '%p %i\n' 2>/dev/null | sort
}

cleanup() {
  local original_status=$?
  trap - EXIT
  if [[ $original_status -ne 0 ]]; then
    STATUS=$original_status
  fi
  if [[ -n "$SWAY_PID" ]]; then
    kill "$SWAY_PID" 2>/dev/null || true
    wait "$SWAY_PID" 2>/dev/null || true
    if kill -0 "$SWAY_PID" 2>/dev/null; then
      echo "cleanup sway-still-running pid=$SWAY_PID"
      STATUS=1
    else
      echo "cleanup sway-stopped pid=$SWAY_PID"
    fi
  fi
  if [[ -n "$XVFB_PID" ]]; then
    kill "$XVFB_PID" 2>/dev/null || true
    wait "$XVFB_PID" 2>/dev/null || true
    if kill -0 "$XVFB_PID" 2>/dev/null; then
      echo "cleanup xvfb-still-running pid=$XVFB_PID"
      STATUS=1
    else
      echo "cleanup xvfb-stopped pid=$XVFB_PID"
    fi
  fi
  host_x_manifest > "$WORK/host-x-after.txt"
  if [[ -f "$WORK/host-x-before.txt" ]]; then
    if cmp -s "$WORK/host-x-before.txt" "$WORK/host-x-after.txt"; then
      echo "cleanup preexisting-host-x-entries-unchanged=yes"
    else
      echo "cleanup preexisting-host-x-entries-unchanged=no"
      diff -u "$WORK/host-x-before.txt" "$WORK/host-x-after.txt" || true
      STATUS=1
    fi
  fi
  echo "workdir=$WORK"
  echo "real-matrix-status=$STATUS"
  exit "$STATUS"
}
trap cleanup EXIT

exec > >(tee "$LOG") 2>&1

echo "real-clipboard-matrix root=$ROOT"
echo "probe=$PROBE"
echo "workdir=$WORK"
host_x_manifest > "$WORK/host-x-before.txt"
echo "preexisting-host-x-entries=$(wc -l < "$WORK/host-x-before.txt")"
[[ -x "$PROBE" ]] || { echo "probe is not executable"; exit 1; }
for helper in sway Xvfb wl-copy wl-paste xclip xdpyinfo sha256sum cmp; do
  command -v "$helper" >/dev/null || { echo "missing-host-helper=$helper"; exit 1; }
done

mkdir -p "$WORK/wayland/runtime" "$WORK/x11"
chmod 700 "$WORK/wayland/runtime"
printf 'xwayland disable\noutput HEADLESS-1 resolution 1280x720 position 0,0\n' \
  > "$WORK/wayland/config"
XDG_RUNTIME_DIR="$WORK/wayland/runtime" \
  WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_HEADLESS_OUTPUTS=1 \
  sway -c "$WORK/wayland/config" >"$WORK/wayland/sway.log" 2>&1 &
SWAY_PID=$!

WAYLAND_READY=0
for _ in $(seq 1 100); do
  [[ -S "$WORK/wayland/runtime/wayland-1" ]] && WAYLAND_READY=1 && break
  kill -0 "$SWAY_PID" 2>/dev/null || break
  sleep 0.05
done
[[ "$WAYLAND_READY" == 1 ]] || { echo "wayland-ready=0"; exit 1; }

# Do not use Xvfb -displayfd here: on this host it can select :0 despite the
# existing lock and replace the desktop Xwayland socket. Pick an explicit high
# display only after checking its lock, socket and connectivity, then verify
# that the process and socket we got belong to this invocation.
for number in $(seq 190 230); do
  [[ ! -e "/tmp/.X${number}-lock" && ! -e "/tmp/.X11-unix/X${number}" ]] || continue
  if DISPLAY=":$number" xdpyinfo >/dev/null 2>&1; then
    continue
  fi
  X_DISPLAY=":$number"
  break
done
[[ -n "$X_DISPLAY" ]] || { echo "no-safe-high-display"; exit 1; }
Xvfb "$X_DISPLAY" -screen 0 1280x720x24 -nolisten tcp \
  >"$WORK/x11/xvfb.log" 2>&1 &
XVFB_PID=$!
X_READY=0
for _ in $(seq 1 100); do
  if DISPLAY="$X_DISPLAY" xdpyinfo >/dev/null 2>&1; then
    X_READY=1
    break
  fi
  kill -0 "$XVFB_PID" 2>/dev/null || break
  sleep 0.05
done
[[ "$X_READY" == 1 ]] || { echo "x11-ready=0 display=$X_DISPLAY"; exit 1; }
[[ -S "/tmp/.X11-unix/X${X_DISPLAY#:}" ]] || { echo "x11-socket-missing"; exit 1; }
XVFB_ARGS=$(tr '\0' ' ' < "/proc/$XVFB_PID/cmdline")
[[ "$XVFB_ARGS" == "Xvfb $X_DISPLAY "* ]] || {
  echo "x11-process-ownership-check-failed args=$XVFB_ARGS"
  exit 1
}
echo "wayland-ready=1 socket=$WORK/wayland/runtime/wayland-1 sway-pid=$SWAY_PID"
echo "x11-ready=1 display=$X_DISPLAY xvfb-pid=$XVFB_PID args=$XVFB_ARGS"

WENV=(env XDG_RUNTIME_DIR="$WORK/wayland/runtime" WAYLAND_DISPLAY=wayland-1
  DISPLAY= PATH=/usr/bin:/bin)
XENV=(env DISPLAY="$X_DISPLAY" WAYLAND_DISPLAY=
  XDG_RUNTIME_DIR="$WORK/no-wayland" PATH=/usr/bin:/bin)
PNG="$ROOT/testdata/images/tiny.png"
EXPECTED_SHA=$(sha256sum "$PNG" | cut -d' ' -f1)
echo "png-fixture bytes=$(wc -c < "$PNG") sha256=$EXPECTED_SHA"

run_case() {
  local name=$1
  shift
  CASE=$((CASE + 1))
  echo "--- case=$CASE name=$name"
  "$@"
  local result=$?
  printf '\n' # Delimit helpers such as xclip -out that omit a trailing newline.
  echo "case=$CASE name=$name exit=$result"
  if [[ $result -ne 0 ]]; then
    STATUS=1
  fi
  return 0
}

copy_file_case() {
  local backend=$1
  local directory="$WORK/$backend/files"
  local path="$directory/clipboard image #1.png"
  local uri="file://$directory/clipboard%20image%20%231.png"
  mkdir -p "$directory"
  cp "$PNG" "$path"
  if [[ "$backend" == wayland ]]; then
    printf '# fixture\r\n%s\r\n' "$uri" | "${WENV[@]}" wl-copy --type text/uri-list || {
      STATUS=1
      return
    }
    run_case wayland-uri-list-path-with-spaces \
      "${WENV[@]}" "$PROBE" file "$path"
  else
    printf '# fixture\r\n%s\r\n' "$uri" | "${XENV[@]}" xclip \
      -selection clipboard -target text/uri-list -in || {
      STATUS=1
      return
    }
    run_case x11-uri-list-path-with-spaces \
      "${XENV[@]}" "$PROBE" file "$path"
  fi
}

run_case wayland-initial-empty "${WENV[@]}" "$PROBE" empty
"${WENV[@]}" wl-copy --type image/png < "$PNG" || STATUS=1
run_case wayland-binary-png "${WENV[@]}" "$PROBE" image "$PNG" "$WORK/wayland.png"
run_case wayland-png-capture-sha256 sha256sum "$WORK/wayland.png"
run_case wayland-png-capture-cmp cmp "$PNG" "$WORK/wayland.png"
"${WENV[@]}" wl-paste --no-newline --type image/png > "$WORK/wayland-helper.png" || STATUS=1
run_case wayland-helper-png-sha256 sha256sum "$WORK/wayland-helper.png"
run_case wayland-helper-png-cmp cmp "$PNG" "$WORK/wayland-helper.png"
TEXT=$'first line\nsecond ✓ line'
printf '%s' "$TEXT" | "${WENV[@]}" wl-copy --type text/plain;charset=utf-8 || STATUS=1
run_case wayland-unicode-multiline-text "${WENV[@]}" "$PROBE" text "$TEXT"
printf '%s' 'WSL-DISABLED-FALLBACK' | "${WENV[@]}" wl-copy --type text/plain;charset=utf-8 || STATUS=1
run_case wsl-disabled-interop-wayland-fallback \
  env THREECODE_WSL_CLIPBOARD_DISABLED=1 "${WENV[@]}" \
  "$PROBE" wsl-fallback WSL-DISABLED-FALLBACK
copy_file_case wayland
"${WENV[@]}" wl-copy --clear || STATUS=1
run_case wayland-cleared-empty "${WENV[@]}" "$PROBE" empty

run_case x11-initial-empty "${XENV[@]}" "$PROBE" empty
"${XENV[@]}" xclip -selection clipboard -target image/png -in < "$PNG" || STATUS=1
run_case x11-target-list "${XENV[@]}" xclip -selection clipboard -target TARGETS -out
run_case x11-binary-png "${XENV[@]}" "$PROBE" image "$PNG" "$WORK/x11.png"
run_case x11-png-capture-sha256 sha256sum "$WORK/x11.png"
run_case x11-png-capture-cmp cmp "$PNG" "$WORK/x11.png"
"${XENV[@]}" xclip -selection clipboard -target image/png -out > "$WORK/x11-helper.png" || STATUS=1
run_case x11-helper-png-sha256 sha256sum "$WORK/x11-helper.png"
run_case x11-helper-png-cmp cmp "$PNG" "$WORK/x11-helper.png"
copy_file_case x11
printf '%s' "$TEXT" | "${XENV[@]}" xclip -selection clipboard -target UTF8_STRING -in || STATUS=1
run_case x11-unicode-multiline-text "${XENV[@]}" "$PROBE" text "$TEXT"
printf '%s' 'WSL-DISABLED-FALLBACK-X11' | "${XENV[@]}" xclip -selection clipboard -target UTF8_STRING -in || STATUS=1
run_case wsl-disabled-interop-x11-fallback \
  env THREECODE_WSL_CLIPBOARD_DISABLED=1 "${XENV[@]}" \
  "$PROBE" wsl-fallback WSL-DISABLED-FALLBACK-X11
printf '%s' 'WSL-UNAVAILABLE-FALLBACK' | "${XENV[@]}" xclip -selection clipboard -target UTF8_STRING -in || STATUS=1
run_case wsl-unavailable-interop-x11-fallback \
  env PATH=/usr/bin:/bin "${XENV[@]}" \
  "$PROBE" wsl-unavailable-fallback WSL-UNAVAILABLE-FALLBACK
printf '%s' 'DISABLED-FIRST' | "${XENV[@]}" xclip -selection clipboard -target UTF8_STRING -in || STATUS=1
run_case wsl-disabled-recovery-first-read \
  env THREECODE_WSL_CLIPBOARD_DISABLED=1 PATH=/usr/bin:/bin "${XENV[@]}" \
  "$PROBE" wsl-recovery-first
printf '%s' 'RECOVERED-SECOND' | "${XENV[@]}" xclip -selection clipboard -target UTF8_STRING -in || STATUS=1
run_case wsl-unavailable-recovery-second-read \
  env PATH=/usr/bin:/bin "${XENV[@]}" \
  "$PROBE" wsl-recovery-second RECOVERED-SECOND

printf 'PRIMARY-MUST-NOT-BE-READ' | "${XENV[@]}" xclip -selection primary -in || STATUS=1
printf 'CLIPBOARD-EXPLICIT' | "${XENV[@]}" xclip -selection clipboard -target UTF8_STRING -in || STATUS=1
run_case x11-primary-independent-value "${XENV[@]}" xclip -selection primary -out
run_case x11-clipboard-independent-value "${XENV[@]}" xclip -selection clipboard -out
run_case x11-explicit-clipboard-backend "${XENV[@]}" "$PROBE" text CLIPBOARD-EXPLICIT

printf 'CLIPBOARD-FALLBACK' | "${XENV[@]}" xclip -selection clipboard -target UTF8_STRING -in || STATUS=1
run_case wayland-unavailable-to-x11-fallback \
  env DISPLAY="$X_DISPLAY" WAYLAND_DISPLAY=missing \
  XDG_RUNTIME_DIR="$WORK/no-wayland" PATH=/usr/bin:/bin \
  "$PROBE" text CLIPBOARD-FALLBACK
run_case missing-helpers \
  env DISPLAY="$X_DISPLAY" WAYLAND_DISPLAY= PATH=/tmp/imgpaste-task7-no-helpers \
  "$PROBE" unavailable
run_case unavailable-displays \
  env DISPLAY=:254 WAYLAND_DISPLAY=missing XDG_RUNTIME_DIR="$WORK/no-wayland" \
  PATH=/usr/bin:/bin "$PROBE" unavailable

if [[ "$STATUS" -eq 0 ]]; then
  ACTUAL_WAYLAND_SHA=$(sha256sum "$WORK/wayland.png" | cut -d' ' -f1)
  ACTUAL_X11_SHA=$(sha256sum "$WORK/x11.png" | cut -d' ' -f1)
  [[ "$ACTUAL_WAYLAND_SHA" == "$EXPECTED_SHA" ]] || STATUS=1
  [[ "$ACTUAL_X11_SHA" == "$EXPECTED_SHA" ]] || STATUS=1
  echo "png-sha256-match wayland=$ACTUAL_WAYLAND_SHA x11=$ACTUAL_X11_SHA expected=$EXPECTED_SHA"
fi
echo "completed-cases=$CASE"
exit "$STATUS"
