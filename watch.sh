#!/bin/bash
# OneDrive watchdog — relaunch OneDrive.app on macOS if it has died.
#
# WHY: OneDrive registers with launchd only as an `application.*` service
# (see `launchctl list | grep OneDrive`), which carries no KeepAlive — when the
# app dies, nothing brings it back. com.microsoft.OneDriveLauncher only fires at
# login. So a crash mid-day leaves OneDrive dead until you happen to notice, and
# anything reading your synced folders quietly works off stale files.
#
# WHAT THIS DOES: every 60s, `pgrep -x OneDrive`. Alive → exit immediately (the
# steady-state cost is one pgrep). Dead → `open -g` it, log the restart, and
# keep a rolling count so a genuine crash-loop notifies you instead of silently
# hammering `open` forever.
#
# WHAT THIS DOES NOT DO: it only detects a DEAD process. OneDrive hanging while
# still running (sync wedged, file hydration timing out) is invisible here —
# that needs a sync-state probe, deliberately out of scope.
#
# DELIBERATELY NOT GUARDED: an in-progress Microsoft update. I wrote a guard to
# skip the relaunch while an updater ran, on the theory that relaunching races a
# bundle swap, then removed it. It was the most complex and most dangerous code
# here, for a speculative benefit:
#   - The obvious process to watch, "Microsoft AutoUpdate", is a PERMANENT
#     daemon (22 days uptime when I measured it), not a transient updater. So
#     guarding on it silently disabled the entire watchdog, while the log
#     cheerfully reported "deferring relaunch one tick" every single minute.
#   - com.microsoft.OneDriveStandaloneUpdater's registered program path
#     (OneDrive.app/Contents/StandaloneUpdater.app/…) does not exist in the
#     shipped bundle, so that arm was dead code anyway.
#   - The unguarded worst case is benign and self-healing: `open` on a bundle
#     mid-swap either fails (logged, retried in 60s) or succeeds and the
#     updater's own relaunch supersedes it.
# If you ever revisit this: anchor on a full executable PATH, never a bare
# process name, and verify the process is transient with `ps -o etime=`.
#
# Intentional quits: this relaunches OneDrive within 60s, including when you
# quit it on purpose. To stop that while you work:
#   touch  ~/.config/onedrive-watchdog/paused    # pause
#   rm     ~/.config/onedrive-watchdog/paused    # resume
#
# Bash 3.2 clean (macOS /bin/bash). Needs no Full Disk Access — it never reads
# your synced files, it only counts a process and launches an app.
set -u

APP="/Applications/OneDrive.app"
PROC="OneDrive"                 # -x exact match; the File Provider appex is
                                # named "OneDrive File Provider" and won't match
STATE_DIR="$HOME/.config/onedrive-watchdog"
PAUSE_FILE="$STATE_DIR/paused"
HIST_FILE="$STATE_DIR/restarts"       # one epoch per line
ALERT_STAMP="$STATE_DIR/alerted"
MISSING_STAMP="$STATE_DIR/app-missing"
LOG="$HOME/Library/Logs/onedrive-watchdog.log"
LOG_MAX_BYTES=262144            # cap the log so a permanent launch failure
LOG_KEEP_LINES=300              # can't grow it unbounded at 2 lines/min

# Crash-loop guard: more than LOOP_MAX restarts inside LOOP_WINDOW seconds means
# OneDrive is dying faster than it's useful — keep restarting (that's the job),
# but notify once per window so a real breakage surfaces instead of hiding in a
# log nobody reads.
LOOP_WINDOW=1800
LOOP_MAX=5

# How a crash-loop reaches you. Default is a macOS notification. Override with
# your own command (it receives the message as $1), e.g. in the plist:
#   ONEDRIVE_WATCHDOG_ALERT_CMD="/usr/local/bin/my-alert-script"
ALERT_CMD="${ONEDRIVE_WATCHDOG_ALERT_CMD:-}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }

