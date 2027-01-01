#!/usr/bin/env bash
# OMEN iPhone job (joe-cloud-iphone.service), started when iphone-gate.sh
# can reach the phone: back it up with libimobiledevice over Wi-Fi, or over
# USB when it is plugged in but not visible on the network, or with
# iphone-tailscale.py when it is away from home, then upload the backup folder
# as the "iphone" profile. Nothing is uploaded unless the phone backup
# succeeded and is encrypted, so a half-written or plaintext backup never
# replaces the Drive copy.
#
# Only the iPhone whose backup is already in PHONE_DIR is backed up, never
# another device; IPHONE_UDID overrides that (see pin_iphone in lib.sh).
#
# A phone that left, whose passcode nobody entered or whose owner cancelled the
# backup exits EXIT_AWAY, which the unit counts as success; any other failed
# phone backup is a failed unit.

JOB=iphone
BACKUP_NAME="iPhone backup"
source "$(dirname "$0")/lib.sh"

PHONE_LOG="$STATE_DIR/idevicebackup2.log"
# Stop the phone backup when its log stops growing (Wi-Fi dropped mid-backup or
# a passcode prompt that never gets answered) or it runs too long, so the
# oneshot exits and the hourly timer and stale reminder keep working.
IDLE_TIMEOUT=${IPHONE_IDLE_TIMEOUT:-600}
MAX_TIMEOUT=${IPHONE_MAX_TIMEOUT:-21600}
EXIT_AWAY=75 # SuccessExitStatus in joe-cloud-iphone.service
# How both tools end when the passcode was not entered or the phone left.
AWAY_ERRORS='Device locked \(MBErrorDomain/208\)|Could not receive from mobilebackup2|the phone left Wi-Fi|Connection[A-Za-z]*Error|TimeoutError'

# A run by hand can overlap the hourly timer: two backups writing one folder, or
# an upload of a folder the other is changing, would ruin the backup.
exec 9>"$STATE_DIR/backup.lock"
if ! flock -n 9; then
  log "another iPhone backup is running; nothing backed up or uploaded"
  exit "$EXIT_AWAY"
fi

if ! reach_iphone; then
  log "no iPhone on Wi-Fi or USB, or charging on Tailscale; nothing backed up or uploaded"
  exit "$EXIT_AWAY"
fi

today=$(date +%F)
if ! encrypted=$("${IPHONE_ENCRYPTION[@]}" 2>&1); then
  log "could not reach the iPhone over $IPHONE_VIA: $encrypted"
  exit "$EXIT_AWAY"
fi
if [[ $encrypted != true ]]; then
  log "iPhone backup encryption is off (WillEncrypt: ${encrypted:-unset}); nothing backed up or uploaded"
  if [[ $(cat "$STATE_DIR/encryption-nag" 2>/dev/null) != "$today" ]]; then
    echo "$today" >"$STATE_DIR/encryption-nag"
    printf '# iPhone backup encryption is off\n\n%s refused to back up the iPhone: an unencrypted backup would put messages and other data on Drive in plain text. Turn encryption on once, with the phone on the Wi-Fi or plugged into %s:\n\n```sh\nidevicebackup2 -i encryption on\n```\n\nSave the backup password: restoring needs it.\n' \
      "$HOST" "$HOST" | notify "joe-cloud" "iPhone backup encryption is off"
  fi
  exit 1
fi

# snapshot_finished — whether the backup folder holds a complete backup.
snapshot_finished() {
  python3 - "$PHONE_DIR/$IPHONE_UDID/Status.plist" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as status:
    sys.exit(plistlib.load(status)["SnapshotState"] != "finished")
PY
}

mkdir -p "$PHONE_DIR"
log "backing up the iPhone over $IPHONE_VIA into $PHONE_DIR (live output: $PHONE_LOG)"
status=0
"${IPHONE_BACKUP[@]}" "$PHONE_DIR" >"$PHONE_LOG" 2>&1 &
pid=$!
started=$(date +%s)
last_activity=$started
last_size=-1
while kill -0 "$pid" 2>/dev/null; do
  sleep 1
  kill -0 "$pid" 2>/dev/null || break
  now=$(date +%s)
  size=$(stat -c %s "$PHONE_LOG" 2>/dev/null || echo "$last_size")
  if [[ $size != "$last_size" ]]; then
    last_size=$size
    last_activity=$now
  fi
  if ((now - started >= MAX_TIMEOUT)); then
    log "the phone backup ran for ${MAX_TIMEOUT}s; stopping it"
    status=124
  elif ((now - last_activity >= IDLE_TIMEOUT)); then
    log "the phone backup wrote nothing for ${IDLE_TIMEOUT}s; stopping it"
    status=$EXIT_AWAY
  else
    continue
  fi
  kill -TERM "$pid" 2>/dev/null
  for _ in {1..10}; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  kill -KILL "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  break
done
if ((status == 0)); then
  wait "$pid"
  status=$?
  # idevicebackup2 can print "Backup Failed" and still exit 0.
  if ((status == 0)) && ! snapshot_finished; then
    log "the phone backup exited 0, but its Status.plist does not say finished"
    status=1
  fi
  # A cancel is logged when it happens, which can be well before the last lines.
  if ((status)) && { [[ $(tail -n 3 "$PHONE_LOG") =~ $AWAY_ERRORS ]] ||
    grep -q 'User has cancelled the backup process' "$PHONE_LOG"; }; then
    status=$EXIT_AWAY
  fi
fi
if ((status)); then
  # idevicebackup2 redraws its progress bars with \r.
  phone_output=$(tr '\r' '\n' <"$PHONE_LOG" | tail -n 20)
  printf '%s\n' "$phone_output"
fi
if ((status == EXIT_AWAY)); then
  log "the phone left, its passcode was not entered or the backup was cancelled on it (over $IPHONE_VIA); nothing uploaded, the next hourly check retries"
  exit "$EXIT_AWAY"
elif ((status)); then
  log "phone backup over $IPHONE_VIA failed (exit $status); nothing uploaded, the next hourly check retries"
  if [[ $(cat "$STATE_DIR/failure-nag" 2>/dev/null) != "$today" ]]; then
    echo "$today" >"$STATE_DIR/failure-nag"
    printf '# iPhone backup failed on %s\n\nThe phone backup over %s failed (exit %s). The phone did not just leave, stay locked or cancel, so this needs a look. The hourly check keeps retrying.\n\n```text\n%s\n```\n\nFull output until the next try: `%s`.\n' \
      "$HOST" "$IPHONE_VIA" "$status" "$phone_output" "$PHONE_LOG" | notify "joe-cloud" "iPhone backup failed on $HOST"
  fi
  exit 1
fi
log "iPhone backup complete"

read -r upload_day uploads 2>/dev/null <"$STATE_DIR/uploads" || true
[[ ${upload_day:-} == "$today" ]] || uploads=0
echo "$today $((uploads + 1))" >"$STATE_DIR/uploads"

# --prune only marks files the phone dropped; their Drive copies stay.
run_backup "$REPO/config.iphone.yaml" joe-cloud-iphone.service --prune
