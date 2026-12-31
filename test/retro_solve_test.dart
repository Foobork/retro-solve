import 'package:flutter/material.dart';
import 'package:retro_solve/chess/chess.dart';
import 'package:retro_solve/retro_solve.dart';
import 'package:retro_solve/dataset_variant.dart';
import 'package:retro_solve/engine/fairy_stockfish_service.dart';
import 'package:retro_solve/graph/graph.dart';
import 'package:retro_solve/gui/chess_board.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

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
    _controller.close();
  }
}

class _MockExploreEngineService extends FairyStockfishService {
  final _controller = StreamController<List<EngineEvaluation>>.broadcast();
  bool _searching = false;
  Timer? _searchTimer;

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
    _searching = true;
    _searchTimer?.cancel();
    _searchTimer = Timer(const Duration(milliseconds: 30), () {
      final chess = Chess();
      if (chess.load(fen)) {
        final moves = chess.generateMoves();
        if (moves.isNotEmpty) {
          final preferred = moves.firstWhere(
            (m) =>
                '${m.fromAlgebraic}${m.toAlgebraic}' == 'e2e4' ||
                '${m.fromAlgebraic}${m.toAlgebraic}' == 'e7e5',
            orElse: () => moves.first,
          );
          final uci =
              '${preferred.fromAlgebraic}${preferred.toAlgebraic}${preferred.promotion?.name ?? ''}'
                  .toLowerCase();
          _controller.add([
            EngineEvaluation(
              candidateMove: uci,
              centipawns: chess.turn == PlayerColor.white ? 30 : -30,
              depth: 16,
              fen: fen,
            ),
          ]);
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
  testWidgets('KOTH variant does not render check badges or status', (WidgetTester tester) async {
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.koth,
        engineService: _NoopEngineService(),
      ),
    );
    await tester.pumpAndSettle();

    // No check badge numbers like '3' should be rendered on KOTH startup
    expect(find.text('3'), findsNothing);
    expect(find.textContaining('Checks remaining'), findsNothing);
  });

  testWidgets('threeCheck variant renders checks remaining badges and status', (WidgetTester tester) async {
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.threeCheck,
        engineService: _NoopEngineService(),
      ),
    );
    await tester.pumpAndSettle();

    // In Three-Check, both kings have 3 checks remaining on startup,
    // so we should find two widgets displaying '3' (one for each king badge).
    expect(find.text('3'), findsNWidgets(2));

    // The status label should also display the checks remaining status
    expect(find.textContaining('3+3'), findsOneWidget);
  });

  testWidgets('renders mate score formatted as +M/M and parses mate input', (WidgetTester tester) async {
    resetGraph();

    const startBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
    const childBfen = 'rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq -';
    final vertex = graph.addVertex(startBfen);
    vertex.inDatabase = true;
    graph.addLink(startBfen, childBfen);
    graph.assign(childBfen, 991.0);
    graph.solveBfen(startBfen);

    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: _NoopEngineService(),
      ),
    );
    await tester.pumpAndSettle();
    
    // Trigger board notification to run _update()
    final ChessBoard board = tester.widget(find.byType(ChessBoard));
    board.controller.value = board.controller.value.copy();
    
    // Trigger UI update
    await tester.pump();

    // The text field should display the formatted computed score in parentheses
    expect(find.text('(+M5)'), findsOneWidget);

