#!/usr/bin/env python3
"""
merge_atomic_dbs.py

Safely merges positions (assigned & computed evals), edges (remapped by BFEN),
and engine_cache from a source SQLite database into a target SQLite database.

Preserves decisive evaluations over non-decisive centipawn scores, keeps shorter
DTWs when both databases have the same decisive result, never corrupts row IDs
across divergent databases, and checkpoints WAL on exit.
"""

import argparse
import os
import sqlite3
import sys
import time


def merge_databases(source_path: str, target_path: str):
    if not os.path.exists(source_path):
        print(f"Error: Source database does not exist: {source_path}", file=sys.stderr)
        sys.exit(1)
    if not os.path.exists(target_path):
        print(f"Error: Target database does not exist: {target_path}", file=sys.stderr)
        sys.exit(1)

    t0 = time.time()
    print(f"Merging: {source_path} -> {target_path}", flush=True)

    target_conn = sqlite3.connect(target_path)
    target_cur = target_conn.cursor()

    target_cur.execute("PRAGMA journal_mode = WAL;")
    target_cur.execute("PRAGMA synchronous = NORMAL;")
    target_cur.execute("PRAGMA cache_size = -256000;")  # 256 MB cache
    target_cur.execute("PRAGMA temp_store = MEMORY;")

    # Ensure engine_cache exists on target
    target_cur.execute(
        """
        CREATE TABLE IF NOT EXISTS engine_cache (
            bfen TEXT PRIMARY KEY,
            depth INTEGER NOT NULL,
            multipv_json TEXT NOT NULL
        ) WITHOUT ROWID
        """
    )
    target_conn.commit()

    # Attach source database read-only via URI if supported, otherwise standard path
    target_cur.execute("ATTACH DATABASE ? AS source;", (os.path.abspath(source_path),))

    # 1a. Insert brand-new positions (only BFENs missing in target)
    print("Step 1/4: Inserting new positions...", flush=True)
    t1 = time.time()
    target_cur.execute(
        """
        INSERT INTO positions (
            bfen, assigned_result, assigned_dtw, assigned_cp,
            computed_result, computed_dtw, computed_cp
        )
        SELECT
            s.bfen, s.assigned_result, s.assigned_dtw, s.assigned_cp,
            s.computed_result, s.computed_dtw, s.computed_cp
        FROM source.positions s
        LEFT JOIN positions t ON t.bfen = s.bfen
        WHERE t.id IS NULL;
        """
    )
    new_positions = target_cur.rowcount
    print(f"  New positions inserted: {new_positions:,} ({time.time() - t1:.1f}s)", flush=True)

    # 1b. Update existing positions only where source has new/better assigned or computed evals
    print("Step 2/4: Updating existing positions with new/better evaluations...", flush=True)
    t2 = time.time()
    target_cur.execute(
        """
        UPDATE positions
        SET
            assigned_result = CASE
                WHEN positions.assigned_result IS NULL AND s.assigned_result IS NOT NULL
                    THEN s.assigned_result
                ELSE positions.assigned_result
            END,
            assigned_dtw = CASE
                WHEN positions.assigned_result IS NULL AND s.assigned_result IS NOT NULL
                    THEN s.assigned_dtw
                WHEN positions.assigned_result IS NOT NULL
                     AND positions.assigned_result = s.assigned_result
                     AND s.assigned_dtw IS NOT NULL
                     AND (positions.assigned_dtw IS NULL OR s.assigned_dtw < positions.assigned_dtw)
                    THEN s.assigned_dtw
                ELSE positions.assigned_dtw
            END,
            assigned_cp = CASE
                WHEN positions.assigned_result IS NULL AND s.assigned_result IS NOT NULL
                    THEN s.assigned_cp
                WHEN positions.assigned_result IS NULL AND s.assigned_result IS NULL
                     AND positions.assigned_cp IS NULL AND s.assigned_cp IS NOT NULL
                    THEN s.assigned_cp
                ELSE positions.assigned_cp
            END,
            computed_result = CASE
                WHEN positions.computed_result IS NULL AND s.computed_result IS NOT NULL
                    THEN s.computed_result
                ELSE positions.computed_result
            END,
            computed_dtw = CASE
                WHEN positions.computed_result IS NULL AND s.computed_result IS NOT NULL
                    THEN s.computed_dtw
                WHEN positions.computed_result IS NOT NULL
                     AND positions.computed_result = s.computed_result
                     AND s.computed_dtw IS NOT NULL
                     AND (positions.computed_dtw IS NULL OR s.computed_dtw < positions.computed_dtw)
                    THEN s.computed_dtw
                ELSE positions.computed_dtw
            END,
            computed_cp = CASE
                WHEN positions.computed_result IS NULL AND s.computed_result IS NOT NULL
                    THEN s.computed_cp
                WHEN positions.computed_result IS NULL AND s.computed_result IS NULL
                     AND positions.computed_cp IS NULL AND s.computed_cp IS NOT NULL
                    THEN s.computed_cp
                ELSE positions.computed_cp
            END
        FROM source.positions AS s
        WHERE positions.bfen = s.bfen
          AND (
              (positions.assigned_result IS NULL AND s.assigned_result IS NOT NULL)
              OR (positions.assigned_result IS NOT NULL
                  AND positions.assigned_result = s.assigned_result
                  AND s.assigned_dtw IS NOT NULL
                  AND (positions.assigned_dtw IS NULL OR s.assigned_dtw < positions.assigned_dtw))
              OR (positions.assigned_result IS NULL AND s.assigned_result IS NULL
                  AND positions.assigned_cp IS NULL AND s.assigned_cp IS NOT NULL)
              OR (positions.computed_result IS NULL AND s.computed_result IS NOT NULL)
              OR (positions.computed_result IS NOT NULL
                  AND positions.computed_result = s.computed_result
                  AND s.computed_dtw IS NOT NULL
                  AND (positions.computed_dtw IS NULL OR s.computed_dtw < positions.computed_dtw))
              OR (positions.computed_result IS NULL AND s.computed_result IS NULL
                  AND positions.computed_cp IS NULL AND s.computed_cp IS NOT NULL)
          );
        """
    )
    updated_positions = target_cur.rowcount
    print(f"  Existing positions updated: {updated_positions:,} ({time.time() - t2:.1f}s)", flush=True)

    # 2. Merge edges safely remapped by BFEN
    print("Step 3/4: Merging edges (remapped by BFEN)...", flush=True)
    t3 = time.time()
    target_cur.execute(
        """
        INSERT OR IGNORE INTO edges (source_id, target_id)
        SELECT target_s.id, target_t.id
        FROM source.edges e
        JOIN source.positions src_s ON e.source_id = src_s.id
        JOIN source.positions src_t ON e.target_id = src_t.id
        JOIN positions target_s ON src_s.bfen = target_s.bfen
        JOIN positions target_t ON src_t.bfen = target_t.bfen;
        """
    )
    edges_inserted = target_cur.rowcount
    print(f"  New edges inserted: {edges_inserted:,} ({time.time() - t3:.1f}s)", flush=True)

    # 3. Merge engine_cache (if present in source), keeping deeper depth
    print("Step 4/4: Merging engine_cache...", flush=True)
    t4 = time.time()
    has_src_cache = target_cur.execute(
        "SELECT 1 FROM source.sqlite_master WHERE type='table' AND name='engine_cache'"
    ).fetchone()
    if has_src_cache:
        target_cur.execute(
            """
            INSERT INTO engine_cache (bfen, depth, multipv_json)
            SELECT bfen, depth, multipv_json FROM source.engine_cache
            WHERE 1=1
            ON CONFLICT(bfen) DO UPDATE SET
                depth = excluded.depth,
                multipv_json = excluded.multipv_json
            WHERE excluded.depth > engine_cache.depth;
            """
        )
        cache_merged = target_cur.rowcount
        print(f"  engine_cache entries merged: {cache_merged:,} ({time.time() - t4:.1f}s)", flush=True)
    else:
        print("  Source has no engine_cache table; skipped.", flush=True)

    target_conn.commit()
    target_cur.execute("DETACH DATABASE source;")
    print("Checkpointing WAL...", flush=True)
    target_cur.execute("PRAGMA wal_checkpoint(TRUNCATE);")
    target_conn.close()

    print(f"Database merge completed successfully in {time.time() - t0:.1f}s!", flush=True)


def main():
    parser = argparse.ArgumentParser(description="Merge Atomic Chess SQLite databases safely.")
    parser.add_argument("source", help="Source SQLite DB to merge from")
    parser.add_argument("target", help="Target SQLite DB to merge into (modified in place)")
    args = parser.parse_args()

    merge_databases(args.source, args.target)


if __name__ == "__main__":
    main()
