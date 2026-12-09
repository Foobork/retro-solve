use rayon::prelude::*;
use shakmaty::variant::Atomic;
use shakmaty::{
    Board, CastlingMode, Color, FromSetup, Piece, Position, Rank, Role, Setup, Square,
};
use std::collections::HashMap;
use std::env;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicI8, AtomicU32, AtomicUsize, Ordering};
use std::time::Instant;

pub const ILLEGAL: i8 = -128;
pub const DRAW: i8 = 0;

// 4-piece tables use 32 MB direct indexing: 2 turns * 64^4 = 33,554,432 entries
pub const TOTAL_STATES: usize = 1 << 25;
pub const CHUNK_SIZE: usize = 1 << 18; // 262,144 states per (turn, wk)
pub const NUM_CHUNKS: usize = 128;

// 5-piece 3-vs-2 tables use 2.14 GB direct indexing: 2 turns * 64^5 = 2,147,483,648 entries
pub const TOTAL_STATES_5P: usize = 1 << 31;
pub const CHUNK_SIZE_5P: usize = 1 << 24; // 16,777,216 states per (turn, wk)
pub const NUM_CHUNKS_5P: usize = 128;

fn get_out_dir() -> PathBuf {
    let p1 = PathBuf::from("data/tablebases/atomic");
    if p1.parent().map(|p| p.exists()).unwrap_or(false) {
        return p1;
    }
    let p2 = PathBuf::from("../../data/tablebases/atomic");
    if p2.parent().map(|p| p.exists()).unwrap_or(false) {
        return p2;
    }
    PathBuf::from("data/tablebases/atomic")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EndgameConfig {
    ThreeVsOne { role1: Role, role2: Role },
    TwoVsTwo { w_role: Role, b_role: Role },
    ThreeVsTwo { w_role1: Role, w_role2: Role, b_role: Role },
    FourVsOne { w_role1: Role, w_role2: Role, w_role3: Role },
}

fn char_to_role(c: char) -> Option<Role> {
    match c {
        'Q' | 'q' => Some(Role::Queen),
        'R' | 'r' => Some(Role::Rook),
        'B' | 'b' => Some(Role::Bishop),
        'N' | 'n' => Some(Role::Knight),
        'P' | 'p' => Some(Role::Pawn),
        _ => None,
    }
}

fn role_to_char(r: Role) -> char {
    match r {
        Role::Queen => 'Q',
        Role::Rook => 'R',
        Role::Bishop => 'B',
        Role::Knight => 'N',
        Role::Pawn => 'P',
        Role::King => 'K',
    }
}

pub fn parse_config(name: &str) -> Option<EndgameConfig> {
    let parts: Vec<&str> = name.split('v').collect();
    if parts.len() != 2 {
        return None;
    }
    let left = parts[0];
    let right = parts[1];

    if !left.starts_with('K') || !right.starts_with('K') {
        return None;
    }

    let left_pieces: Vec<char> = left[1..].chars().collect();
    let right_pieces: Vec<char> = right[1..].chars().collect();

    if left_pieces.len() == 2 && right_pieces.is_empty() {
        let r1 = char_to_role(left_pieces[0])?;
        let r2 = char_to_role(left_pieces[1])?;
        return Some(EndgameConfig::ThreeVsOne { role1: r1, role2: r2 });
    }

    if left_pieces.len() == 1 && right_pieces.len() == 1 {
        let w_role = char_to_role(left_pieces[0])?;
        let b_role = char_to_role(right_pieces[0])?;
        return Some(EndgameConfig::TwoVsTwo { w_role, b_role });
    }

    if left_pieces.len() == 2 && right_pieces.len() == 1 {
        let w_role1 = char_to_role(left_pieces[0])?;
        let w_role2 = char_to_role(left_pieces[1])?;
        let b_role = char_to_role(right_pieces[0])?;
        return Some(EndgameConfig::ThreeVsTwo { w_role1, w_role2, b_role });
    }

    if left_pieces.len() == 3 && right_pieces.is_empty() {
        let mut roles = [
            char_to_role(left_pieces[0])?,
            char_to_role(left_pieces[1])?,
            char_to_role(left_pieces[2])?,
        ];
        roles.sort_by(|a, b| role_order(*b).cmp(&role_order(*a)));
        return Some(EndgameConfig::FourVsOne {
            w_role1: roles[0],
            w_role2: roles[1],
            w_role3: roles[2],
        });
    }

    None
}

#[inline(always)]
pub fn encode_state(turn: Color, wk: Square, bk: Square, p1: Square, p2: Square) -> usize {
    ((turn.is_black() as usize) << 24)
        | ((wk as usize) << 18)
        | ((bk as usize) << 12)
        | ((p1 as usize) << 6)
        | (p2 as usize)
}

#[inline(always)]
pub fn encode_three_vs_two(turn: Color, wk: Square, bk: Square, w1: Square, w2: Square, b1: Square) -> usize {
    ((turn.is_black() as usize) << 30)
        | ((wk as usize) << 24)
        | ((bk as usize) << 18)
        | ((w1 as usize) << 12)
        | ((w2 as usize) << 6)
        | (b1 as usize)
}

#[inline(always)]
pub fn encode_four_vs_one(turn: Color, wk: Square, bk: Square, w1: Square, w2: Square, w3: Square) -> usize {
    ((turn.is_black() as usize) << 30)
        | ((wk as usize) << 24)
        | ((bk as usize) << 18)
        | ((w1 as usize) << 12)
        | ((w2 as usize) << 6)
        | (w3 as usize)
}

#[inline(always)]
pub fn encode_three_piece(turn: Color, wk: Square, bk: Square, p: Square) -> usize {
    ((turn.is_black() as usize) << 18)
        | ((wk as usize) << 12)
        | ((bk as usize) << 6)
        | (p as usize)
}

pub struct MmapTable {
    _file: File,
    mmap: memmap2::Mmap,
}

impl MmapTable {
    pub fn open(path: &std::path::Path) -> Option<Self> {
        let file = File::open(path).ok()?;
        let mmap = unsafe { memmap2::MmapOptions::new().map(&file).ok()? };
        if mmap.len() < 32 + TOTAL_STATES_5P || &mmap[0..4] != b"ATBD" {
            return None;
        }
        Some(Self { _file: file, mmap })
    }

    #[inline(always)]
    pub fn get(&self, idx: usize) -> i8 {
        self.mmap[32 + idx] as i8
    }
}

pub fn find_table_path(name: &str) -> Option<PathBuf> {
    let filename = format!("{}.atbd", name);
    let candidates = [
        get_out_dir().join(&filename),
        PathBuf::from("data/tablebases/atomic").join(&filename),
        PathBuf::from("../../data/tablebases/atomic").join(&filename),
        PathBuf::from(r"G:\My Drive\Chess\tablebases\atomic").join(&filename),
        PathBuf::from(r"G:\My Drive\Chess\tablebases").join(&filename),
    ];
    for p in candidates {
        if p.exists() {
            return Some(p);
        }
    }
    None
}

fn load_three_piece_table(name: &str) -> Option<Vec<i8>> {
    if name == "KQvK" {
        const KQVK_BYTES: &[u8] = include_bytes!("KQvK.atbd");
        if &KQVK_BYTES[0..4] == b"ATBD" && KQVK_BYTES.len() >= 32 + (1 << 19) {
            let payload = &KQVK_BYTES[32..32 + (1 << 19)];
            return Some(unsafe {
                std::slice::from_raw_parts(payload.as_ptr() as *const i8, payload.len()).to_vec()
            });
        }
    }
    if name == "KPvK" {
        const KPVK_BYTES: &[u8] = include_bytes!("KPvK.atbd");
        if &KPVK_BYTES[0..4] == b"ATBD" && KPVK_BYTES.len() >= 32 + (1 << 19) {
            let payload = &KPVK_BYTES[32..32 + (1 << 19)];
            return Some(unsafe {
                std::slice::from_raw_parts(payload.as_ptr() as *const i8, payload.len()).to_vec()
            });
        }
    }

    if let Some(path) = find_table_path(name) {
        if let Ok(mut file) = File::open(&path) {
            let mut header = [0u8; 32];
            if file.read_exact(&mut header).is_ok() && &header[0..4] == b"ATBD" {
                let mut buffer = vec![0u8; 1 << 19];
                if file.read_exact(&mut buffer).is_ok() {
                    return Some(unsafe { std::mem::transmute::<Vec<u8>, Vec<i8>>(buffer) });
                }
            }
        }
    }
    None
}

pub fn role_order(r: Role) -> u8 {
    match r {
        Role::Queen => 5,
        Role::Rook => 4,
        Role::Bishop => 3,
        Role::Knight => 2,
        Role::Pawn => 1,
        _ => 0,
    }
}

pub fn canonical_5p_name(w_r1: Role, w_r2: Role, b_r: Role) -> String {
    let (r1, r2) = if role_order(w_r1) >= role_order(w_r2) {
        (w_r1, w_r2)
    } else {
        (w_r2, w_r1)
    };
    format!("K{}{}vK{}", role_to_char(r1), role_to_char(r2), role_to_char(b_r))
}

pub fn canonical_4v1_name(w_r1: Role, w_r2: Role, w_r3: Role) -> String {
    let mut roles = [w_r1, w_r2, w_r3];
    roles.sort_by(|a, b| role_order(*b).cmp(&role_order(*a)));
    format!(
        "K{}{}{}vK",
        role_to_char(roles[0]),
        role_to_char(roles[1]),
        role_to_char(roles[2])
    )
}

pub fn get_4v1_parent_names(w_role1: Role, w_role2: Role, w_role3: Role) -> Vec<String> {
    let promo_roles = [Role::Queen, Role::Rook, Role::Bishop, Role::Knight];
    let mut names = Vec::new();
    let mut push_unique = |s: String| {
        if !names.contains(&s) {
            names.push(s);
        }
    };

    if w_role1 == Role::Pawn {
        for &pr in &promo_roles {
            push_unique(canonical_4v1_name(pr, w_role2, w_role3));
        }
    }
    if w_role2 == Role::Pawn {
        for &pr in &promo_roles {
            push_unique(canonical_4v1_name(w_role1, pr, w_role3));
        }
    }
    if w_role3 == Role::Pawn {
        for &pr in &promo_roles {
            push_unique(canonical_4v1_name(w_role1, w_role2, pr));
        }
    }

    names
}

pub fn get_5p_parent_names(w_role1: Role, w_role2: Role, b_role: Role) -> Vec<String> {
    let promo_roles = [Role::Queen, Role::Rook, Role::Bishop, Role::Knight];
    let mut names = Vec::new();
    let mut push_unique = |s: String| {
        if !names.contains(&s) {
            names.push(s);
        }
    };

    if w_role1 == Role::Pawn {
        for &pr in &promo_roles {
            push_unique(canonical_5p_name(pr, w_role2, b_role));
        }
    }
    if w_role2 == Role::Pawn && w_role1 != Role::Pawn {
        for &pr in &promo_roles {
            push_unique(canonical_5p_name(w_role1, pr, b_role));
        }
    }
    if b_role == Role::Pawn {
        for &pr in &promo_roles {
            push_unique(canonical_5p_name(w_role1, w_role2, pr));
        }
    }

    names
}

fn load_table_file(name: &str) -> Option<Vec<i8>> {
    let out_dir = get_out_dir();
    let path = out_dir.join(format!("{}.atbd", name));
    if !path.exists() {
        return None;
    }
    let mut file = File::open(&path).ok()?;
    let mut header = [0u8; 32];
    file.read_exact(&mut header).ok()?;
    if &header[0..4] != b"ATBD" {
        return None;
    }
    let mut buffer = vec![0u8; TOTAL_STATES];
    file.read_exact(&mut buffer).ok()?;
    Some(unsafe { std::mem::transmute::<Vec<u8>, Vec<i8>>(buffer) })
}

fn probe_promoted_state(parent_tables: &HashMap<String, Vec<i8>>, pos: &Atomic) -> i8 {
    let wk = pos.board().king_of(Color::White).unwrap();
    let bk = pos.board().king_of(Color::Black).unwrap();

    let mut w_pieces = Vec::new();
    let mut b_pieces = Vec::new();

    for sq in pos.board().by_color(Color::White) {
        if let Some(piece) = pos.board().piece_at(sq) {
            if piece.role != Role::King {
                w_pieces.push((sq, piece.role));
            }
        }
    }
    for sq in pos.board().by_color(Color::Black) {
        if let Some(piece) = pos.board().piece_at(sq) {
            if piece.role != Role::King {
                b_pieces.push((sq, piece.role));
            }
        }
    }

    let role_order = |r: Role| match r {
        Role::Queen => 4,
        Role::Rook => 3,
        Role::Bishop => 2,
        Role::Knight => 1,
        _ => 0,
    };

    // 3 vs 1
    if b_pieces.is_empty() && w_pieces.len() == 2 {
        let (s1, r1) = w_pieces[0];
        let (s2, r2) = w_pieces[1];

        if r1 == r2 {
            let name = format!("K{}{}{}vK", role_to_char(r1), role_to_char(r2), "");
            if let Some(table) = parent_tables.get(&name) {
                let idx = encode_state(pos.turn(), wk, bk, s1, s2);
                return table[idx];
            } else {
                return DRAW;
            }
        } else {
            let ((hp_sq, hp_r), (lp_sq, lp_r)) = if role_order(r1) >= role_order(r2) {
                ((s1, r1), (s2, r2))
            } else {
                ((s2, r2), (s1, r1))
            };
            let name = format!("K{}{}{}vK", role_to_char(hp_r), role_to_char(lp_r), "");
            if let Some(table) = parent_tables.get(&name) {
                let idx = encode_state(pos.turn(), wk, bk, hp_sq, lp_sq);
                return table[idx];
            } else {
                return DRAW;
            }
        }
    }

    // 2 vs 2
    if w_pieces.len() == 1 && b_pieces.len() == 1 {
        let (ws, wr) = w_pieces[0];
        let (bs, br) = b_pieces[0];

        let direct_name = format!("K{}vK{}", role_to_char(wr), role_to_char(br));
        if let Some(table) = parent_tables.get(&direct_name) {
            let idx = encode_state(pos.turn(), wk, bk, ws, bs);
            return table[idx];
        }

        let mirror_name = format!("K{}vK{}", role_to_char(br), role_to_char(wr));
        if let Some(table) = parent_tables.get(&mirror_name) {
            let mir_turn = !pos.turn();
            let mir_wk = Square::new((bk as u32) ^ 56);
            let mir_bk = Square::new((wk as u32) ^ 56);
            let mir_w = Square::new((bs as u32) ^ 56);
            let mir_b = Square::new((ws as u32) ^ 56);
            let idx = encode_state(mir_turn, mir_wk, mir_bk, mir_w, mir_b);
            return table[idx];
        }

        // Fallback if parent table is not loaded: check if opponent has an immediate win
        for opp_m in pos.legal_moves() {
            if let Ok(after_opp) = pos.clone().play(&opp_m) {
                if after_opp.is_game_over() {
                    if let Some(outcome) = after_opp.outcome() {
                        if outcome.winner() == Some(pos.turn()) {
                            return 1; // Opponent has an immediate win!
                        }
                    }
                }
            }
        }
        return DRAW;
    }

    DRAW
}

pub fn solve_table(name: &str, max_hours: f64, checkpoint_dir: PathBuf, resume: bool) {
    let config = match parse_config(name) {
        Some(c) => c,
        None => {
            eprintln!("Invalid table name: {}", name);
            return;
        }
    };

    match config {
        EndgameConfig::ThreeVsOne { .. } | EndgameConfig::TwoVsTwo { .. } => solve_four_piece(name, config),
        EndgameConfig::ThreeVsTwo { w_role1, w_role2, b_role } => solve_three_vs_two(name, w_role1, w_role2, b_role, max_hours, checkpoint_dir, resume),
        EndgameConfig::FourVsOne { w_role1, w_role2, w_role3 } => solve_four_vs_one(name, w_role1, w_role2, w_role3, max_hours, checkpoint_dir, resume),
    }
}

pub fn solve_four_piece(name: &str, config: EndgameConfig) {
    println!("==================================================");
    println!("Generating Atomic DTW Tablebase for {} (4-piece)...", name);
    let t0 = Instant::now();

    // Preload required parent tables for promotions if this table has pawns
    let mut parent_tables: HashMap<String, Vec<i8>> = HashMap::new();
    let has_pawn = match config {
        EndgameConfig::ThreeVsOne { role1, role2 } => role1 == Role::Pawn || role2 == Role::Pawn,
        EndgameConfig::TwoVsTwo { w_role, b_role } => w_role == Role::Pawn || b_role == Role::Pawn,
        _ => unreachable!(),
    };

    if has_pawn {
        println!("Preloading parent tablebases for pawn promotions...");
        let needed_names = match config {
            EndgameConfig::ThreeVsOne { role1, role2 } => {
                if role1 == Role::Pawn && role2 == Role::Pawn {
                    vec!["KQPvK", "KRPvK", "KBPvK", "KNPvK"]
                } else {
                    vec![
                        "KQQvK", "KQRvK", "KQBvK", "KQNvK",
                        "KRRvK", "KRBvK", "KRNvK",
                        "KBBvK", "KBNvK", "KNNvK",
                    ]
                }
            }
            EndgameConfig::TwoVsTwo { w_role, b_role } => {
                if w_role == Role::Pawn && b_role == Role::Pawn {
                    vec![
                        "KQvKP", "KRvKP", "KBvKP", "KNvKP",
                        "KQvKQ", "KQvKR", "KQvKB", "KQvKN",
                        "KRvKR", "KRvKB", "KRvKN",
                        "KBvKB", "KBvKN", "KNvKN",
                    ]
                } else {
                    vec![
                        "KQvKQ", "KQvKR", "KQvKB", "KQvKN",
                        "KRvKR", "KRvKB", "KRvKN",
                        "KBvKB", "KBvKN", "KNvKN",
                    ]
                }
            }
            _ => unreachable!(),
        };

        for t_name in needed_names {
            if let Some(tb) = load_table_file(t_name) {
                println!("  Loaded parent {}.atbd", t_name);
                parent_tables.insert(t_name.to_string(), tb);
            } else {
                eprintln!("  WARNING: parent {}.atbd not found on disk!", t_name);
            }
        }
    }

    println!("Allocating CSR graph and retrograde arrays (32 MB direct indexing)...");
    let mut dtw = vec![ILLEGAL; TOTAL_STATES];
    let mut degrees = vec![0u16; TOTAL_STATES];
    let mut max_loss_dtw = vec![0u8; TOTAL_STATES];
    let mut is_legal = vec![false; TOTAL_STATES];
    let mut can_draw = vec![false; TOTAL_STATES];
    let mut external_wins = vec![255u8; TOTAL_STATES];

    let pred_counts: Vec<AtomicU32> = (0..TOTAL_STATES).map(|_| AtomicU32::new(0)).collect();

    println!("Step 1: Enumerating legal states and counting incoming edges (parallel across {} chunks)...", NUM_CHUNKS);
    let t_step1 = Instant::now();

    let dtw_chunks: Vec<&mut [i8]> = dtw.chunks_exact_mut(CHUNK_SIZE).collect();
    let degrees_chunks: Vec<&mut [u16]> = degrees.chunks_exact_mut(CHUNK_SIZE).collect();
    let is_legal_chunks: Vec<&mut [bool]> = is_legal.chunks_exact_mut(CHUNK_SIZE).collect();
    let can_draw_chunks: Vec<&mut [bool]> = can_draw.chunks_exact_mut(CHUNK_SIZE).collect();
    let ext_wins_chunks: Vec<&mut [u8]> = external_wins.chunks_exact_mut(CHUNK_SIZE).collect();
    let max_loss_chunks: Vec<&mut [u8]> = max_loss_dtw.chunks_exact_mut(CHUNK_SIZE).collect();

    let chunk_data: Vec<_> = dtw_chunks
        .into_iter()
        .zip(degrees_chunks)
        .zip(is_legal_chunks)
        .zip(can_draw_chunks)
        .zip(ext_wins_chunks)
        .zip(max_loss_chunks)
        .enumerate()
        .collect();

    let parent_tables_ref = &parent_tables;

    let local_results: Vec<(Vec<u32>, Vec<(u32, u8)>, Vec<(u32, u8)>, usize, usize, usize)> = chunk_data
        .into_par_iter()
        .map(|(chunk_id, (((((c_dtw, c_degrees), c_is_legal), c_can_draw), c_ext_wins), c_max_loss))| {
            let turn = if chunk_id < 64 { Color::White } else { Color::Black };
            let wk = Square::new((chunk_id % 64) as u32);
            let wk_idx = wk as usize;

            let mut imm_wins_vec = Vec::new();
            let mut ext_wins_vec = Vec::new();
            let mut ext_losses_vec = Vec::new();
            let mut v_count = 0usize;
            let mut imm_wins = 0usize;
            let mut term_losses = 0usize;

            for bk_idx in 0..64 {
                if wk_idx == bk_idx { continue; }
                let bk = Square::new(bk_idx as u32);

                for p1_idx in 0..64 {
                    if p1_idx == wk_idx || p1_idx == bk_idx { continue; }
                    let p1 = Square::new(p1_idx as u32);

                    for p2_idx in 0..64 {
                        if p2_idx == wk_idx || p2_idx == bk_idx || p2_idx == p1_idx { continue; }
                        let p2 = Square::new(p2_idx as u32);

                        // Validate pawn square ranks (ranks 2 to 7)
                        match config {
                            EndgameConfig::ThreeVsOne { role1, role2 } => {
                                if role1 == Role::Pawn && (p1.rank() == Rank::First || p1.rank() == Rank::Eighth) { continue; }
                                if role2 == Role::Pawn && (p2.rank() == Rank::First || p2.rank() == Rank::Eighth) { continue; }
                            }
                            EndgameConfig::TwoVsTwo { w_role, b_role } => {
                                if w_role == Role::Pawn && (p1.rank() == Rank::First || p1.rank() == Rank::Eighth) { continue; }
                                if b_role == Role::Pawn && (p2.rank() == Rank::First || p2.rank() == Rank::Eighth) { continue; }
                            }
                            _ => unreachable!(),
                        }

                        let local_idx = (bk_idx << 12) | (p1_idx << 6) | p2_idx;
                        let global_idx = (chunk_id << 18) | local_idx;

                        let mut board = Board::empty();
                        board.set_piece_at(wk, Piece { color: Color::White, role: Role::King });
                        board.set_piece_at(bk, Piece { color: Color::Black, role: Role::King });

                        match config {
                            EndgameConfig::ThreeVsOne { role1, role2 } => {
                                board.set_piece_at(p1, Piece { color: Color::White, role: role1 });
                                board.set_piece_at(p2, Piece { color: Color::White, role: role2 });
                            }
                            EndgameConfig::TwoVsTwo { w_role, b_role } => {
                                board.set_piece_at(p1, Piece { color: Color::White, role: w_role });
                                board.set_piece_at(p2, Piece { color: Color::Black, role: b_role });
                            }
                            _ => unreachable!(),
                        }

                        let mut setup = Setup::empty();
                        setup.board = board;
                        setup.turn = turn;

                        let pos = match Atomic::from_setup(setup, CastlingMode::Standard) {
                            Ok(p) => p,
                            Err(_) => continue,
                        };

                        c_is_legal[local_idx] = true;
                        v_count += 1;

                        if pos.is_game_over() {
                            if let Some(outcome) = pos.outcome() {
                                if let Some(winner) = outcome.winner() {
                                    if winner != turn {
                                        c_dtw[local_idx] = -1; // checkmate
                                        term_losses += 1;
                                    }
                                } else {
                                    c_dtw[local_idx] = DRAW;
                                }
                            }
                            continue;
                        }

                        let legal_moves = pos.legal_moves();

                        // 1. Check for immediate win FIRST before counting any edges
                        let mut has_imm_win = false;
                        for m in &legal_moves {
                            if let Ok(next) = pos.clone().play(m) {
                                if next.is_game_over() {
                                    if let Some(outcome) = next.outcome() {
                                        if outcome.winner() == Some(turn) {
                                            has_imm_win = true;
                                            break;
                                        }
                                    }
                                }
                            }
                        }

                        if has_imm_win {
                            c_dtw[local_idx] = 1;
                            imm_wins_vec.push(global_idx as u32);
                            imm_wins += 1;
                            continue;
                        }

                        // 2. Count internal edges and external win/draw/loss moves
                        let mut has_draw = false;
                        let mut best_ext_win = 255u8;
                        let mut best_ext_loss = 0u8;

                        for m in &legal_moves {
                            let next = pos.clone().play(m).expect("legal move");
                            if next.is_game_over() {
                                if let Some(outcome) = next.outcome() {
                                    if outcome.winner().is_none() {
                                        has_draw = true;
                                    }
                                }
                                continue;
                            }

                            // If this was a pawn promotion (any promotion role Q, R, B, N), lookup in parent tables
                            if m.promotion().is_some() {
                                let val = probe_promoted_state(parent_tables_ref, &next);
                                if val < 0 && val != ILLEGAL {
                                    let cand_w = if val == -1 { 1 } else { val.unsigned_abs() + 1 };
                                    if cand_w < best_ext_win {
                                        best_ext_win = cand_w;
                                    }
                                } else if val > 0 {
                                    let cand_l = (val as u8) + 1;
                                    if cand_l > best_ext_loss {
                                        best_ext_loss = cand_l;
                                    }
                                } else if val == DRAW {
                                    has_draw = true;
                                }
                                continue;
                            }

                            let c_wk = next.board().king_of(Color::White);
                            let c_bk = next.board().king_of(Color::Black);

                            match config {
                                EndgameConfig::ThreeVsOne { role1, role2 } => {
                                    let mut p1_found = None;
                                    let mut p2_found = None;

                                    if role1 == role2 {
                                        let pieces = next.board().by_color(Color::White) & next.board().by_role(role1);
                                        if pieces.count() == 2 {
                                            let mut iter = pieces.into_iter();
                                            p1_found = iter.next();
                                            p2_found = iter.next();
                                        }
                                    } else {
                                        let pieces1 = next.board().by_color(Color::White) & next.board().by_role(role1);
                                        let pieces2 = next.board().by_color(Color::White) & next.board().by_role(role2);
                                        if pieces1.count() == 1 && pieces2.count() == 1 {
                                            p1_found = pieces1.first();
                                            p2_found = pieces2.first();
                                        }
                                    }

                                    if let (Some(cwk), Some(cbk), Some(cp1), Some(cp2)) = (c_wk, c_bk, p1_found, p2_found) {
                                        let child_idx = encode_state(next.turn(), cwk, cbk, cp1, cp2);
                                        pred_counts[child_idx].fetch_add(1, Ordering::Relaxed);
                                        c_degrees[local_idx] += 1;
                                    }
                                }
                                EndgameConfig::TwoVsTwo { w_role, b_role } => {
                                    let c_w = next.board().by_color(Color::White) & next.board().by_role(w_role);
                                    let c_b = next.board().by_color(Color::Black) & next.board().by_role(b_role);

                                    if let (Some(cwk), Some(cbk)) = (c_wk, c_bk) {
                                        if c_w.count() == 1 && c_b.count() == 1 {
                                            let cp1 = c_w.first().unwrap();
                                            let cp2 = c_b.first().unwrap();
                                            let child_idx = encode_state(next.turn(), cwk, cbk, cp1, cp2);
                                            pred_counts[child_idx].fetch_add(1, Ordering::Relaxed);
                                            c_degrees[local_idx] += 1;
                                        } else if c_w.is_empty() && c_b.is_empty() {
                                            has_draw = true;
                                        }
                                    }
                                }
                                _ => unreachable!(),
                            }
                        }

                        if best_ext_loss > 0 {
                            c_max_loss[local_idx] = best_ext_loss;
                        }

                        if best_ext_win < 255 {
                            c_ext_wins[local_idx] = best_ext_win;
                            ext_wins_vec.push((global_idx as u32, best_ext_win));
                        } else if c_degrees[local_idx] == 0 && !has_draw && best_ext_loss > 0 && best_ext_loss <= 127 {
                            c_dtw[local_idx] = -(best_ext_loss as i8);
                            ext_losses_vec.push((global_idx as u32, best_ext_loss));
                            term_losses += 1;
                        }

                        if has_draw {
                            c_can_draw[local_idx] = true;
                        }
                    }
                }
            }

            (imm_wins_vec, ext_wins_vec, ext_losses_vec, v_count, imm_wins, term_losses)
        })
        .collect();

    let mut buckets: Vec<Vec<(u32, bool)>> = vec![Vec::new(); 128];
    let mut valid_count = 0usize;
    let mut immediate_wins = 0usize;
    let mut terminal_losses = 0usize;

    for (imm_vec, ext_vec, ext_loss_vec, vc, iw, tl) in local_results {
        for idx in imm_vec {
            buckets[1].push((idx, true));
        }
        for (idx, win_dist) in ext_vec {
            buckets[win_dist as usize].push((idx, true));
        }
        for (idx, loss_dist) in ext_loss_vec {
            buckets[loss_dist as usize].push((idx, false));
        }
        valid_count += vc;
        immediate_wins += iw;
        terminal_losses += tl;
    }

    let total_edges: usize = pred_counts.iter().map(|c| c.load(Ordering::Relaxed) as usize).sum();
    println!(
        "Pass 1 completed in {:?}: {} legal states, {} internal edges ({} imm wins, {} term losses)",
        t_step1.elapsed(),
        valid_count,
        total_edges,
        immediate_wins,
        terminal_losses
    );

    println!("Constructing CSR predecessor arrays ({} MB)...", (total_edges * 4 + TOTAL_STATES * 4) / (1024 * 1024));
    let mut row_ptrs = vec![0u32; TOTAL_STATES + 1];
    let mut running_sum = 0u32;
    for i in 0..TOTAL_STATES {
        row_ptrs[i] = running_sum;
        running_sum += pred_counts[i].load(Ordering::Relaxed);
    }
    row_ptrs[TOTAL_STATES] = running_sum;

    let curr_offsets: Vec<AtomicU32> = row_ptrs[0..TOTAL_STATES].iter().map(|&p| AtomicU32::new(p)).collect();
    let col_indices_atomic: Vec<AtomicU32> = (0..total_edges).map(|_| AtomicU32::new(0)).collect();

    println!("Pass 2: Populating CSR predecessor edges (parallel across {} chunks)...", NUM_CHUNKS);
    let t_pass2 = Instant::now();

    let is_legal_ref = &is_legal;
    let dtw_ref = &dtw;
    let curr_offsets_ref = &curr_offsets;
    let col_indices_ref = &col_indices_atomic;

    (0..NUM_CHUNKS).into_par_iter().for_each(|chunk_id| {
        let turn = if chunk_id < 64 { Color::White } else { Color::Black };
        let wk = Square::new((chunk_id % 64) as u32);
        let wk_idx = wk as usize;

        for bk_idx in 0..64 {
            if wk_idx == bk_idx { continue; }
            let bk = Square::new(bk_idx as u32);

            for p1_idx in 0..64 {
                if p1_idx == wk_idx || p1_idx == bk_idx { continue; }
                let p1 = Square::new(p1_idx as u32);

                for p2_idx in 0..64 {
                    if p2_idx == wk_idx || p2_idx == bk_idx || p2_idx == p1_idx { continue; }
                    let p2 = Square::new(p2_idx as u32);

                    let global_idx = (chunk_id << 18) | (bk_idx << 12) | (p1_idx << 6) | p2_idx;
                    if !is_legal_ref[global_idx] || dtw_ref[global_idx] == 1 || dtw_ref[global_idx] == -1 {
                        continue;
                    }

                    let mut board = Board::empty();
                    board.set_piece_at(wk, Piece { color: Color::White, role: Role::King });
                    board.set_piece_at(bk, Piece { color: Color::Black, role: Role::King });

                    match config {
                        EndgameConfig::ThreeVsOne { role1, role2 } => {
                            board.set_piece_at(p1, Piece { color: Color::White, role: role1 });
                            board.set_piece_at(p2, Piece { color: Color::White, role: role2 });
                        }
                        EndgameConfig::TwoVsTwo { w_role, b_role } => {
                            board.set_piece_at(p1, Piece { color: Color::White, role: w_role });
                            board.set_piece_at(p2, Piece { color: Color::Black, role: b_role });
                        }
                        _ => unreachable!(),
                    }

                    let mut setup = Setup::empty();
                    setup.board = board;
                    setup.turn = turn;

                    let pos = match Atomic::from_setup(setup, CastlingMode::Standard) {
                        Ok(p) => p,
                        Err(_) => continue,
                    };

                    for m in pos.legal_moves() {
                        let next = match pos.clone().play(&m) {
                            Ok(n) => n,
                            Err(_) => continue,
                        };
                        if next.is_game_over() {
                            continue;
                        }
                        if m.promotion().is_some() {
                            continue;
                        }
                        let c_wk = next.board().king_of(Color::White);
                        let c_bk = next.board().king_of(Color::Black);

                        match config {
                            EndgameConfig::ThreeVsOne { role1, role2 } => {
                                let mut p1_found = None;
                                let mut p2_found = None;

                                if role1 == role2 {
                                    let pieces = next.board().by_color(Color::White) & next.board().by_role(role1);
                                    if pieces.count() == 2 {
                                        let mut iter = pieces.into_iter();
                                        p1_found = iter.next();
                                        p2_found = iter.next();
                                    }
                                } else {
                                    let pieces1 = next.board().by_color(Color::White) & next.board().by_role(role1);
                                    let pieces2 = next.board().by_color(Color::White) & next.board().by_role(role2);
                                    if pieces1.count() == 1 && pieces2.count() == 1 {
                                        p1_found = pieces1.first();
                                        p2_found = pieces2.first();
                                    }
                                }

                                if let (Some(cwk), Some(cbk), Some(cp1), Some(cp2)) = (c_wk, c_bk, p1_found, p2_found) {
                                    let child_idx = encode_state(next.turn(), cwk, cbk, cp1, cp2);
                                    let offset = curr_offsets_ref[child_idx].fetch_add(1, Ordering::Relaxed);
                                    col_indices_ref[offset as usize].store(global_idx as u32, Ordering::Relaxed);
                                }
                            }
                            EndgameConfig::TwoVsTwo { w_role, b_role } => {
                                let c_w = next.board().by_color(Color::White) & next.board().by_role(w_role);
                                let c_b = next.board().by_color(Color::Black) & next.board().by_role(b_role);

                                if let (Some(cwk), Some(cbk)) = (c_wk, c_bk) {
                                    if c_w.count() == 1 && c_b.count() == 1 {
                                        let cp1 = c_w.first().unwrap();
                                        let cp2 = c_b.first().unwrap();
                                        let child_idx = encode_state(next.turn(), cwk, cbk, cp1, cp2);
                                        let offset = curr_offsets_ref[child_idx].fetch_add(1, Ordering::Relaxed);
                                        col_indices_ref[offset as usize].store(global_idx as u32, Ordering::Relaxed);
                                    }
                                }
                            }
                            _ => unreachable!(),
                        }
                    }
                }
            }
        }
    });

    println!("CSR construction completed in {:?}", t_pass2.elapsed());

    // Verify CSR integrity: exact offset match across all states
    for i in 0..TOTAL_STATES {
        let expected = row_ptrs[i + 1];
        let actual = curr_offsets[i].load(Ordering::Relaxed);
        assert_eq!(
            expected, actual,
            "CSR offset mismatch at state {}: expected {}, got {}",
            i, expected, actual
        );
    }
    println!("CSR integrity verified: all {} edges perfectly mapped.", total_edges);

    let col_indices: Vec<u32> = col_indices_atomic.into_iter().map(|a| a.load(Ordering::Relaxed)).collect();

    println!("Step 2: Retrograde BFS propagation on CSR graph...");
    let t_bfs = Instant::now();

    let mut wins_count = immediate_wins;
    let mut losses_count = terminal_losses;
    let mut max_dtw = 1u8;
    let mut visited = vec![false; TOTAL_STATES];

    for dist in 1..127usize {
        while let Some((curr_idx_u32, is_win)) = buckets[dist].pop() {
            let curr_idx = curr_idx_u32 as usize;

            if visited[curr_idx] {
                continue;
            }
            visited[curr_idx] = true;

            if is_win {
                if dtw[curr_idx] == ILLEGAL || dtw[curr_idx] == DRAW {
                    dtw[curr_idx] = dist as i8;
                    wins_count += 1;
                }
            }

            if (dist as u8) > max_dtw {
                max_dtw = dist as u8;
            }

            let start = row_ptrs[curr_idx] as usize;
            let end = row_ptrs[curr_idx + 1] as usize;

            for edge_idx in start..end {
                let p_idx_u32 = col_indices[edge_idx];
                let p_idx = p_idx_u32 as usize;

                if dtw[p_idx] != ILLEGAL && dtw[p_idx] != DRAW {
                    continue;
                }

                if !is_win {
                    let win_dist = (dist + 1) as u8;
                    if win_dist <= 127 {
                        dtw[p_idx] = win_dist as i8;
                        buckets[win_dist as usize].push((p_idx_u32, true));
                        wins_count += 1;
                    }
                } else {
                    if degrees[p_idx] > 0 {
                        degrees[p_idx] -= 1;
                        let loss_cand = (dist + 1) as u8;
                        if loss_cand > max_loss_dtw[p_idx] {
                            max_loss_dtw[p_idx] = loss_cand;
                        }

                        if degrees[p_idx] == 0 && !can_draw[p_idx] && external_wins[p_idx] == 255 {
                            let loss_dist = max_loss_dtw[p_idx];
                            if loss_dist <= 127 {
                                dtw[p_idx] = -(loss_dist as i8);
                                buckets[loss_dist as usize].push((p_idx_u32, false));
                                losses_count += 1;
                            }
                        }
                    }
                }
            }
        }
    }

    println!("Retrograde BFS completed in {:?}", t_bfs.elapsed());

    let mut draw_count = 0usize;
    for idx in 0..TOTAL_STATES {
        if is_legal[idx] {
            if dtw[idx] == ILLEGAL {
                dtw[idx] = DRAW;
                draw_count += 1;
            } else if dtw[idx] == DRAW {
                draw_count += 1;
            }
        }
    }

    let elapsed = t0.elapsed();
    println!("--------------------------------------------------");
    println!("Finished {} in {:?}", name, elapsed);
    println!("  Total legal states: {}", valid_count);
    println!("  Wins:   {} ({:.1}%)", wins_count, (wins_count as f64 / valid_count as f64) * 100.0);
    println!("  Losses: {} ({:.1}%)", losses_count, (losses_count as f64 / valid_count as f64) * 100.0);
    println!("  Draws:  {} ({:.1}%)", draw_count, (draw_count as f64 / valid_count as f64) * 100.0);
    println!("  Max DTW: {} plies ({} full moves)", max_dtw, (max_dtw + 1) / 2);

    let out_dir = get_out_dir();
    fs::create_dir_all(&out_dir).expect("create output directory");
    let out_path = out_dir.join(format!("{}.atbd", name));
    let mut file = File::create(&out_path).expect("create .atbd file");

    let mut header = [0u8; 32];
    header[0..4].copy_from_slice(b"ATBD");
    header[4] = 1; // version
    header[5] = 4; // 4-piece marker

    file.write_all(&header).expect("write header");
    let byte_slice: &[u8] = unsafe {
        std::slice::from_raw_parts(dtw.as_ptr() as *const u8, dtw.len())
    };
    file.write_all(byte_slice).expect("write dtw bytes");
    println!("Saved {} ({} bytes)", out_path.display(), header.len() + dtw.len());
}

const CHECKPOINT_MAGIC: &[u8; 4] = b"ATBC";
const CHECKPOINT_VERSION: u32 = 1;

fn save_checkpoint(
    name: &str,
    iteration: u32,
    total_wins: usize,
    total_losses: usize,
    total_valid: u32,
    unresolved: &[u32],
    dtw: &[AtomicI8],
    checkpoint_dir: &PathBuf,
) {
    let t0 = Instant::now();
    let cp_path = checkpoint_dir.join(format!("{}.checkpoint.bin", name));
    let tmp_path = checkpoint_dir.join(format!("{}.checkpoint.tmp", name));

    println!("Saving checkpoint to {:?}...", cp_path);
    let mut file = match File::create(&tmp_path) {
        Ok(f) => f,
        Err(e) => {
            eprintln!("Failed to create checkpoint file {:?}: {}", tmp_path, e);
            return;
        }
    };

    let mut header = [0u8; 64];
    header[0..4].copy_from_slice(CHECKPOINT_MAGIC);
    header[4..8].copy_from_slice(&CHECKPOINT_VERSION.to_le_bytes());
    header[8..12].copy_from_slice(&iteration.to_le_bytes());
    header[12..20].copy_from_slice(&(total_wins as u64).to_le_bytes());
    header[20..28].copy_from_slice(&(total_losses as u64).to_le_bytes());
    header[28..36].copy_from_slice(&(total_valid as u64).to_le_bytes());
    header[36..44].copy_from_slice(&(unresolved.len() as u64).to_le_bytes());

    if let Err(e) = file.write_all(&header) {
        eprintln!("Failed to write checkpoint header: {}", e);
        return;
    }

    let unresolved_bytes: &[u8] = unsafe {
        std::slice::from_raw_parts(unresolved.as_ptr() as *const u8, unresolved.len() * 4)
    };
    if let Err(e) = file.write_all(unresolved_bytes) {
        eprintln!("Failed to write unresolved states: {}", e);
        return;
    }

    let dtw_bytes: &[u8] = unsafe {
        std::slice::from_raw_parts(dtw.as_ptr() as *const u8, dtw.len())
    };
    if let Err(e) = file.write_all(dtw_bytes) {
        eprintln!("Failed to write dtw buffer: {}", e);
        return;
    }

    if let Err(e) = file.flush() {
        eprintln!("Failed to flush checkpoint: {}", e);
        return;
    }
    drop(file);

    if let Err(e) = fs::rename(&tmp_path, &cp_path) {
        eprintln!("Failed to rename checkpoint: {}", e);
        return;
    }

    println!("Checkpoint saved in {:?} (iteration {}, {} unresolved)", t0.elapsed(), iteration, unresolved.len());
}

fn load_checkpoint(
    name: &str,
    checkpoint_dir: &PathBuf,
    expected_total_states: usize,
) -> Option<(u32, usize, usize, u32, Vec<u32>, Vec<i8>)> {
    let cp_path = checkpoint_dir.join(format!("{}.checkpoint.bin", name));
    if !cp_path.exists() {
        return None;
    }

    println!("Loading checkpoint from {:?}...", cp_path);
    let t0 = Instant::now();
    let mut file = match File::open(&cp_path) {
        Ok(f) => f,
        Err(e) => {
            eprintln!("Failed to open checkpoint {:?}: {}", cp_path, e);
            return None;
        }
    };

    let mut header = [0u8; 64];
    if let Err(e) = file.read_exact(&mut header) {
        eprintln!("Failed to read checkpoint header: {}", e);
        return None;
    }

    if &header[0..4] != CHECKPOINT_MAGIC {
        eprintln!("Invalid checkpoint magic bytes: {:?}", &header[0..4]);
        return None;
    }

    let version = u32::from_le_bytes(header[4..8].try_into().unwrap());
    if version != CHECKPOINT_VERSION {
        eprintln!("Unsupported checkpoint version: {}", version);
        return None;
    }

    let iteration = u32::from_le_bytes(header[8..12].try_into().unwrap());
    let total_wins = u64::from_le_bytes(header[12..20].try_into().unwrap()) as usize;
    let total_losses = u64::from_le_bytes(header[20..28].try_into().unwrap()) as usize;
    let total_valid = u64::from_le_bytes(header[28..36].try_into().unwrap()) as u32;
    let num_unresolved = u64::from_le_bytes(header[36..44].try_into().unwrap()) as usize;

    println!("Checkpoint header: iteration={}, wins={}, losses={}, valid={}, unresolved={}",
        iteration, total_wins, total_losses, total_valid, num_unresolved);

    let mut unresolved: Vec<u32> = vec![0u32; num_unresolved];
    let unresolved_bytes: &mut [u8] = unsafe {
        std::slice::from_raw_parts_mut(unresolved.as_mut_ptr() as *mut u8, num_unresolved * 4)
    };
    if let Err(e) = file.read_exact(unresolved_bytes) {
        eprintln!("Failed to read unresolved states: {}", e);
        return None;
    }

    let mut dtw: Vec<i8> = vec![0i8; expected_total_states];
    let dtw_bytes: &mut [u8] = unsafe {
        std::slice::from_raw_parts_mut(dtw.as_mut_ptr() as *mut u8, expected_total_states)
    };
    if let Err(e) = file.read_exact(dtw_bytes) {
        eprintln!("Failed to read dtw buffer: {}", e);
        return None;
    }

    println!("Checkpoint loaded in {:?}! Resuming from iteration {}...", t0.elapsed(), iteration + 1);
    Some((iteration, total_wins, total_losses, total_valid, unresolved, dtw))
}

fn remove_checkpoint(name: &str, checkpoint_dir: &PathBuf) {
    let cp_path = checkpoint_dir.join(format!("{}.checkpoint.bin", name));
    if cp_path.exists() {
        let _ = fs::remove_file(cp_path);
    }
}

pub fn solve_three_vs_two(
    name: &str,
    w1_role: Role,
    w2_role: Role,
    b_role: Role,
    max_hours: f64,
    checkpoint_dir: PathBuf,
    resume: bool,
) {
    println!("==================================================");
    println!("Generating Atomic DTW Tablebase for {} (5-piece 3v2)...", name);
    let t0 = Instant::now();

    let identical_w_roles = w1_role == w2_role;

    // Preload 3-piece tables if available (for captures)
    let mut parent_3p_tables: HashMap<String, Vec<i8>> = HashMap::new();
    if let Some(tb) = load_three_piece_table("KQvK") {
        println!("Loaded KQvK 3-piece sub-table for capture evaluations.");
        parent_3p_tables.insert("KQvK".to_string(), tb);
    }
    if let Some(tb) = load_three_piece_table("KPvK") {
        println!("Loaded KPvK 3-piece sub-table for capture evaluations.");
        parent_3p_tables.insert("KPvK".to_string(), tb);
    }

    // Preload 5-piece parent tables for pawn promotions (Q, R, B, N for White and/or Black)
    let mut parent_5p_tables: HashMap<String, MmapTable> = HashMap::new();
    for p_name in get_5p_parent_names(w1_role, w2_role, b_role) {
        println!("Checking for 5-piece parent table: {}.atbd...", p_name);
        if let Some(p_path) = find_table_path(&p_name) {
            println!("  Memory-mapping parent table: {:?}", p_path);
            if let Some(mmap) = MmapTable::open(&p_path) {
                parent_5p_tables.insert(p_name, mmap);
            }
        } else {
            eprintln!("  WARNING: parent {}.atbd not found on disk!", p_name);
        }
    }

    let (iteration_start, mut total_wins, mut total_losses, total_valid_count, mut unresolved, dtw) =
        if resume {
            if let Some((iter, wins, losses, valid, unres, loaded_dtw)) =
                load_checkpoint(name, &checkpoint_dir, TOTAL_STATES_5P)
            {
                (iter + 1, wins, losses, valid, unres, loaded_dtw)
            } else {
                (1, 0, 0, 0, Vec::new(), Vec::new())
            }
        } else {
            (1, 0, 0, 0, Vec::new(), Vec::new())
        };

    let (dtw, total_valid_count) = if unresolved.is_empty() && iteration_start == 1 {
        println!("Allocating 5-piece direct-indexed array (2.14 GB)...");
        let dtw: Vec<i8> = vec![ILLEGAL; TOTAL_STATES_5P];
        let dtw_atomic: &[AtomicI8] = unsafe {
            std::slice::from_raw_parts(dtw.as_ptr() as *const AtomicI8, TOTAL_STATES_5P)
        };

        println!("Pass 1: Enumerating legal states and identifying immediate wins (128 chunks)...");
        let t_pass1 = Instant::now();
        let total_valid = AtomicU32::new(0);
        let total_imm_wins = AtomicU32::new(0);
        let total_term_losses = AtomicU32::new(0);
        let done_chunks = AtomicUsize::new(0);

        let chunk_unresolved_lists: Vec<Vec<u32>> = (0..NUM_CHUNKS_5P)
            .into_par_iter()
            .map(|chunk_id| {
                let turn = if chunk_id < 64 { Color::White } else { Color::Black };
                let wk_idx = chunk_id % 64;
                let wk = Square::new(wk_idx as u32);

                let mut chunk_valid = 0u32;
                let mut chunk_wins = 0u32;
                let mut chunk_losses = 0u32;
                let mut chunk_unresolved = Vec::new();

                for bk_idx in 0..64 {
                    if wk_idx == bk_idx { continue; }
                    let bk = Square::new(bk_idx as u32);

                    for w1_idx in 0..64 {
                        if w1_idx == wk_idx || w1_idx == bk_idx { continue; }
                        let w1 = Square::new(w1_idx as u32);

                        for w2_idx in 0..64 {
                            if w2_idx == wk_idx || w2_idx == bk_idx || w2_idx == w1_idx { continue; }
                            if identical_w_roles && w1_idx > w2_idx { continue; }
                            let w2 = Square::new(w2_idx as u32);

                            for b1_idx in 0..64 {
                                if b1_idx == wk_idx || b1_idx == bk_idx || b1_idx == w1_idx || b1_idx == w2_idx { continue; }
                                let b1 = Square::new(b1_idx as u32);

                                if w1_role == Role::Pawn && (w1.rank() == Rank::First || w1.rank() == Rank::Eighth) { continue; }
                                if w2_role == Role::Pawn && (w2.rank() == Rank::First || w2.rank() == Rank::Eighth) { continue; }
                                if b_role == Role::Pawn && (b1.rank() == Rank::First || b1.rank() == Rank::Eighth) { continue; }

                                let mut board = Board::empty();
                                board.set_piece_at(wk, Piece { color: Color::White, role: Role::King });
                                board.set_piece_at(bk, Piece { color: Color::Black, role: Role::King });
                                board.set_piece_at(w1, Piece { color: Color::White, role: w1_role });
                                board.set_piece_at(w2, Piece { color: Color::White, role: w2_role });
                                board.set_piece_at(b1, Piece { color: Color::Black, role: b_role });

                                let mut setup = Setup::empty();
                                setup.board = board;
                                setup.turn = turn;

                                let pos = match Atomic::from_setup(setup, CastlingMode::Standard) {
                                    Ok(p) => p,
                                    Err(_) => continue,
                                };

                                let local_idx = (bk_idx << 18) | (w1_idx << 12) | (w2_idx << 6) | b1_idx;
                                let global_idx = (chunk_id << 24) | local_idx;

                                let mirror_global_idx = if identical_w_roles {
                                    let mir_local = (bk_idx << 18) | (w2_idx << 12) | (w1_idx << 6) | b1_idx;
                                    Some((chunk_id << 24) | mir_local)
                                } else {
                                    None
                                };

                                let multiplier = if identical_w_roles && w1_idx != w2_idx { 2 } else { 1 };
                                chunk_valid += multiplier;

                                if pos.is_game_over() {
                                    if let Some(outcome) = pos.outcome() {
                                        match outcome.winner() {
                                            Some(winner) => {
                                                if winner == turn {
                                                    dtw_atomic[global_idx].store(1, Ordering::Relaxed);
                                                    if let Some(mir) = mirror_global_idx {
                                                        dtw_atomic[mir].store(1, Ordering::Relaxed);
                                                    }
                                                    chunk_wins += multiplier;
                                                } else {
                                                    dtw_atomic[global_idx].store(-1, Ordering::Relaxed);
                                                    if let Some(mir) = mirror_global_idx {
                                                        dtw_atomic[mir].store(-1, Ordering::Relaxed);
                                                    }
                                                    chunk_losses += multiplier;
                                                }
                                            }
                                            None => {
                                                dtw_atomic[global_idx].store(DRAW, Ordering::Relaxed);
                                                if let Some(mir) = mirror_global_idx {
                                                    dtw_atomic[mir].store(DRAW, Ordering::Relaxed);
                                                }
                                            }
                                        }
                                    }
                                    continue;
                                }

                                let legal_moves = pos.legal_moves();
                                let opp_king = if turn == Color::White { bk } else { wk };
                                let own_king = if turn == Color::White { wk } else { bk };
                                let mut has_imm_win = false;

                                for m in &legal_moves {
                                    let to = m.to();
                                    if m.is_capture() {
                                        if to.distance(opp_king) <= 1 && to.distance(own_king) > 1 {
                                            has_imm_win = true;
                                            break;
                                        }
                                    }
                                }

                                if !has_imm_win && own_king.distance(opp_king) > 1 {
                                    for m in &legal_moves {
                                        if !m.is_capture() {
                                            let to = m.to();
                                            let df = (to.file() as i8 - opp_king.file() as i8).abs();
                                            let dr = (to.rank() as i8 - opp_king.rank() as i8).abs();
                                            let eff_role = m.promotion().unwrap_or(m.role());
                                            let direct_check = match eff_role {
                                                Role::Rook => to.rank() == opp_king.rank() || to.file() == opp_king.file(),
                                                Role::Bishop => df == dr,
                                                Role::Queen => to.rank() == opp_king.rank() || to.file() == opp_king.file() || df == dr,
                                                Role::Knight => (df == 1 && dr == 2) || (df == 2 && dr == 1),
                                                Role::Pawn => df == 1 && dr == 1,
                                                Role::King => false,
                                            };
                                            let discovered_check = if let Some(from) = m.from() {
                                                let fdf = (from.file() as i8 - opp_king.file() as i8).abs();
                                                let fdr = (from.rank() as i8 - opp_king.rank() as i8).abs();
                                                fdf == 0 || fdr == 0 || fdf == fdr
                                            } else {
                                                false
                                            };
                                            if direct_check || discovered_check {
                                                let mut next = pos.clone();
                                                next.play_unchecked(m);
                                                if next.is_game_over() && next.outcome().unwrap().winner() == Some(turn) {
                                                    has_imm_win = true;
                                                    break;
                                                }
                                            }
                                        }
                                    }
                                }

                                if has_imm_win {
                                    dtw_atomic[global_idx].store(1, Ordering::Relaxed);
                                    if let Some(mir) = mirror_global_idx {
                                        dtw_atomic[mir].store(1, Ordering::Relaxed);
                                    }
                                    chunk_wins += multiplier;
                                } else {
                                    dtw_atomic[global_idx].store(DRAW, Ordering::Relaxed);
                                    if let Some(mir) = mirror_global_idx {
                                        dtw_atomic[mir].store(DRAW, Ordering::Relaxed);
                                    }
                                    chunk_unresolved.push(global_idx as u32);
                                }
                            }
                        }
                    }
                }

                total_valid.fetch_add(chunk_valid, Ordering::Relaxed);
                total_imm_wins.fetch_add(chunk_wins, Ordering::Relaxed);
                total_term_losses.fetch_add(chunk_losses, Ordering::Relaxed);

                let done = done_chunks.fetch_add(1, Ordering::Relaxed) + 1;
                if done % 16 == 0 || done == NUM_CHUNKS_5P {
                    println!("  Pass 1 progress: {}/{} chunks completed in {:?}", done, NUM_CHUNKS_5P, t_pass1.elapsed());
                    std::io::stdout().flush().unwrap();
                }

                chunk_unresolved
            })
            .collect();

        unresolved = chunk_unresolved_lists.into_par_iter().flatten().collect();
        total_wins = total_imm_wins.load(Ordering::Relaxed) as usize;
        total_losses = total_term_losses.load(Ordering::Relaxed) as usize;
        let valid_count = total_valid.load(Ordering::Relaxed);

        println!(
            "Pass 1 finished in {:?}: {} legal states ({} imm wins, {} term losses, {} active unresolved states ({:.1} MB))",
            t_pass1.elapsed(),
            valid_count,
            total_wins,
            total_losses,
            unresolved.len(),
            (unresolved.len() * 4) as f64 / (1024.0 * 1024.0)
        );
        std::io::stdout().flush().unwrap();
        (dtw, valid_count)
    } else {
        (dtw, total_valid_count)
    };

    let dtw_atomic: &[AtomicI8] = unsafe {
        std::slice::from_raw_parts(dtw.as_ptr() as *const AtomicI8, TOTAL_STATES_5P)
    };

    println!("Pass 2: Level-by-level retrograde propagation...");
    std::io::stdout().flush().unwrap();
    let t_pass2 = Instant::now();
    let mut max_dtw = 1u8;
    let parent_3p_ref = &parent_3p_tables;
    let parent_5p_ref = &parent_5p_tables;

    for iteration in iteration_start..=120 {
        let t_iter = Instant::now();
        let iter_wins = AtomicU32::new(0);
        let iter_losses = AtomicU32::new(0);

        unresolved.par_iter().for_each(|&global_idx_u32| {
            let global_idx = global_idx_u32 as usize;
            let chunk_id = global_idx >> 24;
            let turn = if chunk_id < 64 { Color::White } else { Color::Black };
            let wk_idx = chunk_id % 64;
            let wk = Square::new(wk_idx as u32);

            let local_idx = global_idx & 0x00FF_FFFF;
            let bk_idx = (local_idx >> 18) & 0x3F;
            let w1_idx = (local_idx >> 12) & 0x3F;
            let w2_idx = (local_idx >> 6) & 0x3F;
            let b1_idx = local_idx & 0x3F;

            let bk = Square::new(bk_idx as u32);
            let w1 = Square::new(w1_idx as u32);
            let w2 = Square::new(w2_idx as u32);
            let b1 = Square::new(b1_idx as u32);

            let mut board = Board::empty();
            board.set_piece_at(wk, Piece { color: Color::White, role: Role::King });
            board.set_piece_at(bk, Piece { color: Color::Black, role: Role::King });
            board.set_piece_at(w1, Piece { color: Color::White, role: w1_role });
            board.set_piece_at(w2, Piece { color: Color::White, role: w2_role });
            board.set_piece_at(b1, Piece { color: Color::Black, role: b_role });

            let mut setup = Setup::empty();
            setup.board = board;
            setup.turn = turn;

            let pos = match Atomic::from_setup(setup, CastlingMode::Standard) {
                Ok(p) => p,
                Err(_) => return,
            };

            let legal_moves = pos.legal_moves();
            if legal_moves.is_empty() {
                return;
            }

            let opp_king = if turn == Color::White { bk } else { wk };
            let own_king = if turn == Color::White { wk } else { bk };
            let opp_turn = turn.other();

            let mut min_win: u8 = 255;
            let mut max_loss: u8 = 0;
            let mut all_moves_lose = true;
            let mut has_unresolved = false;

            for m in &legal_moves {
                let to = m.to();
                let from = match m.from() {
                    Some(f) => f,
                    None => continue,
                };

                if m.is_capture() {
                    let opp_king_explodes = opp_king.distance(to) <= 1;
                    let own_king_explodes = own_king.distance(to) <= 1;
                    if opp_king_explodes && !own_king_explodes {
                        min_win = 1;
                        break;
                    } else if own_king_explodes {
                        continue;
                    } else {
                        // Neither king exploded.
                        // In Atomic chess, both the capturing piece and target piece explode,
                        // along with all non-pawns within distance <= 1 of `to`.
                        // Bystander pawns (`from != sq && to != sq && role == Role::Pawn`) are immune to explosions!
                        let w1_survives = from != w1 && to != w1 && (w1_role == Role::Pawn || w1.distance(to) > 1);
                        let w2_survives = from != w2 && to != w2 && (w2_role == Role::Pawn || w2.distance(to) > 1);

                        // Black had only b1, which always explodes (it was either capturer or target).
                        // Black is always left with a bare King.
                        let child_val: i8 = if w1_survives && !w2_survives {
                            if w1_role == Role::Queen {
                                parent_3p_ref.get("KQvK").map(|t| t[encode_three_piece(opp_turn, wk, bk, w1)]).unwrap_or(0)
                            } else if w1_role == Role::Pawn {
                                parent_3p_ref.get("KPvK").map(|t| t[encode_three_piece(opp_turn, wk, bk, w1)]).unwrap_or(0)
                            } else {
                                0 // <= 1 minor/rook vs bare king is theoretical draw in Atomic chess
                            }
                        } else if w2_survives && !w1_survives {
                            if w2_role == Role::Queen {
                                parent_3p_ref.get("KQvK").map(|t| t[encode_three_piece(opp_turn, wk, bk, w2)]).unwrap_or(0)
                            } else if w2_role == Role::Pawn {
                                parent_3p_ref.get("KPvK").map(|t| t[encode_three_piece(opp_turn, wk, bk, w2)]).unwrap_or(0)
                            } else {
                                0
                            }
                        } else {
                            0 // Bare king vs bare king is a draw
                        };

                        if child_val < 0 && child_val != ILLEGAL {
                            let win_dist = if child_val == -1 { 1 } else { child_val.unsigned_abs() + 1 };
                            if win_dist <= (iteration + 1) as u8 {
                                min_win = min_win.min(win_dist);
                            }
                            all_moves_lose = false;
                        } else if child_val > 0 {
                            let loss_dist = (child_val as u8) + 1;
                            max_loss = max_loss.max(loss_dist);
                        } else {
                            all_moves_lose = false;
                        }
                    }
                } else if let Some(promo_role) = m.promotion() {
                    // Non-capturing promotion (Queen, Rook, Bishop, or Knight) for White or Black
                    let child_val: i8 = if turn == Color::White {
                        let (other_sq, other_role) = if from == w1 {
                            (w2, w2_role)
                        } else {
                            (w1, w1_role)
                        };
                        let (p_name, p_w1, p_w2) = if promo_role == other_role {
                            let (s1, s2) = if to <= other_sq { (to, other_sq) } else { (other_sq, to) };
                            (canonical_5p_name(promo_role, other_role, b_role), s1, s2)
                        } else if role_order(promo_role) > role_order(other_role) {
                            (canonical_5p_name(promo_role, other_role, b_role), to, other_sq)
                        } else {
                            (canonical_5p_name(other_role, promo_role, b_role), other_sq, to)
                        };
                        if let Some(parent) = parent_5p_ref.get(&p_name) {
                            let idx = encode_three_vs_two(Color::Black, wk, bk, p_w1, p_w2, b1);
                            parent.get(idx)
                        } else {
                            0
                        }
                    } else {
                        let p_name = canonical_5p_name(w1_role, w2_role, promo_role);
                        if let Some(parent) = parent_5p_ref.get(&p_name) {
                            let idx = encode_three_vs_two(Color::White, wk, bk, w1, w2, to);
                            parent.get(idx)
                        } else {
                            0
                        }
                    };

                    if child_val < 0 && child_val != ILLEGAL {
                        let win_dist = if child_val == -1 { 1 } else { child_val.unsigned_abs() + 1 };
                        if win_dist <= (iteration + 1) as u8 {
                            min_win = min_win.min(win_dist);
                        }
                        all_moves_lose = false;
                    } else if child_val > 0 {
                        let loss_dist = (child_val as u8) + 1;
                        max_loss = max_loss.max(loss_dist);
                    } else {
                        all_moves_lose = false;
                    }
                } else {
                    let c_wk = if from == wk { to } else { wk };
                    let c_bk = if from == bk { to } else { bk };
                    let c_w1 = if from == w1 { to } else { w1 };
                    let c_w2 = if from == w2 { to } else { w2 };
                    let c_b1 = if from == b1 { to } else { b1 };

                    let child_idx = encode_three_vs_two(opp_turn, c_wk, c_bk, c_w1, c_w2, c_b1);
                    let child_val = dtw_atomic[child_idx].load(Ordering::Relaxed);

                    if child_val < 0 && child_val != ILLEGAL {
                        let win_dist = if child_val == -1 { 1 } else { child_val.unsigned_abs() + 1 };
                        if win_dist <= (iteration + 1) as u8 {
                            min_win = min_win.min(win_dist);
                        }
                        all_moves_lose = false;
                    } else if child_val > 0 {
                        let loss_dist = (child_val as u8) + 1;
                        max_loss = max_loss.max(loss_dist);
                    } else {
                        all_moves_lose = false;
                        has_unresolved = true;
                    }
                }
            }

            let mirror_global_idx = if identical_w_roles {
                let mir_local = (bk_idx << 18) | (w2_idx << 12) | (w1_idx << 6) | b1_idx;
                Some((chunk_id << 24) | mir_local)
            } else {
                None
            };

            let multiplier = if identical_w_roles && w1_idx != w2_idx { 2 } else { 1 };

            if min_win <= (iteration + 1) as u8 {
                dtw_atomic[global_idx].store(min_win as i8, Ordering::Relaxed);
                if let Some(mir) = mirror_global_idx {
                    dtw_atomic[mir].store(min_win as i8, Ordering::Relaxed);
                }
                iter_wins.fetch_add(multiplier, Ordering::Relaxed);
            } else if all_moves_lose && !has_unresolved && max_loss > 0 && max_loss <= 127 {
                dtw_atomic[global_idx].store(-(max_loss as i8), Ordering::Relaxed);
                if let Some(mir) = mirror_global_idx {
                    dtw_atomic[mir].store(-(max_loss as i8), Ordering::Relaxed);
                }
                iter_losses.fetch_add(multiplier, Ordering::Relaxed);
            }
        });

        let new_w = iter_wins.load(Ordering::Relaxed) as usize;
        let new_l = iter_losses.load(Ordering::Relaxed) as usize;
        total_wins += new_w;
        total_losses += new_l;

        if new_w == 0 && new_l == 0 {
            println!("Retrograde propagation converged in {} iterations!", iteration);
            std::io::stdout().flush().unwrap();
            remove_checkpoint(name, &checkpoint_dir);
            break;
        }

        unresolved.retain(|&idx| dtw_atomic[idx as usize].load(Ordering::Relaxed) == DRAW);

        println!(
            "  Iteration {}: +{} wins, +{} losses ({} remaining) in {:?}",
            iteration, new_w, new_l, unresolved.len(), t_iter.elapsed()
        );
        std::io::stdout().flush().unwrap();

        // Check if max runtime exceeded
        if max_hours > 0.0 && t0.elapsed().as_secs_f64() >= max_hours * 3600.0 {
            println!(
                "Reached maximum runtime limit ({:.2} hours). Saving checkpoint at iteration {}...",
                max_hours, iteration
            );
            save_checkpoint(
                name,
                iteration,
                total_wins,
                total_losses,
                total_valid_count,
                &unresolved,
                dtw_atomic,
                &checkpoint_dir,
            );
            println!("Checkpoint saved. Exiting with status 10 for workflow continuation.");
            std::process::exit(10);
        }
    }

    println!("Retrograde propagation completed in {:?}", t_pass2.elapsed());

    let mut draw_count = 0usize;
    for idx in 0..TOTAL_STATES_5P {
        let v = dtw_atomic[idx].load(Ordering::Relaxed);
        if v == DRAW {
            draw_count += 1;
        } else if v > 0 && (v as u8) > max_dtw {
            max_dtw = v as u8;
        }
    }

    let elapsed = t0.elapsed();
    println!("--------------------------------------------------");
    println!("Finished {} in {:?}", name, elapsed);
    println!("  Wins:   {} ({:.1}%)", total_wins, (total_wins as f64 / total_valid_count as f64) * 100.0);
    println!("  Losses: {} ({:.1}%)", total_losses, (total_losses as f64 / total_valid_count as f64) * 100.0);
    println!("  Draws:  {} ({:.1}%)", draw_count, (draw_count as f64 / total_valid_count as f64) * 100.0);
    println!("  Max DTW: {} plies ({} full moves)", max_dtw, (max_dtw + 1) / 2);

    let out_dir = get_out_dir();
    fs::create_dir_all(&out_dir).expect("create output directory");
    let out_path = out_dir.join(format!("{}.atbd", name));
    let mut file = File::create(&out_path).expect("create .atbd file");

    let mut header = [0u8; 32];
    header[0..4].copy_from_slice(b"ATBD");
    header[4] = 1; // version
    header[5] = 5; // 5-piece marker

    file.write_all(&header).expect("write header");
    let byte_slice: &[u8] = unsafe {
        std::slice::from_raw_parts(dtw.as_ptr() as *const u8, dtw.len())
    };
    file.write_all(byte_slice).expect("write dtw bytes");
    println!("Saved {} ({} bytes)", out_path.display(), header.len() + dtw.len());

    remove_checkpoint(name, &checkpoint_dir);
}

#[inline(always)]
fn store_4v1_symmetries(
    dtw_atomic: &[AtomicI8],
    chunk_id: usize,
    bk_idx: usize,
    w1_idx: usize,
    w2_idx: usize,
    w3_idx: usize,
    eq12: bool,
    eq23: bool,
    val: i8,
) {
    let base = (chunk_id << 24) | (bk_idx << 18);
    if eq12 && eq23 {
        let perms = [
            (w1_idx, w2_idx, w3_idx),
            (w1_idx, w3_idx, w2_idx),
            (w2_idx, w1_idx, w3_idx),
            (w2_idx, w3_idx, w1_idx),
            (w3_idx, w1_idx, w2_idx),
            (w3_idx, w2_idx, w1_idx),
        ];
        for (a, b, c) in perms {
            dtw_atomic[base | (a << 12) | (b << 6) | c].store(val, Ordering::Relaxed);
        }
    } else if eq12 {
        dtw_atomic[base | (w1_idx << 12) | (w2_idx << 6) | w3_idx].store(val, Ordering::Relaxed);
        dtw_atomic[base | (w2_idx << 12) | (w1_idx << 6) | w3_idx].store(val, Ordering::Relaxed);
    } else if eq23 {
        dtw_atomic[base | (w1_idx << 12) | (w2_idx << 6) | w3_idx].store(val, Ordering::Relaxed);
        dtw_atomic[base | (w1_idx << 12) | (w3_idx << 6) | w2_idx].store(val, Ordering::Relaxed);
    } else {
        dtw_atomic[base | (w1_idx << 12) | (w2_idx << 6) | w3_idx].store(val, Ordering::Relaxed);
    }
}

pub fn solve_four_vs_one(
    name: &str,
    w1_role: Role,
    w2_role: Role,
    w3_role: Role,
    max_hours: f64,
    checkpoint_dir: PathBuf,
    resume: bool,
) {
    println!("==================================================");
    println!("Generating Atomic DTW Tablebase for {} (5-piece 4v1)...", name);
    let t0 = Instant::now();

    let eq12 = w1_role == w2_role;
    let eq23 = w2_role == w3_role;
    let sym_multiplier: u32 = if eq12 && eq23 { 6 } else if eq12 || eq23 { 2 } else { 1 };

    // Preload 5-piece 4v1 parent tables for pawn promotions (Q, R, B, N for White).
    // Captures are impossible in Atomic 4v1 because Black has only a naked king and kings cannot capture.
    let mut parent_5p_tables: HashMap<String, MmapTable> = HashMap::new();
    for p_name in get_4v1_parent_names(w1_role, w2_role, w3_role) {
        println!("Checking for 5-piece parent table: {}.atbd...", p_name);
        if let Some(p_path) = find_table_path(&p_name) {
            println!("  Memory-mapping parent table: {:?}", p_path);
            if let Some(mmap) = MmapTable::open(&p_path) {
                parent_5p_tables.insert(p_name, mmap);
            }
        } else {
            eprintln!("  WARNING: parent {}.atbd not found on disk!", p_name);
        }
    }

    let (iteration_start, mut total_wins, mut total_losses, total_valid_count, mut unresolved, dtw) =
        if resume {
            if let Some((iter, wins, losses, valid, unres, loaded_dtw)) =
                load_checkpoint(name, &checkpoint_dir, TOTAL_STATES_5P)
            {
                (iter + 1, wins, losses, valid, unres, loaded_dtw)
            } else {
                (1, 0, 0, 0, Vec::new(), Vec::new())
            }
        } else {
            (1, 0, 0, 0, Vec::new(), Vec::new())
        };

    let (dtw, total_valid_count) = if unresolved.is_empty() && iteration_start == 1 {
        println!("Allocating 5-piece direct-indexed array (2.14 GB)...");
        let dtw: Vec<i8> = vec![ILLEGAL; TOTAL_STATES_5P];
        let dtw_atomic: &[AtomicI8] = unsafe {
            std::slice::from_raw_parts(dtw.as_ptr() as *const AtomicI8, TOTAL_STATES_5P)
        };

        println!("Pass 1: Enumerating legal states and identifying immediate checkmates (128 chunks)...");
        let t_pass1 = Instant::now();
        let total_valid = AtomicU32::new(0);
        let total_imm_wins = AtomicU32::new(0);
        let total_term_losses = AtomicU32::new(0);
        let done_chunks = AtomicUsize::new(0);

        let chunk_unresolved_lists: Vec<Vec<u32>> = (0..NUM_CHUNKS_5P)
            .into_par_iter()
            .map(|chunk_id| {
                let turn = if chunk_id < 64 { Color::White } else { Color::Black };
                let wk_idx = chunk_id % 64;
                let wk = Square::new(wk_idx as u32);

                let mut chunk_valid = 0u32;
                let mut chunk_wins = 0u32;
                let mut chunk_losses = 0u32;
                let mut chunk_unresolved = Vec::new();

                for bk_idx in 0..64 {
                    if wk_idx == bk_idx { continue; }
                    let bk = Square::new(bk_idx as u32);

                    for w1_idx in 0..64 {
                        if w1_idx == wk_idx || w1_idx == bk_idx { continue; }
                        let w1 = Square::new(w1_idx as u32);
                        if w1_role == Role::Pawn && (w1.rank() == Rank::First || w1.rank() == Rank::Eighth) { continue; }

                        for w2_idx in 0..64 {
                            if w2_idx == wk_idx || w2_idx == bk_idx || w2_idx == w1_idx { continue; }
                            if eq12 && w1_idx > w2_idx { continue; }
                            let w2 = Square::new(w2_idx as u32);
                            if w2_role == Role::Pawn && (w2.rank() == Rank::First || w2.rank() == Rank::Eighth) { continue; }

                            for w3_idx in 0..64 {
                                if w3_idx == wk_idx || w3_idx == bk_idx || w3_idx == w1_idx || w3_idx == w2_idx { continue; }
                                if eq23 && w2_idx > w3_idx { continue; }
                                let w3 = Square::new(w3_idx as u32);
                                if w3_role == Role::Pawn && (w3.rank() == Rank::First || w3.rank() == Rank::Eighth) { continue; }

                                let mut board = Board::empty();
                                board.set_piece_at(wk, Piece { color: Color::White, role: Role::King });
                                board.set_piece_at(bk, Piece { color: Color::Black, role: Role::King });
                                board.set_piece_at(w1, Piece { color: Color::White, role: w1_role });
                                board.set_piece_at(w2, Piece { color: Color::White, role: w2_role });
                                board.set_piece_at(w3, Piece { color: Color::White, role: w3_role });

                                let mut setup = Setup::empty();
                                setup.board = board;
                                setup.turn = turn;

                                let pos = match Atomic::from_setup(setup, CastlingMode::Standard) {
                                    Ok(p) => p,
                                    Err(_) => continue,
                                };

                                let local_idx = (bk_idx << 18) | (w1_idx << 12) | (w2_idx << 6) | w3_idx;
                                let global_idx = (chunk_id << 24) | local_idx;

                                chunk_valid += sym_multiplier;

                                if pos.is_game_over() {
                                    if let Some(outcome) = pos.outcome() {
                                        match outcome.winner() {
                                            Some(winner) => {
                                                if winner == turn {
                                                    store_4v1_symmetries(dtw_atomic, chunk_id, bk_idx, w1_idx, w2_idx, w3_idx, eq12, eq23, 1);
                                                    chunk_wins += sym_multiplier;
                                                } else {
                                                    store_4v1_symmetries(dtw_atomic, chunk_id, bk_idx, w1_idx, w2_idx, w3_idx, eq12, eq23, -1);
                                                    chunk_losses += sym_multiplier;
                                                }
                                            }
                                            None => {
                                                store_4v1_symmetries(dtw_atomic, chunk_id, bk_idx, w1_idx, w2_idx, w3_idx, eq12, eq23, DRAW);
                                            }
                                        }
                                    }
                                    continue;
                                }

                                let mut has_imm_win = false;
                                // Only White can deliver immediate checkmate in 4v1
                                if turn == Color::White && wk.distance(bk) > 1 {
                                    let legal_moves = pos.legal_moves();
                                    for m in &legal_moves {
                                        let to = m.to();
                                        let df = (to.file() as i8 - bk.file() as i8).abs();
                                        let dr = (to.rank() as i8 - bk.rank() as i8).abs();
                                        let eff_role = m.promotion().unwrap_or(m.role());
                                        let direct_check = match eff_role {
                                            Role::Rook => to.rank() == bk.rank() || to.file() == bk.file(),
                                            Role::Bishop => df == dr,
                                            Role::Queen => to.rank() == bk.rank() || to.file() == bk.file() || df == dr,
                                            Role::Knight => (df == 1 && dr == 2) || (df == 2 && dr == 1),
                                            Role::Pawn => df == 1 && dr == 1,
                                            Role::King => false,
                                        };
                                        let discovered_check = if let Some(from) = m.from() {
                                            let fdf = (from.file() as i8 - bk.file() as i8).abs();
                                            let fdr = (from.rank() as i8 - bk.rank() as i8).abs();
                                            fdf == 0 || fdr == 0 || fdf == fdr
                                        } else {
                                            false
                                        };
                                        if direct_check || discovered_check {
                                            let mut next = pos.clone();
                                            next.play_unchecked(m);
                                            if next.is_game_over() && next.outcome().unwrap().winner() == Some(Color::White) {
                                                has_imm_win = true;
                                                break;
                                            }
                                        }
                                    }
                                }

                                if has_imm_win {
                                    store_4v1_symmetries(dtw_atomic, chunk_id, bk_idx, w1_idx, w2_idx, w3_idx, eq12, eq23, 1);
                                    chunk_wins += sym_multiplier;
                                } else {
                                    store_4v1_symmetries(dtw_atomic, chunk_id, bk_idx, w1_idx, w2_idx, w3_idx, eq12, eq23, DRAW);
                                    chunk_unresolved.push(global_idx as u32);
                                }
                            }
                        }
                    }
                }

                total_valid.fetch_add(chunk_valid, Ordering::Relaxed);
                total_imm_wins.fetch_add(chunk_wins, Ordering::Relaxed);
                total_term_losses.fetch_add(chunk_losses, Ordering::Relaxed);

                let done = done_chunks.fetch_add(1, Ordering::Relaxed) + 1;
                if done % 16 == 0 || done == NUM_CHUNKS_5P {
                    println!("  Pass 1 progress: {}/{} chunks completed in {:?}", done, NUM_CHUNKS_5P, t_pass1.elapsed());
                    std::io::stdout().flush().unwrap();
                }

                chunk_unresolved
            })
            .collect();

        unresolved = chunk_unresolved_lists.into_par_iter().flatten().collect();
        total_wins = total_imm_wins.load(Ordering::Relaxed) as usize;
        total_losses = total_term_losses.load(Ordering::Relaxed) as usize;
        let valid_count = total_valid.load(Ordering::Relaxed);

        println!(
            "Pass 1 done in {:?}: {} valid states, {} immediate wins, {} terminal losses, {} unresolved ({}x sym).",
            t_pass1.elapsed(),
            valid_count,
            total_wins,
            total_losses,
            unresolved.len(),
            sym_multiplier
        );
        std::io::stdout().flush().unwrap();

        (dtw, valid_count)
    } else {
        (dtw, total_valid_count)
    };

    let dtw_atomic: &[AtomicI8] = unsafe {
        std::slice::from_raw_parts(dtw.as_ptr() as *const AtomicI8, TOTAL_STATES_5P)
    };

    println!("Pass 2: Retrograde propagation from iteration {}...", iteration_start);
    let t_pass2 = Instant::now();
    let mut max_dtw = 1u8;
    let parent_5p_ref = &parent_5p_tables;

    for iteration in iteration_start..=126 {
        let t_iter = Instant::now();
        let iter_wins = AtomicU32::new(0);
        let iter_losses = AtomicU32::new(0);

        unresolved.par_iter().for_each(|&global_idx_u32| {
            let global_idx = global_idx_u32 as usize;
            let chunk_id = global_idx >> 24;
            let turn = if chunk_id < 64 { Color::White } else { Color::Black };
            let wk_idx = chunk_id % 64;
            let bk_idx = (global_idx >> 18) & 63;
            let w1_idx = (global_idx >> 12) & 63;
            let w2_idx = (global_idx >> 6) & 63;
            let w3_idx = global_idx & 63;

            let wk = Square::new(wk_idx as u32);
            let bk = Square::new(bk_idx as u32);
            let w1 = Square::new(w1_idx as u32);
            let w2 = Square::new(w2_idx as u32);
            let w3 = Square::new(w3_idx as u32);

            let mut board = Board::empty();
            board.set_piece_at(wk, Piece { color: Color::White, role: Role::King });
            board.set_piece_at(bk, Piece { color: Color::Black, role: Role::King });
            board.set_piece_at(w1, Piece { color: Color::White, role: w1_role });
            board.set_piece_at(w2, Piece { color: Color::White, role: w2_role });
            board.set_piece_at(w3, Piece { color: Color::White, role: w3_role });

            let mut setup = Setup::empty();
            setup.board = board;
            setup.turn = turn;

            let pos = match Atomic::from_setup(setup, CastlingMode::Standard) {
                Ok(p) => p,
                Err(_) => return,
            };

            let legal_moves = pos.legal_moves();
            let mut min_win = 255u8;
            let mut max_loss = 0u8;
            let mut all_moves_lose = true;
            let mut has_unresolved = false;

            let opp_turn = !turn;

            for m in &legal_moves {
                let from = m.from().unwrap();
                let to = m.to();

                if let Some(promo_role) = m.promotion() {
                    let mut pieces = [
                        (if from == w1 { promo_role } else { w1_role }, if from == w1 { to } else { w1 }),
                        (if from == w2 { promo_role } else { w2_role }, if from == w2 { to } else { w2 }),
                        (if from == w3 { promo_role } else { w3_role }, if from == w3 { to } else { w3 }),
                    ];
                    pieces.sort_by(|a, b| role_order(b.0).cmp(&role_order(a.0)).then_with(|| a.1.cmp(&b.1)));
                    let p_name = canonical_4v1_name(pieces[0].0, pieces[1].0, pieces[2].0);
                    let child_val: i8 = if let Some(parent) = parent_5p_ref.get(&p_name) {
                        let idx = encode_four_vs_one(Color::Black, wk, bk, pieces[0].1, pieces[1].1, pieces[2].1);
                        parent.get(idx)
                    } else {
                        0
                    };

                    if child_val < 0 && child_val != ILLEGAL {
                        let win_dist = if child_val == -1 { 1 } else { child_val.unsigned_abs() + 1 };
                        if win_dist <= (iteration + 1) as u8 {
                            min_win = min_win.min(win_dist);
                        }
                        all_moves_lose = false;
                    } else if child_val > 0 {
                        let loss_dist = (child_val as u8) + 1;
                        max_loss = max_loss.max(loss_dist);
                    } else {
                        all_moves_lose = false;
                    }
                } else {
                    let c_wk = if from == wk { to } else { wk };
                    let c_bk = if from == bk { to } else { bk };
                    let c_w1 = if from == w1 { to } else { w1 };
                    let c_w2 = if from == w2 { to } else { w2 };
                    let c_w3 = if from == w3 { to } else { w3 };

                    let child_idx = encode_four_vs_one(opp_turn, c_wk, c_bk, c_w1, c_w2, c_w3);
                    let child_val = dtw_atomic[child_idx].load(Ordering::Relaxed);

                    if child_val < 0 && child_val != ILLEGAL {
                        let win_dist = if child_val == -1 { 1 } else { child_val.unsigned_abs() + 1 };
                        if win_dist <= (iteration + 1) as u8 {
                            min_win = min_win.min(win_dist);
                        }
                        all_moves_lose = false;
                    } else if child_val > 0 {
                        let loss_dist = (child_val as u8) + 1;
                        max_loss = max_loss.max(loss_dist);
                    } else {
                        all_moves_lose = false;
                        has_unresolved = true;
                    }
                }
            }

            if min_win <= (iteration + 1) as u8 {
                store_4v1_symmetries(dtw_atomic, chunk_id, bk_idx, w1_idx, w2_idx, w3_idx, eq12, eq23, min_win as i8);
                iter_wins.fetch_add(sym_multiplier, Ordering::Relaxed);
            } else if all_moves_lose && !has_unresolved && max_loss > 0 && max_loss <= 127 {
                store_4v1_symmetries(dtw_atomic, chunk_id, bk_idx, w1_idx, w2_idx, w3_idx, eq12, eq23, -(max_loss as i8));
                iter_losses.fetch_add(sym_multiplier, Ordering::Relaxed);
            }
        });

        let new_w = iter_wins.load(Ordering::Relaxed) as usize;
        let new_l = iter_losses.load(Ordering::Relaxed) as usize;
        total_wins += new_w;
        total_losses += new_l;

        if new_w == 0 && new_l == 0 {
            println!("Retrograde propagation converged in {} iterations!", iteration);
            std::io::stdout().flush().unwrap();
            remove_checkpoint(name, &checkpoint_dir);
            break;
        }

        unresolved.retain(|&idx| dtw_atomic[idx as usize].load(Ordering::Relaxed) == DRAW);

        println!(
            "  Iteration {}: +{} wins, +{} losses ({} remaining) in {:?}",
            iteration, new_w, new_l, unresolved.len(), t_iter.elapsed()
        );
        std::io::stdout().flush().unwrap();

        if max_hours > 0.0 && t0.elapsed().as_secs_f64() >= max_hours * 3600.0 {
            println!(
                "Reached maximum runtime limit ({:.2} hours). Saving checkpoint at iteration {}...",
                max_hours, iteration
            );
            save_checkpoint(
                name,
                iteration,
                total_wins,
                total_losses,
                total_valid_count,
                &unresolved,
                dtw_atomic,
                &checkpoint_dir,
            );
            println!("Checkpoint saved. Exiting with status 10 for workflow continuation.");
            std::process::exit(10);
        }
    }

    println!("Retrograde propagation completed in {:?}", t_pass2.elapsed());

    let mut draw_count = 0usize;
    for idx in 0..TOTAL_STATES_5P {
        let v = dtw_atomic[idx].load(Ordering::Relaxed);
        if v == DRAW {
            draw_count += 1;
        } else if v > 0 && (v as u8) > max_dtw {
            max_dtw = v as u8;
        }
    }

    let elapsed = t0.elapsed();
    println!("--------------------------------------------------");
    println!("Finished {} in {:?}", name, elapsed);
    println!("  Wins:   {} ({:.1}%)", total_wins, (total_wins as f64 / total_valid_count as f64) * 100.0);
    println!("  Losses: {} ({:.1}%)", total_losses, (total_losses as f64 / total_valid_count as f64) * 100.0);
    println!("  Draws:  {} ({:.1}%)", draw_count, (draw_count as f64 / total_valid_count as f64) * 100.0);
    println!("  Max DTW: {} plies ({} full moves)", max_dtw, (max_dtw + 1) / 2);

    let out_dir = get_out_dir();
    fs::create_dir_all(&out_dir).expect("create output directory");
    let out_path = out_dir.join(format!("{}.atbd", name));
    let mut file = File::create(&out_path).expect("create .atbd file");

    let mut header = [0u8; 32];
    header[0..4].copy_from_slice(b"ATBD");
    header[4] = 1; // version
    header[5] = 5; // 5-piece marker

    file.write_all(&header).expect("write header");
    let byte_slice: &[u8] = unsafe {
        std::slice::from_raw_parts(dtw.as_ptr() as *const u8, dtw.len())
    };
    file.write_all(byte_slice).expect("write dtw bytes");
    println!("Saved {} ({} bytes)", out_path.display(), header.len() + dtw.len());

    remove_checkpoint(name, &checkpoint_dir);
}

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.len() >= 3 && args[1] == "--parent-table" {
        let target = &args[2];
        if let Some(config) = parse_config(target) {
            match config {
                EndgameConfig::ThreeVsTwo { w_role1, w_role2, b_role } => {
                    let parents = get_5p_parent_names(w_role1, w_role2, b_role);
                    if !parents.is_empty() {
                        println!("{}", parents.join(" "));
                        return;
                    }
                }
                EndgameConfig::FourVsOne { w_role1, w_role2, w_role3 } => {
                    let parents = get_4v1_parent_names(w_role1, w_role2, w_role3);
                    if !parents.is_empty() {
                        println!("{}", parents.join(" "));
                        return;
                    }
                }
                _ => {}
            }
        }
        return;
    }

    let mut target = "KRRvKR".to_string();
    let mut max_hours = 0.0f64;
    let mut checkpoint_dir = get_out_dir();
    let mut resume = false;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--max-hours" => {
                if i + 1 < args.len() {
                    max_hours = args[i + 1].parse().unwrap_or(0.0);
                    i += 1;
                }
            }
            "--checkpoint-dir" => {
                if i + 1 < args.len() {
                    checkpoint_dir = PathBuf::from(&args[i + 1]);
                    i += 1;
                }
            }
            "--resume" => {
                resume = true;
            }
            other => {
                if !other.starts_with("--") {
                    target = other.to_string();
                }
            }
        }
        i += 1;
    }

    solve_table(&target, max_hours, checkpoint_dir, resume);
}
