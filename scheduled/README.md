# Scheduled backups

systemd user timers that run `joe-cloud` unattended and report to the
[joe-inbox](https://github.com/joe-salamy/joe-inbox) on OMEN. Each run first
checks every repo in `~/Code` for uncommitted or untracked files, commits on
no remote, and stashes, and sends one "Unpushed work" message if it finds
any. Messages are sent only when there is something to act on.

| Host          | Unit                   | When                                                  | Config               |
|---------------|------------------------|-------------------------------------------------------|----------------------|
| omen          | `joe-cloud-nightly` | 03:00 Pacific (±10 min), catches up after downtime    | `config.omen.yaml`   |
| omen          | `joe-cloud-iphone`  | hourly check; once a day, on Wi-Fi, USB or Tailscale  | `config.iphone.yaml` |
| inspiron-3535 | `joe-cloud-evening` | after 18:00, once on AC for 30+ min (see below)       | `config.linux.yaml`  |

Uploads hold a host-wide lock (`joe-cloud.lock`), so OMEN's two jobs never
upload at the same time; the later one waits. A run that hangs is stopped after
20 hours (12 on the 3535), so the next one and the stale reminder still fire.

## Install

Once per host, from the repo root:

```sh
scheduled/install.sh
```

It needs `credentials.json` in the repo root and `~/.joe-cloud/token.json`
and `~/.joe-cloud/secrets.key`, all copied from a machine that has them
(use the same `secrets.key` everywhere). It builds `.venv` if missing, links
the units into `~/.config/systemd/user`, and enables the timer.

## The 3535's evening run

Closing the lid shuts the laptop down, so the run waits until the laptop is
likely to stay on. The timer fires every 5 minutes from 17:00 to midnight, and
every 15 minutes the rest of the day for the stale-backup reminder.
`laptop-gate.sh` (the unit's `ExecCondition`) lets a run start only when:

- it is 18:00 or later,
- the laptop has been on AC continuously for 30+ minutes (a gap of more than
  12 minutes between ticks, meaning it was off, resets the count),
- no backup has succeeded today,
- there were fewer than 2 attempts today, the last one over an hour ago,
- DNS works.

Being interrupted is safe: `joe-cloud` treats SIGTERM like Ctrl+C,
checkpoints its manifest, and the next run resumes. If no backup has
succeeded in 3 days, each host sends one reminder a day until a backup
succeeds (the 3535 gate checks before any skip; OMEN checks at the start of
its nightly run).

The unit is capped at 2 CPU threads and runs at idle I/O priority, to keep
the laptop cool.

## Inbox delivery

On OMEN, messages go straight to `~/go/bin/joe-inbox send`. The 3535 sends
them over `ssh omen`, which needs a key without a passphrase or a running
agent. If OMEN can't be reached, the message is written to the 3535's own
`~/Inbox` with a note saying so.

What gets sent:

- **Unpushed work on HOST**: the repo check found something.
- **Backup finished with errors on HOST**: `joe-cloud` exited 2 (some files,
  prunes, or the manifest snapshot failed). The message includes the last 60
  lines of output.
- **Backup failed on HOST**: any other non-zero exit.
- **iPhone backup finished with errors / failed on omen**: the same for the
  phone's Drive upload, and once a day when the phone backup itself fails for a
  reason other than the phone leaving, staying locked or cancelling the backup.
  Those are normal: they are only logged, the unit does not count as failed
  (exit 75), and the next hourly check retries.
- **iPhone backup encryption is off**: the job refuses to back up until it is
  on, once a day.
- **localfin / autotrader / hindsight snapshot failed on omen**.
- **No backup from HOST in 3+ days** / **No iPhone backup from omen in 3+ days**: each job watches its own last success, one reminder a day until a backup succeeds.

## OMEN specifics

`omen-nightly.sh` copies live WAL databases with SQLite's backup API into
`~/_snapshots/`, and `config.omen.yaml` excludes the live files:
`autotrader/data/executor.db` (written all day by the executor service) and
`localfin-ai/data/budget.db`. OMEN's localfin checkout is dev-only, so that
snapshot is usually empty; the live budget.db is on the 3535 and is backed up
there directly. `Documents/` and `Downloads/` are excluded because they mirror
the 3535's copies, and `models/` because model weights can be downloaded again.

omp's Hindsight memory database (Postgres in Docker volume `hindsight_pg`, see
computer-info `devices/omen/hindsight/`) is invisible to the file walk, so the
script also writes `~/_snapshots/hindsight/hindsight.dump` with `pg_dump -Fc`.
Restore it into a running stack with
`docker exec -i hindsight-db-1 pg_restore -p 5433 -U hindsight -d hindsight --clean < hindsight.dump`.

## iPhone backup (OMEN)

A full device backup (messages, app data, Health, settings, keychain), not
just photos: `idevicebackup2` from
[libimobiledevice](https://libimobiledevice.org) writes the same format
Finder/iTunes do into `~/Backups/iphone`, and `config.iphone.yaml` uploads that
folder to `joeCloud/iphone` with no exclusions and no size limit.
Skipping any file would make the copy unrestorable, so to shrink it, delete
things on the phone; each run's "Top 10 biggest files" in `last-run.log` shows
what grew. `config.omen.yaml` excludes `Backups/iphone*` (the backup and its
restores) so nothing is uploaded twice.

The timer fires hourly. `iphone-gate.sh` lets a run start when no iPhone backup
has succeeded today, fewer than 3 uploads were tried today, the phone is
reachable, and DNS works. Reachable means netmuxd lists it (Wi-Fi), or else
`idevice_id -l` does (USB); Wi-Fi wins when both do. So plugging the phone
into OMEN gets it backed up within the hour even without Wi-Fi. When neither
finds it, a phone that is charging elsewhere with Tailscale on counts too (see
"Away from home" below).

Ubuntu's `usbmuxd` 1.1.1 cannot find phones on the network, so Wi-Fi goes
through [netmuxd](https://github.com/jkcoxson/netmuxd), run as the user
service `netmuxd.service` on `$XDG_RUNTIME_DIR/netmuxd.sock`; USB stays with
the system `usbmuxd`. A long-running netmuxd can miss a phone that comes back
under the same mDNS name, so the gate restarts it before looking.
`iphone-backup.sh` then:

1. checks that backup encryption is on (`WillEncrypt`), else stops;
2. runs `idevicebackup2 [-n] -u UDID backup ~/Backups/iphone` over the chosen
   transport, or `iphone-tailscale.py backup` over Tailscale (incremental
   after the first run);
3. only if that succeeded, runs `joe-cloud --config config.iphone.yaml --prune`.
   `--prune` marks files the phone dropped as pruned and keeps their Drive
   copies; trash them by hand with `--prune-trash` when you want the space.

An interrupted upload leaves Drive holding a mix of two backups until the next
successful run finishes; restore from a run that ended with exit 0.

One-time setup on OMEN, with the phone plugged in:

```sh
sudo apt install libimobiledevice-utils usbmuxd
idevicepair pair                                 # tap "Trust" on the phone
idevicebackup2 -i encryption on                  # save this password: restore needs it
idevicebackup2 -u UDID backup ~/Backups/iphone   # first full backup over USB; UDID from `idevice_id -l`
```

For Wi-Fi, install netmuxd (pinned to a tested commit; `--locked` matters,
the build fails without it), turn on Wi-Fi connections on the phone while it
is still plugged in, then re-run `scheduled/install.sh`, which enables
`netmuxd.service`:

```sh
cargo install --locked --git https://github.com/jkcoxson/netmuxd --rev a59ccad790af0af3354ccf264aa96378f8395de8 netmuxd
uvx --from pymobiledevice3 pymobiledevice3 lockdown wifi-connections on
scheduled/install.sh
USBMUXD_SOCKET_ADDRESS=UNIX:$XDG_RUNTIME_DIR/netmuxd.sock idevice_id -n   # unplugged, on the home Wi-Fi: lists the phone
```

The job only ever backs up one device: the one whose backup is already in
`~/Backups/iphone`, which is why the first backup is made by hand. Any other
iPhone, iPad or iPod plugged into OMEN is ignored. With no backup there, or
backups of several devices, it logs that and does nothing. To choose the device
yourself, for example after replacing the phone, run
`systemctl --user edit joe-cloud-iphone.service` and add
`[Service]` / `Environment=IPHONE_UDID=<udid>`.

iOS asks for the phone's passcode at the start of every backup, over USB,
Wi-Fi and Tailscale alike (seen on iOS 27.2.1, 2026-12-11: "Waiting for
passcode to be entered on the device" in `idevicebackup2.log`). The run waits
until it is entered on the phone, so a daily backup needs one tap-and-passcode
from you.

### Away from home

iOS resets connections to its normal sync port (62078) from outside the
phone's own subnet, Tailscale included, but its RemotePairing port (49152)
accepts a paired host from any address. `iphone-tailscale.py` backs up through
that port with [pymobiledevice3](https://github.com/doronz88/pymobiledevice3)
into the same folder; `uv` fetches the pinned version on first use. It needs
the phone on Wi-Fi (any network), Tailscale connected, and a charger, so it
does not ask for the passcode all day long.

It does not use mobile data: without Wi-Fi iOS refuses the connection, so no
backup starts, and a running one checks every 5 seconds and stops within
seconds of the phone leaving Wi-Fi. Another phone's hotspot counts as Wi-Fi.

One-time pairing, with the phone plugged into OMEN and trusted:

```sh
uvx -p 3.14 --from pymobiledevice3==11.82.0 pymobiledevice3 lockdown remotepairing --pair
chmod 600 ~/.local/share/pymobiledevice3/remote_*.plist   # private key: gives access to the phone
```

Phone plugged into another machine instead: forward its usbmuxd socket with
`ssh -N -L $XDG_RUNTIME_DIR/iphone-relay.sock:/var/run/usbmuxd HOST` and add
`--usbmux $XDG_RUNTIME_DIR/iphone-relay.sock` to the pairing command.

The phone's Tailscale name defaults to `iphone`; set `IPHONE_TAILSCALE_HOST`
in the service to change it. The first full backup must be made over USB or
Wi-Fi. Every run sends the phone the last backup's index (about 340 MB) twice,
so even a small update takes a while: 5.2 GB took 21 minutes on 2026-12-25.

iOS re-encrypts and resends its big databases in full every time (Photos,
Messages, Health and a few others, about 4.4 GB), so neither the phone nor the
Drive upload can send only the changed parts. The Drive upload fills OMEN's
uplink (about 5 MB/s), so more `upload_workers` do not help.
`idevicebackup2.log` shows how long each slow stage took.

### Timeouts

`iphone-backup.sh` stops the phone backup when `idevicebackup2.log` stops
growing for 10 minutes (default `IPHONE_IDLE_TIMEOUT=600`, e.g. Wi-Fi dropped
mid-backup or an unanswered passcode prompt) or when the backup has run for 6
hours (`IPHONE_MAX_TIMEOUT=21600`). The failed run exits, so the hourly timer
retries and the stale reminder can fire instead of a hung oneshot blocking
both. Override either in `systemctl --user edit joe-cloud-iphone.service`.

Restore (new or wiped phone, plugged in, during or after setup). The Drive copy
is a standard encrypted Finder/iTunes backup, so a Mac or Windows PC can also
restore it: copy the restored `<UDID>` folder into Finder's/Apple Devices'
`MobileSync/Backup` folder. Either way restore needs the backup password and a
phone on the same or a newer iOS.

```sh
joe-cloud --config config.iphone.yaml --restore --output ~/Backups/iphone-restore
idevicebackup2 -i restore --system --settings ~/Backups/iphone-restore   # add -s OLD_UDID for a different phone
```

## Operating

```sh
systemctl --user list-timers 'joe-cloud-*'
systemctl --user start joe-cloud-nightly.service   # OMEN: run now
scheduled/iphone-backup.sh                            # OMEN: back up the phone now, skipping the gate
scheduled/laptop-evening.sh                           # 3535: run now, skipping the gate
journalctl --user -u joe-cloud-evening -n 50        # gate decisions and run output
tail -f ~/.local/state/joe-cloud-scheduled/last-run.log
```

State lives in `~/.local/state/joe-cloud-scheduled/`: `last-success`,
`attempts`, `ac-streak`, `stale-nag`, `installed`, and `last-run.log`. The
iPhone job keeps its own in `iphone/`: `last-success`, `uploads`, `stale-nag`,
`encryption-nag`, `failure-nag`, `installed`, `backup.lock`,
`idevicebackup2.log`, and `last-run.log`.
