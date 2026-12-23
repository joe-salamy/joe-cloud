# joeCloud agent guide

Incremental, manifest-deduped backup of a user profile directory to Google
Drive, plus machine-state inventories and restore. Windows first; Linux and WSL
supported. One current copy per path on Drive: not an image or history tool.

Names: `joeCloud` is the display name and Drive root folder; repo, CLI, units
and state directory are `joe-cloud`; the package is `joe_cloud`. Never spell a
repo folder `joeCloud`: this repo is itself backed up, and the by-name Drive
lookup could pick it as the backup root.

## Layout

`cli.main()` -> `BackupEngine.run()` (`engine.py`): machine state -> manifest ->
`scanner` -> `dedup` -> upload pool via `drive_api` -> prune -> manifest snapshot
and report. `scheduled/` holds the systemd timers (`scheduled/README.md`).
Config, flags and exit codes: `README.md`.

Before editing, read the matching skill in `.omp/skills/`: they hold the
detailed invariants.

## Checks (match CI)

```sh
.venv/bin/pytest
.venv/bin/ruff check .
.venv/bin/mypy src tests scripts     # strict
.venv/bin/black --check src tests scripts
```

Dev install: `pip install -e ".[dev]"` into `.venv`. Smoke run without touching
Drive: `joe-cloud --config config.linux.yaml --dry-run --verbose`.

## Data-loss rules

- Always run `--dry-run --prune --prune-excluded` before a real prune.
  `--prune-excluded` trashes Drive copies even without `--prune`.
- A missing backup root disables scanning and prune. Never let an unmounted root
  turn into "everything was deleted". Prune is also skipped after any
  file/upload error.
- A malformed manifest raises `ManifestLoadError`. Never fall back to an empty
  manifest.
- Drive names are case-insensitive, manifest keys are not: two keys can share a
  `drive_file_id`. Check for shared IDs before trashing.
- Folder trash is derived from the manifest, never from Drive listings.
- Workers do Drive I/O only; the manifest changes only on the main thread.
- Restore never writes to Drive: `find_folder`, never `get_or_create_folder`.
- The secrets key is never uploaded.
- `config.3535-*-archive.yaml` and `config.3590-archive.yaml` are restore-only;
  their `backup_root` is nonexistent by design. Never point it at a real tree.
- `config.iphone.yaml` must keep no exclusions, `max_file_size_mb: null` and
  empty `machine_state_collectors`: one skipped file makes the backup
  unrestorable.

## Conventions

- Per-file failures become report rows, never aborts. Broad `except Exception`
  only at supervision boundaries, with `# noqa: BLE001` and a comment.
- Tests never touch the network or Drive: mock `DriveAPI`, build fixtures with
  `tests/file_helpers.write_tree`.
- One config template per host/OS; never fork code per machine.

## Git

- Never commit `config.yaml`, `credentials.json`, `token.json`, manifests,
  `secrets.key`, `docs/` or `pre-backup.sh` (all gitignored).
- Never force-push or run `git filter-repo` without explicit user approval.
