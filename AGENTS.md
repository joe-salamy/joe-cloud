# joeCloud agent guide

Names: `joeCloud` is the display name and the Drive root folder; the repo, CLI,
units and state directory are `joe-cloud`; the package is `joe_cloud`. Keep the
two spellings different: the top-level Drive lookup matches a folder name
anywhere the app can see, and `~/Code/joe-cloud` is itself backed up, so a repo
folder spelled `joeCloud` could be picked as the backup root. Until 2026-12-22
the project was `drive-profile-backup` (CLI `drive-backup`, Drive root
`Computer Backups`).

Incremental, manifest-deduped backup of a user profile directory to Google
Drive, plus generated machine-state inventories and a restore path. Windows is
the primary target; Linux (incl. WSL) is supported. Not an image/clone tool and
not a file-history tool: one current copy per path on Drive, plus a pruned-file
marker in the manifest.

## Pipeline

`cli.main()` parses flags, resolves the config, builds `Config`, and calls
`BackupEngine.run()`, which does, in order:

1. Refreshes machine-state inventories into `<backup_root>/_machine_state/*.json`
   (skipped with `--skip-machine-state` or a missing backup root; a failing
   collector warns and its previous output is protected from prune).
2. Loads the manifest (ignored under `--full`). On a machine that has no local
   manifest, downloads `_meta/manifest.json` from Drive first.
3. `scanner.scan()` yields a `FileEntry` for **every** file under the root,
   including excluded/oversized/symlinked ones (they carry a skip reason for the
   report).
4. `dedup.needs_upload()` decides upload vs. skip: mtime+size fast path, then
   MD5 when mtime moved but size did not.
5. Uploads run in a `ThreadPoolExecutor` (`upload_workers`, at most 2× in
   flight) through `DriveAPI` with a write throttle and retry budget.
6. Prune phase (only if requested): `--prune` marks missing files pruned,
   `--prune-trash` trashes them, `--prune-excluded` trashes Drive copies the
   current config no longer backs up.
7. Checkpoints the manifest every ~30 s and on clean end / Ctrl+C / SIGTERM,
   then uploads the `_meta/manifest.json` snapshot and writes the JSON report to
   `reports/` next to the manifest and to the Drive profile's `_reports/`.

## Modules

| Path | Responsibility |
|---|---|
| `src/joe_cloud/cli.py` | Arg parsing, `rich` progress, logging, exit codes (`0` ok, `1` fatal, `2` completed with errors, `130`/`143` interrupted) |
| `src/joe_cloud/engine.py` | Orchestration: machine state, manifest sync/checkpoint, upload pool, prune planning/execution, secrets key, report |
| `src/joe_cloud/config.py` | `Config` dataclass, defaults, `resolve_config_path` (`--config` → `$JOE_CLOUD_CONFIG` → `./config.yaml`), validation |
| `src/joe_cloud/scanner.py` | Walk + exclusion/size/symlink rules, `include_path_patterns`, secret classification |
| `src/joe_cloud/dedup.py` | `Manifest` (v1 JSON, atomic save), `needs_upload`, MD5 |
| `src/joe_cloud/drive_api.py` | OAuth, folder ensure/lookup, upload/update/trash/download, rate limiter, retry classification |
| `src/joe_cloud/crypto.py` | AES-256-GCM `*.enc` encrypt/decrypt, key load/generate/display |
| `src/joe_cloud/machine_state.py` | Windows/WSL inventory collectors |
| `src/joe_cloud/restore.py` | Download from the Drive manifest snapshot, decrypt, optional git re-clone |
| `src/joe_cloud/report.py` | Report rows + `BackupReport` TypedDict, `generate_report`, `save_report` |
| `scripts/generate_summary.py` | Human-readable profile summary from a live scan; writes to `docs/` (gitignored) |
| `scheduled/` | systemd user timers + `install.sh` for unattended runs and inbox reporting |

## Checks (match CI)

```sh
.venv/bin/pytest
.venv/bin/ruff check .
.venv/bin/mypy src tests scripts     # strict
.venv/bin/black --check src tests scripts
```

Tool versions are pinned in `pyproject.toml` (`ruff==0.16.9`, `black==26.5.1`);
CI runs those on Python 3.11 Linux and `pytest` again on Windows. Format with
`black src tests scripts`. Install dev deps with `pip install -e ".[dev]"` or
`uv pip install -e .` into `.venv` (what `scheduled/install.sh` does).

Smoke-run without touching Drive:

```sh
joe-cloud --dry-run --verbose
joe-cloud --config config.linux.yaml --dry-run --prune --prune-excluded
```

`--dry-run` writes a `dry-run-backup-*.json` report and never uploads,
snapshots, or saves the manifest.

## State and data model

- Manifest: `{"version": 1, "files": {<rel path>: entry}}`; entry fields
  `md5`, `size`, `mtime`, `drive_file_id`, `drive_parent_id`, `last_uploaded`,
  `pruned`, `encrypted`. Keys are `/`-separated relative paths (Windows
  separators are normalized) and are **case-sensitive**.
- Drive layout: `<drive_parent_folder_name>/<profile_name>/` mirrors the local
  tree; `_meta/manifest.json` holds the dedup snapshot used by
  `--restore`; `_reports/` holds uploaded reports. `drive_parent_folder_name`
  may be a `/`-separated path; retired profiles live under
  `joeCloud/Archive/`. Lookup is by name, so a profile folder moved on
  Drive needs its config's parent path changed too. The tool sees only folders
  it created (`drive.file`), so it must create any new parent folder; a Drive UI
  move of an existing folder is fine because IDs survive moves.