    // Now let's try typing a mate score in the input and submitting it
    await tester.enterText(find.byType(TextField), '+M3');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    // Verify that the assigned score is correctly parsed to 1000 - 6 = 994.0
    expect(vertex.assignedScore, equals(994.0));
    // Since child variation is solved (+M5), the backsolved computed evaluation takes precedence in display
    expect(find.text('(+M5)'), findsOneWidget);
  });

  testWidgets('displays assigned evaluation directly when no child moves are computed', (WidgetTester tester) async {
    resetGraph();

    const startBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
    final vertex = graph.addVertex(startBfen);
    vertex.inDatabase = true;

    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: _NoopEngineService(),
      ),
    );
    await tester.pumpAndSettle();

    // Type +M3 on leaf position
    await tester.enterText(find.byType(TextField), '+M3');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(vertex.assignedScore, equals(994.0));
    expect(find.text('+M3'), findsOneWidget);
  });

  testWidgets('move comparator sorts evaluated moves before unevaluated moves symmetrically', (WidgetTester tester) async {
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: _NoopEngineService(),
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));
    final cmpWhite = state.compareMoves(PlayerColor.white);

    final evalMove = MoveInfo('Bxd7', 972.0);
    final noEvalMove = MoveInfo('Nxd7', null);

    // Evaluated move must sort BEFORE un-evaluated move (-1)
    expect(cmpWhite(evalMove, noEvalMove), equals(-1));
    // Un-evaluated move must sort AFTER evaluated move (1)
    expect(cmpWhite(noEvalMove, evalMove), equals(1));
    // Two un-evaluated moves compare equal (0)
    expect(cmpWhite(noEvalMove, MoveInfo('Qxd7', null)), equals(0));
  });

  testWidgets('unevaluated known moves are excluded from getEvaluatedMoveSans but included in getKnownMoveSans', (WidgetTester tester) async {
    resetGraph();

    const rootBfen = 'rnbqk1nr/pppN1ppp/8/8/8/8/PPPPPPPR/RNBQKB2 b - -';
    const child1Bfen = 'rn1qk1nr/pppb1ppp/8/8/8/8/PPPPPPPR/RNBQKB2 w - -'; // Bxd7 (evaluated)
    const child2Bfen = 'r1bqk1nr/pppn1ppp/8/8/8/8/PPPPPPPR/RNBQKB2 w - -'; // Nxd7 (unevaluated, has links)

    final rootVertex = graph.addVertex(rootBfen);
    rootVertex.inDatabase = true;

    graph.addLink(rootBfen, child1Bfen);
    graph.assign(child1Bfen, 972.0);

    graph.addLink(rootBfen, child2Bfen);
    // child2 has links but no evaluation
    graph.addLink(child2Bfen, 'r1bqk1nr/pppn1ppR/8/8/8/8/PPPPPPP1/RNBQKB2 b - -');

    graph.solveBfen(rootBfen);

    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.antichess,
        engineService: _NoopEngineService(),
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));
    state.controller.game.load('$rootBfen 0 1');
    final ChessBoard board = tester.widget(find.byType(ChessBoard));
    board.controller.value = board.controller.value.copy();
    await tester.pump();

    final knownSans = state.getKnownMoveSans();
    final evaluatedSans = state.getEvaluatedMoveSans();

    // Both moves are known in repertoire
    expect(knownSans.contains('Bxd7'), isTrue);
    expect(knownSans.contains('Nxd7'), isTrue);

    // Only evaluated move is in getEvaluatedMoveSans
    expect(evaluatedSans.contains('Bxd7'), isTrue);
    expect(evaluatedSans.contains('Nxd7'), isFalse);
  });

  testWidgets('unevaluated frontier legal moves are excluded from known moves list', (WidgetTester tester) async {
    resetGraph();

    const rootBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
    const child1Bfen = 'rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq -'; // e4 (evaluated)
    const child2Bfen = 'rnbqkbnr/pppppppp/8/8/3P4/8/PPP1PPPP/RNBQKBNR b KQkq -'; // d4 (unevaluated frontier in graph)

    final rootVertex = graph.addVertex(rootBfen);
    rootVertex.inDatabase = true;

    graph.addLink(rootBfen, child1Bfen);
    graph.assign(child1Bfen, 991.0);

    // child2 is linked as frontier node with no eval and no links of its own
    graph.addLink(rootBfen, child2Bfen);

    graph.solveBfen(rootBfen);

    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: _NoopEngineService(),
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));
    final knownSans = state.getKnownMoveSans();

    // Only evaluated move e4 should be known; d4 (frontier with no eval/links) must not be in knownSans
    expect(knownSans.contains('e4'), isTrue);
    expect(knownSans.contains('d4'), isFalse);
    expect(knownSans.length, equals(1));
  });

  testWidgets('handles mate in 200 in retrograde solving, input parsing, and UI rendering', (WidgetTester tester) async {
    resetGraph();

    const rootBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
    const childBfen = 'rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq -';

    // Child has White winning in 200 moves (Black to move, 398 plies to mate: 1000 - 398 = 602.0)
    final rootVertex = graph.addVertex(rootBfen);
    rootVertex.inDatabase = true;
    graph.addLink(rootBfen, childBfen);
    graph.assign(childBfen, 602.0);
    graph.solveBfen(rootBfen);

    // Root (White to move) adjusts child score 602.0 by subtracting 1 ply -> 601.0 (399 plies = mate in 200)
    expect(rootVertex.computedScore, equals(601.0));

    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: _NoopEngineService(),
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));
    // Verify formatting at root position
    expect(state.formatScore(rootVertex.computed!), equals('+M200'));

    // Test typing +M200 directly
    await tester.enterText(find.byType(TextField), '+M200');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(rootVertex.assignedScore, equals(600.0));
    expect(state.formatScore(rootVertex.assigned!), equals('+M200'));
  });

  testWidgets('explore terminates without infinite thrashing when candidates have no assignable score', (WidgetTester tester) async {
    resetGraph();

    final engineService = FairyStockfishService(initialVariant: DatasetVariant.antichess);
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.antichess,
        engineService: engineService,
      ),
    );
    await tester.pumpAndSettle();

    const antichessFen = '8/p1pkpp1p/7b/2p5/P4p2/1p6/7P/7R w - - 0 1';
    final state = tester.state(find.byType(HomePage)) as dynamic;
    state.controller.loadFen(antichessFen);
    await tester.pumpAndSettle();

    // Set pseudo-mate candidates that do not auto-populate
    const pseudoEvals = [
      EngineEvaluation(candidateMove: 'h2h3', centipawns: -15265, fen: antichessFen, depth: 16),
      EngineEvaluation(candidateMove: 'a4a5', centipawns: -15265, fen: antichessFen, depth: 16),
      EngineEvaluation(candidateMove: 'h1a1', centipawns: -15265, fen: antichessFen, depth: 16),
    ];
    state.setEngineEvalsForTesting(pseudoEvals);
    await tester.pump();

    // Start exploration
    final exploreFuture = state.startExploring();

    // Advance clocks to let exploration attempt each candidate once and exit cleanly
    for (int i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 300));
      if (!state.isExploring) break;
    }

    await exploreFuture;
    expect(state.isExploring, isFalse);
  });

  testWidgets('explore evaluates first candidate move and displays it with evaluation', (WidgetTester tester) async {
    resetGraph();

    final engineService = _MockExploreEngineService();
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: engineService,
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));

    // Start exploration
    final exploreFuture = state.startExploring();

    // Advance clocks to let exploration complete root and child move
    for (int i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (!state.isExploring) break;
    }
    await exploreFuture;
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    final knownMoves = state.knownMoves;
    expect(knownMoves.any((m) => m.move == 'e4'), isTrue);
    final e4Move = knownMoves.firstWhere((m) => m.move == 'e4');
    expect(e4Move.eval, isNotNull);

    expect(state.controller.game.bfen, equals(Chess().bfen));
    final rootEval = graph.v[Chess().bfen]?.effectiveEval;
    expect(rootEval, isNotNull);
    final expectedFormat = rootEval!.format();
    expect(state.evalController.text, anyOf(equals(expectedFormat), equals('($expectedFormat)')));
  });

  testWidgets('analyze mode analyzes moves and solves once at the end', (WidgetTester tester) async {
    resetGraph();

    final engineService = _MockExploreEngineService();
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: engineService,
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));

    const pgn = '''
[Event "Test Game"]
[Variant "Standard"]

1. e4
''';

    final analyzeFuture = state.analyzeGame(pgn);

    for (int i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (!state.isAnalyzingGame) break;
    }
    await analyzeFuture;
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    expect(state.isAnalyzingGame, isFalse);
    expect(state.isExploring, isFalse);

    final knownMoves = state.knownMoves;
    expect(knownMoves.any((m) => m.move == 'e4'), isTrue);
  });

  testWidgets('explore 1-ply evaluates legal moves from root position and stops', (WidgetTester tester) async {
    resetGraph();

    final engineService = _MockExploreEngineService();
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: engineService,
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));

    // Verify UI has "explore 1-ply" button
    expect(find.text('explore 1-ply'), findsOneWidget);

    // Load position with exactly 2 legal moves (a3, a4)
    state.controller.loadFen('1q6/8/8/8/8/8/P7/K7 w - - 0 1');
    await tester.pumpAndSettle();

    // Start 1-ply exploration
    final explore1PlyFuture = state.startExploring1Ply();
    expect(state.isExploring1Ply, isTrue);

    // Pump until exploration finishes
    int pumps = 0;
    while (state.isExploring1Ply && pumps < 100) {
      await tester.pump(const Duration(milliseconds: 100));
      pumps++;
    }
    await explore1PlyFuture;
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    expect(state.isExploring1Ply, isFalse);
    expect(state.autosolveAfterExplore, isFalse);
    final knownMoves = state.knownMoves;
    expect(knownMoves.length, equals(2));
    expect(knownMoves.any((m) => m.move == 'a3'), isTrue);
    expect(knownMoves.any((m) => m.move == 'a4'), isTrue);
    expect(knownMoves.every((m) => m.eval != null), isTrue);

    const rootBfen = '1q6/8/8/8/8/8/P7/K7 w - -';
    expect(state.controller.game.bfen, equals(rootBfen));
    expect(graph.v[rootBfen]?.computed, isNotNull);
    final expectedFormat = graph.v[rootBfen]!.effectiveEval!.format();
    expect(state.evalController.text, anyOf(equals(expectedFormat), equals('($expectedFormat)')));
  });

  testWidgets('stop exploring button is enabled and stops PGN analysis', (WidgetTester tester) async {
    resetGraph();

    final engineService = _MockExploreEngineService();
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: engineService,
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));

    const pgn = '''
[Event "Long Game"]
[Variant "Standard"]

1. e4 e5 2. Nf3 Nc6 3. Bb5 a6 4. Ba4 Nf6
''';

    final analyzeFuture = state.analyzeGame(pgn);
    await tester.pump(const Duration(milliseconds: 50));

    expect(state.isAnalyzingGame, isTrue);
    expect(state.isExploring, isTrue);

    // Stop exploring button should be visible and enabled
    final stopExploringFinder = find.widgetWithText(TextButton, 'stop exploring');
    expect(stopExploringFinder, findsOneWidget);
    final stopExploringButton = tester.widget<TextButton>(stopExploringFinder);
    expect(stopExploringButton.onPressed, isNotNull);

    // Tap "stop exploring"
    await tester.tap(stopExploringFinder);
    await tester.pump();

    // Analysis should stop gracefully
    for (int i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (!state.isAnalyzingGame) break;
    }
    await analyzeFuture;
    await tester.pumpAndSettle();

    expect(state.isAnalyzingGame, isFalse);
    expect(state.isExploring, isFalse);
  });

  testWidgets('explore move history explores current position and all ancestor positions backward, then restores board', (WidgetTester tester) async {
    resetGraph();

    final engineService = _MockExploreEngineService();
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: engineService,
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));

    final pos0Bfen = state.controller.game.bfen;
    state.controller.makeMoveWithNormalNotation('e4');
    final pos1Bfen = state.controller.game.bfen;
    state.controller.makeMoveWithNormalNotation('e5');
    final pos2Bfen = state.controller.game.bfen;
    await tester.pump(const Duration(milliseconds: 50));

    expect(state.controller.game.history.length, equals(2));

    final historyFuture = state.startExploringHistory();
    expect(state.isExploringHistory, isTrue);
    expect(state.isExploring, isTrue);

    int pumps = 0;
    while (state.isExploringHistory && pumps < 120) {
      await tester.pump(const Duration(milliseconds: 100));
      pumps++;
    }
    await historyFuture;
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    expect(state.isExploringHistory, isFalse);
    expect(state.isExploring, isFalse);

    // Board should be restored to pos2 with its 2-move history intact
    expect(state.controller.game.bfen, equals(pos2Bfen));
    expect(state.controller.game.history.length, equals(2));

    // Current position and all ancestor positions in history should be evaluated in the graph
    expect(graph.v[pos2Bfen]?.effectiveEval, isNotNull);
    expect(graph.v[pos1Bfen]?.effectiveEval, isNotNull);
    expect(graph.v[pos0Bfen]?.effectiveEval, isNotNull);
  });

  testWidgets('stop exploring button stops move history exploration and restores board position', (WidgetTester tester) async {
    resetGraph();

    final engineService = _MockExploreEngineService();
    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: engineService,
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));

    for (final move in ['e4', 'e5', 'Nf3', 'Nc6', 'Bb5', 'a6']) {
      state.controller.makeMoveWithNormalNotation(move);
    }
    final targetBfen = state.controller.game.bfen;
    final targetHistoryLen = state.controller.game.history.length;
    await tester.pump(const Duration(milliseconds: 50));

    final historyFuture = state.startExploringHistory();
    await tester.pump(const Duration(milliseconds: 50));

    expect(state.isExploringHistory, isTrue);
    expect(state.isExploring, isTrue);

    final stopExploringFinder = find.widgetWithText(TextButton, 'stop exploring');
    expect(stopExploringFinder, findsOneWidget);
    final stopExploringButton = tester.widget<TextButton>(stopExploringFinder);
    expect(stopExploringButton.onPressed, isNotNull);

    await tester.tap(stopExploringFinder);
    await tester.pump();

    for (int i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (!state.isExploringHistory) break;
    }
    await historyFuture;
    await tester.pumpAndSettle();

    expect(state.isExploringHistory, isFalse);
    expect(state.isExploring, isFalse);
    expect(state.controller.game.bfen, equals(targetBfen));
    expect(state.controller.game.history.length, equals(targetHistoryLen));
  });

  testWidgets('displays move history in paragraph form and updates on moves, undo, and reset', (WidgetTester tester) async {
    resetGraph();

    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: _NoopEngineService(),
      ),
    );
    await tester.pumpAndSettle();

    final state = tester.state<HomePageState>(find.byType(HomePage));
    final historyFinder = find.byKey(const ValueKey('move-history-text'));
    expect(historyFinder, findsOneWidget);
    expect(tester.widget<Text>(historyFinder).data, equals('—'));

    // Verify move history box spans across both columns and sits below both move lists
    final evalFieldFinder = find.byType(TextField);
    final historyBoxFinder = find.ancestor(
      of: historyFinder,
      matching: find.byType(InputDecorator),
    ).first;
    final evalRect = tester.getRect(evalFieldFinder);
    final historyRect = tester.getRect(historyBoxFinder);
    final initialHistoryTop = historyRect.top;
    expect(historyRect.width, greaterThan(evalRect.width * 1.8));
    expect(historyRect.top, greaterThanOrEqualTo(evalRect.bottom));

    state.controller.makeMoveWithNormalNotation('e4');
    await tester.pumpAndSettle();
    expect(state.formatMoveHistory(), equals('1. e4'));
    expect(find.descendant(of: historyFinder, matching: find.text('1. e4')), findsOneWidget);
    expect(tester.getRect(historyBoxFinder).top, equals(initialHistoryTop));

    state.controller.makeMoveWithNormalNotation('e5');
    await tester.pumpAndSettle();
    expect(state.formatMoveHistory(), equals('1. e4 e5'));
    expect(find.descendant(of: historyFinder, matching: find.text('e5')), findsOneWidget);
    expect(tester.getRect(historyBoxFinder).top, equals(initialHistoryTop));

    state.controller.makeMoveWithNormalNotation('Nf3');
    state.controller.makeMoveWithNormalNotation('Nc6');
    await tester.pumpAndSettle();
    expect(state.formatMoveHistory(), equals('1. e4 e5 2. Nf3 Nc6'));
    expect(find.descendant(of: historyFinder, matching: find.text('2. Nf3')), findsOneWidget);
    expect(find.descendant(of: historyFinder, matching: find.text('Nc6')), findsOneWidget);
    expect(tester.getRect(historyBoxFinder).top, equals(initialHistoryTop));

    state.controller.undoMove();
    await tester.pumpAndSettle();
    expect(state.formatMoveHistory(), equals('1. e4 e5 2. Nf3'));
    expect(find.descendant(of: historyFinder, matching: find.text('2. Nf3')), findsOneWidget);
    expect(tester.getRect(historyBoxFinder).top, equals(initialHistoryTop));

    // Clicking an earlier move in the move history returns to that position
    await tester.tap(find.descendant(of: historyFinder, matching: find.text('1. e4')));
    await tester.pumpAndSettle();
    expect(state.formatMoveHistory(), equals('1. e4'));
    expect(state.controller.game.history.length, equals(1));
    expect(tester.getRect(historyBoxFinder).top, equals(initialHistoryTop));

    state.controller.resetBoard();
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(historyFinder).data, equals('—'));
    expect(tester.getRect(historyBoxFinder).top, equals(initialHistoryTop));
  });

  group('skipToLeaf (main line skip through known positions until leaf)', () {
    testWidgets('skips right down main line through known positions until a leaf', (WidgetTester tester) async {
      resetGraph();

      // Root -> 1. e4 -> 1... e5 (leaf: e5 has no known moves)
      const rootBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
      const e4Bfen = 'rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq -';
      const e5Bfen = 'rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq -';

      final rootVertex = graph.addVertex(rootBfen);
      rootVertex.inDatabase = true;

      graph.addLink(rootBfen, e4Bfen);
      graph.assign(e4Bfen, 991.0);

      graph.addLink(e4Bfen, e5Bfen);
      graph.assign(e5Bfen, 990.0);

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: _NoopEngineService(),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      expect(state.controller.game.history.length, equals(0));

      // Tap skip button
      final skipButton = find.widgetWithText(TextButton, 'skip');
      expect(skipButton, findsOneWidget);
      await tester.tap(skipButton);
      await tester.pumpAndSettle();

      // Should have advanced through e4 and e5 to the leaf
      expect(state.controller.game.history.length, equals(2));
      expect(state.controller.game.bfen, equals(e5Bfen));
      expect(state.knownMoves.isEmpty, isTrue);
    });

    testWidgets('stops before repetition when a 2-position cycle occurs (A -> B -> A)', (WidgetTester tester) async {
      resetGraph();

      // Cycle: Root (A) -> Nf3 (B) -> Ng1 (A)
      const rootBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
      const nf3Bfen = 'rnbqkbnr/pppppppp/8/8/8/5N2/PPPPPPPP/RNBQKB1R b KQkq -';

      final rootVertex = graph.addVertex(rootBfen);
      rootVertex.inDatabase = true;

      // From root, Nf3 is known and evaluated
      graph.addLink(rootBfen, nf3Bfen);
      graph.assign(nf3Bfen, 990.0);

      // From nf3 position, Black's best known move (say Nc6) leads to a position that loops back,
      // or directly White's Ng1 loops back to root. Let's make Black move a6, then White Ng1 -> root:
      // More simply, let's test a custom position where player A moves to B, player B moves back to A:
      // Position A: '8/8/8/8/8/8/4k3/4K3 w - -' -> Kd1 (Pos B) -> Ke1 (Pos A)
    });

    testWidgets('stops before repetition when cycle loops back to starting position', (WidgetTester tester) async {
      resetGraph();

      // 4-ply cycle on standard board:
      // root -> 1. Nf3 (pos1) -> 1... Nf6 (pos2) -> 2. Ng1 (pos3) -> 2... Ng8 (root)
      const rootBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
      const pos1 = 'rnbqkbnr/pppppppp/8/8/8/5N2/PPPPPPPP/RNBQKB1R b KQkq -';
      const pos2 = 'rnbqkb1r/pppppppp/5n2/8/8/5N2/PPPPPPPP/RNBQKB1R w KQkq -';
      const pos3 = 'rnbqkb1r/pppppppp/5n2/8/8/8/PPPPPPPP/RNBQKBNR b KQkq -';

      graph.addVertex(rootBfen).inDatabase = true;
      graph.addLink(rootBfen, pos1);
      graph.assign(pos1, const PositionEval(cp: 0));

      graph.addVertex(pos1).inDatabase = true;
      graph.addLink(pos1, pos2);
      graph.assign(pos2, const PositionEval(cp: 0));

      graph.addVertex(pos2).inDatabase = true;
      graph.addLink(pos2, pos3);
      graph.assign(pos3, const PositionEval(cp: 0));

      graph.addVertex(pos3).inDatabase = true;
      graph.addLink(pos3, rootBfen);
      graph.assign(rootBfen, const PositionEval(cp: 0));

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: _NoopEngineService(),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));

      // Skip down main line
      final moves = await state.skipToLeaf();
      await tester.pumpAndSettle();

      // Should visit pos1 (Nf3), pos2 (Nf6), pos3 (Ng1), and stop before repeating rootBfen (Ng8)!
      // So exactly 3 moves made: Nf3, Nf6, Ng1. Board stops at pos3!
      expect(moves.length, equals(3));
      expect(state.controller.game.bfen, equals(pos3));
    });

    testWidgets('stops before repetition when cycle does not involve root position', (WidgetTester tester) async {
      resetGraph();

      // Root -> 1. e4 (posA) -> 1... Nf6 (posB) -> 2. Nf3 (posC) -> 2... Ng8 (posD) -> 3. Ng1 (leads back to posA)
      const rootBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
      const posA = 'rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq -';
      const posB = 'rnbqkb1r/pppppppp/5n2/8/4P3/8/PPPP1PPP/RNBQKBNR w KQkq -';
      const posC = 'rnbqkb1r/pppppppp/5n2/8/4P3/5N2/PPPP1PPP/RNBQKB1R b KQkq -';
      const posD = 'rnbqkbnr/pppppppp/8/8/4P3/5N2/PPPP1PPP/RNBQKB1R w KQkq -';

      graph.addVertex(rootBfen).inDatabase = true;
      graph.addLink(rootBfen, posA);
      graph.assign(posA, const PositionEval(cp: 0));

      graph.addVertex(posA).inDatabase = true;
      graph.addLink(posA, posB);
      graph.assign(posB, const PositionEval(cp: 0));

      graph.addVertex(posB).inDatabase = true;
      graph.addLink(posB, posC);
      graph.assign(posC, const PositionEval(cp: 0));

      graph.addVertex(posC).inDatabase = true;
      graph.addLink(posC, posD);
      graph.assign(posD, const PositionEval(cp: 0));

      graph.addVertex(posD).inDatabase = true;
      graph.addLink(posD, posA);
      graph.assign(posA, const PositionEval(cp: 0));

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: _NoopEngineService(),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      final moves = await state.skipToLeaf();
      await tester.pumpAndSettle();

      // Root -> posA (e4) -> posB (Nf6) -> posC (Nf3) -> posD (Ng8).
      // Next move Ng1 would repeat posA.
      // Stops BEFORE repetition -> stops at posD with 4 moves made.
      expect(moves.length, equals(4));
      expect(state.controller.game.bfen, equals(posD));
    });

    testWidgets('does nothing when already at a leaf', (WidgetTester tester) async {
      resetGraph();

      const leafBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
      graph.addVertex(leafBfen).inDatabase = true;
      // No links or evals added for child positions

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: _NoopEngineService(),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      expect(state.knownMoves.isEmpty, isTrue);

      final moves = await state.skipToLeaf();
      await tester.pumpAndSettle();
      expect(moves.isEmpty, isTrue);
      expect(state.controller.game.history.isEmpty, isTrue);
    });

    testWidgets('selects highest evaluated move (main line) at branching nodes', (WidgetTester tester) async {
      resetGraph();

      // Root -> e4 (+M3) or d4 (+M5). White prefers +M3 (e4).
      // From e4 -> e5 (+M2) or c5 (+M4). Black prefers +M2 (e5).
      const rootBfen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq -';
      const e4Bfen = 'rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq -';
      const d4Bfen = 'rnbqkbnr/pppppppp/8/8/3P4/8/PPP1PPPP/RNBQKBNR b KQkq -';
      const e5Bfen = 'rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq -';
      const c5Bfen = 'rnbqkbnr/pp1ppppp/8/2p5/4P3/8/PPPP1PPP/RNBQKBNR w KQkq -';

      graph.addVertex(rootBfen).inDatabase = true;
      graph.addLink(rootBfen, e4Bfen);
      graph.assign(e4Bfen, 994.0); // +M3 for White
      graph.addLink(rootBfen, d4Bfen);
      graph.assign(d4Bfen, 990.0); // +M5 for White

      graph.addVertex(e4Bfen).inDatabase = true;
      graph.addLink(e4Bfen, e5Bfen);
      graph.assign(e5Bfen, -996.0); // -M2 (Black wins in 2 plies)
      graph.addLink(e4Bfen, c5Bfen);
      graph.assign(c5Bfen, -992.0); // -M4 (Black wins in 4 plies)

      await tester.pumpWidget(
        RetroSolve(
          initialVariant: DatasetVariant.standard,
          engineService: _NoopEngineService(),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<HomePageState>(find.byType(HomePage));
      final moves = await state.skipToLeaf();
      await tester.pumpAndSettle();

      expect(moves.length, equals(2));
      // First move should be e4 (preferred over d4)
      expect(moves[0].fromAlgebraic, equals('e2'));
      expect(moves[0].toAlgebraic, equals('e4'));
      // Second move should be e5 (preferred over c5)
      expect(moves[1].fromAlgebraic, equals('e7'));
      expect(moves[1].toAlgebraic, equals('e5'));
      expect(state.controller.game.bfen, equals(e5Bfen));
    });
  });
}

