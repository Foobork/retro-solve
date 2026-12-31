import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:retro_solve/chess/chess.dart';
import 'package:retro_solve/dataset_variant.dart';
import 'package:retro_solve/engine/fairy_stockfish_service.dart';
import 'package:retro_solve/graph/graph.dart';
import 'package:retro_solve/retro_solve.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
    _searchTimer = Timer(const Duration(milliseconds: 50), () {
      final chess = Chess();
      if (chess.load(fen)) {
        final moves = chess.generateMoves();
        if (moves.isNotEmpty) {
          final m = moves.first;
          final uci =
              '${m.fromAlgebraic}${m.toAlgebraic}${m.promotion?.name ?? ''}'
                  .toLowerCase();
          _controller.add([
            EngineEvaluation(
              candidateMove: uci,
              centipawns: chess.turn == PlayerColor.white ? 20 : -20,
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
    await _controller.close();
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> pumpApp(
    WidgetTester tester,
    FairyStockfishService engine,
    Size size,
  ) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      RetroSolve(
        initialVariant: DatasetVariant.standard,
        engineService: engine,
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();
  }

  testWidgets('Explore progress bar appears below move history in wide layout',
      (WidgetTester tester) async {
    resetGraph();
    final engine = _MockExploreEngineService();

    await pumpApp(tester, engine, const Size(1200, 900));

    expect(find.byKey(const ValueKey('explore-progress-widget')), findsNothing);

    await tester.tap(find.text('explore'));
    await tester.pump();

    final progressFinder =
        find.byKey(const ValueKey('explore-progress-widget'));
    final moveHistoryFinder = find.byKey(const ValueKey('move-history-text'));
    expect(progressFinder, findsOneWidget);
    expect(moveHistoryFinder, findsOneWidget);
    expect(
      find.descendant(
        of: progressFinder,
        matching: find.byType(LinearProgressIndicator),
      ),
      findsOneWidget,
    );

    // Verify it is positioned below the move history widget.
    final historyBottom = tester.getBottomLeft(moveHistoryFinder).dy;
    final progressTop = tester.getTopLeft(progressFinder).dy;
    expect(progressTop, greaterThan(historyBottom));

    // Stop exploring and let pending timers finish.
    await tester.tap(find.text('stop exploring'));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();

    expect(progressFinder, findsNothing);
  });

  testWidgets('Explore progress bar appears below move history in narrow layout',
      (WidgetTester tester) async {
    resetGraph();
    final engine = _MockExploreEngineService();

    await pumpApp(tester, engine, const Size(600, 1000));

    expect(find.byKey(const ValueKey('explore-progress-widget')), findsNothing);

    await tester.tap(find.text('explore 1-ply'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final progressFinder =
        find.byKey(const ValueKey('explore-progress-widget'));
    final moveHistoryFinder = find.byKey(const ValueKey('move-history-text'));
    expect(progressFinder, findsOneWidget);
    expect(moveHistoryFinder, findsOneWidget);
    expect(
      find.descendant(
        of: progressFinder,
        matching: find.byType(LinearProgressIndicator),
      ),
      findsOneWidget,
    );

    final historyBottom = tester.getBottomLeft(moveHistoryFinder).dy;
    final progressTop = tester.getTopLeft(progressFinder).dy;
    expect(progressTop, greaterThan(historyBottom));

    await tester.tap(find.text('stop 1-ply'));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();

    expect(progressFinder, findsNothing);
  });

  testWidgets('Explore progress shows numbered move line as depth increases',
      (WidgetTester tester) async {
    resetGraph();
    final engine = _MockExploreEngineService();

    await pumpApp(tester, engine, const Size(1200, 900));

    final state = tester.state<HomePageState>(find.byType(HomePage));
    // Load a position on Black's 19th move.
    state.controller.loadFen(
        'r1bqk2r/pppp1ppp/2n2n2/2b1p3/2B1P3/3P1N2/PPP2PPP/RNBQK2R b KQkq - 0 19');
    await tester.pumpAndSettle();

    await tester.tap(find.text('explore'));
    await tester.pump();

    final progressFinder =
        find.byKey(const ValueKey('explore-progress-widget'));
    expect(progressFinder, findsOneWidget);
    expect(
      find.descendant(
        of: progressFinder,
        matching: find.textContaining('Exploring 19... Rb8'),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('stop exploring'));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
  });
}
