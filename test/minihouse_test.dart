import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:retro_solve/chess/chess.dart';
import 'package:retro_solve/dataset_variant.dart';
import 'package:retro_solve/engine/engine_service.dart';
import 'package:retro_solve/engine/fairy_stockfish_service_io.dart';
import 'package:retro_solve/graph/graph_import.dart';

void main() {
  group('MinihouseChess rules', () {
    test('initial position and 6x6 dimensions', () {
      final game = MinihouseChess();
      expect(game.isMinihouse, isTrue);
      expect(game.isCrazyhouse, isTrue);
      expect(game.boardFiles, 6);
      expect(game.boardRanks, 6);
      expect(game.generateFen(), '2bnrk/5p/6/6/P5/KRNB2[] w - - 0 1');
      expect(game.generateBfen(), '2bnrk/5p/6/6/P5/KRNB2[] w - -');
    });

    test('no double-step pawn move and stays within 6x6 board', () {
      final game = MinihouseChess();
      final moves = game.generateMoves();
      final uciMoves = moves.map((m) => '${m.fromAlgebraic}${m.toAlgebraic}').toSet();

      // Pawn on a2 can move to a3, NOT a4 (doubleStep = false)
      expect(uciMoves.contains('a2a3'), isTrue);
      expect(uciMoves.contains('a2a4'), isFalse);

      // Bishop on d1 can reach f3 (on board) but never g4 or h5
      expect(uciMoves.contains('d1f3'), isTrue);
      expect(uciMoves.any((m) => m.contains('g') || m.contains('h') || m.contains('7') || m.contains('8')), isFalse);
    });

    test('pawn promotes on rank 6 to N, B, R only (no Queen)', () {
      final game = MinihouseChess();
      expect(game.load('5k/P5/6/6/6/K5[] w - - 0 1'), isTrue);

      final pawnMoves = game.generateMoves({'square': 'a5'});
      final promos = pawnMoves.map((m) => m.promotion).toSet();
      expect(promos, {rook, bishop, knight});
      expect(promos.contains(queen), isFalse);
    });

    test('captures go to pocket and drops respect 6x6 bounds and rank 1/6 pawn restriction', () {
      final game = MinihouseChess();
      expect(game.load('5k/6/6/6/6/K5[PN] w - - 0 1'), isTrue);

      final moves = game.generateMoves();
      final pawnDrops = moves
          .where((m) => (m.flags & Chess.bitsDrop) != 0 && m.piece == pawn)
          .map((m) => m.toAlgebraic)
          .toSet();
      final knightDrops = moves
          .where((m) => (m.flags & Chess.bitsDrop) != 0 && m.piece == knight)
          .map((m) => m.toAlgebraic)
          .toSet();

      // Pawns cannot drop on rank 1 or rank 6
      expect(pawnDrops.any((sq) => sq.endsWith('1') || sq.endsWith('6')), isFalse);
      // 4 middle ranks * 6 files = 24 squares
      expect(pawnDrops.length, 24);
      // Knights can drop on any of the 34 empty squares on 6x6
      expect(knightDrops.length, 34);
      expect(knightDrops.any((sq) => sq.contains('g') || sq.contains('h') || sq.endsWith('7') || sq.endsWith('8')), isFalse);

      // Perform a drop and undo it
      expect(game.move('N@c3'), isTrue);
      expect(game.get('c3')?.type, knight);
      expect(game.pockets[white]![knight], 0);
      game.undoMove();
      expect(game.get('c3'), isNull);
      expect(game.pockets[white]![knight], 1);
    });

    test('captured promoted piece returns to pocket as a pawn', () {
      final game = MinihouseChess();
      expect(game.load('1r3k/P5/6/6/6/K5[] w - - 0 1'), isTrue);
      expect(game.move('a5a6r'), isTrue);
      expect(game.move('b6a6'), isTrue);
      expect(game.pockets[black]![pawn], 1);
      expect(game.pockets[black]![rook], 0);
    });

    test('EngineCache validates 6x6 Minihouse moves and drops', () {
      const startFen = '2bnrk/5p/6/6/P5/KRNB2[] w - - 0 1';
      expect(EngineCache.isMoveColorConsistentWithFen(startFen, 'a2a3'), isTrue);
      expect(EngineCache.isMoveColorConsistentWithFen(startFen, 'f5f4'), isFalse);
      expect(EngineCache.isMoveColorConsistentWithFen(startFen, 'c3c4'), isFalse);

      const dropFen = '5k/6/6/6/6/K5[PN] w - - 0 1';
      expect(EngineCache.isMoveColorConsistentWithFen(dropFen, 'N@c3'), isTrue);
      expect(EngineCache.isMoveColorConsistentWithFen(dropFen, 'P@c3'), isTrue);
      expect(EngineCache.isMoveColorConsistentWithFen(dropFen, 'P@c6'), isFalse);
      expect(EngineCache.isMoveColorConsistentWithFen(dropFen, 'P@c1'), isFalse);
      expect(EngineCache.isMoveColorConsistentWithFen(dropFen, 'R@c3'), isFalse);
    });

    test('DatasetVariant and graph_import support minihouse', () {
      expect(DatasetVariant.minihouse.label, 'Minihouse');
      expect(DatasetVariant.minihouse.dataPath, 'data/Minihouse.txt');
      expect(uciVariantForDataset(DatasetVariant.minihouse), 'minihouse');
      expect(createGameForVariant('minihouse'), isA<MinihouseChess>());
    });

    test('FairyStockfishService starts Minihouse with NNUE and evaluates startpos', () async {
      if (!Platform.isWindows) return;
      final engine = FairyStockfishService(initialVariant: DatasetVariant.minihouse);
      await engine.start();
      try {
        expect(engine.isEngineAvailable, isTrue);
        expect(engine.isNNUE, isTrue);

        final eval = await engine.evaluatePositionSync(
          MinihouseChess.minihouseStartFen,
          depth: 6,
        );
        expect(eval, isNotNull);
        expect(eval!.candidateMove, isNotNull);

        // Verify the engine's chosen move is legal in MinihouseChess
        final game = MinihouseChess();
        expect(game.move(eval.candidateMove!), isTrue);
      } finally {
        await engine.dispose();
      }
    });
  });
}
