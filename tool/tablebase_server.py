#!/usr/bin/env python3
"""
Local Syzygy and Antichess Tablebase HTTP Sidecar Server for RetroSolve.

Provides a fast, local REST API compatible with the Lichess Tablebase API:
    GET /atomic?fen=<FEN>
    GET /antichess?fen=<FEN>
    GET /health

Uses:
- python-chess with AtomicBoard and Syzygy tablebases (3-4-5 pieces) located in data/tablebases/atomic.
- antichess_tb_api.dll with .an0 tablebases (2-3-4 pieces) located in data/tablebases/antichess.
"""

import argparse
import ctypes
import json
import logging
import os
import struct
import sys
import threading
import time
import urllib.parse
import urllib.request
import urllib.error
import uuid
from collections import OrderedDict
from http.server import HTTPServer, ThreadingHTTPServer, BaseHTTPRequestHandler
from typing import Optional, Dict, Any, List, Set, Tuple, Union

try:
    import requests as _requests
except ImportError:
    _requests = None

import chess
import chess.variant
import chess.syzygy

logger = logging.getLogger("tablebase_server")

CATEGORY_MAP = {
    2: "win",
    1: "win",
    0: "draw",
    -1: "loss",
    -2: "loss",
}

PIECE_TYPE_MAP = {
    chess.PAWN: 1,
    chess.KNIGHT: 2,
    chess.BISHOP: 3,
    chess.ROOK: 4,
    chess.QUEEN: 5,
    chess.KING: 6,
}


ROLE_CHARS = {
    chess.QUEEN: "Q",
    chess.ROOK: "R",
    chess.BISHOP: "B",
    chess.KNIGHT: "N",
    chess.PAWN: "P",
}

ROLE_ORDER = {
    chess.QUEEN: 5,
    chess.ROOK: 4,
    chess.BISHOP: 3,
    chess.KNIGHT: 2,
    chess.PAWN: 1,
}


class _RemoteAtbdFile:
    """File-like object supporting 1-byte HTTP Range reads against remote .atbd files (e.g. Hugging Face)."""

    def __init__(
        self,
        origin_url: str,
        resolved_url: str,
        session: Any = None,
        token: Optional[str] = None,
        cache_max_entries: int = 100_000,
    ):
        self.origin_url = origin_url
        self.resolved_url = resolved_url
        self._session = session
        self._token = token
        self._pos = 0
        self._cache: OrderedDict[int, bytes] = OrderedDict()
        self._cache_max = cache_max_entries
        self._lock = threading.Lock()

    def seek(self, offset: int) -> int:
        self._pos = offset
        return self._pos

    def _auth_headers(self, url: str) -> Dict[str, str]:
        headers: Dict[str, str] = {}
        # Only send Bearer token to huggingface.co, not to signed CDN redirect URLs
        if self._token and "huggingface.co" in url:
            headers["Authorization"] = f"Bearer {self._token}"
        return headers

    def _re_resolve(self) -> Optional[str]:
        headers = self._auth_headers(self.origin_url)
        try:
            if self._session is not None:
                r = self._session.head(self.origin_url, headers=headers, allow_redirects=True, timeout=15)
                if r.status_code in (200, 206):
                    self.resolved_url = r.url
                    return self.resolved_url
            else:
                req = urllib.request.Request(self.origin_url, headers=headers, method="HEAD")
                with urllib.request.urlopen(req, timeout=15) as resp:
                    self.resolved_url = resp.geturl()
                    return self.resolved_url
        except Exception as e:
            logger.warning("Failed to re-resolve remote tablebase URL %s: %s", self.origin_url, e)
        return None

    def _fetch_range(self, url: str, start: int, end: int) -> Tuple[int, Optional[bytes]]:
        headers = self._auth_headers(url)
        headers["Range"] = f"bytes={start}-{end}"
        if self._session is not None:
            r = self._session.get(url, headers=headers, allow_redirects=True, timeout=15)
            if r.status_code in (200, 206):
                return r.status_code, r.content[: (end - start + 1)]
            return r.status_code, None
        req = urllib.request.Request(url, headers=headers, method="GET")
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                return resp.status, resp.read(end - start + 1)
        except urllib.error.HTTPError as e:
            return e.code, None

    def read(self, n: int = 1) -> bytes:
        offset = self._pos
        self._pos += n
        if n == 1:
            with self._lock:
                cached = self._cache.get(offset)
                if cached is not None:
                    self._cache.move_to_end(offset)
                    return cached

        end = offset + n - 1
        data: Optional[bytes] = None
        for attempt in range(2):
            try:
                status, body = self._fetch_range(self.resolved_url, offset, end)
                if status in (200, 206) and body is not None and len(body) == n:
                    data = body
                    break
                if status in (401, 403, 404, 410) and attempt == 0:
                    # Signed CDN URL may have expired; re-resolve from origin URL
                    if self._re_resolve():
                        continue
                break
            except Exception as e:
                if attempt == 0:
                    self._re_resolve()
                    continue
                logger.warning("Remote .atbd range read failed (%s @ %d): %s", self.origin_url, offset, e)

        if data is None:
            # Return -128 sentinel so AtomicAtbdProber treats it as unknown (None)
            return b"\x80" * n

        if n == 1:
            with self._lock:
                self._cache[offset] = data
                if len(self._cache) > self._cache_max:
                    self._cache.popitem(last=False)
        return data

    def close(self):
        with self._lock:
            self._cache.clear()


