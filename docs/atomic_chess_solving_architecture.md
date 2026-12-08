# Architecture & Roadmap: Weakly Solving Atomic Chess via Best-First Graph Search

**Author:** Antigravity & Pair Programmer  
**Updated:** December 8, 2026  
**Status:** Active (Phases 1–3 Complete; Phase 4 In Progress)  
**Scope:** Best-first AND/OR proof search, Atomic DTW tablebase probing, cyclic transposition solving (Tarjan SCC / CSR), unattended GitHub Actions solving & DB sync, and independent proof verification within `retro-solve`.

> **Architecture Note:** Proof-number search (`df-pn` / `1@df-pn`) is **deprecated** in favor of **best-first search** ([`tool/solve_best_first.py`](file:///C:/vscode/retro-solve/tool/solve_best_first.py)), which mirrors `retro-solve`'s UI mate solver (`_proveMateRecursive`) with durable `engine_cache` reuse, cycle backtracking, and endgame mop-up heuristics.

---

## 1. Executive Summary

Atomic Chess is a deterministic, perfect-information chess variant where captures trigger a $3 \times 3$ explosion removing the capturing piece, the captured piece, and all adjacent non-pawn pieces. Kings cannot capture and lose immediately if caught in a blast.

White holds a massive first-move initiative: after `1. Nf3`, **17 of Black's 20 legal replies lose immediately to forced mates in 2–3 plies** (already proven in [`data/Nf3_17_blunders.proof`](file:///C:/vscode/retro-solve/data/Nf3_17_blunders.proof)). Only three replies survive immediate tactical refutation: `1... d6`, `1... e5`, and `1... f6`.

This document describes the active **meet-in-the-middle best-first proof architecture**:
1. **Bottom-Up Atomic Tablebases (DTW):** Local `.atbd` / Syzygy probing and remote HTTP Range probing against Hugging Face (`Foobork/atomic-chess-dtw-tablebases`) via [`AtomicAtbdProber`](file:///C:/vscode/retro-solve/tool/tablebase_server.py) and [`TablebaseService`](file:///C:/vscode/retro-solve/lib/engine/tablebase_service.dart).
2. **Top-Down Best-First AND/OR Search:** Unattended recursive best-first proof search ([`tool/solve_best_first.py`](file:///C:/vscode/retro-solve/tool/solve_best_first.py)) guided by Fairy-Stockfish NNUE (`atomic-*.nnue`), with durable SQLite `engine_cache`, irreversible-move cycle breaking, single-PV mate finder, Atomic mop-up heuristics, fortress unwinding, and shuffle/depth cutoffs.
3. **Cyclic Transposition Graph Solving:** Exact retrograde minimax backpropagation (`solve_bfen`) plus out-of-core global Tarjan SCC sweeps via [`CsrGraphSolver`](file:///C:/vscode/retro-solve/lib/graph/csr_graph_solver.dart).
4. **Unattended Distributed Execution & Sync:** Auto-chaining GitHub Actions workflow ([`.github/workflows/solve_atomic.yml`](file:///C:/vscode/retro-solve/.github/workflows/solve_atomic.yml)) syncing checkpoints to Google Drive and safely merging worker DBs via [`tool/merge_atomic_dbs.py`](file:///C:/vscode/retro-solve/tool/merge_atomic_dbs.py).
5. **Independent Verification:** Exporting minimal winning sub-DAGs to standalone proof certificates verifiable without any engine or heuristic assumptions.

---

## 2. Goals & Non-Goals

### Goals
1. **Weak Solution from Initial Position:** Construct an exact, mathematically sound proof that White has a forced win after `1. Nf3`.
2. **Exhaustive AND/OR Proof Tree:**
   - **White (OR nodes):** Prove at least **one** winning move per reachable state.
   - **Black (AND nodes):** Prove that **all** legal responses are refuted.
3. **Sound Transposition & Cycle Handling:** Handle transpositions and repetition cycles safely via path-cycle detection, irreversible-move backtracking, and Tarjan SCC resolution.
4. **Bottom-Up Tablebase Cutoffs:** Terminate branches immediately upon reaching proven Atomic DTW tablebase positions.
5. **Durable Out-of-Core Persistence:** Store positions, edges, and `engine_cache` in normalized SQLite (`data/Atomic.db`) so runs resume with zero lost work.
6. **Independent Proof Verification:** Export minimal winning sub-DAGs checkable by a standalone verifier.

### Non-Goals
1. **Strong Solution:** We do not attempt to solve arbitrary unreachable positions.
2. **Alternative First Moves:** A single proven winning opening (`1. Nf3`) is sufficient for a weak solve.
3. **Heuristic Proof Certification:** Engine scores guide search order only; every leaf in a proof must be an exact checkmate, king detonation, or tablebase win.

---

## 3. System Architecture

```mermaid
flowchart LR
    subgraph Storage ["Persistence & Graph Layer"]
        DB[("SQLite: Atomic.db\n(positions, edges WITHOUT ROWID, engine_cache)")]
        CSR["CsrGraphSolver\n(Tarjan SCC / Int32List)"]
        TB[("Atomic DTW Tablebases\n(Local + Hugging Face Range)")]
    end

    subgraph Search ["Best-First Solver"]
        BFS["solve_best_first.py\n(OR/AND Best-First + Mop-Up + Cycle Unwind)"]
        FS["Fairy-Stockfish NNUE\n(MultiPV + Single-PV Mate Finder)"]
    end

    subgraph Cloud ["Unattended Pipeline"]
        GHA["GitHub Actions\n(solve_atomic.yml auto-chain)"]
        GDrive["Google Drive Sync\n+ merge_atomic_dbs.py"]
    end

    FS -->|"Ranked Moves & Mates"| BFS
    BFS <-->|"Nodes, Edges, engine_cache"| DB
    BFS -->|"DTW Queries"| TB
    DB -->|"Batch Cycle Resolution"| CSR
    CSR -->|"Converged Scores"| DB
    GHA --> BFS
    GHA <--> GDrive
```

---

## 4. Core Components

### 4.1 Best-First AND/OR Solver (`tool/solve_best_first.py`)
Replaces deprecated `df-pn` / `1@df-pn` with a heuristic-guided recursive best-first proof search:
- **OR Nodes (White):** Evaluates candidates via Fairy-Stockfish `MultiPV` (cached durably in SQLite `engine_cache`), selects winning candidates ($\ge$ `min_win_cp` or forced mate), and stops as soon as one candidate is proven.
- **AND Nodes (Black):** Expands all legal replies (reusing existing `Atomic.db` child evals where available), prioritizing lines that minimize defender replies and failing fast if any reply escapes.
- **Cycle & Fortress Handling:**
  - Prioritizes irreversible moves (`board.is_zeroing(move)` — captures/explosions and pawn pushes) when `halfmove_clock >= 10` or when backtracking from a repetition cycle.
  - Detects and unwinds fortresses without burning time on reversible retries; memoizes shuffle/depth cutoffs and path-independent `failed_bfens` in-session.
- **Endgame Conversion:**
  - **Single-PV Mate Finder:** Switches to focused single-PV search when native FSF eval $\ge +1500\text{ cp}$.
  - **Atomic Mop-Up Heuristic (WIP):** Guides $\le 14$-piece winning endgames (pawn pushes, heavy-piece approach) when in late endgames or active shuffling within 300 cp, preventing horizon thrashing (`max_depth` cap 200). *Note: currently WIP, over-complicated, and still breaks down in some cases.*

### 4.2 Atomic Tablebase Integration
- **Remote & Local DTW Probing:** [`AtomicAtbdProber`](file:///C:/vscode/retro-solve/tool/tablebase_server.py) probes `.atbd` DTW tablebases locally or on-demand via HTTP Range requests against `Foobork/atomic-chess-dtw-tablebases` on Hugging Face (generated via [`.github/workflows/build_atomic_tb.yml`](file:///C:/vscode/retro-solve/.github/workflows/build_atomic_tb.yml)).
- **UI & Sidecar Support:** [`TablebaseService`](file:///C:/vscode/retro-solve/lib/engine/tablebase_service.dart) and [`tool/tablebase_server.py`](file:///C:/vscode/retro-solve/tool/tablebase_server.py) expose tablebase lookups to the Flutter app.

### 4.3 Unattended Pipeline & Safe DB Merging
- **GitHub Actions Auto-Chaining:** [`.github/workflows/solve_atomic.yml`](file:///C:/vscode/retro-solve/.github/workflows/solve_atomic.yml) runs 300-minute solver slices on `ubuntu-latest`, refreshes Google Drive OAuth tokens on push, uploads checkpoints, and automatically triggers the next chained run while `remaining_chains > 0`.
- **Safe Merging:** [`tool/merge_atomic_dbs.py`](file:///C:/vscode/retro-solve/tool/merge_atomic_dbs.py) merges worker databases into master `Atomic.db` preserving assigned/computed evals, BFEN edges, and `engine_cache`.

### 4.4 Defensive Partitioning (`1. Nf3`)

| Black Move Category | Moves | Status | Notes |
| :--- | :--- | :--- | :--- |
| **Bucket 1: 17 Immediate Blunders** | `1... e6`, `d5`, `Nc6`, `Nh6`, `Na6`, `c6`, `c5`, `b6`, `b5`, `a6`, `a5`, `f5`, `g6`, `g5`, `h6`, `h5`, `Nf6` | **Complete** | Proven in [`data/Nf3_17_blunders.proof`](file:///C:/vscode/retro-solve/data/Nf3_17_blunders.proof) via [`tool/prove_17_blunders.py`](file:///C:/vscode/retro-solve/tool/prove_17_blunders.py). |
| **Bucket 2: Candidate 1 (`1... d6`)** | `1... d6` | **In Progress** | Active target in `solve_atomic.yml` (`default: 'Nf3 d6'`). |
| **Bucket 3: Candidate 2 (`1... e5`)** | `1... e5` | **Planned** | Next subtree after `1... d6`. |
| **Bucket 4: Candidate 3 (`1... f6`)** | `1... f6` | **Planned** | Primary defensive bastion; deepest subtree (>80% of total work). |

---

## 5. Phased Implementation Roadmap

- [x] **Phase 1: Graph Storage, Out-of-Core Solver & Best-First Engine Core**
  - Normalized SQLite schema with `WITHOUT ROWID` edges and persistent `engine_cache`.
  - Out-of-core `CachedGraph` + `CsrGraphSolver` (Tarjan SCC).
  - Unattended best-first solver ([`tool/solve_best_first.py`](file:///C:/vscode/retro-solve/tool/solve_best_first.py)) replacing deprecated `df-pn`.
- [x] **Phase 2: Atomic Tablebase Subsystem**
  - Atomic DTW tablebase generation workflow (`build_atomic_tb.yml`) and Hugging Face HTTP Range probing (`AtomicAtbdProber`).
  - Integrated into both `solve_best_first.py` and `TablebaseService`.
- [x] **Phase 3: Immediate Blunder Refutations (Bucket 1)**
  - Proven all 17 immediate blunders after `1. Nf3` (`data/Nf3_17_blunders.proof`).
- [ ] **Phase 4: Candidate 1 (`1... d6`) & Candidate 2 (`1... e5`)** *(In Progress)*
  - Complete unattended best-first proof of `1. Nf3 d6` via chained GitHub Actions runs.
  - Solve `1. Nf3 e5` and merge sub-DAGs into `Atomic.db`.
- [ ] **Phase 5: Primary Bastion (`1... f6`)**
  - Partition `1. Nf3 f6` at ply 4 across parallel worker runs and merge via `merge_atomic_dbs.py`.
- [ ] **Phase 6: Proof Export & Independent Verification**
  - Extract the minimal winning sub-DAG from `Atomic.db`.
  - Run a standalone zero-dependency proof verifier checking every White move, complete Black legal reply set, and terminal/tablebase leaf.

---

## 6. Deprecated Approaches

- **Depth-First Proof-Number Search (`df-pn` / `1@df-pn`):** Deprecated. On deep Atomic subtrees with heavy transpositions and sharp tactical conversions, `df-pn` suffered from poor move-conversion focus and graph-history overhead compared to Fairy-Stockfish-guided best-first search with explicit cycle backtracking and mop-up heuristics.
- **Pure Alpha-Beta / MCTS:** Unsuitable for exact AND-node mathematical proofs.
