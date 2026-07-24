# OneDrive watchdog

OneDrive keeps dying on my Mac. Not crashing loudly — just quietly not being there anymore, so files stop syncing and I don't find out until something downstream is reading stale data.

Turns out macOS won't restart it for you. OneDrive registers with launchd only as an `application.*` service:

```bash
launchctl list | grep -i onedrive
```

No `KeepAlive` on that. And `com.microsoft.OneDriveLauncher` only fires at login. So if OneDrive dies at 11am, it stays dead until you notice.

This is a ~100-line LaunchAgent that checks every 60 seconds and relaunches it.

## Install

```bash
git clone https://github.com/marctytus/onedrive-watchdog.git && cd onedrive-watchdog && ./install.sh
```

Logs to `~/Library/Logs/onedrive-watchdog.log`. Uninstall with `./install.sh --uninstall`.

Pause it when you're deliberately quitting OneDrive (otherwise it'll cheerfully bring it back in under a minute):

```bash
touch ~/.config/onedrive-watchdog/paused
```

## Things I thought about while writing it

**It has to be free at idle.** It runs 1,440 times a day and does nothing 1,439 of those. The steady-state path is one `pgrep` and an exit — no subshells, no `id`, no file reads. Everything expensive lives behind the "it's actually dead" branch.

**A watchdog that lies is worse than no watchdog.** I originally added a guard to skip relaunching while a Microsoft updater was running, to avoid racing a bundle swap. Tested it, saw `deferring relaunch one tick` in the log, moved on.

It was matching `Microsoft AutoUpdate` — which isn't a transient updater at all, it's a permanent daemon. 22 days of uptime on my machine. That guard would have disabled the entire watchdog forever while logging a reassuring message every minute. I only caught it because my fake test process had already exited, so the match had to be coming from somewhere else.

I removed the guard rather than fix it. The risk it addressed is self-healing anyway: `open` during a bundle swap either fails and gets retried in 60s, or succeeds and the updater's own relaunch wins. If you ever add something like this, match on a full executable path, never a bare process name, and check the process is actually short-lived with `ps -o etime=`.

**Restarting forever isn't success.** If OneDrive dies 6+ times in 30 minutes, something is actually broken and quietly resurrecting it just hides that. It keeps restarting, but it also notifies you once per window. Point `ONEDRIVE_WATCHDOG_ALERT_CMD` at your own script if you want it somewhere other than Notification Center.

**Failure modes shouldn't accumulate.** If OneDrive isn't installed, that branch would have logged 1,440 lines a day forever — now once a day. If OneDrive becomes permanently unlaunchable, the log would grow unbounded — now capped at 256KB, truncated in place so launchd's open file descriptor stays valid.

**`pgrep` needs a `-U`.** Unscoped, another account's OneDrive under fast user switching reads as "mine is fine" and the relaunch never happens.

## What it doesn't do

Only detects a **dead process**. If OneDrive is running but wedged — sync stuck, hydration timing out — this sees a healthy pid and does nothing. That needs a real sync-state probe, which is a different and much less lightweight thing.

## Requirements

macOS. Bash 3.2 (the one Apple ships). No Full Disk Access needed — it never touches your synced files, it just counts a process and launches an app.

MIT.
