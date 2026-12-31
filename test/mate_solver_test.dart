import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:retro_solve/chess/chess.dart';
import 'package:retro_solve/dataset_variant.dart';
import 'package:retro_solve/engine/fairy_stockfish_service.dart';
import 'package:retro_solve/graph/graph.dart';
import 'package:retro_solve/retro_solve.dart';

class _MockMateEngineService extends FairyStockfishService {
  final _controller = StreamController<List<EngineEvaluation>>.broadcast();
  bool _searching = false;
  Timer? _searchTimer;
  final Map<String, List<EngineEvaluation>> responses;
  final List<String> queriedFens = [];

  _MockMateEngineService({this.responses = const {}});

  @override
  bool get isEngineAvailable => true;

  @override
  Stream<List<EngineEvaluation>> get evaluationStream => _controller.stream;

  @override
  bool get isSearching => _searching;

  @override
  Future<void> start() async {}

  @override
  Future<void> startSearch(String fen) async {
    queriedFens.add(fen);
    _searching = true;
    _searchTimer?.cancel();
    _searchTimer = Timer(const Duration(milliseconds: 20), () {
      if (responses.containsKey(fen)) {
        _controller.add(responses[fen]!);
      } else {
        // Default evaluation
        final chess = Chess();
        if (chess.load(fen)) {
          final moves = chess.generateMoves();
          if (moves.isNotEmpty) {
            final m = moves.first;
            final uci = '${m.fromAlgebraic}${m.toAlgebraic}${m.promotion?.name ?? ''}'.toLowerCase();
            _controller.add([
              EngineEvaluation(
                candidateMove: uci,
                centipawns: chess.turn == PlayerColor.white ? 100 : -100,
                depth: 16,
                fen: fen,
              ),
            ]);
          }
        }
      }
      _searching = false;
    });
  }