class AtomicAtbdProber:
    """Direct lookup prober for 3-, 4-, and 5-piece Atomic Chess DTW tablebases (.atbd)."""

    def __init__(
        self,
        tablebase_dir: Union[str, List[str]] = "data/tablebases/atomic",
        remote_base_url: Optional[str] = None,
        remote_token: Optional[str] = None,
    ):
        dirs = []
        if isinstance(tablebase_dir, list):
            dirs.extend(tablebase_dir)
        elif isinstance(tablebase_dir, str):
            dirs.append(tablebase_dir)

        # Standard search paths for tablebases
        standard_dirs = [
            "data/tablebases/atomic",
            "data/tablebases",
            os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", "tablebases", "atomic"),
            os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", "tablebases"),
            r"G:\My Drive\Chess\tablebases\atomic",
            r"G:\My Drive\Chess\tablebases",
        ]
        for s_dir in standard_dirs:
            if s_dir and os.path.exists(s_dir):
                norm = os.path.normpath(os.path.abspath(s_dir))
                if norm not in dirs:
                    dirs.append(norm)

        self.tablebase_dirs = dirs
        self.remote_base_url = remote_base_url.rstrip("/") if remote_base_url else None
        self.remote_token = remote_token
        self._http_session = _requests.Session() if (_requests is not None and self.remote_base_url) else None
        self._remote_missing: Set[str] = set()
        self._files: Dict[str, Any] = {}
        self._file_paths: Dict[str, str] = {}
        for d in dirs:
            if os.path.exists(d):
                try:
                    for fname in os.listdir(d):
                        if fname.endswith(".atbd") and fname not in self._file_paths:
                            self._file_paths[fname] = os.path.join(d, fname)
                except Exception as e:
                    logger.warning("Could not list tablebase dir %s: %s", d, e)
        logger.info(
            "AtomicAtbdProber indexed %d local .atbd files across %s (remote=%s)",
            len(self._file_paths),
            dirs,
            self.remote_base_url or "none",
        )

    def _get_remote_file(self, fname: str):
        if not self.remote_base_url or fname in self._remote_missing:
            return None
        origin_url = f"{self.remote_base_url}/{fname}"
        headers: Dict[str, str] = {}
        if self.remote_token and "huggingface.co" in origin_url:
            headers["Authorization"] = f"Bearer {self.remote_token}"
        try:
            if self._http_session is not None:
                r = self._http_session.head(origin_url, headers=headers, allow_redirects=True, timeout=15)
                if r.status_code in (200, 206):
                    rf = _RemoteAtbdFile(
                        origin_url=origin_url,
                        resolved_url=r.url,
                        session=self._http_session,
                        token=self.remote_token,
                    )
                    self._files[fname] = rf
                    logger.info("Opened remote tablebase %s (%s)", fname, origin_url)
                    return rf
                if r.status_code == 404:
                    self._remote_missing.add(fname)
                    return None
                logger.warning("Remote tablebase HEAD %s returned HTTP %d", origin_url, r.status_code)
            else:
                req = urllib.request.Request(origin_url, headers=headers, method="HEAD")
                with urllib.request.urlopen(req, timeout=15) as resp:
                    rf = _RemoteAtbdFile(
                        origin_url=origin_url,
                        resolved_url=resp.geturl(),
                        session=None,
                        token=self.remote_token,
                    )
                    self._files[fname] = rf
                    logger.info("Opened remote tablebase %s (%s)", fname, origin_url)
                    return rf
        except urllib.error.HTTPError as e:
            if e.code == 404:
                self._remote_missing.add(fname)
                return None
            logger.warning("Remote tablebase HEAD %s failed: HTTP %d", origin_url, e.code)
        except Exception as e:
            logger.warning("Remote tablebase HEAD %s failed: %s", origin_url, e)
        return None

    def _get_file(self, fname: str):
        f = self._files.get(fname)
        if f is not None:
            return f
        known_path = self._file_paths.get(fname)
        if known_path and os.path.exists(known_path):
            try:
                f_opened = open(known_path, "rb")
                self._files[fname] = f_opened
                logger.info("Opened tablebase %s from %s", fname, known_path)
                return f_opened
            except Exception as e:
                logger.warning("Could not open tablebase file %s: %s", known_path, e)
        for d in self.tablebase_dirs:
            if os.path.exists(d):
                fpath = os.path.join(d, fname)
                if os.path.exists(fpath):
                    try:
                        f_opened = open(fpath, "rb")
                        self._files[fname] = f_opened
                        self._file_paths[fname] = fpath
                        logger.info("Dynamically loaded new tablebase %s from %s", fname, fpath)
                        return f_opened
                    except Exception as e:
                        logger.warning("Could not open tablebase file %s: %s", fpath, e)
        return self._get_remote_file(fname)

    def is_available(self) -> bool:
        return len(self._files) > 0 or len(self._file_paths) > 0 or bool(self.remote_base_url)

    def close(self):
        for f in self._files.values():
            try:
                f.close()
            except Exception:
                pass
        self._files.clear()
        if self._http_session is not None:
            try:
                self._http_session.close()
            except Exception:
                pass
            self._http_session = None

    def probe(self, board: chess.variant.AtomicBoard) -> Optional[int]:
        w_pieces = []
        b_pieces = []
        for sq, p in board.piece_map().items():
            if p.piece_type == chess.KING:
                continue
            if p.color == chess.WHITE:
                w_pieces.append((sq, p.piece_type))
            else:
                b_pieces.append((sq, p.piece_type))

        wk = board.king(chess.WHITE)
        bk = board.king(chess.BLACK)
        if wk is None or bk is None:
            return None

        total_non_king = len(w_pieces) + len(b_pieces)

        # 3-piece: 2 vs 1
        if total_non_king == 1:
            if len(w_pieces) == 1:
                sq, r = w_pieces[0]
                fname = f"K{ROLE_CHARS.get(r)}vK.atbd"
                f = self._get_file(fname)
                if not f:
                    return None
                idx = ((1 if board.turn == chess.BLACK else 0) << 18) | (wk << 12) | (bk << 6) | sq
                f.seek(32 + idx)
                val = struct.unpack("b", f.read(1))[0]
                return None if val == -128 else val
            else:
                sq, r = b_pieces[0]
                fname = f"K{ROLE_CHARS.get(r)}vK.atbd"
                f = self._get_file(fname)
                if not f:
                    return None
                mir_turn = 1 if board.turn == chess.WHITE else 0
                mir_wk = bk ^ 56
                mir_bk = wk ^ 56
                mir_sq = sq ^ 56
                idx = (mir_turn << 18) | (mir_wk << 12) | (mir_bk << 6) | mir_sq
                f.seek(32 + idx)
                val = struct.unpack("b", f.read(1))[0]
                return None if val == -128 else val

        # 4-piece: 3 vs 1 or 2 vs 2
        if total_non_king == 2:
            if len(w_pieces) == 2:
                s1, r1 = w_pieces[0]
                s2, r2 = w_pieces[1]
                if ROLE_ORDER.get(r1, 0) < ROLE_ORDER.get(r2, 0):
                    s1, s2 = s2, s1
                    r1, r2 = r2, r1
                fname = f"K{ROLE_CHARS.get(r1)}{ROLE_CHARS.get(r2)}vK.atbd"
                f = self._get_file(fname)
                if not f:
                    return None
                idx = ((1 if board.turn == chess.BLACK else 0) << 24) | (wk << 18) | (bk << 12) | (s1 << 6) | s2
                f.seek(32 + idx)
                val = struct.unpack("b", f.read(1))[0]
                return None if val == -128 else val
            elif len(b_pieces) == 2:
                s1, r1 = b_pieces[0]
                s2, r2 = b_pieces[1]
                if ROLE_ORDER.get(r1, 0) < ROLE_ORDER.get(r2, 0):
                    s1, s2 = s2, s1
                    r1, r2 = r2, r1
                fname = f"K{ROLE_CHARS.get(r1)}{ROLE_CHARS.get(r2)}vK.atbd"
                f = self._get_file(fname)
                if not f:
                    return None
                mir_turn = 1 if board.turn == chess.WHITE else 0
                mir_wk = bk ^ 56
                mir_bk = wk ^ 56
                mir_s1 = s1 ^ 56
                mir_s2 = s2 ^ 56
                idx = (mir_turn << 24) | (mir_wk << 18) | (mir_bk << 12) | (mir_s1 << 6) | mir_s2
                f.seek(32 + idx)
                val = struct.unpack("b", f.read(1))[0]
                return None if val == -128 else val
            else:
                ws, wr = w_pieces[0]
                bs, br = b_pieces[0]
                fname1 = f"K{ROLE_CHARS.get(wr)}vK{ROLE_CHARS.get(br)}.atbd"
                f1 = self._get_file(fname1)
                if f1:
                    idx = ((1 if board.turn == chess.BLACK else 0) << 24) | (wk << 18) | (bk << 12) | (ws << 6) | bs
                    f1.seek(32 + idx)
                    val = struct.unpack("b", f1.read(1))[0]
                    return None if val == -128 else val
                fname2 = f"K{ROLE_CHARS.get(br)}vK{ROLE_CHARS.get(wr)}.atbd"
                f2 = self._get_file(fname2)
                if f2:
                    mir_turn = 1 if board.turn == chess.WHITE else 0
                    mir_wk = bk ^ 56
                    mir_bk = wk ^ 56
                    mir_ws = bs ^ 56
                    mir_bs = ws ^ 56
                    idx = (mir_turn << 24) | (mir_wk << 18) | (mir_bk << 12) | (mir_ws << 6) | mir_bs
                    f2.seek(32 + idx)
                    val = struct.unpack("b", f2.read(1))[0]
                    return None if val == -128 else val

        # 5-piece: 3 vs 2 (e.g. KRRvKR)
        if total_non_king == 3:
            if len(w_pieces) == 2 and len(b_pieces) == 1:
                s1, r1 = w_pieces[0]
                s2, r2 = w_pieces[1]
                if ROLE_ORDER.get(r1, 0) < ROLE_ORDER.get(r2, 0):
                    s1, s2 = s2, s1
                    r1, r2 = r2, r1
                bs, br = b_pieces[0]
                fname = f"K{ROLE_CHARS.get(r1)}{ROLE_CHARS.get(r2)}vK{ROLE_CHARS.get(br)}.atbd"
                f = self._get_file(fname)
                if not f:
                    return None
                chunk = wk if board.turn == chess.WHITE else (64 + wk)
                local = (bk << 18) | (s1 << 12) | (s2 << 6) | bs
                idx = (chunk << 24) | local
                f.seek(32 + idx)
                val = struct.unpack("b", f.read(1))[0]
                return None if val == -128 else val
            elif len(b_pieces) == 2 and len(w_pieces) == 1:
                s1, r1 = b_pieces[0]
                s2, r2 = b_pieces[1]
                if ROLE_ORDER.get(r1, 0) < ROLE_ORDER.get(r2, 0):
                    s1, s2 = s2, s1
                    r1, r2 = r2, r1
                ws, wr = w_pieces[0]
                fname = f"K{ROLE_CHARS.get(r1)}{ROLE_CHARS.get(r2)}vK{ROLE_CHARS.get(wr)}.atbd"
                f = self._get_file(fname)
                if not f:
                    return None
                mir_turn = 1 if board.turn == chess.WHITE else 0
                mir_wk = bk ^ 56
                mir_bk = wk ^ 56
                mir_s1 = s1 ^ 56
                mir_s2 = s2 ^ 56
                mir_bs = ws ^ 56
                chunk = mir_wk if mir_turn == 0 else (64 + mir_wk)
                local = (mir_bk << 18) | (mir_s1 << 12) | (mir_s2 << 6) | mir_bs
                idx = (chunk << 24) | local
                f.seek(32 + idx)
                val = struct.unpack("b", f.read(1))[0]
                return None if val == -128 else val
            elif len(w_pieces) == 3 and len(b_pieces) == 0:
                sorted_w = sorted(w_pieces, key=lambda x: (-ROLE_ORDER.get(x[1], 0), x[0]))
                (s1, r1), (s2, r2), (s3, r3) = sorted_w
                fname = f"K{ROLE_CHARS.get(r1)}{ROLE_CHARS.get(r2)}{ROLE_CHARS.get(r3)}vK.atbd"
                f = self._get_file(fname)
                if not f:
                    return None
                chunk = wk if board.turn == chess.WHITE else (64 + wk)
                local = (bk << 18) | (s1 << 12) | (s2 << 6) | s3
                idx = (chunk << 24) | local
                f.seek(32 + idx)
                val = struct.unpack("b", f.read(1))[0]
                return None if val == -128 else val
            elif len(b_pieces) == 3 and len(w_pieces) == 0:
                sorted_b = sorted(b_pieces, key=lambda x: (-ROLE_ORDER.get(x[1], 0), x[0] ^ 56))
                (s1, r1), (s2, r2), (s3, r3) = sorted_b
                fname = f"K{ROLE_CHARS.get(r1)}{ROLE_CHARS.get(r2)}{ROLE_CHARS.get(r3)}vK.atbd"
                f = self._get_file(fname)
                if not f:
                    return None
                mir_turn = 1 if board.turn == chess.WHITE else 0
                mir_wk = bk ^ 56
                mir_bk = wk ^ 56
                mir_s1 = s1 ^ 56
                mir_s2 = s2 ^ 56
                mir_s3 = s3 ^ 56
                chunk = mir_wk if mir_turn == 0 else (64 + mir_wk)
                local = (mir_bk << 18) | (mir_s1 << 12) | (mir_s2 << 6) | mir_s3
                idx = (chunk << 24) | local
                f.seek(32 + idx)
                val = struct.unpack("b", f.read(1))[0]
                return None if val == -128 else val

        return None