alert() {
    if [ -n "$ALERT_CMD" ]; then
        "$ALERT_CMD" "$1" >/dev/null 2>&1 || true
    else
        osascript -e "display notification \"$1\" with title \"OneDrive watchdog\"" >/dev/null 2>&1 || true
    fi
}

# --- fast path: paused, or already running -----------------------------------
# Scoped to our own uid: with fast user switching, another account's OneDrive is
# not ours and must not read as "alive". $UID avoids forking `id` every tick.
[ -e "$PAUSE_FILE" ] && exit 0
pgrep -x -U "$UID" "$PROC" >/dev/null 2>&1 && exit 0

# OneDrive.app missing is a permanent condition (installed on a Mac without
# OneDrive) — log it once a day, not once a minute. Without this throttle the
# branch below wrote 1,440 lines/day forever on such a machine.
if [ ! -d "$APP" ]; then
    if [ ! -f "$MISSING_STAMP" ] || [ -n "$(find "$MISSING_STAMP" -mtime +1 -print 2>/dev/null)" ]; then
        mkdir -p "$STATE_DIR" 2>/dev/null || true
        : > "$MISSING_STAMP"
        log "OneDrive.app not found at $APP — nothing to watch (uninstall this job here)"
    fi
    exit 0
fi

# --- OneDrive is dead: record, relaunch --------------------------------------
mkdir -p "$STATE_DIR" 2>/dev/null || true
now=$(date +%s)
cutoff=$((now - LOOP_WINDOW))

tmp="$HIST_FILE.tmp.$$"
: > "$tmp"
[ -f "$HIST_FILE" ] && awk -v c="$cutoff" '$1 ~ /^[0-9]+$/ && $1 >= c' "$HIST_FILE" >> "$tmp"
echo "$now" >> "$tmp"
mv -f "$tmp" "$HIST_FILE"
count=$(wc -l < "$HIST_FILE" | tr -d ' ')

# Cap the log in place (same inode, so launchd's held stdout fd stays valid).
if [ -f "$LOG" ]; then
    size=$(wc -c < "$LOG" 2>/dev/null | tr -d ' ')
    case "$size" in ''|*[!0-9]*) size=0;; esac
    if [ "$size" -gt "$LOG_MAX_BYTES" ]; then
        kept=$(tail -n "$LOG_KEEP_LINES" "$LOG" 2>/dev/null)
        printf '%s\n' "$kept" > "$LOG"
    fi
fi

log "OneDrive not running — relaunching (restart $count in the last $((LOOP_WINDOW / 60))m)"
open -g -a "$APP"
rc=$?

# Poll rather than a flat sleep — a cold launch can take longer than a fixed
# wait, and a false "didn't take" in the log is worse than waiting 2s more.
up=""
for _try in 1 2 3 4 5 6 7 8 9 10; do
    sleep 1.5
    up=$(pgrep -x -U "$UID" "$PROC" 2>/dev/null | head -1)
    [ -n "$up" ] && break
done
if [ -n "$up" ]; then
    log "  ✓ OneDrive is back up (pid $up)"
else
    log "  ✗ relaunch did not take within 15s (open rc=$rc) — will retry next tick"
fi

# --- crash-loop alert (at most one per LOOP_WINDOW) --------------------------
if [ "$count" -gt "$LOOP_MAX" ]; then
    stale=1
    if [ -f "$ALERT_STAMP" ]; then
        stamped=$(cat "$ALERT_STAMP" 2>/dev/null || echo 0)
        case "$stamped" in ''|*[!0-9]*) stamped=0;; esac
        [ "$stamped" -ge "$cutoff" ] && stale=0
    fi
    if [ "$stale" -eq 1 ]; then
        echo "$now" > "$ALERT_STAMP"
        alert "OneDrive has restarted $count times in $((LOOP_WINDOW / 60))m. Still relaunching it, but sync may be unreliable."
        log "  ⚠️ crash-loop alert sent ($count restarts in $((LOOP_WINDOW / 60))m)"
    fi
fi

exit 0
