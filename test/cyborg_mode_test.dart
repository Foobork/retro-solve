import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:retro_solve/chess/chess.dart';
import 'package:retro_solve/dataset_variant.dart';
import 'package:retro_solve/engine/fairy_stockfish_service.dart';
import 'package:retro_solve/graph/graph.dart';
import 'package:retro_solve/retro_solve.dart';

class _NoopEngineService extends FairyStockfishService {
  final _controller = StreamController<List<EngineEvaluation>>.broadcast();

  @override
  Stream<List<EngineEvaluation>> get evaluationStream => _controller.stream;

  @override
  Future<void> start() async {}

  @override
  Future<void> startSearch(String fen) async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }
}

class _MockDepth16EngineService extends FairyStockfishService {
  final _controller = StreamController<List<EngineEvaluation>>.broadcast();
  bool _searching = false;
  Timer? _timer;
  final Map<String, int> scoresByBfen;
  final Map<String, List<String>> multiPvByBfen;
  final List<String> searchedBfens = [];

  _MockDepth16EngineService(this.scoresByBfen, {this.multiPvByBfen = const {}});

  @override
  bool get isEngineAvailable => true;

  @override
  bool get isSearching => _searching;

  @override
  Stream<List<EngineEvaluation>> get evaluationStream => _controller.stream;

  @override
  Future<void> start() async {}

  @override
  Future<void> startSearch(String fen) async {
    _searching = true;
    _timer?.cancel();
    final bfen = fen.split(' ').take(4).join(' ');
    searchedBfens.add(bfen);
    _timer = Timer(const Duration(milliseconds: 20), () {
      final cp = scoresByBfen[bfen] ?? 200;
      final pvs = multiPvByBfen[bfen];
      _searching = false;
      if (pvs != null && pvs.isNotEmpty) {
        _controller.add([
          for (int i = 0; i < pvs.length; i++)
            EngineEvaluation(
              centipawns: cp + i * 20,
              depth: 16,
              multipv: i + 1,
              candidateMove: pvs[i],
              fen: fen,
            ),
        ]);
      } else {
        _controller.add([
          EngineEvaluation(
            centipawns: cp,
            depth: 16,
            fen: fen,
          ),
        ]);
      }
    });
  }

  @override
  Future<void> dispose() async {
    _timer?.cancel();
    await _controller.close();
  }
}

