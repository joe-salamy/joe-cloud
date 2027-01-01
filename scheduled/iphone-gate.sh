#!/usr/bin/env bash
# ExecCondition for the OMEN iPhone backup: exit 0 runs it, exit 1 skips.
# The timer fires hourly, so the backup happens the first time each day the
# phone is reachable: over Wi-Fi, plugged in over USB, or charging elsewhere
# with Tailscale on. A run needs: no success yet today, fewer than 3 upload
# attempts today, the phone reachable (reach_iphone), and working DNS. Also
# nags once a day when no iPhone backup succeeded in 3 days.

JOB=iphone
BACKUP_NAME="iPhone backup"
source "$(dirname "$0")/lib.sh"

MAX_UPLOADS=3

today=$(date +%F)
skip() {
  log "skip: $*"
  exit 1
}

stale_check 'The iPhone backup runs hourly on omen whenever the phone is on the home Wi-Fi, plugged into omen, or charging elsewhere on Wi-Fi with Tailscale on. It waits for the passcode on the phone. Check `journalctl --user -u joe-cloud-iphone` on omen, or run it by hand with:

```sh
~/Code/joe-cloud/scheduled/iphone-backup.sh
```'

if [[ -f $STATE_DIR/last-success ]] && [[ $(date -d "@$(cat "$STATE_DIR/last-success")" +%F) == "$today" ]]; then
  skip "already backed up today"
fi
read -r upload_day uploads 2>/dev/null <"$STATE_DIR/uploads" || true
if [[ ${upload_day:-} == "$today" ]] && ((uploads >= MAX_UPLOADS)); then
  skip "already tried uploading $uploads times today"
fi
# A run started by hand; reach_iphone may restart netmuxd under it.
flock -n "$STATE_DIR/backup.lock" true || skip "an iPhone backup is already running"
reach_iphone || skip "no iPhone${IPHONE_UDID:+ $IPHONE_UDID} on Wi-Fi or USB, or charging on Tailscale"
getent hosts www.googleapis.com >/dev/null || skip "no network"
log "conditions met: iPhone reachable over $IPHONE_VIA"
