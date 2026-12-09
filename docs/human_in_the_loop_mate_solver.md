# Design Document: Cyborg Mode (Human-in-the-Loop Mate Solver)

**Date:** December 8, 2026  
**Status:** Ready to Implement  
**Scope:** Interactive Flutter UI mode in `lib/retro_solve.dart` combining human attacking guidance with automated defender 1-ply exploration, engine evaluation, and DTW backtracking.

---

## 1. Overview & Motivation

Fully automated mate solvers (`_proveMateRecursive` / `tool/solve_best_first.py`) can stall in complex endgames, fortresses, or variants with biased NNUE evaluations (e.g., Minihouse). Conversely, manually exploring every single defender reply by hand is tedious.

**Cyborg Mode** splits the work cleanly:
- **Machine handles AND-nodes (Defender):** Automatically runs 1-ply exploration of all legal defender replies, updates the transposition graph, backtracks whenever all replies are refuted (DTW proven), and otherwise plays the strongest unproven defense on the board.
- **Human handles OR-nodes (Attacker):** Sees the live Fairy-Stockfish evaluation and known-move tree as normal, and chooses the attacking move whenever DTW is not yet known.

---

## 2. Proposed Control Flow

When the user enables **Cyborg Mode** (fixing `attackingColor` = side to move, or user-selected side):

```mermaid
flowchart TD
    Start["Enter Step(currentPosition)"] --> CheckDTW{"Does currentPosition\nhave a DTW?"}

    CheckDTW -- Yes --> HasHistory{"Can undo 1 ply?"}
    HasHistory -- No --> Done["Start Position Solved! Exit HIL Mode"]
    HasHistory -- Yes --> Backtrack["Backsolve & Undo 1 ply"]
    Backtrack --> Start

    CheckDTW -- No --> WhoseTurn{"Whose turn?"}

    WhoseTurn -- "Defender (AND)" --> Explore["Run 1-ply explore\n(evaluate unevaluated replies\n& backsolve)"]
    Explore --> RecheckDTW{"Does currentPosition\nnow have a DTW?"}
    RecheckDTW -- Yes --> HasHistory
    RecheckDTW -- No --> PlayDef["Play top unproven defense\non the board"]
    PlayDef --> Start

    WhoseTurn -- "Attacker (OR)" --> EngineEngage["Engine engages as normal\n(live Fairy-Stockfish + TB)"]
    EngineEngage --> LiveDTW{"DTW found?"}
    LiveDTW -- Yes --> Backtrack
    LiveDTW -- No --> WaitHuman["Wait for Human to make\nan attacking move"]
    WaitHuman --> HumanMove["Human plays move"]
    HumanMove --> Start
```

### Step-by-Step Behavior
1. **DTW Check (Entry Guard):**
   - Inspect the current position's `effectiveEval` in the graph (and terminal/tablebase status).
   - If a DTW is already known, **backtrack** 1 ply (after ensuring `solveBfenAsync` has propagated the score to the parent) and re-run the step at the parent. If there is no move history left (`history.isEmpty`), the start position itself is solved — stop and notify the user.
2. **Defender's Turn (AND-Node):**
   - Run a **1-ply explore** (reusing `_exploreLegalMoves` logic: link all legal children in the graph, assign terminal/tablebase states, and evaluate any unevaluated replies with Fairy-Stockfish).
   - Backsolve the defender node. If all legal replies now have a proven attacker-win DTW, the defender node itself now has a DTW → **backtrack**.
   - Otherwise, select the **top defense** (best move for the defender among unproven replies) and play it on the board.
3. **Attacker's Turn (OR-Node):**
   - Let the engine engage normally on the board (live MultiPV stream + tablebase).
   - If a DTW is found (via DB transposition, tablebase, or engine — see Question 1 below), **backtrack**.
   - Otherwise, wait for the human to make a move on the board (via drag-and-drop or clicking a candidate/known move), then re-enter Step 1.

---

## 3. Resolved Design Decisions