void main() {
  group('Cyborg Mode (Human-in-the-Loop Mate Solver)', () {
    testWidgets('backtracks automatically when current position has attacker-win DTW', (tester) async {
      graph = Graph();
      final game = Chess();
      final rootBfen = game.bfen;
      game.move('e4');
      final afterE4 = game.bfen;
      game.move('e5');
      final afterE5 = game.bfen;

      graph.addLink(rootBfen, afterE4);
      graph.addLink(afterE4, afterE5);
      // Mark afterE5 as a proven White win with DTW=3
      graph.assign(afterE5, const PositionEval(result: GameResult.whiteWins, dtw: 3));

      final engine = _NoopEngineService();
      await tester.pumpWidget(
        RetroSolve(
          engineService: engine,
          initialVariant: DatasetVariant.standard,
          autoImportGraph: false,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state(find.byType(HomePage)) as dynamic;
      state.controller.makeMoveWithNormalNotation('e4');
      state.controller.makeMoveWithNormalNotation('e5');
      await tester.pumpAndSettle();

      // Start Cyborg Mode at afterE5 (White to move, already has DTW=3)
      // It should backtrack 1 ply to afterE4 (Black to move), then pick an unproven Black reply!
      // Pre-evaluate a6 as best Black defense so it doesn't need engine
      final temp = Chess()..load('$afterE4 0 1');
      for (final m in temp.generateMoves()) {
        final san = temp.moveToSan(m);
        temp.makeMove(m);
        final childBfen = temp.bfen;
        temp.undoMove();
        graph.addLink(afterE4, childBfen);
        if (childBfen != afterE5) {
          // Make c5 look best for Black (-50cp), others +200cp
          graph.assign(childBfen, PositionEval(cp: san == 'c5' ? -50 : 200));
        }
      }

      unawaited(state.startCyborgModeForTest(attackingColor: white));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();

      // Should have backtracked from afterE5 -> afterE4, skipped proven e5, and played top defense c5!
      final expected = Chess();
      expected.move('e4');
      expected.move('c5');
      expect(state.controller.game.bfen, expected.bfen);
      expect(state.isCyborgMode, isTrue);
      expect(state.isCyborgBusy, isFalse);
      expect(find.byKey(const ValueKey('cyborg-status-banner')), findsOneWidget);

      state.stopCyborgModeForTest();
      await tester.pumpAndSettle();
      expect(state.isCyborgMode, isFalse);
      await engine.dispose();
    });

    testWidgets('Back button in Cyborg Mode unwinds 2 plies to last human move', (tester) async {
      graph = Graph();
      final engine = _NoopEngineService();

      await tester.pumpWidget(
        RetroSolve(
          engineService: engine,
          initialVariant: DatasetVariant.standard,
          autoImportGraph: false,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state(find.byType(HomePage)) as dynamic;
      final rootBfen = state.controller.game.bfen;

      // Play 1. e4 e5 so we are on White's turn at ply 2
      state.controller.makeMoveWithNormalNotation('e4');
      state.controller.makeMoveWithNormalNotation('e5');
      await tester.pumpAndSettle();

      // Start Cyborg Mode as White (no DTW yet, so it waits for White's move)
      unawaited(state.startCyborgModeForTest(attackingColor: white));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
      expect(state.isCyborgMode, isTrue);
      expect(state.isCyborgBusy, isFalse);
      expect(state.controller.game.history.length, 2);

      // Press Back -> should unwind 2 plies past kickoff point to White's previous move (root)!
      state.backForTest();
      await tester.pumpAndSettle();

      expect(state.controller.game.bfen, rootBfen);
      expect(state.controller.game.turn, white);
      expect(state.isCyborgMode, isTrue);
      expect(state.isCyborgBusy, isFalse);

      state.stopCyborgModeForTest();
      await tester.pumpAndSettle();
      await engine.dispose();
    });

    testWidgets('human move from waiting state triggers defender response automatically', (tester) async {
      graph = Graph();
      final engine = _NoopEngineService();

      // Pre-populate all Black replies to 1. e4 so no engine is needed
      final afterE4Game = Chess();
      afterE4Game.move('e4');
      final afterE4Bfen = afterE4Game.bfen;
      for (final m in afterE4Game.generateMoves()) {
        final san = afterE4Game.moveToSan(m);
        afterE4Game.makeMove(m);
        final childBfen = afterE4Game.bfen;
        afterE4Game.undoMove();
        graph.addLink(afterE4Bfen, childBfen);
        graph.assign(childBfen, PositionEval(cp: san == 'e5' ? -100 : 150));
      }

      await tester.pumpWidget(
        RetroSolve(
          engineService: engine,
          initialVariant: DatasetVariant.standard,
          autoImportGraph: false,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state(find.byType(HomePage)) as dynamic;
      unawaited(state.startCyborgModeForTest(attackingColor: white));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();

      // Waiting for White at startpos
      expect(state.isCyborgMode, isTrue);
      expect(state.isCyborgBusy, isFalse);

      // Human plays 1. e4 -> Cyborg should automatically play top defense 1... e5!
      state.controller.makeMoveWithNormalNotation('e4');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();

      final expected = Chess();
      expected.move('e4');
      expected.move('e5');
      expect(state.controller.game.bfen, expected.bfen);
      expect(state.controller.game.turn, white);
      expect(state.isCyborgBusy, isFalse);

      state.stopCyborgModeForTest();
      await tester.pumpAndSettle();
      await engine.dispose();
    });

    testWidgets('auto-backtracks when live engine finds DTW while waiting on attacker turn', (tester) async {
      graph = Graph();
      final engine = _NoopEngineService();

      // Pre-populate all Black replies to 1. e4 so after backtracking from e5, Cyborg picks c5
      final afterE4Game = Chess();
      afterE4Game.move('e4');
      final afterE4Bfen = afterE4Game.bfen;
      String? afterE5Bfen;
      for (final m in afterE4Game.generateMoves()) {
        final san = afterE4Game.moveToSan(m);
        afterE4Game.makeMove(m);
        final childBfen = afterE4Game.bfen;
        afterE4Game.undoMove();
        graph.addLink(afterE4Bfen, childBfen);
        if (san == 'e5') {
          afterE5Bfen = childBfen;
        } else {
          graph.assign(childBfen, PositionEval(cp: san == 'c5' ? -50 : 200));
        }
      }

      await tester.pumpWidget(
        RetroSolve(
          engineService: engine,
          initialVariant: DatasetVariant.standard,
          autoImportGraph: false,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state(find.byType(HomePage)) as dynamic;
      state.controller.makeMoveWithNormalNotation('e4');
      state.controller.makeMoveWithNormalNotation('e5');
      await tester.pumpAndSettle();
      expect(state.controller.game.bfen, afterE5Bfen);

      // Start Cyborg Mode on White's turn (afterE5 has no DB eval yet -> waits for human/engine)
      unawaited(state.startCyborgModeForTest(attackingColor: white));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
      expect(state.isCyborgMode, isTrue);
      expect(state.isCyborgBusy, isFalse);

      // Simulate live engine finding +M3 on afterE5!
      final currentFen = state.controller.game.fen as String;
      engine._controller.add([
        EngineEvaluation(
          mate: 3,
          depth: 12,
          candidateMove: 'g1f3',
          fen: currentFen,
        ),
      ]);

      // Wait for 150ms debounce timer + 50ms backtrack + 50ms top defense play
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();

      // Should have auto-backtracked from e5 -> afterE4, skipped now-proven e5, and played top defense c5!
      final expected = Chess();
      expected.move('e4');
      expected.move('c5');
      expect(state.controller.game.bfen, expected.bfen);
      expect(state.isCyborgMode, isTrue);
      expect(state.isCyborgBusy, isFalse);

      state.stopCyborgModeForTest();
      await tester.pumpAndSettle();
      await engine.dispose();
    });

    testWidgets('1-ply explore waits for depth-16 engine eval on all unevaluated defender replies', (tester) async {
      graph = Graph();

      // 6k1/8/4K3/8/8/8/8/R7 b - - -> Black has 4 legal king moves, none mate-in-1
      const fen = '6k1/8/4K3/8/8/8/8/R7 b - - 0 1';
      final g = Chess()..load(fen);
      final legalMoves = g.generateMoves();
      expect(legalMoves.length, 4);

      final scores = <String, int>{};
      String? bestDefBfen;
      final allChildBfens = <String>[];
      for (final m in legalMoves) {
        final san = g.moveToSan(m);
        g.makeMove(m);
        final bf = g.bfen;
        g.undoMove();
        allChildBfens.add(bf);
        if (san == 'Kh8') {
          bestDefBfen = bf;
          scores[bf] = 50; // Best for Black (lowest White cp)
        } else {
          scores[bf] = 400;
        }
      }

      final engine = _MockDepth16EngineService(scores);
      await tester.pumpWidget(
        RetroSolve(
          engineService: engine,
          initialVariant: DatasetVariant.standard,
          autoImportGraph: false,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state(find.byType(HomePage)) as dynamic;
      state.controller.loadFen(fen);
      await tester.pumpAndSettle();

      unawaited(state.startCyborgModeForTest(attackingColor: white));
      for (int i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();

      // All 4 replies must have been evaluated at depth 16 and saved in graph
      for (final bf in allChildBfens) {
        expect(graph.v[bf]?.assigned?.cp, scores[bf]);
      }
      // And Cyborg should have played the top defense (Kh8, +50cp < +400cp)
      expect(state.controller.game.bfen, bestDefBfen);
      expect(state.isCyborgMode, isTrue);
      expect(state.isCyborgBusy, isFalse);

      state.stopCyborgModeForTest();
      await tester.pumpAndSettle();
      await engine.dispose();
    });

    testWidgets('plays MultiPV defense immediately before falling back to full 1-ply explore', (tester) async {
      graph = Graph();

      const fen = '6k1/8/4K3/8/8/8/8/R7 b - - 0 1';
      const rootBfen = '6k1/8/4K3/8/8/8/8/R7 b - -';
      final g = Chess()..load(fen);
      String? kh8Bfen;
      String? kf8Bfen;
      String? kh7Bfen;
      for (final m in g.generateMoves()) {
        final san = g.moveToSan(m);
        g.makeMove(m);
        final bf = g.bfen;
        g.undoMove();
        if (san == 'Kh8') kh8Bfen = bf;
        if (san == 'Kf8') kf8Bfen = bf;
        if (san == 'Kh7') kh7Bfen = bf;
      }

      final engine = _MockDepth16EngineService(
        {kh7Bfen!: 100},
        multiPvByBfen: {
          rootBfen: ['g8h8', 'g8f8'], // Top 2 MultiPV defenses
        },
      );

      await tester.pumpWidget(
        RetroSolve(
          engineService: engine,
          initialVariant: DatasetVariant.standard,
          autoImportGraph: false,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state(find.byType(HomePage)) as dynamic;
      state.controller.loadFen(fen);
      await tester.pumpAndSettle();

      // Stage 1: Kh8 is unproven -> should play Kh8 immediately WITHOUT 1-ply exploring Kh7!
      unawaited(state.startCyborgModeForTest(attackingColor: white));
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();

      expect(state.controller.game.bfen, kh8Bfen);
      expect(graph.v[kh7Bfen]?.assigned, isNull); // Full 1-ply was NOT run yet

      // Now mark both MultiPV defenses (Kh8, Kf8) as proven White wins and return to root
      state.stopCyborgModeForTest();
      await tester.pumpAndSettle();
      graph.assign(kh8Bfen!, const PositionEval(result: GameResult.whiteWins, dtw: 5));
      graph.assign(kf8Bfen!, const PositionEval(result: GameResult.whiteWins, dtw: 5));
      state.controller.loadFen(fen);
      await tester.pumpAndSettle();

      // Stage 2: All MultiPV defenses cleared -> falls through to full 1-ply explore!
      unawaited(state.startCyborgModeForTest(attackingColor: white));
      for (int i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();

      expect(graph.v[kh7Bfen]?.assigned?.cp, 100);
      expect(state.controller.game.bfen, kh7Bfen);

      state.stopCyborgModeForTest();
      await tester.pumpAndSettle();
      await engine.dispose();
    });
  });
}
