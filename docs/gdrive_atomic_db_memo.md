# Google Drive `Atomic.db` Upload Memo

## Known Issue
Uploading/updating multi-GB `data/databases/Atomic.db` (currently ~3.76 GB) with `gdrive mutate update` can fail with:

- **HTTP 403 `RATE_LIMIT_EXCEEDED`**
- Metric: `drive.googleapis.com/default` (`defaultPerMinutePerProject`)
- Limit: `12000` requests/minute on consumer `projects/1071006060591` (shared plugin project)

## Cooldown / When to Retry
- The quota is a **1-minute rolling window** on the shared plugin project (`projects/1071006060591`), so even single read calls (`gdrive readonly info`) can occasionally hit `RATE_LIMIT_EXCEEDED` when the project is busy.
- For multi-GB uploads, always prefer the local `G:\` mount below instead of `gdrive mutate update`.

## Existing Drive Target
- Folder: `G:\My Drive\Chess\databases` (moved out of `tablebases\atomic` `1Kkhu15J2UdplmUyvVPhNhYpM0m8MNnn6`)
- File: `Atomic.db` (`1RJBO_64D4to8fi8JtJV1xHHksgnqERD5`)
- Link: https://drive.google.com/file/d/1RJBO_64D4to8fi8JtJV1xHHksgnqERD5/view?usp=drivesdk
- Last verified state (2026-12-31): `4,037,234,688` bytes (~3.76 GB), moved to `G:\My Drive\Chess\databases\Atomic.db`.

## Preferred Solution (Local Mount)
Google Drive for Desktop is mapped at `G:\`. Overwrite the file directly so Google Drive for Desktop handles the upload in the background (avoids the `gdrive` CLI's 12,000 req/min rate limit and keeps the existing Drive ID/link/sharing):

```powershell
Copy-Item -Path "C:\vscode\retro-solve\data\databases\Atomic.db" -Destination "G:\My Drive\Chess\databases\Atomic.db" -Force
```

*(Ensure no `-wal`/`-shm` files exist or SQLite writers are closed first.)*

## Fallback Workarounds
1. **Google Drive Web UI (in-place update, keeps link & sharing):**
   Open `Atomic.db` → **Manage versions → Upload new version**.
2. **Custom GCP quota project (optional):**
   Retry via `gdrive mutate update --quota_project_id <PROJECT_ID> 1RJBO_64D4to8fi8JtJV1xHHksgnqERD5 data\databases\Atomic.db` using your own project with Drive API enabled.
