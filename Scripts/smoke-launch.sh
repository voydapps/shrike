#!/bin/bash
# Smoke launch of the packaged Release app. For each target a fresh Shrike is
# started; it must stay alive, write no crash report, show a window and put a
# picture in it, and is then quit. Used by the release gate and by CI on the
# GitHub runners (the Release build is otherwise never started).
#
#   Scripts/smoke-launch.sh <path/to/Shrike.app> <photo or folder>...
#
# It writes into the user's real app data (Recent Folders etc.), so it only runs
# on GitHub Actions, or when SHRIKE_ALLOW_LOCAL_SMOKE=1 is set on purpose.
#
# Exit status: 0 all targets shown; 1 failure; 2 usage; 3 not allowed here;
# 4 Shrike started but stopped with its "no graphics support" notice (a runner
# without Metal). 4 is not a pass: no picture was shown.
#
# Quitting: on GitHub Actions a running Shrike is stopped with SIGTERM/SIGKILL
# (nobody works there). On any other Mac Shrike is asked to quit the normal way
# and the script stops if it stays open (see Scripts/lib/quit-shrike.sh).
#
# What counts as proof (nothing in the app had to change):
#   1. a normal on-screen window of the Shrike process, at least 200 x 200 points
#      (CGWindowList, needs no permission);
#   2. signposts of that process (subsystem app.shrike), read with `log show`:
#      for a photo, `firstImageFrame`, emitted once when the first real (not
#      placeholder) photo frame has been presented; for a folder,
#      a finished `folderHydrate` (begun only after the listing is on screen) and
#      a finished `thumbnail` request. A failed request ends the same way and
#      the log hides its text, so for a folder this does not prove that a
#      thumbnail was drawn.
set -u
app="${1:-}"
usage() { echo "usage: $0 <Shrike.app> <photo or folder>..."; exit 2; }
[ -d "$app" ] && [ $# -ge 2 ] || usage
shift
for target in "$@"; do [ -e "$target" ] || usage; done
if [ "${GITHUB_ACTIONS:-}" != "true" ] && [ "${SHRIKE_ALLOW_LOCAL_SMOKE:-}" != "1" ]; then
  echo "smoke launch skipped: not on GitHub Actions (set SHRIKE_ALLOW_LOCAL_SMOKE=1 to force)"; exit 3
fi
# shellcheck source=lib/quit-shrike.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/quit-shrike.sh"

force=0
[ "${GITHUB_ACTIONS:-}" = "true" ] && { force=1; SHRIKE_QUIT_WAIT="${SHRIKE_QUIT_WAIT:-10}"; }
shrike_pids() { pgrep -x Shrike 2>/dev/null; return 0; }
# Path of the .app a running Shrike pid was started from.
app_of_pid() {
  local exe; exe="$(ps -o comm= -p "$1" 2>/dev/null)"
  case "$exe" in */Contents/MacOS/Shrike) printf '%s\n' "${exe%/Contents/MacOS/Shrike}" ;; *) printf '%s\n' "$app" ;; esac
}

reports="$HOME/Library/Logs/DiagnosticReports"
count_reports() { find "$reports" -maxdepth 1 \( -name 'Shrike*.ips' -o -name 'Shrike*.crash' \) 2>/dev/null | wc -l | tr -d ' '; }

# Number of normal on-screen windows (layer 0, >= 200 x 200) that belong to a pid.
count_windows() {
  /usr/bin/osascript -l JavaScript -e 'function run(argv) {
    ObjC.import("CoreGraphics");
    var pid = parseInt(argv[0], 10);
    var list = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo($.kCGWindowListOptionOnScreenOnly, 0)));
    var n = 0;
    for (var i = 0; i < list.length; i++) {
      var w = list[i], b = w.kCGWindowBounds;
      if (w.kCGWindowOwnerPID === pid && w.kCGWindowLayer === 0 && b && b.Width >= 200 && b.Height >= 200) n++;
    }
    return String(n);
  }' "$1" 2>/dev/null
}

quit_leftover() {
  local first_pid; first_pid="$(shrike_pids | head -n 1)"
  [ -n "$first_pid" ] || return 0
  shrike_quit_running "$(app_of_pid "$first_pid")" "$force" || { echo "FAIL: an older Shrike is still running; not touching it"; exit 1; }
}

