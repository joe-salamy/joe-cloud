---
name: backup-pipeline-flow
description: Use when changing the joe-cloud CLI, BackupEngine orchestration, upload/prune flow, or progress/report handoff between scanner, dedup, Drive API, and report generation.
---

# Backup Pipeline Flow

## Read first

Use this skill before editing `src/joe_cloud/cli.py`, `engine.py`, or behavior that crosses module boundaries.

## Repo flow

- Entry point: `joe-cloud = joe_cloud.cli:main` in `pyproject.toml`.
- CLI loads `config.yaml`, builds `BackupEngine`, runs `engine.run()`, and prints report summaries.
- Engine order: `scanner.scan(config)` -> `dedup.needs_upload()` -> `DriveAPI` upload/update/trash -> manifest update -> `report.generate_report()` and `save_report()`.
- Dry-run must not authenticate, upload, prune, or save manifest changes for would-be operations.
- `--full` ignores manifest upload decisions; `--prune` depends on manifest state and is rejected with `--full`.
- Per file: `_prepare_upload` (main thread: skip/dedup) -> `_execute_upload` (worker: Drive I/O only) -> `_complete_upload` (main thread: manifest and stats). Checkpointing is not thread-safe, so workers never touch the manifest.
- `scanner.scan()` yields every file, including skipped ones, with a skip reason for the report.
- Prune is skipped with an unavailable backup root or after any file/upload error; the reason lands in `prune_skipped_reason`.
- `--prune` respects only `prune_protected_paths`. `--prune-excluded` keeps Drive-only files, unreadable files, and files that grew past a size limit.
- A folder is trashed whole only when no kept manifest entry sits under it; otherwise `_split_folder_job` falls back to its direct files and subfolders. `_group_by_trashable_folder` refuses when a kept path differs only in case or shares the folder ID.
- A failed collector's previous machine-state output is protected from prune.
- Flipping `encrypt_secrets` trashes the stale Drive copy only after the replacement uploads.
- Progress callbacks use action strings consumed by `cli.py`; update CLI display and tests together when adding actions.

## Safe change pattern

1. Start at the caller-visible contract: CLI flags, report fields, manifest side effects.
2. Keep the engine as the only orchestrator; do not move Drive concerns into scanner/dedup/report.
3. Preserve report dictionaries as plain JSON-serializable values.
4. Mock Drive behavior in tests; never require real Google credentials for unit tests.

## Verification

Run focused tests for touched flow:

```powershell
pytest tests/test_cli.py tests/test_engine.py tests/test_report.py
```

Run `joe-cloud --dry-run` only when local `config.yaml` is safe for the current machine.

## Sources

- Python entry points and `pyproject.toml`: https://packaging.python.org/en/latest/guides/writing-pyproject-toml/
- Rich progress API used by `cli.py`: https://rich.readthedocs.io/en/stable/progress.html