- Local state: `~/.joe-cloud/profiles/<profile_name>/manifest.json`
  (default), `~/.joe-cloud/token.json`, `~/.joe-cloud/secrets.key`.
  All writes go through `utils.atomic_write_json`.
- `Manifest.load` raises `ManifestLoadError` on a malformed manifest. Do not
  soften that: silently starting from an empty manifest re-uploads everything
  and can mark live Drive files as missing.

## Invariants that bite

- **Drive names are case-insensitive; manifest keys are not.** Two keys can end
  up pointing at the same `drive_file_id`, and trashing via the stale alias
  destroys the live file. Before trash-pruning, check for shared IDs.
  `_group_by_trashable_folder` already refuses to trash a folder when a kept
  path differs only in case or shares the folder ID.
- **Prune previews are mandatory.** `--prune-excluded` trashes Drive copies even
  without `--prune`; run `--dry-run --prune --prune-excluded` first. `--prune`
  only respects `prune_protected_paths`; Drive-only files, unreadable files and
  files that grew past a size limit keep their copies.
- **Folder trash is derived from the manifest, never from Drive listings.** A
  folder is trashed whole only when no kept entry sits under it; otherwise
  `_split_folder_job` falls back to its direct files and subfolders.
- **Downloads must use `get_media`** (`DriveAPI.download_file`). Passing
  `alt="media"` makes google-api-python-client send `alt=json` and returns
  metadata instead of bytes.
- **Retry classification is deliberate:** `429`/`500`/`503`, rate-limit `403`,
  HTML-body `400` (Google frontend quirk), and transient SSL/read-timeout
  errors retry; JSON `400` and certificate failures fail fast. Do not widen to
  bare `OSError` — `FileNotFoundError` must propagate so vanished files are
  recorded.
- **A missing backup root disables scanning *and* prune** (see
  `config.3535-windows-archive.yaml`). Never let an unmounted root turn into
  "everything was deleted".
- **Prune is skipped** under `--full`, with an unavailable backup root, or after
  any file/upload error; the reason lands in `prune_skipped_reason`.
- **Secrets:** matching files upload as `<name>.enc` (AES-256-GCM). The key is
  never uploaded; flipping `encrypt_secrets` trashes the stale Drive copy only
  after the replacement uploads.
- **Manifest snapshot is best effort** but its failure sets
  `manifest_snapshot_error` → exit 2. Snapshot uploads are always resumable
  (the manifest exceeds Drive's 5 MB single-request media limit) and skipped
  when Drive's `md5Checksum` already matches the local manifest.
- **Drive requests per file are budgeted.** A changed file updates its
  manifest `drive_file_id` in place with no folder lookups. A new file resolves
  its folders, then looks for an orphan from an interrupted run only if
  `DriveAPI.created_folder` says this process did not create the folder.
- **Restore never writes to Drive:** it uses `find_folder`, never
  `get_or_create_folder`.
- **Manifest mutation happens on the main thread** from worker `UploadResult`s;
  workers never touch the manifest. Keep it that way — checkpointing is not
  thread-safe.
- Per-file flow: `_prepare_upload` (main thread: skip/dedup decisions) →
  `_execute_upload` (worker: Drive I/O only) → `_complete_upload` (main
  thread: manifest and stats).

## Conventions

- `mypy --strict` covers `src`, `tests`, `scripts`. Report shapes are
  `TypedDict`s in `report.py`; treat them as a contract with anything reading
  the JSON reports.
- Config validation raises `ValueError` on purpose (`TRY004` is ignored for
  this) so `cli.main` can report bad user input without a traceback. Do not
  switch to `TypeError`.
- Broad `except Exception` is only acceptable at supervision boundaries
  (collector refresh, snapshot sync, key display, report rendering) and carries
  `# noqa: BLE001` with a comment. Per-file failures become report rows, never
  aborts.
- Tests must not hit the network or Drive: fake `DriveAPI` with mocks
  (`tests/test_engine.py`) or `MagicMock` HTTP errors (`tests/test_drive_api.py`);
  build fixtures with `tests/file_helpers.write_tree` under `tmp_path`. Add
  regression tests in the test module next to the code they cover.

## Repo hygiene

- Never commit `config.yaml`, `credentials.json`, `token.json`, manifests,
  `secrets.key`, `docs/`, or `pre-backup.sh` — all gitignored on purpose.
- One tracked template per host/OS: `config.example.yaml` (Windows),
  `config.wsl.yaml`, `config.linux.yaml`, `config.omen.yaml`. Machine identity
  comes from `profile_name`; never fork code per machine.
- `config.3535-windows-archive.yaml`, `config.3535-restore-archive.yaml`,
  `config.3535-wsl-archive.yaml` and `config.3590-archive.yaml` are
  restore-only, under `joeCloud/Archive`: `backup_root` points at a
  nonexistent path by design so a mistaken backup run uploads and prunes
  nothing. Never point them at a real tree.
- `config.iphone.yaml` mirrors an `idevicebackup2` backup folder (OMEN,
  `scheduled/iphone-backup.sh`). It must keep no exclusions and
  `max_file_size_mb: null`: one skipped hashed file makes the whole iPhone
  backup unrestorable. Its empty `machine_state_collectors` keeps
  `_machine_state/` out of the backup folder.
- `docs/` is local-only (not tracked) and was purged from git history; the
  remote still holds old history, so any push after a history rewrite needs
  `--force-with-lease` and explicit user approval. Never force-push or run
  `git filter-repo` unprompted.
- Native Windows Python on NTFS roots; WSL over `/mnt/c` adds bridge latency
  concurrency cannot hide.