class AtomicTablebaseEngine:
    def __init__(self, tablebase_dir: str):
        self.tablebase_dir = tablebase_dir
        self.atbd = AtomicAtbdProber(tablebase_dir)
        self.tb = chess.syzygy.Tablebase(VariantBoard=chess.variant.AtomicBoard)
        total_syzygy = 0
        for d in self.atbd.tablebase_dirs:
            if os.path.exists(d):
                try:
                    count = self.tb.add_directory(d)
                    total_syzygy += count
                except Exception as e:
                    logger.warning("Failed to add syzygy dir %s: %s", d, e)
        logger.info("Loaded %d Atomic Syzygy tablebase files across %d dirs (%s)", total_syzygy, len(self.atbd.tablebase_dirs), self.atbd.tablebase_dirs)

    def close(self):
        self.atbd.close()
        try:
            self.tb.close()
        except Exception:
            pass

    def is_supported(self, board: chess.variant.AtomicBoard) -> bool:
        piece_count = len(board.piece_map())
        return piece_count <= 5

    def probe(self, fen: str) -> Dict[str, Any]:
        clean_fen = fen.replace("_", " ").strip()
        tokens = clean_fen.split()
        if len(tokens) < 2:
            raise ValueError(f"Invalid FEN: {fen}")

        try:
            board = chess.variant.AtomicBoard(clean_fen)
        except Exception as e:
            raise ValueError(f"Could not parse atomic FEN: {e}")

        if not self.is_supported(board):
            return {
                "error": "Atomic tablebase only supports positions with 5 or fewer pieces",
                "category": "unknown",
                "moves": [],
            }

        if board.is_game_over():
            outcome = board.outcome()
            is_draw = outcome is None or outcome.winner is None
            is_win = False if is_draw else outcome.winner == board.turn
            is_loss = False if is_draw else outcome.winner != board.turn
            is_checkmate = outcome.termination == chess.Termination.CHECKMATE if outcome else False
            is_variant_win = outcome.termination == chess.Termination.VARIANT_LOSS and is_win if outcome else False
            is_variant_loss = outcome.termination == chess.Termination.VARIANT_LOSS and is_loss if outcome else False

            category = "draw" if is_draw else ("win" if is_win else "loss")
            return {
                "category": category,
                "dtz": 0,
                "precise_dtz": 0,
                "dtm": 0 if not is_draw else None,
                "dtw": 0 if not is_draw else None,
                "checkmate": is_checkmate,
                "stalemate": outcome.termination == chess.Termination.STALEMATE if outcome else False,
                "variant_win": is_variant_win,
                "variant_loss": is_variant_loss,
                "insufficient_material": outcome.termination == chess.Termination.INSUFFICIENT_MATERIAL if outcome else False,
                "moves": [],
            }

        # Try .atbd DTW first (exact DTW for <= 4 pieces)
        root_dtw = self.atbd.probe(board)
        root_dtz = None
        root_dtm = None
        pos_cat = "unknown"

        if root_dtw is not None:
            pos_cat = "draw" if root_dtw == 0 else ("win" if root_dtw > 0 else "loss")
            root_dtz = root_dtw
            root_dtm = None if root_dtw == 0 else ((abs(root_dtw) + 1) // 2 if root_dtw > 0 else -((abs(root_dtw) + 1) // 2))
        else:
            # Fallback to Syzygy (for 5 pieces or ungenerated tables)
            try:
                wdl = self.tb.probe_wdl(board)
                dtz = self.tb.probe_dtz(board)
                pos_cat = CATEGORY_MAP.get(wdl, "unknown")
                root_dtz = dtz
            except Exception as e:
                return {
                    "error": f"Tablebase probe failed: {e}",
                    "category": "unknown",
                    "moves": [],
                }

        moves_data = []

        for move in board.legal_moves:
            uci = move.uci()
            san = board.san(move)
            zeroing = board.is_zeroing(move)

            board.push(move)
            if board.is_game_over():
                outcome = board.outcome()
                is_draw = outcome is None or outcome.winner is None
                prev_won = False if is_draw else outcome.winner == (not board.turn)
                is_cm = outcome.termination == chess.Termination.CHECKMATE if outcome else False
                is_vw = outcome.termination == chess.Termination.VARIANT_LOSS and prev_won if outcome else False
                is_vl = outcome.termination == chess.Termination.VARIANT_LOSS and not prev_won if outcome else False

                move_cat = "draw" if is_draw else ("loss" if prev_won else "win")
                moves_data.append({
                    "uci": uci,
                    "san": san,
                    "category": move_cat,
                    "dtz": 0,
                    "precise_dtz": 0,
                    "dtm": -1 if prev_won else (1 if not is_draw else None),
                    "dtw": -1 if prev_won else (1 if not is_draw else None),
                    "checkmate": is_cm,
                    "stalemate": outcome.termination == chess.Termination.STALEMATE if outcome else False,
                    "variant_win": is_vw,
                    "variant_loss": is_vl,
                    "zeroing": True,
                })
            else:
                # Try .atbd probe for child position
                child_dtw = self.atbd.probe(board)
                if child_dtw is not None:
                    opp_cat = "draw" if child_dtw == 0 else ("win" if child_dtw > 0 else "loss")
                    opp_dtm = None if child_dtw == 0 else ((abs(child_dtw) + 1) // 2 if opp_cat == "win" else -((abs(child_dtw) + 1) // 2))
                    moves_data.append({
                        "uci": uci,
                        "san": san,
                        "category": opp_cat,
                        "dtz": child_dtw,
                        "precise_dtz": child_dtw,
                        "dtm": opp_dtm,
                        "dtw": child_dtw,
                        "checkmate": False,
                        "stalemate": False,
                        "variant_win": False,
                        "variant_loss": False,
                        "zeroing": zeroing,
                    })
                else:
                    # Fallback to Syzygy for child move
                    try:
                        m_wdl = self.tb.probe_wdl(board)
                        m_dtz = self.tb.probe_dtz(board)
                        m_cat = CATEGORY_MAP.get(m_wdl, "unknown")

                        moves_data.append({
                            "uci": uci,
                            "san": san,
                            "category": m_cat,
                            "dtz": m_dtz,
                            "precise_dtz": m_dtz,
                            "dtm": None,
                            "dtw": None,
                            "checkmate": False,
                            "stalemate": False,
                            "variant_win": False,
                            "variant_loss": False,
                            "zeroing": zeroing,
                        })
                    except Exception:
                        moves_data.append({
                            "uci": uci,
                            "san": san,
                            "category": "unknown",
                            "dtz": None,
                            "precise_dtz": None,
                            "dtm": None,
                            "dtw": None,
                            "checkmate": False,
                            "stalemate": False,
                            "variant_win": False,
                            "variant_loss": False,
                            "zeroing": zeroing,
                        })
            board.pop()

        def sort_key(item):
            cat = item.get("category")
            dt = item.get("dtw")
            if dt is None:
                dt = item.get("dtz") or 0
            if cat == "loss":
                return (0, abs(dt))
            elif cat == "draw":
                return (1, 0)
            elif cat == "win":
                return (2, -abs(dt))
            return (3, 0)

        moves_data.sort(key=sort_key)

        return {
            "checkmate": False,
            "stalemate": False,
            "variant_win": False,
            "variant_loss": False,
            "insufficient_material": False,
            "dtz": root_dtz,
            "precise_dtz": root_dtz,
            "dtm": root_dtm,
            "dtw": root_dtw,
            "category": pos_cat,
            "moves": moves_data,
        }


class AntichessTablebaseEngine:
    def __init__(self, tablebase_dir: str):
        self.tablebase_dir = tablebase_dir
        self.dll = None
        dll_candidates = [
            os.path.join(tablebase_dir, "antichess_tb_api.dll"),
            os.path.join("data", "tablebases", "antichess", "antichess_tb_api.dll"),
            os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", "tablebases", "antichess", "antichess_tb_api.dll"),
            r"G:\My Drive\Chess\tablebases\antichess\antichess_tb_api.dll",
        ]
        dll_path = next((p for p in dll_candidates if os.path.exists(p)), None)
        if not dll_path:
            logger.warning("Antichess DLL not found in %s or default paths", tablebase_dir)
            return

        try:
            self.dll = ctypes.CDLL(os.path.abspath(dll_path))
            self.dll.antichess_tb_init.restype = ctypes.c_int32
            self.dll.antichess_tb_init.argtypes = []

            self.dll.antichess_tb_add_path.restype = ctypes.c_int32
            self.dll.antichess_tb_add_path.argtypes = [ctypes.c_char_p, ctypes.c_size_t]

            self.dll.antichess_tb_probe_dtw.restype = ctypes.c_int32
            self.dll.antichess_tb_probe_dtw.argtypes = [
                ctypes.POINTER(ctypes.c_int32),
                ctypes.POINTER(ctypes.c_int32),
                ctypes.c_size_t,
                ctypes.POINTER(ctypes.c_int32),
                ctypes.POINTER(ctypes.c_int32),
                ctypes.c_size_t,
                ctypes.c_int32,
                ctypes.c_int32,
                ctypes.POINTER(ctypes.c_int32),
            ]

            init_res = self.dll.antichess_tb_init()
            if init_res != 0:
                logger.error("antichess_tb_init() failed with code %d", init_res)
                self.dll = None
                return

            standard_antichess_dirs = [
                tablebase_dir,
                os.path.dirname(os.path.abspath(dll_path)),
                "data/tablebases/antichess",
                os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", "tablebases", "antichess"),
                r"G:\My Drive\Chess\tablebases\antichess",
            ]
            added_dirs = set()
            for adir in standard_antichess_dirs:
                if adir and os.path.exists(adir):
                    norm = os.path.normpath(os.path.abspath(adir))
                    if norm not in added_dirs:
                        try:
                            has_an0 = any(f.endswith(".an0") for f in os.listdir(norm))
                        except Exception:
                            has_an0 = False
                        if not has_an0:
                            continue
                        added_dirs.add(norm)
                        abs_tb_dir = norm.encode("utf-8")
                        add_res = self.dll.antichess_tb_add_path(abs_tb_dir, len(abs_tb_dir))
                        logger.info("Loaded Antichess tablebases from %s (res: %d)", norm, add_res)
        except Exception as e:
            logger.exception("Failed to load Antichess tablebase library: %s", e)
            self.dll = None

    def is_available(self) -> bool:
        return self.dll is not None

    def _probe_single(self, board: chess.variant.AntichessBoard) -> Optional[Dict[str, Any]]:
        if not self.dll:
            return None

        # Check terminal conditions
        num_w_pieces = len(board.pieces(chess.PAWN, chess.WHITE) |
                           board.pieces(chess.KNIGHT, chess.WHITE) |
                           board.pieces(chess.BISHOP, chess.WHITE) |
                           board.pieces(chess.ROOK, chess.WHITE) |
                           board.pieces(chess.QUEEN, chess.WHITE) |
                           board.pieces(chess.KING, chess.WHITE))

        num_b_pieces = len(board.pieces(chess.PAWN, chess.BLACK) |
                           board.pieces(chess.KNIGHT, chess.BLACK) |
                           board.pieces(chess.BISHOP, chess.BLACK) |
                           board.pieces(chess.ROOK, chess.BLACK) |
                           board.pieces(chess.QUEEN, chess.BLACK) |
                           board.pieces(chess.KING, chess.BLACK))

        # Antichess win: side with 0 pieces wins, or side to move stalemated wins
        if num_w_pieces == 0:
            winner = chess.WHITE
            stm_won = (board.turn == winner)
            return {"category": "win" if stm_won else "loss", "dtw": 0, "cursed": False}
        if num_b_pieces == 0:
            winner = chess.BLACK
            stm_won = (board.turn == winner)
            return {"category": "win" if stm_won else "loss", "dtw": 0, "cursed": False}

        legal_moves = list(board.legal_moves)
        if len(legal_moves) == 0:
            # Stalemated side wins
            return {"category": "win", "dtw": 0, "cursed": False}

        total = num_w_pieces + num_b_pieces
        if total > 4 or num_w_pieces < 1 or num_b_pieces < 1:
            return None

        w_sq = (ctypes.c_int32 * 64)()
        w_pc = (ctypes.c_int32 * 64)()
        b_sq = (ctypes.c_int32 * 64)()
        b_pc = (ctypes.c_int32 * 64)()
        w_idx = 0
        b_idx = 0

        for sq, piece in board.piece_map().items():
            pt = PIECE_TYPE_MAP[piece.piece_type]
            if piece.color == chess.WHITE:
                w_sq[w_idx] = sq
                w_pc[w_idx] = pt
                w_idx += 1
            else:
                b_sq[b_idx] = sq
                b_pc[b_idx] = pt
                b_idx += 1

        stm = 0 if board.turn == chess.WHITE else 1
        ep = board.ep_square if board.ep_square is not None else -1
        dtw_out = ctypes.c_int32(0)

        code = self.dll.antichess_tb_probe_dtw(
            w_sq, w_pc, w_idx,
            b_sq, b_pc, b_idx,
            stm, ep, ctypes.byref(dtw_out),
        )

        if code < 0:
            return None
        if code == 2:
            return {"category": "draw", "dtw": None, "cursed": False}

        raw_dtw = dtw_out.value
        stm_wins = raw_dtw >= 0
        return {
            "category": "win" if stm_wins else "loss",
            "dtw": abs(raw_dtw),
            "cursed": code == 1,
        }

    def probe(self, fen: str) -> Dict[str, Any]:
        clean_fen = fen.replace("_", " ").strip()
        tokens = clean_fen.split()
        if len(tokens) < 2:
            raise ValueError(f"Invalid FEN: {fen}")

        try:
            board = chess.variant.AntichessBoard(clean_fen)
        except Exception as e:
            raise ValueError(f"Could not parse antichess FEN: {e}")

        piece_count = len(board.piece_map())
        if piece_count > 4:
            return {
                "error": "Local Antichess tablebase only supports 4 or fewer pieces",
                "category": "unknown",
                "moves": [],
            }

        root = self._probe_single(board)
        if not root:
            return {
                "error": "Antichess tablebase lookup failed",
                "category": "unknown",
                "moves": [],
            }

        moves_data = []
        for move in board.legal_moves:
            uci = move.uci()
            san = board.san(move)
            board.push(move)

            child = self._probe_single(board)
            if child:
                opp_cat = child["category"]
                opp_dtw = child["dtw"]
                signed_dtw = -opp_dtw if opp_cat == "loss" else (opp_dtw if opp_cat == "win" else None)
                moves_data.append({
                    "uci": uci,
                    "san": san,
                    "category": opp_cat,
                    "dtz": signed_dtw,
                    "dtm": signed_dtw,
                    "dtw": signed_dtw,
                    "checkmate": False,
                    "stalemate": False,
                    "variant_win": False,
                    "variant_loss": False,
                })
            else:
                moves_data.append({
                    "uci": uci,
                    "san": san,
                    "category": "unknown",
                    "dtz": None,
                    "dtm": None,
                    "dtw": None,
                    "checkmate": False,
                    "stalemate": False,
                    "variant_win": False,
                    "variant_loss": False,
                })
            board.pop()

        def sort_key(item):
            cat = item.get("category")
            dtw = item.get("dtw") or 9999
            if cat == "loss":
                return (0, abs(dtw))
            elif cat == "draw":
                return (1, 0)
            elif cat == "win":
                return (2, -abs(dtw))
            return (3, 0)

        moves_data.sort(key=sort_key)

        return {
            "checkmate": False,
            "stalemate": False,
            "variant_win": False,
            "variant_loss": False,
            "insufficient_material": False,
            "dtz": root["dtw"],
            "precise_dtz": root["dtw"],
            "dtm": root["dtw"],
            "dtw": root["dtw"],
            "category": root["category"],
            "moves": moves_data,
        }


class ClientManager:
    """Manages active RetroSolve client sessions and handles idle auto-shutdown."""

    def __init__(
        self,
        heartbeat_timeout: float = 15.0,
        idle_timeout: float = 0.0,
        on_idle_shutdown=None,
    ):
        self.heartbeat_timeout = heartbeat_timeout
        self.idle_timeout = idle_timeout
        self.on_idle_shutdown = on_idle_shutdown
        self._lock = threading.Lock()
        self._clients: Dict[str, float] = {}  # client_id -> last_seen_epoch
        self._last_active_time = time.time()
        self._had_clients = False
        self._stop_event = threading.Event()
        self._worker_thread: Optional[threading.Thread] = None

    def start(self) -> None:
        if self.idle_timeout > 0:
            self._worker_thread = threading.Thread(
                target=self._monitor_loop,
                name="client-manager-watchdog",
                daemon=True,
            )
            self._worker_thread.start()
            logger.info(
                "Client manager active (heartbeat_timeout=%.1fs, idle_timeout=%.1fs)",
                self.heartbeat_timeout,
                self.idle_timeout,
            )

    def stop(self) -> None:
        self._stop_event.set()

    def register(self, client_id: Optional[str] = None) -> str:
        with self._lock:
            cid = client_id or str(uuid.uuid4())
            self._clients[cid] = time.time()
            self._had_clients = True
            logger.info("Client registered: %s (active clients: %d)", cid, len(self._clients))
            return cid

    def heartbeat(self, client_id: str) -> bool:
        with self._lock:
            self._clients[client_id] = time.time()
            self._had_clients = True
            return True

    def unregister(self, client_id: str) -> None:
        with self._lock:
            if client_id in self._clients:
                del self._clients[client_id]
                logger.info("Client unregistered: %s (remaining active: %d)", client_id, len(self._clients))
                if not self._clients:
                    self._last_active_time = time.time()

    def active_count(self) -> int:
        with self._lock:
            return len(self._clients)

    def is_managed(self) -> bool:
        return self.idle_timeout > 0

    def _monitor_loop(self) -> None:
        while not self._stop_event.is_set():
            time.sleep(1.0)
            now = time.time()
            with self._lock:
                expired = [
                    cid for cid, last_seen in self._clients.items()
                    if now - last_seen > self.heartbeat_timeout
                ]
                for cid in expired:
                    logger.info("Client heartbeat timed out: %s", cid)
                    del self._clients[cid]
                    if not self._clients:
                        self._last_active_time = now

                count = len(self._clients)
                idle_duration = now - self._last_active_time
                should_shutdown = (
                    count == 0
                    and (self._had_clients or idle_duration >= self.idle_timeout)
                    and idle_duration >= self.idle_timeout
                )

            if should_shutdown:
                logger.info(
                    "No active RetroSolve clients for %.1fs (idle timeout %.1fs reached). Initiating server shutdown...",
                    idle_duration,
                    self.idle_timeout,
                )
                if self.on_idle_shutdown:
                    self.on_idle_shutdown()
                break


class TablebaseRequestHandler(BaseHTTPRequestHandler):
    atomic_engine: Optional[AtomicTablebaseEngine] = None
    antichess_engine: Optional[AntichessTablebaseEngine] = None
    client_manager: Optional[ClientManager] = None

    def _extract_client_id(self, parsed_url) -> Optional[str]:
        qs = urllib.parse.parse_qs(parsed_url.query)
        cid = qs.get("client_id", [None])[0]
        if not cid and self.command == "POST":
            length = int(self.headers.get("Content-Length", 0))
            if length > 0:
                try:
                    body = self.rfile.read(length).decode("utf-8")
                    data = json.loads(body)
                    cid = data.get("client_id")
                except Exception:
                    pass
        return cid

    def do_POST(self):
        self.do_GET()

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path in ("/health", "/status"):
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            active_clients = self.client_manager.active_count() if self.client_manager else 0
            is_managed = self.client_manager.is_managed() if self.client_manager else False
            resp = {
                "status": "ok",
                "clients": active_clients,
                "managed": is_managed,
                "variants": {
                    "atomic": self.atomic_engine.tablebase_dir if self.atomic_engine else None,
                    "antichess": self.antichess_engine.tablebase_dir if self.antichess_engine and self.antichess_engine.is_available() else None,
                },
            }
            self.wfile.write(json.dumps(resp).encode("utf-8"))
            return

        if path == "/client/register":
            cid = self._extract_client_id(parsed)
            assigned_id = (
                self.client_manager.register(cid)
                if self.client_manager
                else (cid or str(uuid.uuid4()))
            )
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            active_clients = self.client_manager.active_count() if self.client_manager else 1
            resp = {
                "status": "ok",
                "client_id": assigned_id,
                "clients": active_clients,
            }
            self.wfile.write(json.dumps(resp).encode("utf-8"))
            return

        if path == "/client/heartbeat":
            cid = self._extract_client_id(parsed)
            if not cid:
                self.send_response(400)
                self.send_header("Content-Type", "application/json")
                self.send_header("Access-Control-Allow-Origin", "*")
                self.end_headers()
                self.wfile.write(json.dumps({"error": "Missing client_id parameter"}).encode("utf-8"))
                return

            if self.client_manager:
                self.client_manager.heartbeat(cid)

            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            active_clients = self.client_manager.active_count() if self.client_manager else 1
            resp = {
                "status": "ok",
                "client_id": cid,
                "clients": active_clients,
            }
            self.wfile.write(json.dumps(resp).encode("utf-8"))
            return

        if path == "/client/unregister":
            cid = self._extract_client_id(parsed)
            if cid and self.client_manager:
                self.client_manager.unregister(cid)

            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            active_clients = self.client_manager.active_count() if self.client_manager else 0
            resp = {
                "status": "ok",
                "client_id": cid,
                "clients": active_clients,
            }
            self.wfile.write(json.dumps(resp).encode("utf-8"))
            return

        engine = None
        if path == "/atomic":
            engine = self.atomic_engine
        elif path == "/antichess":
            engine = self.antichess_engine

        if engine is not None:
            qs = urllib.parse.parse_qs(parsed.query)
            fen = qs.get("fen", [None])[0]
            if not fen:
                self.send_response(400)
                self.send_header("Content-Type", "application/json")
                self.send_header("Access-Control-Allow-Origin", "*")
                self.end_headers()
                self.wfile.write(json.dumps({"error": "Missing fen query parameter"}).encode("utf-8"))
                return

            try:
                result = engine.probe(fen)
                status_code = 404 if "error" in result and result.get("category") == "unknown" else 200
                logger.info("[%s] probe: %s -> %s (status: %d)", path.strip("/"), fen, result.get("category"), status_code)
                self.send_response(status_code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Access-Control-Allow-Origin", "*")
                self.end_headers()
                self.wfile.write(json.dumps(result).encode("utf-8"))
            except ValueError as e:
                self.send_response(400)
                self.send_header("Content-Type", "application/json")
                self.send_header("Access-Control-Allow-Origin", "*")
                self.end_headers()
                self.wfile.write(json.dumps({"error": str(e)}).encode("utf-8"))
            except Exception as e:
                logger.exception("Internal error processing request")
                self.send_response(500)
                self.send_header("Content-Type", "application/json")
                self.send_header("Access-Control-Allow-Origin", "*")
                self.end_headers()
                self.wfile.write(json.dumps({"error": str(e)}).encode("utf-8"))
            return

        self.send_response(404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(json.dumps({"error": f"Endpoint not found: {path}"}).encode("utf-8"))

    def log_message(self, format, *args):
        logger.debug("%s - - [%s] %s", self.client_address[0], self.log_date_time_string(), format % args)


def run_server(
    host: str = "127.0.0.1",
    port: int = 8080,
    atomic_dir: str = "data/tablebases/atomic",
    antichess_dir: str = "data/tablebases/antichess",
    managed: bool = False,
    idle_timeout: float = 30.0,
    heartbeat_timeout: float = 15.0,
):
    logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(message)s")
    TablebaseRequestHandler.atomic_engine = AtomicTablebaseEngine(atomic_dir)
    TablebaseRequestHandler.antichess_engine = AntichessTablebaseEngine(antichess_dir)

    server_address = (host, port)
    try:
        httpd = ThreadingHTTPServer(server_address, TablebaseRequestHandler)
    except OSError as e:
        logger.info("Cannot bind to http://%s:%d (%s). Server may already be running.", host, port, e)
        return

    effective_idle_timeout = idle_timeout if managed else 0.0
    client_manager = ClientManager(
        heartbeat_timeout=heartbeat_timeout,
        idle_timeout=effective_idle_timeout,
        on_idle_shutdown=lambda: threading.Thread(target=httpd.shutdown, daemon=True).start(),
    )
    TablebaseRequestHandler.client_manager = client_manager
    client_manager.start()

    logger.info("Tablebase Server running on http://%s:%d (managed=%s, idle_timeout=%.1fs)", host, port, managed, effective_idle_timeout)
    logger.info("Endpoints: /health, /client/register, /client/heartbeat, /client/unregister, /atomic?fen=<fen>, /antichess?fen=<fen>")

    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        logger.info("Shutting down server...")
    finally:
        client_manager.stop()
        httpd.server_close()
        logger.info("Server stopped.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="RetroSolve Tablebase Sidecar Server")
    parser.add_argument("--host", default="127.0.0.1", help="Host to bind to (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=8080, help="Port to bind to (default: 8080)")
    parser.add_argument("--atomic-tables", default="data/tablebases/atomic", help="Path to atomic tablebases")
    parser.add_argument("--antichess-tables", default="data/tablebases/antichess", help="Path to antichess tablebases")
    parser.add_argument("--managed", action="store_true", help="Enable managed client heartbeat tracking and auto-shutdown on idle")
    parser.add_argument("--idle-timeout", type=float, default=30.0, help="Seconds without active clients before auto-shutdown (default: 30.0)")
    parser.add_argument("--heartbeat-timeout", type=float, default=15.0, help="Seconds before an inactive client is considered timed out (default: 15.0)")
    args = parser.parse_args()

    run_server(
        host=args.host,
        port=args.port,
        atomic_dir=args.atomic_tables,
        antichess_dir=args.antichess_tables,
        managed=args.managed,
        idle_timeout=args.idle_timeout,
        heartbeat_timeout=args.heartbeat_timeout,
    )
