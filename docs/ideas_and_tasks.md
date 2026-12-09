# RetroSolve — Tasks, Enhancements & Ideas

*Last updated: December 9, 2026*

---

## 1. RetroSolve (Flutter App, Graph & Cyborg Mode)

### Cyborg Mode & Human-in-the-Loop Solving
- [ ] **Smart Cyborg Focus Queue:** Surface the highest-leverage open OR/AND bottlenecks (e.g., shallowest unproven lines, narrowest defender reply sets, or lines where FSF is stuck in a fortress/mop-up loop) so human intervention goes straight to hard positions.
- [ ] **One-Click Mop-Up / Tablebase Bridge:** In Cyborg Mode, let the user pin a target conversion plan or trigger a focused mate/DTW search from the current board without leaving the main proof tree.
- [ ] **Proof Progress Dashboard:** Show live subtree stats (proven vs. open replies per ply, `%` of `1. Nf3 d6` / `e5` / `f6` closed, TB cutoff hit rate, and deepest unproven leaf).
- [ ] **Cyborg Mode Persistence / Resume:** Save the active Cyborg target line and unresolved frontier so restarting the app resumes immediately where you left off.

### Graph, UI & UX
- [ ] **Remote HF `.atbd` Probing in Sidecar (`tablebase_server.py`):** Wire `--tb-remote-url` (Hugging Face Range probing) into the local sidecar daemon so the Flutter app can probe all 110 five-piece Atomic `.atbd` tables without storing 220 GB locally.
- [ ] **4v1 & 3v2 DTW Display in UI:** Show exact DTW ply counts (and best DTW-decreasing moves) from `.atbd` in the move list and board badge, distinguishing exact DTW from Syzygy DTZ50.
- [ ] **Visual Proof Tree / Transposition Diff:** Add a compact tree/DAG view highlighting proven wins, open AND-node replies, repetition cycles, and tablebase leaves.
- [ ] **DB Sync Button (Google Drive ↔ Local):** One-click pull/merge of `Atomic.db` from Google Drive (via `merge_atomic_dbs.py`) directly from the app or a helper script.
- [ ] **Proof Export & Verification UI:** Trigger minimal winning sub-DAG export (`.proof`) and run the standalone verifier from the app menu.

---

## 2. Minihouse (6×6 Crazyhouse Variant)

