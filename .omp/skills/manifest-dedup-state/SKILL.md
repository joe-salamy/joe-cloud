---
name: manifest-dedup-state
description: Use when changing manifest schema, MD5 computation, dedup upload decisions, stale-entry pruning, or local state paths under ~/.joe-cloud.
---

# Manifest Dedup State

## Scope

Use this skill for `src/joe_cloud/dedup.py`, manifest-related `engine.py` paths, and tests in `tests/test_dedup.py` or manifest sections of `tests/test_engine.py`.

## Manifest contract

- Shape: `{"version": 1, "files": {<relative path>: entry}}`. Keys are scanner `relative_path` values, `/`-separated and case-sensitive.
- Each entry stores `md5`, `size`, `mtime`, `drive_file_id`, `drive_parent_id`, `last_uploaded`, `pruned`, and `encrypted`.
- A missing manifest loads as empty; a malformed one raises `ManifestLoadError`. Do not soften that: an empty manifest re-uploads everything and can mark live Drive files as missing.
- With no local manifest, the engine downloads `_meta/manifest.json` from Drive first.
- Drive names are case-insensitive, keys are not: two keys can share a `drive_file_id`, and trashing via the stale alias destroys the live file.
- Snapshot upload is best effort, but a failure sets `manifest_snapshot_error` (exit 2). It is always resumable (the manifest exceeds Drive's 5 MB single-request limit) and skipped when Drive's `md5Checksum` matches.
- Save must create parent directories. Write local state through `utils.atomic_write_json`.
- Fast path: matching mtime and size skips upload without recomputing MD5.
- If mtime differs, compute MD5; matching MD5 skips upload, differing MD5 uploads.
- If MD5 cannot be computed, upload rather than silently losing changes.
- Pruning removes manifest entries only after Drive trash succeeds; dry-run prune reports stale entries without saving removals.

## Change pattern

1. Treat manifest schema changes as migrations: preserve old manifests or intentionally document incompatibility.
2. Keep MD5 streaming; do not read whole files into memory.
3. Do not use Drive IDs as primary manifest keys; local relative path is the identity used across scanner/report/tests.
4. Update report fields when adding new dedup/prune reasons.

## Verification

```powershell
pytest tests/test_dedup.py tests/test_engine.py
```

Add edge tests for missing files, corrupted JSON, unchanged content with changed mtime, and prune failure paths.