# On a runner without Metal the app must print the no-Metal notice and fail
# (not wait on a modal alert): `open` drops the environment, so pass the flag on.
env_args=()
[ "${GITHUB_ACTIONS:-}" = "true" ] && env_args=(--env GITHUB_ACTIONS=true)
stderr_file="$(mktemp -t shrike-smoke)"
trap '/bin/rm -f "$stderr_file"' EXIT

# Ends the run with status 4 when the app said this Mac has no Metal.
check_no_metal() {
  if grep -q "can't show photos in Shrike" "$stderr_file"; then
    echo "NO METAL: Shrike started on this Mac, then stopped with its no-graphics notice. No picture was shown."
    exit 4
  fi
}

# Signpost lines of one process since the launch.
signposts() {
  /usr/bin/log show --start "$started" --signpost --info --debug --style compact \
    --predicate "subsystem == \"app.shrike\" AND processIdentifier == $1" 2>&1
}

# A line of `log show --style compact` reads "[category] [spid .., process,   end] name: text".
# Match the signpost's own name, not the category; an interval must have finished.
has_signpost() {
  local before='\] '
  case "$2" in thumbnail|folderHydrate) before='end\] ' ;; esac
  printf '%s\n' "$1" | grep -Eq "${before}$2(:|\$)"
}

check_target() {
  local target="$1" kind=photo needed="firstImageFrame"
  [ -d "$target" ] && { kind=folder; needed="folderHydrate thumbnail"; }
  echo "--- $kind: ${target##*/}"
  quit_leftover
  before=$(count_reports)
  : > "$stderr_file"
  started="$(date '+%Y-%m-%d %H:%M:%S')"
  # -F: no windows restored from the launch before, which could pass for this one.
  open -F --stderr "$stderr_file" ${env_args[@]+"${env_args[@]}"} -a "$app" "$target" || { echo "FAIL: open failed"; exit 1; }

  # Wait up to 30 s for the process, then it must stay alive for 10 more seconds.
  local pid="" i
  for i in $(seq 1 30); do pid="$(shrike_pids | head -n 1)"; [ -n "$pid" ] && break; check_no_metal; sleep 1; done
  [ -n "$pid" ] || { check_no_metal; echo "FAIL: Shrike never started"; cat "$stderr_file"; exit 1; }
  for i in $(seq 1 10); do
    pgrep -x Shrike >/dev/null || { check_no_metal; echo "FAIL: Shrike exited $i s after it started"; cat "$stderr_file"; exit 1; }
    sleep 1
  done
  after=$(count_reports)
  if [ "$after" != "$before" ]; then echo "FAIL: new Shrike crash report ($before -> $after)"; exit 1; fi

  # Proof 1: a window is on screen.
  local windows; windows="$(count_windows "$pid")"
  if [ -z "$windows" ]; then echo "FAIL: could not list the windows of Shrike (pid $pid)"; exit 1; fi
  if [ "$windows" -lt 1 ]; then echo "FAIL: Shrike runs but shows no on-screen window of at least 200 x 200 points"; exit 1; fi

  # Proof 2: the signposts. The log store fills a moment after the event, so
  # retry for up to 10 s.
  local out="" missing="" name log_failed=0
  for i in 1 2 3 4 5; do
    missing=""
    if out="$(signposts "$pid")"; then
      log_failed=0
      for name in $needed; do has_signpost "$out" "$name" || missing="$missing $name"; done
      [ -z "$missing" ] && break
    else
      log_failed=1
    fi
    sleep 2
  done
  if [ "$log_failed" = 1 ]; then
    echo "FAIL: 'log show' failed, so the proof could not be read: $(printf '%s' "$out" | head -n 1)"; exit 1
  fi
  if [ -n "$missing" ]; then
    echo "FAIL: no$missing signpost since $started: Shrike has a window ($windows) but no picture was shown in it"; exit 1
  fi

  shrike_quit_running "$app" "$force" || { echo "FAIL: Shrike did not quit after the check"; exit 1; }
  echo "OK: $kind ${target##*/}: alive for 10 s, no crash report, $windows window(s) on screen, $needed"
}

for target in "$@"; do check_target "$target"; done
echo "smoke launch OK: $# target(s)"
exit 0
