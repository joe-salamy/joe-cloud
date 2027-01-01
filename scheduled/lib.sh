#!/usr/bin/env bash
# Shared helpers for the scheduled backup jobs. Sourced, not executed.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Callers may set before sourcing: JOB (own state subdirectory, e.g. "iphone")
# and BACKUP_NAME (used in inbox titles; default "Backup").
STATE_ROOT="${XDG_STATE_HOME:-$HOME/.local/state}/joe-cloud-scheduled"
STATE_DIR="$STATE_ROOT${JOB:+/$JOB}"
BACKUP_NAME="${BACKUP_NAME:-Backup}"
HOST="$(hostname)"
INBOX_HOST="omen" # the one inbox; other hosts deliver over ssh
JOE_INBOX="go/bin/joe-inbox" # relative to $HOME, locally and over ssh
mkdir -p "$STATE_DIR"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

# notify FROM TITLE < body.md — deliver a message to the OMEN inbox, falling
# back to this host's ~/Inbox when OMEN can't be reached.
notify() {
  local from=$1 title=${2//[\'\\]/} body
  body=$(cat)
  if [[ $HOST == "$INBOX_HOST" ]]; then
    printf '%s\n' "$body" | "$HOME/$JOE_INBOX" send -from "$from" -title "$title" && return
  elif printf '%s\n' "$body" | ssh -o BatchMode=yes -o ConnectTimeout=10 "$INBOX_HOST" \
    "~/$JOE_INBOX send -from '$from' -title '$title'"; then
    return
  fi
  log "inbox delivery to $INBOX_HOST failed; writing to local ~/Inbox"
  deliver_local "$from" "$title" "$body"
}

# The by-hand delivery from joe-inbox's README: write aside, then mv in.
deliver_local() {
  local from=$1 title=$2 body=$3 dir="${INBOX_DIR:-$HOME/Inbox}" tmp
  mkdir -p "$dir/.tmp"
  tmp=$(mktemp "$dir/.tmp/XXXXXX")
  {
    printf -- '---\nfrom: %s\ntitle: %s\ndate: %s\n---\n\n' "$from" "$title" "$(date -Iseconds)"
    printf '%s\n\n_(%s could not reach the inbox on %s.)_\n' "$body" "$HOST" "$INBOX_HOST"
  } >"$tmp"
  mv "$tmp" "$dir/$(date +%Y-%m-%dT%H%M%S)-$from.md"
}

STALE_AFTER=$((3 * 24 * 3600))

# stale_check HOW_TO_RUN — send one inbox reminder a day when no backup has
# succeeded in 3+ days. HOW_TO_RUN is per-host markdown telling how to run
# the backup by hand. Call before any skip so it fires even when the backup
# never starts; run_backup records success, which silences it.
stale_check() {
  local how_to_run=$1 now today last_success
  now=$(date +%s)
  today=$(date +%F)
  last_success=$(cat "$STATE_DIR/last-success" 2>/dev/null || cat "$STATE_DIR/installed" 2>/dev/null || echo "$now")
  if ((now - last_success > STALE_AFTER)) && [[ $(cat "$STATE_DIR/stale-nag" 2>/dev/null) != "$today" ]]; then
    echo "$today" >"$STATE_DIR/stale-nag"
    printf '# No %s from %s in %s days\n\n%s\n\nLast success: %s.\n' \
      "${BACKUP_NAME,}" "$HOST" "$(((now - last_success) / 86400))" "$how_to_run" "$(date -d "@$last_success" '+%F %R')" |
      notify "joe-cloud" "No ${BACKUP_NAME,} from $HOST in 3+ days"
  fi
}

# Ubuntu's usbmuxd 1.1.1 cannot see phones on the network, so Wi-Fi goes
# through netmuxd (netmuxd.service) on its own socket; USB stays on usbmuxd.
NETMUXD_SOCKET="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/netmuxd.sock"

PHONE_DIR="$HOME/Backups/iphone" # backup_root in config.iphone.yaml

# pin_iphone — set IPHONE_UDID to the one device this job may back up, so a
# second iPhone, iPad or iPod that is plugged in is never taken for it: the
# device whose backup is already in PHONE_DIR (idevicebackup2 names the folder
# after the UDID), unless the service sets IPHONE_UDID. Returns 1 rather than
# guess when PHONE_DIR holds no backup or several.
pin_iphone() {
  [[ -z ${IPHONE_UDID:-} ]] || return 0
  local dir found=()
  for dir in "$PHONE_DIR"/*/; do
    dir=$(basename "$dir")
    [[ $dir =~ ^([0-9a-f]{40}|[0-9A-F]{8}-[0-9A-F]{16})$ ]] && found+=("$dir")
  done
  if ((${#found[@]} != 1)); then
    log "cannot tell which device is the iPhone: ${#found[@]} device backups in $PHONE_DIR, expected 1; set IPHONE_UDID (scheduled/README.md)"
    return 1
  fi
  IPHONE_UDID=${found[0]}
}

# lists_iphone -n|-l — whether idevice_id lists the pinned iPhone on Wi-Fi
# (-n, netmuxd) or USB (-l, usbmuxd).
lists_iphone() {
  local tool=()
  if [[ $1 == -n ]]; then
    [[ -S $NETMUXD_SOCKET ]] || return 1
    tool=(env "USBMUXD_SOCKET_ADDRESS=UNIX:$NETMUXD_SOCKET")
  fi
  grep -qxF -- "$IPHONE_UDID" <<<"$("${tool[@]}" idevice_id "$1" 2>/dev/null)"
}

# restart_netmuxd — make netmuxd browse mDNS afresh (a long-running one can
# miss a phone that comes back under the same service name), then give it up
# to 10 s to see the iPhone. Does nothing when netmuxd.service is not running.
restart_netmuxd() {
  systemctl --user try-restart netmuxd.service 2>/dev/null || return 0
  local i
  for i in {1..10}; do
    sleep 1
    lists_iphone -n && return 0
  done
  return 0
}

# find_iphone — look for the pinned iPhone, Wi-Fi (netmuxd) first, then USB.
# Sets IPHONE_VIA ("Wi-Fi", "USB" or "Tailscale") and two commands for that
# phone and transport: IPHONE_ENCRYPTION prints true when backups are
# encrypted, IPHONE_BACKUP plus a folder backs it up into there. Returns 1 when
# it is reachable neither way.
find_iphone() {
  local tool=() device=(-u "$IPHONE_UDID")
  if lists_iphone -n; then
    tool=(env "USBMUXD_SOCKET_ADDRESS=UNIX:$NETMUXD_SOCKET")
    device=(-n "${device[@]}")
    IPHONE_VIA=Wi-Fi
  elif lists_iphone -l; then
    IPHONE_VIA=USB
  else
    return 1
  fi
  IPHONE_ENCRYPTION=("${tool[@]}" ideviceinfo "${device[@]}" -q com.apple.mobile.backup -k WillEncrypt)
  IPHONE_BACKUP=("${tool[@]}" idevicebackup2 "${device[@]}" backup)
}

# find_iphone_tailscale — the same for a phone away from this network, through
# iphone-tailscale.py. Needs the RemotePairing record from the one-time setup
# in README.md. Only a charging phone counts: it is reachable all day, and
# every attempt puts a passcode prompt on its screen.
find_iphone_tailscale() {
  local udid=$IPHONE_UDID ip err
  local tool=("$HOME/.local/bin/uv" run --quiet --script "$REPO/scheduled/iphone-tailscale.py")
  [[ -f $HOME/.local/share/pymobiledevice3/remote_$udid.plist ]] || return 1
  ip=$(tailscale ip -4 "${IPHONE_TAILSCALE_HOST:-iphone}" 2>/dev/null) || return 1
  if ! err=$("${tool[@]}" charging "$udid" "$ip" 2>&1); then
    # A plain "no" (not charging) prints nothing.
    [[ -z $err ]] || log "iPhone not reachable over Tailscale: ${err##*$'\n'}"
    return 1
  fi
  IPHONE_ENCRYPTION=("${tool[@]}" encryption "$udid" "$ip")
  IPHONE_BACKUP=("${tool[@]}" backup "$udid" "$ip")
  IPHONE_VIA=Tailscale
}

# reach_iphone — try every route, the local ones first.
reach_iphone() {
  pin_iphone || return 1
  find_iphone || { restart_netmuxd && find_iphone; } || find_iphone_tailscale
}

# repo_report [ROOT] — markdown list of repos with work not on any remote.
# Uses local remote-tracking refs only (no fetch), so it never needs network.
repo_report() {
  local root=${1:-$HOME/Code} dir name changes stashes branch count
  for dir in "$root"/*/; do
    [[ -e $dir/.git ]] || continue
    name=$(basename "$dir")
    local issues=()
    changes=$(git -C "$dir" status --porcelain 2>/dev/null | wc -l)
    ((changes)) && issues+=("$changes uncommitted/untracked files")
    if [[ -z $(git -C "$dir" remote) ]]; then
      issues+=("no remote")
    else
      while read -r branch; do
        count=$(git -C "$dir" rev-list --count "refs/heads/$branch" --not --remotes 2>/dev/null)
        ((count)) && issues+=("\`$branch\` has $count unpushed commit(s)")
      done < <(git -C "$dir" for-each-ref --format='%(refname:short)' refs/heads)
    fi
    stashes=$(git -C "$dir" stash list 2>/dev/null | wc -l)
    ((stashes)) && issues+=("$stashes stashes")
    if ((${#issues[@]})); then
      local joined
      joined=$(printf '%s; ' "${issues[@]}")
      printf -- '- **%s**: %s\n' "$name" "${joined%; }"
    fi
  done
}

# repo_check — send the report to the inbox, only when something is unpushed.
repo_check() {
  local report
  report=$(repo_report)
  if [[ -z $report ]]; then
    log "repo check: everything is pushed"
    return
  fi
  log "repo check: unpushed work found"
  printf '%s\n' "$report"
  {
    printf '# Unpushed work on %s\n\n' "$HOST"
    printf '%s\n\n' "$report"
    printf 'Commit and push, or stash/drop what you do not need. Checked %s.\n' "$(date '+%F %R')"
  } | notify "repo-check" "Unpushed work on $HOST"
}

# run_backup CONFIG UNIT [JOE_CLOUD_ARGS...] — run joe-cloud, record
# success, report failures. Runs hold a host-wide lock so two jobs never
# upload at once (they share token.json and the uplink).
# Output goes to a file, not a pipe: on shutdown SIGTERM hits every process in
# the unit, and a dead pipe reader would kill joe-cloud mid-checkpoint.
run_backup() {
  local config=$1 unit=$2 out="$STATE_DIR/last-run.log" status=0
  shift 2
  trap 'log "SIGTERM received; waiting for joe-cloud to checkpoint"' TERM
  log "running joe-cloud --config $config $* (live output: $out)"
  COLUMNS=120 flock "$STATE_ROOT/joe-cloud.lock" \
    "$REPO/.venv/bin/joe-cloud" --config "$config" "$@" >"$out" 2>&1 || status=$?
  trap - TERM
  # Printed by this shell: journald drops the unit from lines whose process has
  # already exited, which hid cat's output from journalctl -u.
  printf '%s\n' "$(<"$out")"
  case $status in
    0)
      date +%s >"$STATE_DIR/last-success"
      log "backup succeeded"
      ;;
    130 | 143)
      log "backup interrupted (exit $status); the next run resumes"
      return 0
      ;;
    *)
      local title="$BACKUP_NAME failed on $HOST"
      ((status == 2)) && title="$BACKUP_NAME finished with errors on $HOST"
      {
        printf '# %s\n\n' "$title"
        printf 'joe-cloud exited %s at %s.\n\n' "$status" "$(date '+%F %R')"
        printf 'Last lines of the run:\n\n```text\n%s\n```\n\n' "$(tail -n 60 "$out")"
        printf 'Full output: `%s`, or `journalctl --user -u %s` on %s.\n' "$out" "$unit" "$HOST"
      } | notify "joe-cloud" "$title"
      ;;
  esac
  return "$status"
}
