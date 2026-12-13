#!/usr/bin/env bash
# OMEN nightly job (drive-backup-nightly.service): snapshot live databases,
# remind about unpushed work, then back up.

source "$(dirname "$0")/lib.sh"
stale_check 'Check `journalctl --user -u drive-backup-nightly` on omen, or run the backup by hand with:

```sh
~/Code/drive-profile-backup/scheduled/omen-nightly.sh
```'

SNAPSHOTS="$HOME/_snapshots"

# snapshot_sqlite SRC DEST — consistent copy of a live (WAL) SQLite database
# via the backup API; a plain file copy can catch it mid-write.
snapshot_sqlite() {
  python3 - "$1" "$2" <<'PY'
import os
import sqlite3
import sys

src, dest = sys.argv[1:]
os.makedirs(os.path.dirname(dest), exist_ok=True)
tmp = dest + ".tmp"
source, target = sqlite3.connect(src), sqlite3.connect(tmp)
try:
    source.backup(target)
finally:
    target.close()
    source.close()
os.replace(tmp, dest)
PY
}

# snapshot_pg DEST — pg_dump (custom format) of omp's Hindsight memory database, which lives in a
# Docker volume the file walk can't see (computer-info devices/omen/hindsight). Restore:
# docker exec -i hindsight-db-1 pg_restore -p 5433 -U hindsight -d hindsight --clean < DEST
snapshot_pg() {
  mkdir -p "$(dirname "$1")" &&
    docker exec hindsight-db-1 pg_dump -p 5433 -U hindsight -Fc hindsight >"$1.tmp" &&
    mv "$1.tmp" "$1"
}

# snapshot NAME DEST CMD... — run CMD (which writes DEST), reporting a failure to the inbox.
snapshot() {
  local name=$1 dest=$2 err
  shift 2
  if ! err=$("$@" 2>&1); then
    log "$name snapshot failed: $err"
    printf '# %s snapshot failed on %s\n\n```text\n%s\n```\n\nThe backup still ran, but it holds the previous snapshot in %s.\n' \
      "$name" "$HOST" "$err" "$dest" | notify "drive-backup" "$name snapshot failed on $HOST"
  fi
}

snapshot localfin "$SNAPSHOTS/localfin-ai/budget.db" \
  snapshot_sqlite "$HOME/Code/localfin-ai/data/budget.db" "$SNAPSHOTS/localfin-ai/budget.db"
snapshot autotrader "$SNAPSHOTS/autotrader/executor.db" \
  snapshot_sqlite "$HOME/Code/autotrader/data/executor.db" "$SNAPSHOTS/autotrader/executor.db"
snapshot hindsight "$SNAPSHOTS/hindsight/hindsight.dump" \
  snapshot_pg "$SNAPSHOTS/hindsight/hindsight.dump"

repo_check
run_backup "$REPO/config.omen.yaml" drive-backup-nightly.service
