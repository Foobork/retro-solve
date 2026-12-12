# Cloud Agent Handoff: Monitoring GitHub Actions Atomic Solver

This runbook is for a cloud agent supervising unattended Atomic Chess subtree solving on GitHub Actions (`.github/workflows/solve_atomic.yml`).

## 1. Architecture & Division of Responsibility

- **Compute (GitHub Actions):** `.github/workflows/solve_atomic.yml` runs `tool/solve_best_first.py` on `ubuntu-latest` (up to `300m` per run, auto-chaining via `auto_chain=true`). It pulls `Atomic.db` from Google Drive, caches 3-/4-piece `.atbd` tablebases (with remote Hugging Face probing for 5-piece), runs Fairy-Stockfish + Atomic NNUE, checkpoints SQLite WAL, uploads `Atomic.db` back to Drive, and uploads `data/best_first_status.json` as an artifact.
- **Supervisor (Cloud Agent):** Dispatches runs, checks completed/cancelled artifacts & logs, detects stalls or horizon thrashing, extracts stuck PGNs/FENs, and decides when to cancel, pivot to a sibling branch, or escalate a position to the user for local **Cyborg Mode** (human-in-the-loop) steering.
- **Strategy rule:** Proof-number search (`df-pn`) is **deprecated**. Always use best-first search (`tool/solve_best_first.py`).

---

## 2. Dispatching & Controlling Runs

The workflow has `concurrency: { group: "solve-atomic", cancel-in-progress: false }`. Only **one** run executes at a time; a newly dispatched run will stay `pending` until the active run finishes or is cancelled.

### Check active / recent runs
```bash
gh run list --workflow=solve_atomic.yml --limit 10
```

### Dispatch a run
```bash
gh workflow run solve_atomic.yml --ref main \
  -f target_line="Nf3 d6" \
  -f timeout_minutes="300" \
  -f engine_depth="16" \
  -f min_win_cp="200" \
  -f max_depth="200" \
  -f gdrive_db_name="Atomic.db" \
  -f auto_chain="true" \
  -f remaining_chains="10"
```

### Cancel and restart cleanly
```bash
gh run cancel <RUN_ID>
gh workflow run solve_atomic.yml --ref main -f target_line="..."
```
*(Cancelled runs still checkpoint WAL, upload `Atomic.db`, and upload `best_first_status.json` unless force-killed.)*

---

## 3. Monitoring Progress & Extracting Lines

> **Note:** GitHub Actions does not expose logs or artifacts via `gh` while a run is `in_progress`. Inspect completed/cancelled runs via their status artifact and job logs.

### Download `best_first_status.json` from a finished/cancelled run
```bash
gh run download <RUN_ID> -D /tmp/run_<RUN_ID>
cat /tmp/run_<RUN_ID>/*/best_first_status.json
```
Key fields in `best_first_status.json`:
- `nodes_explored`, `engine_evals`, `cache_hits`, `db_reuse_hits`
- `mates_found`, `tb_hits`, `cycles_backtracked`, `failed_memo_size`
- `current_ply`, `current_line` (full SAN move sequence from startpos)
- `ply_progress` (map of ply → `Move(i/total)` showing top-of-tree progress)

### Inspect job logs (for completed/cancelled runs)
```bash
JOB_ID=$(gh api repos/Foobork/retro-solve/actions/runs/<RUN_ID>/jobs --jq '.jobs[0].id')
gh api repos/Foobork/retro-solve/actions/jobs/$JOB_ID/logs | grep -E "\[T\+|\[full-line\]|\[cutoff\]|\[backtrack\]|\[defense-holds\]" | tail -n 50
```
- The solver logs `[full-line]` in numbered PGN format at startup and every 2 minutes so lines can be copied straight into RetroSolve/Lichess.

---

## 4. Detecting Healthy Progress vs. Stalls

### Healthy signs
- `mates_found` climbs steadily (typically 10,000–25,000+ per 5-hour run).
- `cycles_backtracked` stays low (tens, not thousands).
- `current_ply` stays in a reasonable range (~30–100) and `ply_progress` advances at shallower plies over time.

### Known Atomic failure modes (when to intervene)
1. **Horizon thrashing (`current_ply` hovering at `max_depth - 2` .. `max_depth`, e.g., 198–202):**
   - `cycles_backtracked` spikes into the thousands while top plies (`P0`–`P5`) never move.
2. **Atomic fortresses (`+9.00` to `+11.00` NNUE with locked pawns and adjacent kings):**
   - NNUE overvalues material when kings touch and pawns are locked, so FSF never sees mate.
3. **Saturated `+30.00` multi-queen endgames:**
   - In Atomic chess, captures explode the capturing piece too. FSF NNUE penalizes simplifying piece-trades (e.g. `Rxd3`, `Rxd8`, `Qxh5`) and prefers shuffling extra queens.
4. **High-branching Defender (AND) explosions:**
   - Quiet attacker moves leaving Black 25–30 legal replies across 4–5 consecutive plies.

### What to do when stuck
1. **Cancel** the stalled run (`gh run cancel <RUN_ID>`) so it doesn't waste runner hours.
2. **Extract** `current_line` (numbered PGN) and final FEN from `best_first_status.json`.
3. **Escalate or pivot:**
   - Present the stuck PGN + FEN + last `[defense-holds]` / `[cutoff]` summary to the user so they can steer 1–2 human moves in RetroSolve **Cyborg Mode** (e.g., a simplifying trade or pawn-queen plan), **OR**
   - Pivot `target_line` to a sibling branch that still needs proving.
4. **Avoid piling on brittle move-ordering heuristics** in `tool/solve_best_first.py` — past experience showed complex mop-up heuristics tend to override strong middlegame moves (`16. Re1`, `27. Ne4`) and create new edge cases.

---

## 5. Database Safety & Merging

- **Single source of truth:** `Atomic.db` on Google Drive (`~2.2–2.5 GB`, WAL mode).
- **Avoid clobbering local Cyborg work:** If the user is actively editing `data/Atomic.db` locally while cloud runs are active, do **not** blindly overwrite one with the other. Either:
  - Run the cloud solver against a separate `gdrive_db_name` (e.g., `Atomic_cloud.db`) and merge into local `data/Atomic.db` afterward, **or**
  - Pull Drive's `Atomic.db` and merge safely using:
    ```bash
    python tool/merge_atomic_dbs.py <source_remote.db> data/Atomic.db
    ```
  `tool/merge_atomic_dbs.py` remaps edges by `bfen`, keeps decisive results over centipawn scores, keeps shorter DTWs, merges `engine_cache`, and checkpoints WAL (`TRUNCATE`).
- **Before committing any code changes:**
  - Python-only (`tool/solve_best_first.py`): run `python -m py_compile tool/solve_best_first.py`.
  - Dart/Flutter (`lib/`, `test/`): follow `AGENTS.md` (`flutter analyze`, `flutter test`, and `flutter build windows --debug` before `git push`).
  - Keep commit messages to a concise single line.

---

## 6. Reference Docs in Repo

- [atomic_chess_solving_architecture.md](atomic_chess_solving_architecture.md) — overall Atomic solving architecture & tablebases
- [human_in_the_loop_mate_solver.md](human_in_the_loop_mate_solver.md) — Cyborg Mode workflow
- [ideas_and_tasks.md](ideas_and_tasks.md) — active backlog & open ideas
- [AGENTS.md](../AGENTS.md) — global verification, architecture, and git rules
