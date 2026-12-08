part of chess;

class MinihouseChess extends CrazyhouseChess {
  static const String minihouseStartFen = '2bnrk/5p/6/6/P5/KRNB2[] w - - 0 1';

  MinihouseChess() : super();

  @override
  bool get isMinihouse => true;

  @override
  int get boardFiles => 6;

  @override
  int get boardRanks => 6;

  @override
  bool get allowDoubleStep => false;

  @override
  List<PieceType> get promotionPieces => const [rook, bishop, knight];

  @override
  List<PieceType> get pocketPieceTypes => const [rook, bishop, knight, pawn];

  @override
  bool get insufficientMaterial {
    for (final color in [white, black]) {
      final pocket = pockets[color];
      if (pocket != null && pocket.values.any((c) => c > 0)) {
        return false;
      }
    }
    return super.insufficientMaterial;
  }

  @override
  void reset() {
    load(minihouseStartFen);
  }

  @override
  MinihouseChess copy() {
    return MinihouseChess()
      ..board = Chess.cloneBoard(board)
      ..kings = ColorMap<int>.clone(kings)
      ..turn = turn
      ..castling = ColorMap<int>.clone(castling)
      ..epSquare = epSquare
      ..halfMoves = halfMoves
      ..moveNumber = moveNumber
      ..history = history.map(GameState.clone).toList()
      ..header = Map.from(header)
      ..pockets = pockets.map((color, map) => MapEntry(color, Map<PieceType, int>.from(map)))
      ..promoted = List<bool>.from(promoted);
  }
}