  @override
  Future<void> dispose() async {
    _searchTimer?.cancel();
    _controller.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    resetGraph();
  });

  group('Mate Solver Mode Tests', () {
    testWidgets('Immediate FSF confirmed mate proves position without expanding moves', (WidgetTester tester) async {
      const scholarsFen = 'r1bqkb1r/pppp1ppp/2n5/4p2Q/2B1P3/8/PPPP1PPP/RNB1K1NR w KQkq - 4 4';
      final engineService = _MockMateEngineService(
        responses: {
          scholarsFen: const [
            EngineEvaluation(
              candidateMove: 'h5f7',
              mate: 1,
              depth: 16,
              fen: scholarsFen,
            ),
          ],
        },
      );

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      state.controller.load(scholarsFen);
      await tester.pumpAndSettle();

      final solverFuture = state.startMateSolver(maxDepth: 10);
      expect(state.isMateSolving, isTrue);

      int pumps = 0;
      while (state.isMateSolving && pumps < 50) {
        await tester.pump(const Duration(milliseconds: 50));
        pumps++;
      }

      final proven = await solverFuture;
      await tester.pumpAndSettle();

      expect(proven, isTrue);
      expect(state.isMateSolving, isFalse);

      expect(find.text('Mate Search Complete'), findsOneWidget);
      expect(find.textContaining('Nodes explored:'), findsOneWidget);
      expect(find.textContaining('Time:'), findsOneWidget);
      await tester.tap(find.byTooltip('Dismiss'));
      await tester.pumpAndSettle();
      expect(find.text('Mate Search Complete'), findsNothing);

      final rootBfen = state.controller.game.bfen;
      expect(graph.v[rootBfen]?.effectiveEval?.result, equals(GameResult.whiteWins));
    });

    testWidgets('Multi-ply mate proves White top move and refutes all Black defenses', (WidgetTester tester) async {
      // White to move: 1. Qf7+ Kh8 2. Qxf8#
      // Position where Black has only one legal response Kh8
      const testFen = '5k2/5p2/5Q2/8/8/8/8/4K3 w - - 0 1';
      // Moves: 1. Qh8+ Ke7 2. Qe8# (or Qf7#)
      final chess = Chess();
      chess.load(testFen);
      final rootBfen = chess.bfen;

      // After 1. Qh8+ (White):
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'f6h8'));
      final posAfterQh8 = chess.fen;
      // Black must play 1... Ke7:
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'f8e7'));
      final posAfterKe7 = chess.fen;

      final engineService = _MockMateEngineService(
        responses: {
          testFen: const [
            EngineEvaluation(
              candidateMove: 'f6h8',
              centipawns: 500,
              depth: 16,
              fen: testFen,
            ),
          ],
          posAfterQh8: [
            EngineEvaluation(
              candidateMove: 'f8e7',
              centipawns: -500,
              depth: 16,
              fen: posAfterQh8,
            ),
          ],
          posAfterKe7: [
            EngineEvaluation(
              candidateMove: 'h8e8',
              mate: 1,
              depth: 16,
              fen: posAfterKe7,
            ),
          ],
        },
      );

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      state.controller.load(testFen);
      await tester.pumpAndSettle();

      final solverFuture = state.startMateSolver(maxDepth: 10);
      expect(state.isMateSolving, isTrue);

      int pumps = 0;
      while (state.isMateSolving && pumps < 60) {
        await tester.pump(const Duration(milliseconds: 50));
        pumps++;
      }

      final proven = await solverFuture;
      await tester.pumpAndSettle();

      expect(proven, isTrue);
      expect(state.isMateSolving, isFalse);

      expect(find.text('Mate Search Complete'), findsOneWidget);
      expect(find.textContaining('Nodes explored:'), findsOneWidget);
      expect(find.textContaining('Time:'), findsOneWidget);
      await tester.tap(find.byTooltip('Dismiss'));
      await tester.pumpAndSettle();
      expect(find.text('Mate Search Complete'), findsNothing);

      // Root position should be restored and solved as White win
      expect(state.controller.game.bfen, equals(rootBfen));
      expect(graph.v[rootBfen]?.effectiveEval?.result, equals(GameResult.whiteWins));
    });

    testWidgets('Depth cutoff returns false if mate is unproven within maxDepth', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1200, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final engineService = _MockMateEngineService(responses: {});

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      final rootBfen = state.controller.game.bfen;

      // Set maxDepth to 1 ply
      final solverFuture = state.startMateSolver(maxDepth: 1);
      int pumps = 0;
      while (state.isMateSolving && pumps < 30) {
        await tester.pump(const Duration(milliseconds: 50));
        pumps++;
      }

      final proven = await solverFuture;
      await tester.pumpAndSettle();

      expect(proven, isFalse);
      expect(state.isMateSolving, isFalse);

      expect(find.text('Mate Search Failed'), findsOneWidget);
      expect(find.textContaining('Nodes explored:'), findsOneWidget);
      expect(find.textContaining('Time:'), findsOneWidget);

      // Verify jumping to failure point and returning to start
      final jumpFinder = find.widgetWithText(OutlinedButton, 'Jump to failure (1 ply)');
      expect(jumpFinder, findsOneWidget);

      await tester.tap(jumpFinder);
      await tester.pumpAndSettle();

      // Board has jumped to point of failure
      expect(state.controller.game.bfen, equals(state.mateSolverResult!.failureBfen));
      expect(find.widgetWithText(OutlinedButton, 'Return to start'), findsOneWidget);

      // Return to start
      await tester.tap(find.widgetWithText(OutlinedButton, 'Return to start'));
      await tester.pumpAndSettle();

      // Board has returned to root
      expect(state.controller.game.bfen, equals(rootBfen));
      expect(find.widgetWithText(OutlinedButton, 'Jump to failure (1 ply)'), findsOneWidget);

      await tester.tap(find.byTooltip('Dismiss'));
      await tester.pumpAndSettle();
      expect(find.text('Mate Search Failed'), findsNothing);

      expect(state.controller.game.bfen, equals(rootBfen));
    });

    testWidgets('Stop button halts mate search and restores board to root', (WidgetTester tester) async {
      final engineService = _MockMateEngineService(responses: {});

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      final rootBfen = state.controller.game.bfen;

      final solverFuture = state.startMateSolver(maxDepth: 20);
      expect(state.isMateSolving, isTrue);

      await tester.pump(const Duration(milliseconds: 50));

      // Stop button should be visible in the action buttons row
      final stopButtonFinder = find.widgetWithText(TextButton, 'stop mate');
      expect(stopButtonFinder, findsOneWidget);

      await tester.tap(stopButtonFinder);
      await tester.pump();

      for (int i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      await solverFuture;
      await tester.pumpAndSettle();

      expect(state.isMateSolving, isFalse);
      expect(find.text('Mate Search Stopped'), findsOneWidget);
      expect(find.textContaining('Nodes explored:'), findsOneWidget);
      expect(find.textContaining('Time:'), findsOneWidget);
      await tester.tap(find.byTooltip('Dismiss'));
      await tester.pumpAndSettle();
      expect(find.text('Mate Search Stopped'), findsNothing);

      expect(state.controller.game.bfen, equals(rootBfen));
    });

    testWidgets('Progress card title refers to starting position with move number and san', (WidgetTester tester) async {
      final engineService = _MockMateEngineService(responses: {});

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      state.controller.makeMoveWithNormalNotation('e4');
      state.controller.makeMoveWithNormalNotation('e5');
      state.controller.makeMoveWithNormalNotation('Nf3');
      await tester.pumpAndSettle();

      final solverFuture = state.startMateSolver(maxDepth: 1);
      expect(state.isMateSolving, isTrue);
      // The starting position was after White played 2. Nf3!
      // Since the evaluation favors White (+1.00), search searches for mate for White even though it is Black to move.
      expect(state.mateSolverTitle, equals('Finding mate for white after 2. Nf3'));

      for (int i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await solverFuture;
      await tester.pumpAndSettle();

      expect(find.text('Mate Search Failed'), findsOneWidget);
      await tester.tap(find.byTooltip('Dismiss'));
      await tester.pumpAndSettle();
      expect(find.text('Mate Search Failed'), findsNothing);
    });

    testWidgets('Stacked minibars render progress for active defender plies', (WidgetTester tester) async {
      final engineService = _MockMateEngineService(responses: {});

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      final solverFuture = state.startMateSolver(maxDepth: 4);

      // Pump a bit to enter the search tree
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      // If solver is active in defender plies
      if (state.mateSolverPlyProgress.isNotEmpty) {
        expect(find.textContaining('P1'), findsWidgets);
      }

      state.stopMateSolver();
      for (int i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await solverFuture;
      await tester.pumpAndSettle();

      expect(state.mateSolverPlyProgress, isEmpty);
    });

    testWidgets('Mate solver determines attacking color from evaluation: favors White or Black regardless of turn', (WidgetTester tester) async {
      final engineService = _MockMateEngineService(responses: {});

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));

      // 1. Text field eval favoring White with Black to move
      state.controller.load('rnbqkbnr/pppp1ppp/8/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R b KQkq - 1 2');
      await tester.pumpAndSettle();
      state.evalController.text = '+2.50';
      expect(state.determineAttackingColor(), equals(PlayerColor.white));

      // 2. Text field eval favoring Black with White to move
      state.controller.load('rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1');
      await tester.pumpAndSettle();
      state.evalController.text = '-3.00';
      expect(state.determineAttackingColor(), equals(PlayerColor.black));

      // 3. Mate score favoring Black with White to move
      state.evalController.text = '-M2';
      expect(state.determineAttackingColor(), equals(PlayerColor.black));

      // 4. Mate score favoring White with Black to move
      state.controller.load('rnbqkbnr/pppp1ppp/8/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R b KQkq - 1 2');
      await tester.pumpAndSettle();
      state.evalController.text = '+M3';
      expect(state.determineAttackingColor(), equals(PlayerColor.white));

      // 5. Zero / neutral eval falls back to turn
      state.evalController.text = '0.00';
      expect(state.determineAttackingColor(), equals(PlayerColor.black));

      state.controller.load('rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1');
      await tester.pumpAndSettle();
      state.evalController.text = '0.00';
      expect(state.determineAttackingColor(), equals(PlayerColor.white));
    });

    testWidgets('Cycle causes attacker to backtrack to next candidate and prioritize irreversible moves', (WidgetTester tester) async {
      const testFen = '5k2/5p2/5Q2/8/8/8/4P3/4K3 w - - 0 1';
      final chess = Chess();
      chess.load(testFen);
      final rootBfen = chess.bfen;

      // 1. Qh8+ (White)
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'f6h8'));
      final posAfterQh8 = chess.fen;

      // 1... Ke7 (Black)
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'f8e7'));
      final posAfterKe7 = chess.fen;

      // 2. Qf6+ (White)
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'h8f6'));
      final posAfterQf6 = chess.fen;

      // Alternative: 1. e4 (White)
      final chess2 = Chess();
      chess2.load(testFen);
      chess2.makeMove(chess2.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'e2e4'));
      final posAfterE4 = chess2.fen;

      final engineService = _MockMateEngineService(
        responses: {
          testFen: const [
            // Top candidate is Qh8+ (reversible, +600 cp)
            EngineEvaluation(
              candidateMove: 'f6h8',
              centipawns: 600,
              depth: 16,
              fen: testFen,
            ),
            // Second candidate is e4 (irreversible pawn move, +500 cp)
            EngineEvaluation(
              candidateMove: 'e2e4',
              centipawns: 500,
              depth: 16,
              fen: testFen,
            ),
          ],
          posAfterQh8: [
            EngineEvaluation(
              candidateMove: 'f8e7',
              centipawns: -600,
              depth: 16,
              fen: posAfterQh8,
            ),
          ],
          posAfterKe7: [
            EngineEvaluation(
              candidateMove: 'h8f6',
              centipawns: 600,
              depth: 16,
              fen: posAfterKe7,
            ),
          ],
          posAfterQf6: [
            // Black plays 2... Kf8 leading back to root testFen!
            EngineEvaluation(
              candidateMove: 'e7f8',
              centipawns: -600,
              depth: 16,
              fen: posAfterQf6,
            ),
          ],
          posAfterE4: [
            // Alternative candidate 1. e4 proves forced mate in 1
            EngineEvaluation(
              candidateMove: 'f8e8',
              mate: -1,
              depth: 16,
              fen: posAfterE4,
            ),
          ],
        },
      );

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      state.controller.load(testFen);
      await tester.pumpAndSettle();

      final solverFuture = state.startMateSolver(maxDepth: 10);
      expect(state.isMateSolving, isTrue);

      int pumps = 0;
      while (state.isMateSolving && pumps < 80) {
        await tester.pump(const Duration(milliseconds: 50));
        pumps++;
      }

      final proven = await solverFuture;
      await tester.pumpAndSettle();

      expect(proven, isTrue);
      expect(state.isMateSolving, isFalse);
      expect(state.mateSolverCyclesBacktracked, greaterThanOrEqualTo(1));
      expect(state.mateSolverResult?.cyclesBacktracked, greaterThanOrEqualTo(1));

      expect(find.text('Mate Search Complete'), findsOneWidget);
      expect(find.textContaining('Cycles backtracked:'), findsOneWidget);

      await tester.tap(find.byTooltip('Dismiss'));
      await tester.pumpAndSettle();
      expect(find.text('Mate Search Complete'), findsNothing);

      // Root position should be restored and solved as White win
      expect(state.controller.game.bfen, equals(rootBfen));
      expect(graph.v[rootBfen]?.effectiveEval?.result, equals(GameResult.whiteWins));
    });

    testWidgets('Does not stop at +Mate without DTW; continues until exact DTW is found',
        (WidgetTester tester) async {
      // White to move: 1. Ra8# is checkmate, or FSF reports mate in 1.
      const testFen = '6k1/5ppp/8/8/8/8/8/R5K1 w - - 0 1';
      final chess = Chess();
      chess.load(testFen);
      final rootBfen = chess.bfen;

      final engineService = _MockMateEngineService(
        responses: {
          testFen: const [
            EngineEvaluation(
              candidateMove: 'a1a8',
              mate: 1,
              depth: 16,
              fen: testFen,
            ),
          ],
        },
      );

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      state.controller.load(testFen);
      await tester.pumpAndSettle();

      // Pre-assign +Mate WITHOUT DTW (pseudo-mate from tablebase/older DB entry)
      graph.assign(rootBfen, const PositionEval(result: GameResult.whiteWins));
      expect(graph.v[rootBfen]?.effectiveEval?.dtw, isNull);

      final solverFuture = state.startMateSolver(maxDepth: 6);
      int pumps = 0;
      while (state.isMateSolving && pumps < 40) {
        await tester.pump(const Duration(milliseconds: 50));
        pumps++;
      }

      final proven = await solverFuture;
      await tester.pumpAndSettle();

      expect(proven, isTrue);
      expect(graph.v[rootBfen]?.effectiveEval?.result, equals(GameResult.whiteWins));
      expect(graph.v[rootBfen]?.effectiveEval?.dtw, isNotNull);
    });

    testWidgets('Backtracking from cycle then hitting max depth does not backtrack parent attacker plies',
        (WidgetTester tester) async {
      const testFen = '5k2/5p2/5Q2/8/8/8/4P3/4K3 w - - 0 1';
      final chess = Chess();
      chess.load(testFen);

      // Ply 0 alternative (should NOT be explored)
      final chessAlt = Chess();
      chessAlt.load(testFen);
      chessAlt.makeMove(chessAlt.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'e1d2'));
      final posAfterKd2 = chessAlt.fen;

      // 1. e4 (ply 0 -> ply 1)
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'e2e4'));
      final posAfterE4 = chess.fen;

      // 1... Kg8 (ply 1 -> ply 2)
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'f8g8'));
      final posAfterKg8 = chess.fen;

      // Branch A at ply 2: 2. Qd8+ -> 2... Kg7 -> 3. Qf6+ -> 3... Kg8 (cycle!)
      final chessCycle = Chess();
      chessCycle.load(posAfterKg8);
      chessCycle.makeMove(chessCycle.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'f6d8'));
      final posAfterQd8 = chessCycle.fen;
      chessCycle.makeMove(chessCycle.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'g8g7'));
      final posAfterKg7 = chessCycle.fen;
      chessCycle.makeMove(chessCycle.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'd8f6'));
      final posAfterQf6 = chessCycle.fen;

      // Branch B at ply 2: 2. e5 -> 2... Kf8 -> 3. Kd2 -> 3... Ke8 (hits maxDepth = 6)
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'e4e5'));
      final posAfterE5 = chess.fen;
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'g8f8'));
      final posAfterE5Kf8 = chess.fen;
      chess.makeMove(chess.generateMoves().firstWhere((m) => '${m.fromAlgebraic}${m.toAlgebraic}' == 'e1d2'));
      final posAfterE5Kf8Kd2 = chess.fen;

      final engineService = _MockMateEngineService(
        responses: {
          testFen: const [
            EngineEvaluation(candidateMove: 'e2e4', centipawns: 600, depth: 16, fen: testFen),
            EngineEvaluation(candidateMove: 'e1d2', centipawns: 500, depth: 16, fen: testFen),
          ],
          posAfterE4: [
            EngineEvaluation(candidateMove: 'f8g8', centipawns: -600, depth: 16, fen: posAfterE4),
          ],
          posAfterKg8: [
            EngineEvaluation(candidateMove: 'f6d8', centipawns: 600, depth: 16, fen: posAfterKg8),
            EngineEvaluation(candidateMove: 'e4e5', centipawns: 500, depth: 16, fen: posAfterKg8),
          ],
          posAfterQd8: [
            EngineEvaluation(candidateMove: 'g8g7', centipawns: -600, depth: 16, fen: posAfterQd8),
          ],
          posAfterKg7: [
            EngineEvaluation(candidateMove: 'd8f6', centipawns: 600, depth: 16, fen: posAfterKg7),
          ],
          posAfterQf6: [
            EngineEvaluation(candidateMove: 'g7g8', centipawns: -600, depth: 16, fen: posAfterQf6),
          ],
          posAfterE5: [
            EngineEvaluation(candidateMove: 'g8f8', centipawns: -500, depth: 16, fen: posAfterE5),
          ],
          posAfterE5Kf8: [
            EngineEvaluation(candidateMove: 'e1d2', centipawns: 500, depth: 16, fen: posAfterE5Kf8),
          ],
          posAfterE5Kf8Kd2: [
            EngineEvaluation(candidateMove: 'f8e8', centipawns: -500, depth: 16, fen: posAfterE5Kf8Kd2),
          ],
        },
      );

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      state.controller.load(testFen);
      await tester.pumpAndSettle();

      final solverFuture = state.startMateSolver(maxDepth: 6);
      int pumps = 0;
      while (state.isMateSolving && pumps < 100) {
        await tester.pump(const Duration(milliseconds: 50));
        pumps++;
      }

      final proven = await solverFuture;
      await tester.pumpAndSettle();

      expect(proven, isFalse);
      // Should backtrack once at ply 2, NOT again at ply 0 after hitting maxDepth
      expect(state.mateSolverCyclesBacktracked, equals(1));
      expect(state.mateSolverResult?.cyclesBacktracked, equals(1));
      expect(state.mateSolverResult?.failureReason, contains('Depth cutoff'));
      // Ply 0's second candidate (1. Kd2) must never have been searched
      expect(engineService.queriedFens, isNot(contains(posAfterKd2)));
    });

    testWidgets('Failed mate search clears unproven mate eval after non-mate refutation', (WidgetTester tester) async {
      // Position where White plays 1. Ke2 (top move).
      // Black has two defenses: 1... Kh8 (mocked as mate for White) and 1... Kf8 (mocked as non-mate +200 cp, depth cutoff).
      // Wait: use a simple position with only a couple of legal moves for Black.
      const rootFen = '6k1/8/8/8/8/8/5P2/4K3 w - - 0 1';
      final g = Chess()..load(rootFen);
      final whiteMoves = g.generateMoves();
      final m1 = whiteMoves.firstWhere((m) => m.fromAlgebraic == 'e1' && m.toAlgebraic == 'd2');
      final m1San = g.moveToSan(m1);
      final m1Uci = '${m1.fromAlgebraic}${m1.toAlgebraic}';

      g.makeMove(m1);
      final childFen = g.fen;
      final childBfen = g.bfen;
      final blackMoves = g.generateMoves();
      final d1 = blackMoves[0];
      final d2 = blackMoves[1];
      final d1Uci = '${d1.fromAlgebraic}${d1.toAlgebraic}';
      final d2Uci = '${d2.fromAlgebraic}${d2.toAlgebraic}';

      g.makeMove(d1);
      final d1Fen = g.fen;
      g.undo();

      g.makeMove(d2);
      final d2Fen = g.fen;
      final d2Reply = g.generateMoves().first;
      final d2ReplyUci = '${d2Reply.fromAlgebraic}${d2Reply.toAlgebraic}';
      g.undo();

      final responses = <String, List<EngineEvaluation>>{
        rootFen: [
          EngineEvaluation(candidateMove: m1Uci, centipawns: 250, depth: 16, fen: rootFen),
        ],
        childFen: [
          EngineEvaluation(candidateMove: d1Uci, centipawns: -250, depth: 16, fen: childFen),
          EngineEvaluation(candidateMove: d2Uci, centipawns: -200, depth: 16, fen: childFen),
        ],
        d1Fen: [
          EngineEvaluation(candidateMove: 'd2e2', mate: 1, depth: 16, fen: d1Fen),
        ],
        d2Fen: [
          EngineEvaluation(candidateMove: d2ReplyUci, centipawns: 200, depth: 16, fen: d2Fen),
        ],
      };

      final engineService = _MockMateEngineService(responses: responses);

      // Use CachedGraph (in-memory, dbService unopened) so solveSCC produces unprovenResult
      final cachedGraph = CachedGraph();
      graph = cachedGraph;

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: engineService,
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      state.controller.load(rootFen);
      await tester.pumpAndSettle();

      final solverFuture = state.startMateSolver(maxDepth: 2);
      int pumps = 0;
      while (state.isMateSolving && pumps < 100) {
        await tester.pump(const Duration(milliseconds: 50));
        pumps++;
      }

      final proven = await solverFuture;
      await tester.pumpAndSettle();

      expect(proven, isFalse);
      // Verify the first move tried does NOT retain a spurious unproven mate evaluation (~+M...)
      final moveEval = state.knownMoves
          .where((m) => m.move == m1San)
          .map((m) => m.eval)
          .firstOrNull;
      expect(moveEval, isNotNull);
      expect(moveEval!.unprovenResult, isNull,
          reason: 'Expected non-mate eval after refutation, got ${moveEval.format(isMove: true)}');
      expect(graph.v[childBfen]?.effectiveEval?.unprovenResult, isNull);
    });
  });
}