1. **Strict Graph DTW + Optional Manual Mate Prover:**
   - Auto-backtracking triggers only on **graph-proven DTW** (`effectiveEval?.dtw != null` from checkmate/explosion, tablebase, or backpropagated proven children).
   - On the attacker's turn, the human can either play a move manually *or* click the existing **Mate Prover** (`_proveMateRecursive`) to finish proving a forced mate subtree. Once the mate prover finishes and populates the node's DTW, HIL mode resumes and automatically backtracks.
2. **Back Button Backtracks to Last Human Move:**
   - While HIL mode is active, clicking the Back button (or pressing Left Arrow) unwinds to the **last human (attacker) turn** (2 plies if currently on attacker's turn, 1 ply if on defender's turn, down to the start of the game), instead of landing on Defender's turn and immediately replaying the same defense. No artificial kickoff-point clamp is imposed — both automated and manual backtracking can unwind past where HIL mode was enabled.
3. **Non-Win Terminals / Blunders / Cycles:**
   - If the human plays into a defender mate, draw, or repetition cycle, HIL mode pauses with a clear status message so the human can inspect and press Back to try another move.
4. **Top Defense Selection:**
   - Defender picks the best-scoring **unproven** legal reply (excluding replies that already have an attacker-win DTW).
5. **Backsolving:**
   - HIL mode always runs `solveBfenAsync` after 1-ply exploration and mate proofs so DTWs reliably propagate upward.
6. **Visual Feedback While Automation Runs:**
   - Display a compact **HIL Status Banner** above/beside the board:
     - **Automated phases** (1-ply explore, playing top defense, backtracking): animated spinner + live status text (e.g., `HIL: Exploring defender replies (4/18)...`, `HIL: DTW found — backtracking...`) and disabled board drag while moving.
     - **Human turn:** clear highlight (`HIL: Your turn (White) — make a move or run Mate Prover`) with board interaction enabled.
     - **Controls:** Stop HIL button (and existing Back + Mate Prover buttons integrated cleanly).

---

## 4. Potential Issues & Edge Cases

1. **Repetition / Transposition Cycles**
   - If the defender's top unproven move transposes back to an ancestor on the current active path (`pathBfens`), playing it creates an infinite loop.
   - *Mitigation:* Track `pathBfens` from `rootPly`. If the top defense hits a cycle, either flag it as a repetition failure for the human's attacking line (prompting the human to backtrack and choose an irreversible move) or highlight it clearly in the status bar.

2. **Stale Async Engine Evaluations (Race Conditions)**
   - When advancing or backtracking rapidly, an in-flight `EngineEvaluation` from the previous position could arrive after the board has already moved.
   - *Mitigation:* Only act on engine evaluations whose `eval.fen` matches the current board's canonical FEN and after `_waitingForReadyOk` clears (and cancel/ignore any pending async step if the user clicks Stop/Pause/Undo).

3. **Slow 1-Ply Explore on High-Branching Positions**
   - In positions with 30–40 legal defender moves, a full depth-16 1-ply explore on every defender ply can take noticeable time.
   - *Mitigation:*
     - Skip moves already present in `Atomic.db` / `engine_cache` (already done in `_exploreLegalMoves`).
     - Optionally use a configurable explore depth (e.g., depth 12–14 for 1-ply defender screening) or short-circuit if a defender reply immediately refutes the attack (e.g., eval drops below a threshold like `0.00` or defender mate).

4. **Human Plays an Already-Refuted or Already-Proven Move**
   - If the human clicks a move that already has a proven attacker-win DTW in the DB, Step 1 immediately catches it and backtracks (which is actually helpful — instant confirmation!).
   - If the human plays a move into an already-known draw/loss, we should show a clear toast/banner before backtracking so it doesn't feel jarring.

5. **UI Feedback & Control Clarity**
   - Because the board will move on its own during 1-ply explore and backtracking, the user needs a clear, non-intrusive **HIL Status Bar** showing:
     - Active attacking side & root line
     - Current phase (`Exploring defender replies (5/18)...`, `Playing top defense: ...`, `Waiting for your move`, `DTW found (+M7) — backtracking...`)
     - Controls: **Pause/Resume**, **Undo to My Turn (2 plies)**, **Stop HIL Mode**.