- [ ] **Fix / Mitigate FSF Black Bias (~0.5 pawn):** Upstream Fairy-Stockfish has a ~0.5 pawn eval bias toward Black on 6×6 Minihouse ([Fairy-Stockfish#307](https://github.com/fairy-stockfish/Fairy-Stockfish/issues/307)). Options:
  - Train or fine-tune a fresh Minihouse NNUE net (self-play or Bullet/nnue-pytorch) to eliminate the asymmetry.
  - Or test whether the bias comes from classical PST / board-size indexing in FSF's C++ source and patch it in our custom FSF fork.
- [ ] **Minihouse Opening Book & Repertoire Solving:** Build a `Minihouse.db` opening graph and test whether 6×6 Minihouse is strongly biased or even weakly solvable from the start position (smaller board + drops = extremely sharp tactical lines).
- [ ] **Drop-Move UX Polish:** Ensure pocket piece drag/click-to-drop, promotion-revert-to-pawn-on-capture rules, and 6×6 board coordinates/highlights feel crisp on both desktop and web.
- [ ] **CLI Best-First Solver Support for Minihouse:** Extend `solve_best_first.py` (or a generalized variant solver) to support `python-chess` / custom 6×6 Minihouse rules + drop moves so Minihouse lines can be solved unattended on GitHub Actions too.

---

## 3. Fairy-Stockfish (FSF) & NNUE

- [ ] **In-Engine Atomic `.atbd` Probing (Custom FSF Fork):** Just like `fairySF_egtb_avx2.exe` probes Antichess `.an0` DTW tables inside alpha-beta search, add `.atbd` (or Syzygy `.atbw`/`.atbz` + `.atbd` root/interior) probing directly into FSF's Atomic search so the engine sees exact 5-piece DTW wins *inside* its tree (huge boost for 6–10 piece conversions!).
- [ ] **Mop-Up / Overwhelming Endgame Eval Gradient:** Fix FSF's flat eval plateau in overwhelming Atomic positions (+1500 to +3000cp where every move looks equally winning):
  - Reward king proximity / cornering the enemy king / pawn advancement / reducing enemy mobility when material advantage is decisive.
  - Penalize shuffling / high halfmove clock in winning Atomic endgames so FSF naturally finds a decreasing gradient to mate.
- [ ] **Updated Atomic NNUE Training:** Fine-tune or retrain an Atomic NNUE net with better endgame/conversion data (including `.atbd`-labeled 5-piece and 6–8 piece positions) so FSF's leaf evaluations align with actual Atomic DTW.
- [ ] **Unified Custom FSF Build Pipeline (GitHub Actions):** Build Windows (`avx2`) + Linux (`x86-64-modern`) + WASM binaries from our patched FSF fork in CI so both the desktop app and `solve_atomic.yml` run the exact same improved engine.
- [ ] **Investigate Minihouse Eval Bug in FSF C++:** Audit `evaluate.cpp` / `psqt.cpp` / `nnue` feature indexing for 6×6 boards in Fairy-Stockfish to pinpoint the root cause of the Black bias.

---

## 4. CLI Atomic Solver (`tool/solve_best_first.py` & `solve_atomic.yml`)

- [ ] **Simplify & Harden Atomic Mop-Up Heuristics:** Replace or streamline the current WIP mop-up logic (noted as over-complicated in `dcbbe76`) now that all **110/110** five-piece `.atbd` tables (both 3v2 and 4v1) are complete and available on HF.
- [ ] **Syzygy `.atbz`/`.atbw` Fallback for 6-Piece Positions:** Consider probing 6-piece Atomic Syzygy (or Lichess/local `.atbw`) for WDL/DTZ guidance in 6-piece endgames to bridge the gap down to our exact 5-piece `.atbd` tables.
- [ ] **Parallel Subtree Partitioning (`1. Nf3 d6`, `e5`, `f6`):** Add a helper script / workflow mode to automatically split a deep subtree at ply 4–6 into independent GitHub Actions matrix workers, then merge all worker DBs into master `Atomic.db` via `merge_atomic_dbs.py`.
- [ ] **Proof Verification & Minimal DAG Export:** Build a standalone, zero-dependency proof verifier (`tool/verify_atomic_proof.py`) that checks:
  - Every White (OR) node has at least one proven winning child.
  - Every Black (AND) node has **all** legal replies proven.
  - Every leaf is a legal checkmate, king explosion, or verified `.atbd` winning position (with no unsound cycles).
- [ ] **Local HTTP Range Cache for `.atbd`:** Add a small LRU cache (in-memory or SQLite) in `AtomicAtbdProber` for remote HF Range reads so repeated probes of hot 5-piece positions during a 5-hour solver run don't make redundant HTTP calls.
- [ ] **Automatic Post-Run `CsrGraphSolver` / Tarjan SCC Pass:** Periodically run a fast SCC/backsolve pass over `Atomic.db` after merges to close cyclic transpositions that recursive DFS alone deferred.

---

## 5. Tablebases, Infrastructure & Other Variants

- [ ] **Finish & Verify Hugging Face Sync (`sync_gdrive_to_hf.yml`):** Confirm all **143 `.atbd` files** (~221 GiB: 33 3-/4-piece + 75 5-piece 3v2 + 35 5-piece 4v1) are live on `Foobork/atomic-chess-dtw-tablebases` and update the dataset `README.md` with full coverage tables and max-DTW stats.
- [ ] **Spot-Check New 4v1 & 2-/3-Pawn `.atbd` Tables:** Run `tool/verify_atomic_tb.py` (sampling against Syzygy `.atbw`/`.atbz`) on the newly built `KPPvKP`, `KBPvKP`, `KNPvKP`, `KPPvKX`, and `KPPPvK` / `4v1` tables to confirm 100% agreement on WDL.
- [ ] **Update `docs/atomic_chess_solving_architecture.md`:** Document that all 110 five-piece `.atbd` tables (3v2 + 4v1) are complete and synced to HF, and record the new `sync_gdrive_to_hf.yml` pipeline.
- [ ] **Local Disk Cleanup:** Optionally delete local 5-piece `.atbd` files from `data/tablebases/atomic/` once `tablebase_server.py` supports remote HF Range probing (reclaiming ~34 GB locally while keeping 3-/4-piece `.atbd` local).
- [ ] **Other Variants (Opportunistic):**
  - **Antichess:** Verify Watkins proof import + longest-game eval edge cases.
  - **Racing Kings / 3-Check / KOTH / Horde:** Reuse the generalized best-first solver + Cyborg Mode if you want to explore sharp opening refutations in other variants.
