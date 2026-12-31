// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:file_selector/file_selector.dart';

import 'chess/chess.dart';
import 'chess/pgn_parser.dart';
import 'dataset_variant.dart';
import 'config.dart';
import 'engine/fairy_stockfish_service.dart';
import 'graph/graph.dart';
import 'graph/graph_export.dart';
import 'graph/graph_import.dart';
import 'gui/chess_board.dart';
import 'gui/chess_board_controller.dart';
import 'persistence/database_service.dart';

class RetroSolve extends StatelessWidget {
  const RetroSolve({
    required this.initialVariant,
    required this.engineService,
    this.autoImportGraph = false,
    this.importGraphOverride,
    Key? key,
  }) : super(key: key);

  final DatasetVariant initialVariant;
  final EngineService engineService;
  final bool autoImportGraph;
  final Future<void> Function(String dataPath)? importGraphOverride;

  @override
  Widget build(BuildContext context) {
    var theme = ThemeData(primarySwatch: Colors.deepPurple);
    return MaterialApp(
      title: 'Retro Solve',
      theme: theme,
      home: HomePage(
        initialVariant: initialVariant,
        engineService: engineService,
        autoImportGraph: autoImportGraph,
        importGraphOverride: importGraphOverride,
      ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({
    required this.initialVariant,
    required this.engineService,
    this.autoImportGraph = false,
    this.importGraphOverride,
    Key? key,
  }) : super(key: key);

  final DatasetVariant initialVariant;
  final EngineService engineService;
  final bool autoImportGraph;
  final Future<void> Function(String dataPath)? importGraphOverride;

  @override
  HomePageState createState() => HomePageState();
}

enum _MoreAction { solve, mateSolver, export_, analyzeGame, exploreHistory, explore1Ply, copyFen, pasteFen, copyMoveHistory, toggleBacksolve, toggleTablebase, toggleAutosolveAfterExplore, skipToLeaf }

class HomePageState extends State<HomePage> with WidgetsBindingObserver {
  StreamSubscription<List<EngineEvaluation>>? _evalSub;
  Timer? _evalTimer;
  List<EngineEvaluation>? _pendingEvals;
  bool _interactiveBacksolving = true;
  bool _enableTablebase = Config.enableRemoteTablebase;
  bool _autosolveAfterExplore = false;

  @visibleForTesting
  bool get interactiveBacksolving => _interactiveBacksolving;

  @visibleForTesting
  void setInteractiveBacksolvingForTesting(bool value) =>
      _toggleInteractiveBacksolving(value);

  @visibleForTesting
  bool get autosolveAfterExplore => _autosolveAfterExplore;

  @visibleForTesting
  void setAutosolveAfterExploreForTesting(bool value) =>
      _toggleAutosolveAfterExplore(value);

  @visibleForTesting
  bool get isExploring1Ply => _isExploring1Ply;

  @visibleForTesting
  Future<void> startExploring1Ply() => _startExploring1Ply();

  @visibleForTesting
  bool get isExploringHistory => _isExploringHistory;

  @visibleForTesting
  Future<void> startExploringHistory() => _startExploringHistory();

  @visibleForTesting
  String get mateSolverTitle => _mateSolverTitle;

  @visibleForTesting
  MateSolverResult? get mateSolverResult => _mateSolverResult;

  @visibleForTesting
  void jumpToFailurePoint() => _jumpToFailurePoint();

  @visibleForTesting
  void returnToStartPoint() => _returnToStartPoint();

  @visibleForTesting
  int get mateSolverNodesCount => _mateSolverNodesCount;

  @visibleForTesting
  int get mateSolverCyclesBacktracked => _mateSolverCyclesBacktracked;

  @visibleForTesting
  Map<int, MateSolverPlyProgress> get mateSolverPlyProgress =>
      Map.unmodifiable(_mateSolverPlyProgress);

  @visibleForTesting
  bool get isMateSolving => _isMateSolving;

  @visibleForTesting
  Future<bool> startMateSolver({int maxDepth = 20, PlayerColor? attackingColor}) =>
      _startMateSolver(maxDepth: maxDepth, attackingColor: attackingColor);

  @visibleForTesting
  void stopMateSolver() => _stopMateSolver();

  @visibleForTesting
  PlayerColor determineAttackingColor() => _determineAttackingColor();

  @visibleForTesting
  Future<void> solveForTesting() => _solve();

  @visibleForTesting
  void setSolvingForTesting(bool value, {double progress = 0.0, String status = ''}) {
    setState(() {
      _isSolving = value;
      _solveProgress = progress;
      _solveStatus = status;
    });
  }

  void _toggleInteractiveBacksolving(bool value) {
    setState(() {
      _interactiveBacksolving = value;
    });
    InteractiveBacksolvingStore.save(value);
  }

  void _toggleAutosolveAfterExplore(bool value) {
    setState(() {
      _autosolveAfterExplore = value;
    });
    AutosolveAfterExploreStore.save(value);
  }



  @override
  Widget build(BuildContext context) {
    final bool isBoardDisabled =
        _isExploring || _isAnalyzingGame || _isExploringHistory || _isBatchEvaluating || _isLoadingVariant || _isPickingFile || _isSolving || _isMateSolving || _isSkippingToLeaf || _isCyborgBusy;

    final lastMove = _controller.game.history.isNotEmpty ? _controller.game.history.last.move : null;
    final lastMoveFrom = lastMove?.fromAlgebraic;
    final lastMoveTo = lastMove?.toAlgebraic;

    var chessboard = IgnorePointer(
      ignoring: isBoardDisabled,
      child: ChessBoard(
        controller: _controller,
        boardColor: BoardColor.brown,
        boardOrientation: _orientation,
        enableUserMoves: !isBoardDisabled,
        lastMoveFrom: lastMoveFrom,
        lastMoveTo: lastMoveTo,
      ),
    );
    var turn = Text(_turn, style: _textStyle);
    var appBar = AppBar(
      title: _isSolving
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('RetroSolve'),
                const SizedBox(width: 8),
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                  ),
                ),
                if (_solveStatus.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      _solveStatus,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.normal,
                        color: Colors.white70,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ],
            )
          : const Text('RetroSolve'),
      actions: [
        DropdownButtonHideUnderline(
          child: DropdownButton<DatasetVariant>(
            value: _variant,
            dropdownColor: Colors.deepPurple.shade50,
            onChanged: isBoardDisabled ? null : (v) => _setVariant(v),
            items: DatasetVariant.values
                .map(
                  (v) => DropdownMenuItem(
                    value: v,
                    child: Text(v.label),
                  ),
                )
                .toList(),
          ),
        ),
        const SizedBox(width: 12),
      ],
    );

    final moreMenu = PopupMenuButton<_MoreAction>(
      tooltip: 'More actions',
      enabled: !isBoardDisabled,
      onSelected: _onMoreAction,
      itemBuilder: (_) => [
        PopupMenuItem(
          value: _MoreAction.solve,
          enabled: !_isSolving && !_isMateSolving,
          child: Row(
            children: [
              const Text('Solve'),
              if (_isSolving) ...[
                const SizedBox(width: 8),
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ],
            ],
          ),
        ),
        PopupMenuItem(
          value: _MoreAction.mateSolver,
          enabled: !_isSolving && !_isExploring && !_isExploringHistory && !_isAnalyzingGame,
          child: Row(
            children: [
              Text(_isMateSolving ? 'Stop Mate Solver' : 'Mate Solver'),
              if (_isMateSolving) ...[
                const SizedBox(width: 8),
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ],
            ],
          ),
        ),
        const PopupMenuItem(
          value: _MoreAction.export_,
          child: Text('Export'),
        ),
        const PopupMenuItem(
          value: _MoreAction.analyzeGame,
          child: Text('Analyze Game'),
        ),
        PopupMenuItem(
          value: _MoreAction.exploreHistory,
          enabled: !isBoardDisabled,
          child: const Text('Explore move history'),
        ),
        PopupMenuItem(
          value: _MoreAction.explore1Ply,
          enabled: !isBoardDisabled,
          child: const Text('Explore legal moves (1-ply)'),
        ),
        PopupMenuItem(
          value: _MoreAction.skipToLeaf,
          enabled: !isBoardDisabled,
          child: const Text('Skip to leaf (main line)'),
        ),
        PopupMenuItem(
          value: _MoreAction.pasteFen,
          enabled: !isBoardDisabled,
          child: const Text('Paste FEN from clipboard'),
        ),
        const PopupMenuItem(
          value: _MoreAction.copyFen,
          child: Text('Copy FEN to clipboard'),
        ),
        const PopupMenuItem(
          value: _MoreAction.copyMoveHistory,
          child: Text('Copy move history to clipboard'),
        ),
        const PopupMenuDivider(),
        CheckedPopupMenuItem<_MoreAction>(
          value: _MoreAction.toggleBacksolve,
          checked: _interactiveBacksolving,
          child: const Text('Interactive Backsolving'),
        ),
        CheckedPopupMenuItem<_MoreAction>(
          value: _MoreAction.toggleTablebase,
          checked: _enableTablebase,
          child: const Text('Online Tablebase (DTW)'),
        ),
        CheckedPopupMenuItem<_MoreAction>(
          value: _MoreAction.toggleAutosolveAfterExplore,
          checked: _autosolveAfterExplore,
          child: const Text('Auto-solve after explore'),
        ),
      ],
    );

    final actionButtons = Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 2,
      runSpacing: 2,
      children: [
        _button("reset", (isBoardDisabled || _isCyborgMode) ? null : _reset),
        _button("back", (_isExploring || _isAnalyzingGame || _isExploringHistory || _isBatchEvaluating || _isLoadingVariant || _isPickingFile || _isSolving || _isMateSolving || _isSkippingToLeaf) ? null : _back,
            tooltip: _isCyborgMode ? "Backtrack to last human move" : null),
        _button("skip", (isBoardDisabled || _isCyborgMode) ? null : _skipToLeaf, tooltip: "Skip to leaf down main line"),
        _button("flip", _flip),
        _button(_isCyborgMode ? "stop cyborg" : "cyborg",
            (_isPickingFile || _isExploring || _isAnalyzingGame || _isExploringHistory || _isSolving || _isMateSolving || _isSkippingToLeaf)
                ? null
                : _cyborgToggle,
            tooltip: _isCyborgMode ? "Stop Cyborg Mode" : "Start Cyborg Mode (human-in-the-loop mate solver)"),
        _button(_isExploring && !_isExploring1Ply ? "stop exploring" : "explore",
            (_isCyborgMode || _isPickingFile || _isExploring1Ply || _isMateSolving || ((_isAnalyzingGame || _isExploringHistory) && !_isExploring)) ? null : _exploreToggle),
        _button(_isExploring1Ply ? "stop 1-ply" : "explore 1-ply",
            (_isCyborgMode || _isPickingFile || _isAnalyzingGame || _isExploringHistory || _isMateSolving || (_isExploring && !_isExploring1Ply))
                ? null
                : _explore1PlyToggle),
        if (_isMateSolving)
          _button("stop mate", _stopMateSolver),
        moreMenu,
        if (Config.showBatchEval)
          _button("batch eval", isBoardDisabled ? null : _batchEval),
      ],
    );

    var body = LayoutBuilder(
      builder: (context, constraints) {
        final isNarrow = constraints.maxWidth < 800;

        if (isNarrow) {
          final boardSize = (constraints.maxWidth - 24).clamp(100.0, 440.0);
          return SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: boardSize,
                  child: chessboard,
                ),
                const SizedBox(height: 8),
                turn,
                const SizedBox(height: 4),
                actionButtons,
                const Divider(height: 20),
                Wrap(
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.start,
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    _evaluationWidget(width: 280),
                    _engineWidget(width: 280),
                  ],
                ),
                if (_isAnalyzingGame || _isExploringHistory) ...[
                  const SizedBox(height: 12),
                  _analyzeGameProgress(),
                ],
                if (Config.showBatchEval && _isBatchEvaluating) ...[
                  const SizedBox(height: 12),
                  _batchEvalProgress(),
                ],
                const SizedBox(height: 16),
                const Text('Known Moves',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                const SizedBox(height: 8),
                _movesTable(),
                const SizedBox(height: 16),
                _moveHistoryWidget(width: (constraints.maxWidth - 24).clamp(280.0, 572.0)),
                if (_isExploring && !_isAnalyzingGame && !_isExploringHistory) ...[
                  const SizedBox(height: 12),
                  _exploreProgressWidget(width: (constraints.maxWidth - 24).clamp(280.0, 572.0)),
                ],
                if (_isCyborgMode) ...[
                  const SizedBox(height: 12),
                  _cyborgStatusBanner(width: (constraints.maxWidth - 24).clamp(280.0, 572.0)),
                ],
                if (_isSolving) ...[
                  const SizedBox(height: 12),
                  _solveProgressWidget(width: (constraints.maxWidth - 24).clamp(280.0, 572.0)),
                ],
                if (_isMateSolving || _mateSolverResult != null) ...[
                  const SizedBox(height: 12),
                  _mateSolverCard(width: (constraints.maxWidth - 24).clamp(280.0, 572.0)),
                ],
                const SizedBox(height: 32),
              ],
            ),
          );
        }

                final double columnWidth = constraints.maxWidth >= 1100
                    ? 340.0
                    : (constraints.maxWidth >= 950 ? 310.0 : 280.0);
                return Center(
                  child: _padded(
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            children: <Widget>[
                              Expanded(
                                child: Center(
                                  child: chessboard,
                                ),
                              ),
                              const SizedBox(height: 6),
                              turn,
                              const SizedBox(height: 4),
                              actionButtons,
                            ],
                          ),
                        ),
                        const SizedBox(width: 16),
                        SizedBox(
                          width: columnWidth * 2 + 16,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              SizedBox(
                                height: _maxKnownMovesHeight + 92.0,
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    SizedBox(
                                      width: columnWidth,
                                      child: _movesColumn(columnWidth),
                                    ),
                                    const SizedBox(width: 16),
                                    SizedBox(
                                      width: columnWidth,
                                      child: _engineColumn(columnWidth),
                                    ),
                                  ],
                                ),
                              ),
                              Expanded(
                                child: SingleChildScrollView(
                                  child: _padded(
                                    Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        _moveHistoryWidget(width: columnWidth * 2),
                                        if (_isExploring && !_isAnalyzingGame && !_isExploringHistory) ...[
                                          const SizedBox(height: 12),
                                          _exploreProgressWidget(width: columnWidth * 2),
                                        ],
                                        if (_isCyborgMode) ...[
                                          const SizedBox(height: 12),
                                          _cyborgStatusBanner(width: columnWidth * 2),
                                        ],
                                        if (_isSolving) ...[
                                          const SizedBox(height: 12),
                                          _solveProgressWidget(width: columnWidth * 2),
                                        ],
                                        if (_isMateSolving || _mateSolverResult != null) ...[
                                          const SizedBox(height: 12),
                                          _mateSolverCard(width: columnWidth * 2),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );
      },
    );

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): _pasteFenFromClipboard,
        const SingleActivator(LogicalKeyboardKey.keyV, meta: true): _pasteFenFromClipboard,
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          appBar: appBar,
          body: Stack(
            children: [
              body,
              if (_isLoadingVariant)
                ColoredBox(
                  color: const Color(0x66000000),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        if (_loadingMessage != null) ...[
                          const SizedBox(height: 16),
                          Text(
                            _loadingMessage!,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  final _controller = ChessBoardController();
  @visibleForTesting
  ChessBoardController get controller => _controller;
  @visibleForTesting
  void setEngineEvalsForTesting(List<EngineEvaluation> evals) {
    setState(() {
      _engineEvals = evals;
    });
  }
  final _textStyle = const TextStyle(fontSize: 20);

  late DatasetVariant _variant;
  bool _isLoadingVariant = false;
  String? _loadingMessage;
  List<MoveInfo> _knownMoves = [];
  String _bfen = "";
  String _eval = "";
  List<EngineEvaluation> _engineEvals = [];
  bool _engineAvailable = false;
  bool _engineEvalPending = false;
  String _turn = "";
  PlayerColor _orientation = white;
  final TextEditingController _evalController = TextEditingController();
  final ScrollController _knownMovesScrollController = ScrollController();
  @visibleForTesting
  ScrollController get knownMovesScrollController => _knownMovesScrollController;

  bool _isBatchEvaluating = false;
  bool _isExploring = false;
  bool _isExploring1Ply = false;
  bool _isExploringHistory = false;
  int _exploreProgress = 0;
  int _exploreTotal = 0;
  int _exploreNodesEvaluated = 0;
  int _exploreRootHistoryLen = 0;
  String _exploreStatus = "";
  bool _isMateSolving = false;
  bool _isCyborgMode = false;
  bool _isCyborgBusy = false;
  PlayerColor _cyborgAttackingColor = white;
  String _cyborgStatus = '';
  String? _cyborgWaitingBfen;
  int _cyborgSeq = 0;

  @visibleForTesting
  bool get isCyborgMode => _isCyborgMode;

  @visibleForTesting
  bool get isCyborgBusy => _isCyborgBusy;

  @visibleForTesting
  String get cyborgStatus => _cyborgStatus;

  @visibleForTesting
  PlayerColor get cyborgAttackingColor => _cyborgAttackingColor;

  @visibleForTesting
  Future<void> startCyborgModeForTest({PlayerColor? attackingColor}) =>
      _startCyborgMode(attackingColor: attackingColor);

  @visibleForTesting
  void stopCyborgModeForTest() => _stopCyborgMode();

  @visibleForTesting
  void backForTest() => _back();
  String _mateSolverTitle = "";
  String _mateSolverStatus = "";
  int _mateSolverNodesCount = 0;
  int _mateSolverCyclesBacktracked = 0;
  final Map<int, MateSolverPlyProgress> _mateSolverPlyProgress = {};
  MateSolverResult? _mateSolverResult;
  int _evalProgress = 0;
  int _evalTotal = 0;
  String _batchTimeText = "";

  bool _isSolving = false;
  double _solveProgress = 0.0;
  String _solveStatus = "";
  @visibleForTesting
  bool get isSolving => _isSolving;

  bool _isSkippingToLeaf = false;
  @visibleForTesting
  bool get isSkippingToLeaf => _isSkippingToLeaf;

  bool _isAnalyzingGame = false;
  bool _isPickingFile = false;
  int _analyzeProgress = 0;
  int _analyzeTotal = 0;
  String _analyzeTimeText = "";
  String _analyzeChapterText = "";
  final Stopwatch _analyzeStopwatch = Stopwatch();

  @visibleForTesting
  String formatMoveWithNumber(String move) {
    if (move.isEmpty || move == '—') return move;
    if (RegExp(r'^\d+\.{1,3}\s*').hasMatch(move)) return move;
    final isWhite = _controller.game.turn == white;
    final num = _controller.game.moveNumber;
    return isWhite ? '$num. $move' : '$num... $move';
  }

  TableRow _buildMoveRow(String move, String evalStr, {Color? color}) {
    final displayText = formatMoveWithNumber(move);
    return TableRow(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8.0, right: 20.0),
          child: Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, 0),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                alignment: Alignment.centerLeft,
              ),
              onPressed: _isExploring || move == '—'
                  ? null
                  : () => _controller.makeMoveWithNormalNotation(move),
              child: Text(displayText,
                  softWrap: false,
                  maxLines: 1,
                  style: TextStyle(
                      fontSize: 20, fontWeight: FontWeight.bold, color: color)),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 8.0, right: 12.0),
          child: Text(
            evalStr,
            softWrap: false,
            maxLines: 1,
            style: TextStyle(
                fontSize: 20,
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()]),
            textAlign: TextAlign.right,
          ),
        ),
      ],
    );
  }

  static const int _maxVisibleKnownMoves = 8;
  static const double _moveRowHeight = 37.0;
  static const double _maxKnownMovesHeight = _maxVisibleKnownMoves * _moveRowHeight;

  Widget _movesTable() {
    var rows = _knownMoves.map((MoveInfo info) {
      String evalStr = "";
      if (info.eval != null) {
        evalStr = info.eval!.format(isMove: true);
      }
      return _buildMoveRow(info.move, evalStr);
    }).toList();

    return _padded(
      ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: _maxKnownMovesHeight),
        child: Scrollbar(
          controller: _knownMovesScrollController,
          thumbVisibility: _knownMoves.length > _maxVisibleKnownMoves ? true : null,
          child: SingleChildScrollView(
            controller: _knownMovesScrollController,
            padding: const EdgeInsets.only(right: 16.0),
            child: Table(
              columnWidths: const <int, TableColumnWidth>{
                0: IntrinsicColumnWidth(),
                1: IntrinsicColumnWidth(),
              },
              children: rows,
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
            ),
          ),
        ),
      ),
    );
  }

  Widget _movesColumn([double? width]) {
    final widgetWidth = (width != null ? width - 16 : 280.0).clamp(240.0, 340.0);
    return _padded(
      Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          _evaluationWidget(width: widgetWidth),
          Flexible(
            child: _movesTable(),
          ),
        ],
      ),
    );
  }

  Widget _solveProgressWidget({double? width}) {
    final percent = _solveProgress.clamp(0.0, 1.0);
    return Container(
      width: width ?? double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      margin: const EdgeInsets.only(bottom: 8.0),
      decoration: BoxDecoration(
        color: Colors.deepPurple.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.deepPurple.shade200),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.deepPurple.shade700),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  _solveStatus.isNotEmpty ? _solveStatus : "Solving graph...",
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.deepPurple.shade900,
                    fontWeight: FontWeight.bold,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: percent > 0 ? percent : null,
              minHeight: 6,
              backgroundColor: Colors.deepPurple.shade100,
              valueColor: AlwaysStoppedAnimation<Color>(Colors.deepPurple.shade600),
            ),
          ),
        ],
      ),
    );
  }

  Widget _exploreProgressWidget({double? width}) {
    final double? percent = _exploreTotal > 0
        ? (_exploreProgress / _exploreTotal).clamp(0.0, 1.0)
        : null;
    final String defaultTitle =
        _isExploring1Ply ? "Exploring 1-ply..." : "Exploring...";
    final String detailText;
    if (_exploreTotal > 0) {
      final pctText = ((percent ?? 0.0) * 100).toStringAsFixed(0);
      detailText =
          "$_exploreProgress / $_exploreTotal ($pctText%) • $_exploreNodesEvaluated evaluated";
    } else {
      detailText = _exploreNodesEvaluated > 0
          ? "$_exploreNodesEvaluated evaluated"
          : "Analyzing position...";
    }

    return Container(
      key: const ValueKey('explore-progress-widget'),
      width: width ?? double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      margin: const EdgeInsets.only(bottom: 8.0),
      decoration: BoxDecoration(
        color: Colors.teal.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.teal.shade200),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor:
                      AlwaysStoppedAnimation<Color>(Colors.teal.shade700),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  _exploreStatus.isNotEmpty ? _exploreStatus : defaultTitle,
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.teal.shade900,
                    fontWeight: FontWeight.bold,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: percent,
              minHeight: 6,
              backgroundColor: Colors.teal.shade100,
              valueColor: AlwaysStoppedAnimation<Color>(Colors.teal.shade600),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            detailText,
            style: TextStyle(fontSize: 11, color: Colors.teal.shade800),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  String _formatDuration(Duration d) {
    if (d.inHours > 0) {
      final hours = d.inHours;
      final minutes = d.inMinutes % 60;
      final seconds = d.inSeconds % 60;
      return '${hours}h ${minutes}m ${seconds}s';
    } else if (d.inMinutes > 0) {
      final minutes = d.inMinutes;
      final seconds = d.inSeconds % 60;
      return '${minutes}m ${seconds}s';
    } else {
      return '${(d.inMilliseconds / 1000).toStringAsFixed(1)}s';
    }
  }

  Widget _mateSolverCard({double? width}) {
    if (_isMateSolving) {
      return _mateSolverProgressWidget(width: width);
    } else if (_mateSolverResult != null) {
      return _mateSolverResultWidget(width: width);
    }
    return const SizedBox.shrink();
  }

  Widget _mateSolverResultWidget({double? width}) {
    if (_mateSolverResult == null) return const SizedBox.shrink();
    final result = _mateSolverResult!;

    final Color bgColor;
    final Color borderColor;
    final Color primaryColor;
    final IconData icon;

    if (result.proven) {
      bgColor = Colors.green.shade50;
      borderColor = Colors.green.shade300;
      primaryColor = Colors.green.shade900;
      icon = Icons.check_circle_outline;
    } else if (result.stopped) {
      bgColor = Colors.grey.shade100;
      borderColor = Colors.grey.shade400;
      primaryColor = Colors.grey.shade900;
      icon = Icons.stop_circle_outlined;
    } else {
      bgColor = Colors.amber.shade50;
      borderColor = Colors.amber.shade400;
      primaryColor = Colors.brown.shade900;
      icon = Icons.error_outline;
    }

    return Container(
      width: width ?? double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      margin: const EdgeInsets.only(bottom: 8.0),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: primaryColor, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  result.title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                    color: primaryColor,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  result.message,
                  style: TextStyle(
                    fontSize: 13,
                    color: primaryColor,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Nodes explored: ${result.nodes} • Time: ${_formatDuration(result.elapsed)}${result.cyclesBacktracked > 0 ? ' • Cycles backtracked: ${result.cyclesBacktracked}' : ''}',
                  style: TextStyle(
                    fontSize: 12,
                    color: primaryColor.withValues(alpha: 0.85),
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (!result.proven && result.failureMoves != null && result.failureMoves!.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Builder(
                    builder: (context) {
                      final isAtFailure =
                          result.failureBfen != null && _controller.game.bfen == result.failureBfen;
                      return OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: primaryColor,
                          side: BorderSide(color: primaryColor.withValues(alpha: 0.5)),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          minimumSize: const Size(0, 28),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: Icon(
                          isAtFailure ? Icons.replay : Icons.arrow_forward,
                          size: 14,
                        ),
                        label: Text(
                          isAtFailure
                              ? 'Return to start'
                              : 'Jump to failure (${result.failureMoves!.length} ${result.failureMoves!.length == 1 ? 'ply' : 'plies'})',
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                        onPressed: isAtFailure ? _returnToStartPoint : _jumpToFailurePoint,
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 18),
            color: primaryColor,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            tooltip: 'Dismiss',
            onPressed: () {
              setState(() {
                _mateSolverResult = null;
              });
            },
          ),
        ],
      ),
    );
  }

  void _jumpToFailurePoint() {
    final result = _mateSolverResult;
    if (result == null || result.failureMoves == null || result.failureMoves!.isEmpty) return;

    if (result.rootBfen != null) {
      while (_controller.game.bfen != result.rootBfen && _controller.game.history.isNotEmpty) {
        _controller.undoMove();
      }
      if (_controller.game.bfen != result.rootBfen && result.rootFen != null) {
        _controller.load(result.rootFen!);
      }
    }

    for (final move in result.failureMoves!) {
      final san = _controller.game.moveToSan(move);
      final success = _controller.makeMoveWithNormalNotation(san);
      if (!success) {
        if (move.promotion != null) {
          _controller.makeMoveWithPromotion(
            from: move.fromAlgebraic,
            to: move.toAlgebraic,
            pieceToPromoteTo: move.promotion!.name.toUpperCase(),
          );
        } else {
          _controller.makeMove(
            from: move.fromAlgebraic,
            to: move.toAlgebraic,
          );
        }
      }
    }

    if (result.failureFen != null && _controller.game.fen != result.failureFen) {
      _controller.load(result.failureFen!);
    }

    if (mounted) {
      setState(_update);
      _requestEngineEval();
    }
  }

  void _returnToStartPoint() {
    final result = _mateSolverResult;
    if (result == null || result.rootBfen == null) return;

    while (_controller.game.bfen != result.rootBfen && _controller.game.history.isNotEmpty) {
      _controller.undoMove();
    }
    if (_controller.game.bfen != result.rootBfen && result.rootFen != null) {
      _controller.load(result.rootFen!);
    }

    if (mounted) {
      setState(_update);
      _requestEngineEval();
    }
  }

  Widget _matePlyProgressBar(MateSolverPlyProgress progress) {
    final pct = progress.total > 0 ? (progress.current / progress.total).clamp(0.0, 1.0) : 0.0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.0),
      child: Row(
        children: [
          SizedBox(
            width: 38,
            child: Text(
              'P${progress.ply}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: Colors.deepPurple.shade800,
              ),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: pct,
                minHeight: 8,
                backgroundColor: Colors.deepPurple.shade100,
                valueColor: AlwaysStoppedAnimation<Color>(Colors.deepPurple.shade600),
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 52,
            child: Text(
              '${progress.current}/${progress.total}',
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: 11,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w600,
                color: Colors.deepPurple.shade900,
              ),
            ),
          ),
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 44, maxWidth: 80),
            child: Text(
              progress.moveSan,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: Colors.deepPurple.shade900,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _mateSolverProgressWidget({double? width}) {
    final sortedPlies = _mateSolverPlyProgress.keys.toList()..sort();
    return Container(
      width: width ?? double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      margin: const EdgeInsets.only(bottom: 8.0),
      decoration: BoxDecoration(
        color: Colors.deepPurple.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.deepPurple.shade200),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.deepPurple.shade700),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  _mateSolverTitle.isNotEmpty ? _mateSolverTitle : "Searching for forced mate...",
                  style: TextStyle(
                    fontSize: 14,
                    color: Colors.deepPurple.shade900,
                    fontWeight: FontWeight.bold,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
          if (sortedPlies.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.deepPurple.shade100.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: Colors.deepPurple.shade200.withValues(alpha: 0.6)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final p in sortedPlies)
                    _matePlyProgressBar(_mateSolverPlyProgress[p]!),
                ],
              ),
            ),
          ],
          if (_mateSolverStatus.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              _mateSolverStatus,
              style: TextStyle(
                fontSize: 13,
                color: Colors.deepPurple.shade900,
                fontWeight: FontWeight.w600,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
    );
  }

  Widget _batchEvalProgress() {
    final percent = _evalTotal > 0 ? (_evalProgress / _evalTotal).clamp(0.0, 1.0) : 0.0;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      margin: const EdgeInsets.only(bottom: 8.0),
      decoration: BoxDecoration(
        color: Colors.blue.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.blue.shade200),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            "Evaluating $_evalProgress / $_evalTotal (${(percent * 100).toStringAsFixed(1)}%)",
            style: const TextStyle(
              fontSize: 13,
              color: Colors.blue,
              fontWeight: FontWeight.bold,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: percent,
              minHeight: 6,
              backgroundColor: Colors.blue.shade100,
              valueColor: const AlwaysStoppedAnimation<Color>(Colors.blue),
            ),
          ),
          const SizedBox(height: 4),
          SizedBox(
            height: 16,
            child: Text(
              _batchTimeText.isNotEmpty ? _batchTimeText : "Calculating ETA...",
              style: TextStyle(fontSize: 11, color: Colors.blueGrey.shade700),
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    );
  }

  Widget _analyzeGameProgress() {
    final percent = _analyzeTotal > 0
        ? (_analyzeProgress / _analyzeTotal).clamp(0.0, 1.0)
        : 0.0;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      margin: const EdgeInsets.only(bottom: 8.0),
      decoration: BoxDecoration(
        color: Colors.blue.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.blue.shade200),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_analyzeChapterText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 2.0),
              child: Text(
                _analyzeChapterText,
                style: TextStyle(
                  fontSize: 12,
                  color: Colors.blue.shade900,
                  fontWeight: FontWeight.w600,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
              ),
            ),
          Text(
            "Position $_analyzeProgress / $_analyzeTotal (${(percent * 100).toStringAsFixed(1)}%)",
            style: const TextStyle(
              fontSize: 13,
              color: Colors.blue,
              fontWeight: FontWeight.bold,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: percent,
              minHeight: 6,
              backgroundColor: Colors.blue.shade100,
              valueColor: const AlwaysStoppedAnimation<Color>(Colors.blue),
            ),
          ),
          const SizedBox(height: 4),
          SizedBox(
            height: 16,
            child: Text(
              _analyzeTimeText.isNotEmpty ? _analyzeTimeText : "Calculating ETA...",
              style: TextStyle(fontSize: 11, color: Colors.blueGrey.shade700),
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    );
  }

  _engineColumn([double? width]) {
    final widgetWidth = (width != null ? width - 16 : 280.0).clamp(240.0, 340.0);
    return _padded(
      Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (_isAnalyzingGame || _isExploringHistory)
            _analyzeGameProgress(),
          if (Config.showBatchEval && _isBatchEvaluating)
            _batchEvalProgress(),
          Expanded(
            child: SingleChildScrollView(
              child: _engineWidget(width: widgetWidth),
            ),
          ),
        ],
      ),
    );
  }

  HomePageState() {
    _update();
    _controller.addListener(_chessBoardListener);
    graph.onNodeUpdated = (bfen, assigned, computed) {
      DatabaseService.instance.upsertNode(bfen, assigned, computed);
    };
    graph.onEdgeAdded = (source, target) {
      DatabaseService.instance.upsertEdge(source, target);
    };
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _variant = widget.initialVariant;
    _controller.setGame(_createGameForVariant(_variant));
    _controller.game.reset();
    _engineAvailable = widget.engineService.isEngineAvailable;
    if (widget.autoImportGraph) {
      _isLoadingVariant = true;
      _loadingMessage = 'Loading database...';
      _initStartup();
    }
    InteractiveBacksolvingStore.load().then((val) {
      if (mounted) setState(() => _interactiveBacksolving = val);
    });
    TablebaseStore.load().then((val) {
      if (mounted) {
        setState(() {
          _enableTablebase = val;
          Config.enableRemoteTablebase = val;
          Config.enableLocalTablebase = val;
        });
      }
    });
    AutosolveAfterExploreStore.load().then((val) {
      if (mounted) setState(() => _autosolveAfterExplore = val);
    });
    _evalSub = widget.engineService.evaluationStream.listen((evals) {
      if (!mounted || _isBatchEvaluating) return;
      _pendingEvals = evals;
      if (_evalTimer == null || !_evalTimer!.isActive) {
        _evalTimer = Timer(const Duration(milliseconds: 150), () async {
          if (!mounted || _pendingEvals == null) return;
          final currentFen = _controller.game.fen;
          final currentKey = EngineCache.canonicalKey(_variant, currentFen);
          final whiteToMove = _controller.game.turn == white;
          final validEvals = _pendingEvals!
              .where((e) =>
                  (e.centipawns != null || e.mate != null) &&
                  e.fen != null &&
                  EngineCache.canonicalKey(_variant, e.fen!) == currentKey &&
                  (e.candidateMove == null ||
                      EngineCache.isMoveColorConsistentWithFen(currentFen, e.candidateMove!)))
              .map((e) => e.asWhitePerspective(whiteToMove: whiteToMove))
              .toList();

          setState(() {
            _engineEvalPending = widget.engineService.isSearching;
            if (validEvals.isNotEmpty) {
              _engineEvals = validEvals;
            }
          });

          // Auto-populate node directly if not in database and depth is sufficient
          if (_isExploring || _isMateSolving || _isAnalyzingGame || _isBatchEvaluating || _isCyborgBusy) return;
          final bfen = _controller.game.bfen;
          final existingAssigned = graph.v[bfen]?.assigned;
          if (_engineEvals.isNotEmpty) {
            final bestEval = _engineEvals.first;
            final bool isSufficient = bestEval.dtw != null ||
                bestEval.mate != null ||
                bestEval.isPseudoMate ||
                (bestEval.depth != null && bestEval.depth! >= 16) ||
                (!widget.engineService.isSearching &&
                    bestEval.depth != null);
            if (bestEval.fen != null &&
                EngineCache.canonicalKey(_variant, bestEval.fen!) == currentKey &&
                isSufficient) {
              final posEval = _engineEvalToPositionEval(bestEval, _controller.game.turn == white);
              if (posEval != null) {
                // DTW overrides engine eval:
                // Only assign if node has no assigned eval, or if new eval has DTW and existing lacks DTW
                final canAssign = existingAssigned == null ||
                    (posEval.dtw != null && existingAssigned.dtw == null);
                if (canAssign) {
                  graph.assign(bfen, posEval);
                  graph.v[bfen]?.inDatabase = true;
                if (_interactiveBacksolving) {
                  if (graph is CachedGraph) {
                    await (graph as CachedGraph).solveBfenAsync(bfen);
                  } else {
                    graph.solveBfen(bfen);
                  }
                }
                  if (mounted && _controller.game.bfen == bfen) {
                    setState(() {
                      _knownMovesToSan();
                      final assigned = graph.v[bfen]?.assigned;
                      final computed = graph.v[bfen]?.computed;
                      if (computed != null) {
                        final bool isSameAsAssigned = assigned != null && computed == assigned;
                        _eval = isSameAsAssigned
                            ? assigned.format()
                            : '(${computed.format()})';
                      } else if (assigned != null) {
                        _eval = assigned.format();
                      }
                      if (_evalController.text != _eval) {
                        _evalController.text = _eval;
                      }
                    });
                  }
                }
                if (mounted && _controller.game.bfen == bfen) {
                  _wakeCyborgIfDtwFound(bfen);
                }
              }
            }
          }
        });
    }
  });
    _update();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _knownMovesScrollController.dispose();
    _evalController.dispose();
    _evalTimer?.cancel();
    _evalSub?.cancel();
    widget.engineService.dispose();
    TablebaseService.instance.unregisterClient();
    super.dispose();
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await TablebaseService.instance.unregisterClient();
    return AppExitResponse.exit;
  }

  Future<void> _initStartup() async {
    // Let the loading overlay paint before starting background tasks
    await Future<void>.delayed(const Duration(milliseconds: 16));
    if (!mounted) return;

    // Start engine concurrently in background
    widget.engineService.start().then((_) {
      if (mounted) {
        setState(() {
          _engineAvailable = widget.engineService.isEngineAvailable;
        });
        if (!_isLoadingVariant) {
          _update();
        }
      }
    }).catchError((e, st) {
      print('[RetroSolve] Error starting engine: $e\n$st');
    });

    // Ensure tablebase sidecar server is running concurrently in background if enabled
    if (TablebaseService.instance.isLocalEnabled &&
        Config.autoLaunchTablebaseServer) {
      TablebaseService.instance.ensureServerRunning().then((ready) {
        if (ready && mounted) {
          print(
              '[tablebase] Sidecar server ready and registered (client: ${TablebaseService.instance.clientId})');
        }
      }).catchError((e, st) {
        print('[tablebase] Error ensuring tablebase server: $e\n$st');
      });
    }

    try {
      graph.onNodeUpdated = (bfen, assigned, computed) {
        DatabaseService.instance.upsertNode(bfen, assigned, computed);
      };
      graph.onEdgeAdded = (source, target) {
        DatabaseService.instance.upsertEdge(source, target);
      };
      if (widget.importGraphOverride != null) {
        await widget.importGraphOverride!(_variant.dataPath);
      } else {
        await importGraph(_variant.dataPath);
      }
    } catch (e, st) {
      print('[RetroSolve] Error importing graph on startup: $e\n$st');
    } finally {
      if (mounted) {
        setState(() {
          _isLoadingVariant = false;
          _loadingMessage = null;
          _engineAvailable = widget.engineService.isEngineAvailable;
          _update();
        });
        _chessBoardListener();
      }
    }
  }

  Future<void> _setVariant(DatasetVariant? v) async {
    if (v == null) return;
    if (v == _variant) return;
    if (_isCyborgMode) {
      _stopCyborgMode();
    }

    setState(() {
      _variant = v;
      _isLoadingVariant = true;
      _loadingMessage = 'Loading ${v.label}...';
    });

    _controller.removeListener(_chessBoardListener);

    try {
      await widget.engineService.setVariant(_variant);
      await widget.engineService.newGame();
      _controller.setGame(_createGameForVariant(_variant));
      _controller.resetBoard();

      // Let the loading overlay paint before we block.
      await Future<void>.delayed(const Duration(milliseconds: 16));

      resetGraph();
      // Re-hook the callback after reset
      graph.onNodeUpdated = (bfen, assigned, computed) {
        DatabaseService.instance.upsertNode(bfen, assigned, computed);
      };
      graph.onEdgeAdded = (source, target) {
        DatabaseService.instance.upsertEdge(source, target);
      };

      if (widget.importGraphOverride != null) {
        await widget.importGraphOverride!(_variant.dataPath);
      } else {
        await importGraph(_variant.dataPath);
      }
      await DatasetVariantStore.save(_variant);
    } catch (e, st) {
      print('[RetroSolve] Error switching variant to $v: $e\n$st');
    } finally {
      _controller.addListener(_chessBoardListener);
      if (mounted) {
        setState(() {
          _isLoadingVariant = false;
          _loadingMessage = null;
          _update();
        });
        _chessBoardListener();
      }
    }
  }

  int _chessBoardListenerSeq = 0;

  void _chessBoardListener() async {
    if (_isLoadingVariant) return;
    final seq = ++_chessBoardListenerSeq;
    var game = _controller.game.copy();
    String a = game.bfen;

    List<Move> moves = game.generateMoves();
    final childBfens = <String>[];
    for (var move in moves) {
      game.makeMove(move);
      childBfens.add(game.bfen);
      game.undo();
    }

    if (graph is CachedGraph) {
      await (graph as CachedGraph).prefetchPositions([a, ...childBfens]);
    }

    if (!mounted || seq != _chessBoardListenerSeq) return;

    if (game.gameOver) {
      final score = game.terminalEvaluation;
      if (score != null && graph.v[a]?.assigned == null) {
        graph.assign(a, score);
      }
      if (mounted && seq == _chessBoardListenerSeq) {
        setState(_update);
      }
      if (_interactiveBacksolving && !_isExploring && !_isAnalyzingGame) {
        if (graph is CachedGraph) {
          (graph as CachedGraph).solveBfenAsync(a).then((_) {
            if (mounted && seq == _chessBoardListenerSeq) setState(_update);
          });
        } else {
          graph.solveBfen(a);
          if (mounted && seq == _chessBoardListenerSeq) setState(_update);
        }
      }
      return;
    }

    final bool parentIsWhite = game.turn == white;
    bool hasNewTerminalAssignment = false;
    for (int i = 0; i < moves.length; i++) {
      final move = moves[i];
      final b = childBfens[i];
      game.makeMove(move);
      if (game.gameOver) {
        final score = game.terminalEvaluation;
        final posEval = PositionEval.fromLegacyScore(score);
        if (posEval != null &&
            (posEval.result?.isWinFor(parentIsWhite) == true || moves.length == 1) &&
            graph.v[b]?.assigned == null) {
          graph.assign(b, posEval);
          hasNewTerminalAssignment = true;
        }
      }
      game.undo();
      graph.addLink(a, b);
    }

    // Immediately render board position, known moves table, and current eval
    if (mounted && seq == _chessBoardListenerSeq) {
      setState(_update);
    }

    // Backsolve asynchronously in background only when needed without blocking navigation
    if (_interactiveBacksolving && !_isExploring && !_isAnalyzingGame && !_isCyborgBusy) {
      if (graph is CachedGraph) {
        (graph as CachedGraph).solveBfenAsync(a).then((_) {
          if (mounted && seq == _chessBoardListenerSeq) {
            setState(_update);
            _wakeCyborgIfDtwFound(a);
          }
        });
      } else {
        final needsSolve = hasNewTerminalAssignment || graph.v[a]?.effectiveEval == null;
        if (needsSolve) {
          graph.solveBfen(a);
          if (mounted && seq == _chessBoardListenerSeq) {
            setState(_update);
            _wakeCyborgIfDtwFound(a);
          }
        }
      }
    }

    // If Cyborg Mode is waiting for a human move and the board position changed, resume automation
    if (_isCyborgMode &&
        !_isCyborgBusy &&
        !_isMateSolving &&
        _cyborgWaitingBfen != null &&
        a != _cyborgWaitingBfen) {
      _cyborgWaitingBfen = null;
      _runCyborgStep();
    }
  }

  void _update() {
    _knownMovesToSan();
    _bfen = _controller.game.bfen;
    if (_controller.game.isThreeCheck) {
      final wChecks = _controller.game.checksCount[white];
      final bChecks = _controller.game.checksCount[black];
      _turn = _controller.game.turn == white
          ? "White to move ($wChecks+$bChecks)"
          : "Black to move ($wChecks+$bChecks)";
    } else {
      _turn = _controller.game.turn == white ? "White to move" : "Black to move";
    }
    final vertex = graph.v[_bfen];
    if (vertex != null) {
      final assigned = vertex.assigned;
      final computed = vertex.computed;
      if (computed != null) {
        final bool isSameAsAssigned = assigned != null && computed == assigned;
        _eval = isSameAsAssigned
            ? assigned.format()
            : '(${computed.format()})';
      } else if (assigned != null) {
        _eval = assigned.format();
      } else {
        _eval = "";
      }
    } else {
      _eval = "";
    }
    if (_evalController.text != _eval) {
      _evalController.text = _eval;
    }
    if (_engineAvailable) {
      if (!_isCyborgBusy) {
        _engineEvalPending = true;
        _requestEngineEval();
      }
    } else {
      _engineEvalPending = false;
      _engineEvals = [];
    }
  }

  void _requestEngineEval() {
    if (!_engineAvailable) return;
    final fen = _controller.game.fen;
    final whiteToMove = _controller.game.turn == white;
    final cached = widget.engineService.getCachedEvaluation(fen, minDepth: 16);
    if (cached != null && cached.isNotEmpty) {
      final validEvals = cached
          .where((e) =>
              (e.centipawns != null || e.mate != null) &&
              (e.candidateMove == null ||
                  EngineCache.isMoveColorConsistentWithFen(fen, e.candidateMove!)))
          .map((e) => e.copyWithFen(fen).asWhitePerspective(whiteToMove: whiteToMove))
          .toList();
      if (validEvals.isNotEmpty) {
        setState(() {
          _engineEvalPending = false;
          _engineEvals = validEvals;

          final bfen = _controller.game.bfen;
          final existingAssigned = graph.v[bfen]?.assigned;
          if (_engineEvals.isNotEmpty) {
            final bestEval = _engineEvals.first;
            final hasFull = bestEval.dtw != null ||
                bestEval.mate != null ||
                bestEval.isPseudoMate ||
                (bestEval.depth != null &&
                    bestEval.depth! >= 16);
            if (hasFull) {
              final posEval = _engineEvalToPositionEval(bestEval, whiteToMove);
              final canAssign = existingAssigned == null ||
                  (posEval?.dtw != null && existingAssigned.dtw == null);
              if (posEval != null && canAssign) {
                graph.assign(bfen, posEval);
                graph.v[bfen]?.inDatabase = true;
                if (_interactiveBacksolving) {
                  if (graph is CachedGraph) {
                    (graph as CachedGraph).solveBfenAsync(bfen).then((_) {
                      if (mounted) {
                        setState(_update);
                        _wakeCyborgIfDtwFound(bfen);
                      }
                    });
                  } else {
                    graph.solveBfen(bfen);
                    _knownMovesToSan();
                    Future.microtask(() => _wakeCyborgIfDtwFound(bfen));
                  }
                } else {
                  _knownMovesToSan();
                  Future.microtask(() => _wakeCyborgIfDtwFound(bfen));
                }
              } else {
                Future.microtask(() => _wakeCyborgIfDtwFound(bfen));
              }
            }
          }
        });
        final bestCached = validEvals.first;
        final hasFull = bestCached.dtw != null ||
            bestCached.mate != null ||
            bestCached.isPseudoMate ||
            (bestCached.depth != null &&
                bestCached.depth! >= 16);
        if (hasFull) {
          return;
        }
        widget.engineService.startSearch(fen);
        return;
      }
    }

    final shallower = widget.engineService.getCachedEvaluation(fen, minDepth: 0);
    if (shallower != null && shallower.isNotEmpty) {
      final validEvals = shallower
          .where((e) =>
              (e.centipawns != null || e.mate != null) &&
              (e.candidateMove == null ||
                  EngineCache.isMoveColorConsistentWithFen(fen, e.candidateMove!)))
          .map((e) => e.copyWithFen(fen).asWhitePerspective(whiteToMove: whiteToMove))
          .toList();
      if (validEvals.isNotEmpty) {
        setState(() {
          _engineEvalPending = true;
          _engineEvals = validEvals;
        });
        widget.engineService.startSearch(fen);
        return;
      }
    }

    final currentKey = EngineCache.canonicalKey(_variant, fen);
    final isSameFen = _engineEvals.isNotEmpty &&
        _engineEvals.any((e) =>
            e.fen != null && EngineCache.canonicalKey(_variant, e.fen!) == currentKey);

    setState(() {
      _engineEvalPending = true;
      if (!isSameFen) {
        _engineEvals = [];
      }
    });
    widget.engineService.startSearch(fen);
  }

  _compare(PlayerColor turn) => (MoveInfo i, MoveInfo j) {
        return PositionEval.compare(i.eval, j.eval, turn == white);
      };

  void _knownMovesToSan() {
    _knownMoves = [];
    _controller.getPossibleMoves().forEach(_addMoveIfKnown);
    _knownMoves.sort(_compare(_controller.game.turn));
    print('[KNOWN-MOVES] bfen="${_controller.game.bfen}" count=${_knownMoves.length} moves=${_knownMoves.map((m) => "${m.move} (${m.eval})").toList()}');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_knownMovesScrollController.hasClients) {
        _knownMovesScrollController.jumpTo(0);
      }
    });
  }

  void _addMoveIfKnown(Move move) {
    var game = _controller.game.copy();
    var scratch = game.copy();
    scratch.makeMove(move);
    var vertex = graph.v[scratch.bfen];
    if (vertex == null) return;
    if (vertex.effectiveEval == null && vertex.links.isEmpty) return;
    _knownMoves.add(MoveInfo(game.moveToSan(move), vertex.effectiveEval));
  }

  void _back() {
    if (_isExploring) return;
    if (_isCyborgMode) {
      _cyborgBackToLastHumanMove();
      return;
    }
    _controller.undoMove();
  }

  Future<List<Move>> _skipToLeaf() async {
    if (_isSkippingToLeaf ||
        _isExploring ||
        _isAnalyzingGame ||
        _isExploringHistory ||
        _isBatchEvaluating ||
        _isLoadingVariant ||
        _isPickingFile ||
        _isSolving ||
        _isMateSolving) {
      return [];
    }

    setState(() {
      _isSkippingToLeaf = true;
    });

    try {
      final visitedBfens = <String>{_controller.game.bfen};
      final movesToMake = <Move>[];
      final runningGame = _controller.game.copy();

      while (true) {
        if (runningGame.gameOver) break;

        final moves = runningGame.generateMoves();
        if (moves.isEmpty) break;

        final childBfens = <String>[];
        for (final move in moves) {
          runningGame.makeMove(move);
          childBfens.add(runningGame.bfen);
          runningGame.undo();
        }

        if (graph is CachedGraph) {
          await (graph as CachedGraph).prefetchPositions([runningGame.bfen, ...childBfens]);
        }

        final knownMoves = <({Move move, String childBfen, PositionEval? eval})>[];
        for (int i = 0; i < moves.length; i++) {
          final move = moves[i];
          final childBfen = childBfens[i];
          final vertex = graph.v[childBfen];
          if (vertex == null) continue;
          if (vertex.effectiveEval == null && vertex.links.isEmpty) continue;
          knownMoves.add((move: move, childBfen: childBfen, eval: vertex.effectiveEval));
        }

        if (knownMoves.isEmpty) {
          break; // Leaf reached: no known moves leading from this position
        }

        // Sort so the best move for the active side comes first
        knownMoves.sort((a, b) =>
            PositionEval.compare(a.eval, b.eval, runningGame.turn == white));
        final best = knownMoves.first;

        // Cycle avoidance: if the best move leads to a position already visited
        // in this skip sequence, stop before the repetition (do not make the move).
        if (visitedBfens.contains(best.childBfen)) {
          print('[skip] Cycle detected: ${best.childBfen} was already visited. Stopping before repetition.');
          break;
        }

        visitedBfens.add(best.childBfen);
        movesToMake.add(best.move);
        runningGame.makeMove(best.move);

        if (movesToMake.length >= 1000) {
          print('[skip] Maximum skip depth reached.');
          break;
        }
      }

      if (movesToMake.isNotEmpty && mounted) {
        _controller.makeMoves(movesToMake);
      }
      return movesToMake;
    } finally {
      if (mounted) {
        setState(() {
          _isSkippingToLeaf = false;
        });
      }
    }
  }

  void _reset() {
    if (_isExploring || _isMateSolving) return;
    setState(() {
      _mateSolverResult = null;
    });
    _controller.resetBoard();
  }

  void _doFlip() {
    _orientation = _orientation == white ? black : white;
  }

  void _flip() {
    setState(_doFlip);
  }

  void _export() {
    exportGraph(_variant.dataPath);
  }

  Future<void> _solve() async {
    if (_isSolving) return;
    setState(() {
      _isSolving = true;
      _solveProgress = 0.0;
      _solveStatus = 'Solving graph...';
    });
    try {
      if (graph is CachedGraph) {
        await (graph as CachedGraph).solveGlobal(
          onProgress: (progress, status) {
            if (mounted) {
              setState(() {
                _solveProgress = progress;
                _solveStatus = status;
              });
            }
          },
        );
      } else {
        graph.solve();
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSolving = false;
          _solveProgress = 0.0;
          _solveStatus = '';
          _update();
        });
      }
    }
  }

  void _onMoreAction(_MoreAction action) {
    switch (action) {
      case _MoreAction.solve:
        _solve();
        break;
      case _MoreAction.mateSolver:
        if (_isMateSolving) {
          _stopMateSolver();
        } else {
          _startMateSolver();
        }
        break;
      case _MoreAction.export_:
        _export();
        break;
      case _MoreAction.analyzeGame:
        _pickAndAnalyzeGame();
        break;
      case _MoreAction.exploreHistory:
        _startExploringHistory();
        break;
      case _MoreAction.toggleBacksolve:
        _toggleInteractiveBacksolving(!_interactiveBacksolving);
        break;
      case _MoreAction.toggleTablebase:
        setState(() {
          _enableTablebase = !_enableTablebase;
          Config.enableRemoteTablebase = _enableTablebase;
          Config.enableLocalTablebase = _enableTablebase;
          TablebaseStore.save(_enableTablebase);
        });
        break;
      case _MoreAction.toggleAutosolveAfterExplore:
        _toggleAutosolveAfterExplore(!_autosolveAfterExplore);
        break;
      case _MoreAction.explore1Ply:
        _explore1PlyToggle();
        break;
      case _MoreAction.copyFen:
        _copyFenToClipboard();
        break;
      case _MoreAction.pasteFen:
        _pasteFenFromClipboard();
        break;
      case _MoreAction.copyMoveHistory:
        _copyMoveHistoryToClipboard();
        break;
      case _MoreAction.skipToLeaf:
        _skipToLeaf();
        break;
    }
  }


  void _copyMoveHistoryToClipboard() {
    final history = formatMoveHistory();
    if (history.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No move history to copy'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    Clipboard.setData(ClipboardData(text: history));
    if (mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Move history copied to clipboard'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  void _copyFenToClipboard() {
    final fen = _controller.game.fen;
    Clipboard.setData(ClipboardData(text: fen));
    if (mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('FEN copied to clipboard'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  bool _loadPositionFromFen(String rawFen) {
    if (_isExploring || _isMateSolving || _isSolving) return false;
    final fen = rawFen.trim();
    if (fen.isEmpty) return false;

    final normalized = Chess.normalizeFen(fen);
    final validation = Chess.validateFen(normalized);
    if (validation['valid'] != true) {
      if (mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Invalid FEN: ${validation['error'] ?? "Unknown error"}'),
            duration: const Duration(seconds: 3),
          ),
        );
      }
      return false;
    }

    final success = _controller.loadFen(normalized);
    if (!success) {
      if (mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Failed to load FEN position'),
            duration: Duration(seconds: 3),
          ),
        );
      }
      return false;
    }

    setState(() {
      _mateSolverResult = null;
      _engineEvals = [];
      _update();
    });

    if (mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('New starting position loaded from FEN'),
          duration: Duration(seconds: 2),
        ),
      );
    }
    return true;
  }

  Future<void> _pasteFenFromClipboard() async {
    if (_isExploring || _isMateSolving || _isSolving) return;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim();
      if (text == null || text.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).hideCurrentSnackBar();
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Clipboard is empty'),
              duration: Duration(seconds: 2),
            ),
          );
        }
        return;
      }
      _loadPositionFromFen(text);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error reading clipboard: $e'),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }
  }

  void _exploreToggle() {
    if (_isExploring) {
      setState(() => _isExploring = false);
    } else if (!_isAnalyzingGame && !_isExploringHistory) {
      _startExploring();
    }
  }

  Future<void> _startExploring() async {
    if (!_engineAvailable) return;
    setState(() {
      _isExploring = true;
      _exploreProgress = 0;
      _exploreTotal = 0;
      _exploreNodesEvaluated = 0;
      _exploreRootHistoryLen = _controller.game.history.length;
      _exploreStatus = "Analyzing root position...";
    });
    WakelockPlus.enable();
    print('[explore] Started exploring');

    final rootBfen = _controller.game.bfen;

    try {
      await _exploreRecursive(isRoot: true);
    } finally {
      if (!_isCyborgMode) {
        WakelockPlus.disable();
      }

      while (_controller.game.bfen != rootBfen && _controller.game.history.isNotEmpty) {
        _controller.undoMove();
      }

      if (_interactiveBacksolving) {
        if (graph is CachedGraph) {
          await (graph as CachedGraph).solveBfenAsync(rootBfen);
        } else {
          graph.solveBfen(rootBfen);
        }
      }
      if (_autosolveAfterExplore) {
        await _solve();
      }

      if (mounted) {
        setState(() {
          _isExploring = false;
          _exploreProgress = 0;
          _exploreTotal = 0;
          _exploreNodesEvaluated = 0;
          _exploreStatus = "";
          _update();
        });
      }
      print('[explore] Exploration ended/stopped.');
    }
  }

  Future<void> _ensureCurrentPositionLinked() async {
    final game = _controller.game.copy();
    final a = game.bfen;

    final moves = game.generateMoves();
    final childBfens = <String>[];
    for (final move in moves) {
      game.makeMove(move);
      childBfens.add(game.bfen);
      game.undo();
    }

    if (graph is CachedGraph) {
      await (graph as CachedGraph).prefetchPositions([a, ...childBfens]);
    }

    if (game.gameOver) {
      final score = game.terminalEvaluation;
      if (score != null && graph.v[a]?.assigned == null) {
        graph.assign(a, score);
      }
      return;
    }

    final bool parentIsWhite = game.turn == white;
    for (int i = 0; i < moves.length; i++) {
      final move = moves[i];
      final b = childBfens[i];
      game.makeMove(move);
      if (game.gameOver) {
        final score = game.terminalEvaluation;
        final posEval = PositionEval.fromLegacyScore(score);
        if (posEval != null &&
            (posEval.result?.isWinFor(parentIsWhite) == true || moves.length == 1) &&
            graph.v[b]?.assigned == null) {
          graph.assign(b, posEval);
        }
      }
      game.undo();
      graph.addLink(a, b);
    }
  }

  Future<void> _startExploringHistory() async {
    if (!_engineAvailable ||
        _isExploring ||
        _isSolving ||
        _isAnalyzingGame ||
        _isExploringHistory ||
        _isBatchEvaluating) {
      return;
    }

    final savedGame = _controller.game.copy();
    final savedBfen = savedGame.bfen;

    _analyzeTotal = _controller.game.history.length + 1;
    _analyzeProgress = 0;
    _analyzeTimeText = "";
    _analyzeChapterText = "Exploring move history";
    _analyzeStopwatch.reset();
    _analyzeStopwatch.start();

    setState(() {
      _isExploring = true;
      _isExploringHistory = true;
    });
    WakelockPlus.enable();
    print('[explore-history] Started exploring move history ($_analyzeTotal positions)');

    try {
      while (_isExploring && mounted) {
        _recordAnalyzeProgress();

        final targetHistoryLen = _controller.game.history.length;
        final stepBfen = _controller.game.bfen;

        await _ensureCurrentPositionLinked();
        if (!mounted || !_isExploring) break;
        setState(_update);

        await _waitForEngineStabilization();
        if (!mounted || !_isExploring) break;

        if (graph.v[stepBfen]?.assigned == null && _engineEvals.isNotEmpty) {
          final bestEval = _engineEvals.first;
          final currentFen = _controller.game.fen;
          final currentKey = EngineCache.canonicalKey(_variant, currentFen);
          if (bestEval.fen != null &&
              EngineCache.canonicalKey(_variant, bestEval.fen!) == currentKey) {
            final posEval =
                _engineEvalToPositionEval(bestEval, _controller.game.turn == white);
            if (posEval != null) {
              graph.assign(stepBfen, posEval);
              graph.v[stepBfen]?.inDatabase = true;
            }
          }
        }

        await _exploreRecursive(isRoot: true);

        while (_controller.game.history.length > targetHistoryLen &&
            _controller.game.history.isNotEmpty) {
          _controller.undoMove();
        }

        if (_interactiveBacksolving) {
          if (graph is CachedGraph) {
            await (graph as CachedGraph).solveBfenAsync(stepBfen);
          } else {
            graph.solveBfen(stepBfen);
          }
        }

        if (!_isExploring || !mounted) break;
        if (_controller.game.history.isEmpty) break;

        print('[explore-history] Stepping back in move history');
        _controller.undoMove();
      }
    } finally {
      _analyzeStopwatch.stop();
      if (!_isCyborgMode) {
        WakelockPlus.disable();
      }

      _controller.setGame(savedGame);
      await _ensureCurrentPositionLinked();

      if (_interactiveBacksolving) {
        if (graph is CachedGraph) {
          await (graph as CachedGraph).solveBfenAsync(savedBfen);
        } else {
          graph.solveBfen(savedBfen);
        }
      }
      if (_autosolveAfterExplore) {
        await _solve();
      }

      if (mounted) {
        setState(() {
          _isExploring = false;
          _isExploringHistory = false;
          _analyzeTimeText = "";
          _analyzeChapterText = "";
          _update();
        });
      }
      print('[explore-history] Move history exploration ended/stopped.');
    }
  }

  void _explore1PlyToggle() {
    if (_isExploring1Ply || _isExploring) {
      setState(() {
        _isExploring = false;
        _isExploring1Ply = false;
      });
    } else {
      _startExploring1Ply();
    }
  }

  Future<void> _startExploring1Ply() async {
    if (!_engineAvailable || _isExploring || _isSolving || _isAnalyzingGame || _isExploringHistory) return;
    setState(() {
      _isExploring = true;
      _isExploring1Ply = true;
      _exploreProgress = 0;
      _exploreTotal = 0;
      _exploreNodesEvaluated = 0;
      _exploreRootHistoryLen = _controller.game.history.length;
      _exploreStatus = "Preparing 1-ply exploration...";
    });
    WakelockPlus.enable();
    print('[explore-1ply] Started wide shallow exploration of legal moves');

    final rootBfen = _controller.game.bfen;

    try {
      await _exploreLegalMoves();
    } finally {
      if (!_isCyborgMode) {
        WakelockPlus.disable();
      }

      while (_controller.game.bfen != rootBfen && _controller.game.history.isNotEmpty) {
        _controller.undoMove();
      }

      if (_interactiveBacksolving) {
        if (graph is CachedGraph) {
          await (graph as CachedGraph).solveBfenAsync(rootBfen);
        } else {
          graph.solveBfen(rootBfen);
        }
      }
      if (_autosolveAfterExplore) {
        await _solve();
      }

      if (mounted) {
        setState(() {
          _isExploring = false;
          _isExploring1Ply = false;
          _exploreProgress = 0;
          _exploreTotal = 0;
          _exploreNodesEvaluated = 0;
          _exploreStatus = "";
          _update();
        });
      }
      print('[explore-1ply] Exploration ended/stopped.');
    }
  }

  Future<void> _exploreLegalMoves() async {
    if (!_isExploring || !mounted) return;

    final rootBfen = _controller.game.bfen;
    final moves = _controller.game.generateMoves();
    print('[explore-1ply] Position $rootBfen: Found ${moves.length} legal moves');

    final moveSans = moves.map((m) => _controller.game.moveToSan(m)).toList();

    // Prioritize candidate moves from current engine evaluations if available
    final List<int> indices = List.generate(moves.length, (i) => i);
    final engineCandidateSans = _engineEvals
        .map((e) => _uciToSan(e.candidateMove))
        .where((s) => s != '—')
        .toList();

    indices.sort((a, b) {
      final aSan = moveSans[a];
      final bSan = moveSans[b];
      final aIdx = engineCandidateSans.indexOf(aSan);
      final bIdx = engineCandidateSans.indexOf(bSan);
      if (aIdx != -1 && bIdx != -1) return aIdx.compareTo(bIdx);
      if (aIdx != -1) return -1;
      if (bIdx != -1) return 1;
      return 0;
    });

    final tempGame = _controller.game.copy();

    if (mounted) {
      setState(() {
        _exploreTotal = indices.length;
        _exploreProgress = 0;
        _exploreStatus = "Exploring 1-ply (0 / ${indices.length} moves)";
      });
    }

    for (final idx in indices) {
      if (!_isExploring || !mounted) break;

      final move = moves[idx];
      final san = moveSans[idx];

      try {
        // 1. Peek child BFEN and terminal status on copy
        tempGame.makeMove(move);
        final childBfen = tempGame.bfen;
        final isGameOver = tempGame.gameOver;
        final termEval = tempGame.terminalEvaluation;
        tempGame.undoMove();

        // Ensure graph link exists from root to child
        graph.addLink(rootBfen, childBfen);

        // If game over, assign terminal evaluation directly
        if (isGameOver) {
          if (termEval != null && graph.v[childBfen]?.assigned == null) {
            graph.assign(childBfen, termEval);
            graph.v[childBfen]?.inDatabase = true;
            _exploreNodesEvaluated++;
            if (_interactiveBacksolving) {
              if (graph is CachedGraph) {
                await (graph as CachedGraph).solveBfenAsync(childBfen);
              } else {
                graph.solveBfen(childBfen);
              }
            }
          }
          continue;
        }

        // Check if child already has an evaluation in graph
        final existingAssigned = graph.v[childBfen]?.assigned;
        final existingComputed = graph.v[childBfen]?.computed;
        if (existingAssigned != null || existingComputed != null) {
          print('[explore-1ply] Move $san ($childBfen) already evaluated: ${existingAssigned ?? existingComputed}. Skipping.');
          continue;
        }

        // 2. Play the move on the board to evaluate with engine
        print('[explore-1ply] Evaluating unassigned move: $san ($childBfen)');
        _controller.makeMoveWithNormalNotation(san);
        final line = _formatRecentMoves(
            _controller.game.history.length - _exploreRootHistoryLen);
        if (mounted) {
          setState(() {
            _exploreStatus =
                "Exploring ${line.isNotEmpty ? line : san}";
          });
        }

        // Wait for engine evaluation on the resulting position
        await _waitForEngineStabilization();

        // Assign engine evaluation if available
        if (graph.v[childBfen]?.assigned == null && _engineEvals.isNotEmpty) {
          final bestEval = _engineEvals.first;
          final currentFen = _controller.game.fen;
          final currentKey = EngineCache.canonicalKey(_variant, currentFen);
          if (bestEval.fen != null &&
              EngineCache.canonicalKey(_variant, bestEval.fen!) == currentKey) {
            final posEval = _engineEvalToPositionEval(
                bestEval, _controller.game.turn == white);
            if (posEval != null) {
              graph.assign(childBfen, posEval);
              graph.v[childBfen]?.inDatabase = true;
              _exploreNodesEvaluated++;
              if (_interactiveBacksolving) {
                if (graph is CachedGraph) {
                  await (graph as CachedGraph).solveBfenAsync(childBfen);
                } else {
                  graph.solveBfen(childBfen);
                }
              }
            }
          }
        }

        // 3. Undo move to return to root position
        _controller.undoMove();
      } finally {
        _exploreProgress++;
        if (mounted) {
          setState(() {
            _exploreStatus = "Exploring 1-ply ($_exploreProgress / $_exploreTotal moves)";
            _update();
          });
        }
      }
    }

    if (_controller.game.bfen != rootBfen) {
      _controller.undoMove();
    }
    if (mounted) {
      setState(_update);
      _requestEngineEval();
    }
  }

  bool _mateSolverStopRequested = false;

  void _stopMateSolver() {
    if (_isMateSolving) {
      _mateSolverStopRequested = true;
      setState(() {
        _isMateSolving = false;
        _mateSolverStatus = 'Stopping mate solver...';
        _mateSolverPlyProgress.clear();
      });
      print('[mate-solver] Stop requested.');
    }
  }

  String _formatStartPositionDescription(PlayerColor attackingColor) {
    final targetColor = attackingColor == white ? 'white' : 'black';
    if (_controller.game.history.isEmpty) {
      return 'Finding mate for $targetColor from starting position';
    }
    final g = _controller.game.copy();
    final lastMove = g.undoMove();
    if (lastMove == null) {
      return 'Finding mate for $targetColor';
    }
    final san = g.moveToSan(lastMove);
    final num = g.moveNumber;
    final isWhite = lastMove.color == white;
    final moveStr = isWhite ? '$num. $san' : '$num... $san';
    return 'Finding mate for $targetColor after $moveStr';
  }

  PositionEval? _getCurrentEval() {
    // 1. Check text field evaluation if entered or populated
    if (_evalController.text.trim().isNotEmpty) {
      final parsed = _parsePositionEval(_evalController.text);
      if (parsed != null) return parsed;
    }

    // 2. Check graph vertex evaluation for the current position
    final bfen = _controller.game.bfen;
    final graphEval = graph.v[bfen]?.effectiveEval ??
        graph.v[bfen]?.assigned ??
        graph.v[bfen]?.computed;
    if (graphEval != null) return graphEval;

    // 3. Check current engine evaluations for the current position
    final currentFen = _controller.game.fen;
    final currentKey = EngineCache.canonicalKey(_variant, currentFen);
    final currentEvals = _engineEvals
        .where((e) =>
            e.fen != null &&
            EngineCache.canonicalKey(_variant, e.fen!) == currentKey &&
            (e.candidateMove == null ||
                EngineCache.isMoveColorConsistentWithFen(currentFen, e.candidateMove!)))
        .toList();
    if (currentEvals.isNotEmpty) {
      final bestEval = currentEvals.first;
      final whiteToMove = _controller.game.turn == white;
      final posEval = _engineEvalToPositionEval(bestEval, whiteToMove, variant: _variant);
      if (posEval != null) return posEval;
    }

    // 4. Check cached engine evaluations
    final isWhiteToMove = _controller.game.turn == white;
    final cached = widget.engineService.getCachedEvaluation(currentFen, minDepth: 0);
    if (cached != null && cached.isNotEmpty) {
      final validCached = cached
          .where((e) =>
              (e.centipawns != null || e.mate != null) &&
              (e.candidateMove == null ||
                  EngineCache.isMoveColorConsistentWithFen(currentFen, e.candidateMove!)))
          .map((e) => e.copyWithFen(currentFen).asWhitePerspective(whiteToMove: isWhiteToMove))
          .toList();
      if (validCached.isNotEmpty) {
        final posEval =
            _engineEvalToPositionEval(validCached.first, isWhiteToMove, variant: _variant);
        if (posEval != null) return posEval;
      }
    }

    // 5. Check terminal game over evaluation
    if (_controller.game.gameOver) {
      final term = _controller.game.terminalEvaluation;
      if (term != null) {
        return PositionEval.fromLegacyScore(term);
      }
    }

    return null;
  }

  PlayerColor _determineAttackingColor() {
    final eval = _getCurrentEval();
    if (eval != null) {
      if (eval.result == GameResult.whiteWins) return white;
      if (eval.result == GameResult.blackWins) return black;
      if (eval.cp != null) {
        if (eval.cp! > 0) return white;
        if (eval.cp! < 0) return black;
      }
    }
    // Default to current turn if evaluation is equal (0) or unavailable
    return _controller.game.turn;
  }

  Future<bool> _startMateSolver({int maxDepth = 20, PlayerColor? attackingColor}) async {
    if (!_engineAvailable ||
        _isMateSolving ||
        _isExploring ||
        _isSolving ||
        _isAnalyzingGame ||
        _isExploringHistory) {
      return false;
    }

    attackingColor ??= _isCyborgMode ? _cyborgAttackingColor : _determineAttackingColor();
    final targetColor = attackingColor == white ? 'white' : 'black';

    final startDesc = _formatStartPositionDescription(attackingColor);

    setState(() {
      _isMateSolving = true;
      _cyborgWaitingBfen = null;
      _mateSolverResult = null;
      _mateSolverTitle = startDesc;
      _mateSolverStatus = 'Starting search...';
      _mateSolverNodesCount = 0;
      _mateSolverCyclesBacktracked = 0;
      _mateSolverPlyProgress.clear();
    });
    WakelockPlus.enable();
    print('[mate-solver] Started mate-solver (maxDepth: $maxDepth, attackingColor: $attackingColor)');

    _mateSolverStopRequested = false;
    final rootBfen = _controller.game.bfen;
    final rootFen = _controller.game.fen;
    final rootHistoryLength = _controller.game.history.length;
    final pathBfens = <String>{};
    bool proven = false;
    final stopwatch = Stopwatch()..start();

    List<Move>? failureMoves;
    String? failureBfen;
    String? failureFen;
    String? failureReason;

    void onLeafFailure(String reason) {
      failureMoves = _controller.game.history.length >= rootHistoryLength
          ? _controller.game.history.sublist(rootHistoryLength).map((h) => h.move).toList()
          : <Move>[];
      failureBfen = _controller.game.bfen;
      failureFen = _controller.game.fen;
      failureReason = reason;
    }

    try {
      final searchResult = await _proveMateRecursive(
        ply: 0,
        maxDepth: maxDepth,
        attackingColor: attackingColor,
        pathBfens: pathBfens,
        onLeafFailure: onLeafFailure,
      );
      proven = searchResult.proven;
      if (proven) {
        print('[mate-solver] Successfully proven mate from $rootBfen!');
      } else {
        print('[mate-solver] Failed to prove mate within cutoff (${searchResult.reason}).');
      }
    } catch (e, st) {
      print('[mate-solver] Error during mate search: $e\n$st');
    } finally {
      stopwatch.stop();
      final elapsed = stopwatch.elapsed;
      if (!_isCyborgMode) {
        WakelockPlus.disable();
      }

      while (_controller.game.history.length > rootHistoryLength && _controller.game.history.isNotEmpty) {
        _controller.undoMove();
      }

      final nodesExplored = _mateSolverNodesCount;
      final wasStopRequested = _mateSolverStopRequested;

      if (mounted) {
        final resultTitle = proven
            ? 'Mate Search Complete'
            : (wasStopRequested ? 'Mate Search Stopped' : 'Mate Search Failed');
        final resultMessage = proven
            ? 'Forced mate proven for $targetColor!'
            : (wasStopRequested
                ? 'Search stopped by user.'
                : 'Could not prove forced mate for $targetColor within depth cutoff.');

        setState(() {
          _isMateSolving = false;
          _mateSolverTitle = '';
          _mateSolverStatus = '';
          _mateSolverPlyProgress.clear();
          _mateSolverResult = MateSolverResult(
            title: resultTitle,
            message: resultMessage,
            nodes: nodesExplored,
            elapsed: elapsed,
            proven: proven,
            stopped: wasStopRequested,
            rootBfen: rootBfen,
            rootFen: rootFen,
            failureBfen: failureBfen,
            failureFen: failureFen,
            failureMoves: failureMoves,
            failureReason: failureReason,
            cyclesBacktracked: _mateSolverCyclesBacktracked,
          );
          _update();
          _requestEngineEval();
        });
      }
      print('[mate-solver] Mate solver ended/stopped in ${_formatDuration(elapsed)}.');
    }
    if (_isCyborgMode && mounted) {
      if (proven) {
        _cyborgWaitingBfen = null;
        _runCyborgStep();
      } else {
        final colorName = _cyborgAttackingColor == white ? 'White' : 'Black';
        setState(() {
          _cyborgWaitingBfen = _controller.game.bfen;
          _cyborgStatus = 'Your turn ($colorName) — make a move or run Mate Solver';
        });
      }
    }
    return proven;
  }

  void _wakeCyborgIfDtwFound(String bfen) {
    if (_isCyborgMode &&
        !_isCyborgBusy &&
        !_isMateSolving &&
        mounted &&
        _controller.game.bfen == bfen &&
        _isCyborgAttackerWinDtw(graph.v[bfen]?.effectiveEval)) {
      _cyborgWaitingBfen = null;
      _runCyborgStep();
    }
  }

  Future<void> _backsolveBfen(String bfen) async {
    if (graph is CachedGraph) {
      await (graph as CachedGraph).solveBfenAsync(bfen);
    } else {
      graph.solveBfen(bfen);
    }
  }

  bool _isCyborgAttackerWinDtw(PositionEval? eval) {
    if (eval == null || eval.dtw == null) return false;
    return _cyborgAttackingColor == white
        ? eval.result == GameResult.whiteWins
        : eval.result == GameResult.blackWins;
  }

  bool _isCyborgDefenderWinOrDraw(PositionEval? eval) {
    if (eval == null) return false;
    if (eval.result == GameResult.draw) return true;
    return _cyborgAttackingColor == white
        ? eval.result == GameResult.blackWins
        : eval.result == GameResult.whiteWins;
  }

  Set<String> _currentHistoryBfens() {
    final result = <String>{};
    final scratch = _controller.game.copy();
    result.add(scratch.bfen);
    while (scratch.history.isNotEmpty) {
      scratch.undoMove();
      result.add(scratch.bfen);
    }
    return result;
  }

  Widget _cyborgStatusBanner({double? width}) {
    final busy = _isCyborgBusy || _isMateSolving;
    final bgColor = busy ? Colors.deepPurple.shade50 : Colors.teal.shade50;
    final borderColor = busy ? Colors.deepPurple.shade300 : Colors.teal.shade400;
    final accentColor = busy ? Colors.deepPurple.shade700 : Colors.teal.shade800;
    final displayStatus = _isMateSolving ? 'Proving mate...' : _cyborgStatus;

    return Container(
      key: const ValueKey('cyborg-status-banner'),
      width: width,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        children: [
          ExcludeSemantics(
            child: busy
                ? SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(accentColor),
                    ),
                  )
                : Icon(Icons.smart_toy, size: 16, color: accentColor),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ExcludeSemantics(
              child: Text(
                'Cyborg: $displayStatus',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: accentColor,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          if (!busy && !_isMateSolving && _engineAvailable && _controller.game.turn == _cyborgAttackingColor)
            TextButton(
              onPressed: () => _startMateSolver(attackingColor: _cyborgAttackingColor),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('Prove Mate', style: TextStyle(fontSize: 12)),
            ),
          TextButton(
            onPressed: _isMateSolving ? _stopMateSolver : _stopCyborgMode,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(_isMateSolving ? 'Stop Mate' : 'Stop', style: const TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  void _cyborgToggle() {
    if (_isCyborgMode) {
      _stopCyborgMode();
    } else {
      _startCyborgMode();
    }
  }

  Future<void> _startCyborgMode({PlayerColor? attackingColor}) async {
    if (_isCyborgMode ||
        _isExploring ||
        _isSolving ||
        _isAnalyzingGame ||
        _isExploringHistory ||
        _isMateSolving) {
      return;
    }

    final targetColor = attackingColor ?? _determineAttackingColor();
    setState(() {
      _isCyborgMode = true;
      _isCyborgBusy = false;
      _cyborgAttackingColor = targetColor;
      _cyborgWaitingBfen = null;
      _cyborgStatus = 'Starting Cyborg Mode (${targetColor == white ? "White" : "Black"})...';
    });
    WakelockPlus.enable();
    await _runCyborgStep();
  }

  void _stopCyborgMode({String? snackbarMessage}) {
    if (!_isCyborgMode) return;
    _cyborgSeq++;
    WakelockPlus.disable();
    setState(() {
      _isCyborgMode = false;
      _isCyborgBusy = false;
      _cyborgWaitingBfen = null;
      _cyborgStatus = '';
      _update();
    });
    if (snackbarMessage != null && mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(snackbarMessage),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  void _cyborgBackToLastHumanMove() {
    if (!_isCyborgMode) return;
    _cyborgSeq++;
    final wasBusy = _isCyborgBusy;
    _isCyborgBusy = false;
    _cyborgWaitingBfen = null;

    if (_controller.game.history.isEmpty) {
      setState(() {
        _cyborgWaitingBfen = _controller.game.bfen;
        _cyborgStatus =
            'At start position — your turn (${_cyborgAttackingColor == white ? "White" : "Black"})';
        _update();
      });
      return;
    }

    // Always undo at least 1 ply, then keep undoing until it is the human's (attacker's) turn
    _controller.undoMove();
    while (_controller.game.history.isNotEmpty &&
        _controller.game.turn != _cyborgAttackingColor) {
      _controller.undoMove();
    }

    final colorName = _cyborgAttackingColor == white ? 'White' : 'Black';
    setState(() {
      _cyborgWaitingBfen = _controller.game.bfen;
      _cyborgStatus = _controller.game.turn == _cyborgAttackingColor
          ? 'Your turn ($colorName) — make a move or run Mate Solver'
          : (wasBusy
              ? 'Paused at start ($colorName attacking) — press Cyborg or make a move'
              : 'At start position — make a move');
      _update();
    });
  }

  Future<void> _runCyborgStep() async {
    if (!_isCyborgMode || !mounted || _isMateSolving) return;
    final stepSeq = ++_cyborgSeq;

    if (mounted) {
      setState(() {
        _isCyborgBusy = true;
        _cyborgWaitingBfen = null;
      });
    }

    try {
      while (_isCyborgMode && mounted && stepSeq == _cyborgSeq && !_isMateSolving) {
        final bfen = _controller.game.bfen;
        if (graph is CachedGraph) {
          await (graph as CachedGraph).prefetchPositions([bfen]);
        }
        if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return;

        // 1. Assign terminal evaluation if position is game over, or detect immediate mate-in-1
        if (_controller.game.gameOver) {
          final termEval = _controller.game.terminalEvaluation;
          if (termEval != null && graph.v[bfen]?.assigned == null) {
            graph.assign(bfen, termEval);
            graph.v[bfen]?.inDatabase = true;
            await _backsolveBfen(bfen);
          }
        } else if (_controller.game.turn == _cyborgAttackingColor &&
            !_isCyborgAttackerWinDtw(graph.v[bfen]?.effectiveEval)) {
          final scratch = _controller.game.copy();
          for (final move in scratch.generateMoves()) {
            scratch.makeMove(move);
            final isOver = scratch.gameOver;
            final termEval = isOver ? scratch.terminalEvaluation : null;
            final childBfen = isOver ? scratch.bfen : null;
            scratch.undoMove();
            if (isOver && termEval != null && childBfen != null) {
              final posEval = PositionEval.fromLegacyScore(termEval);
              if (_isCyborgAttackerWinDtw(posEval)) {
                graph.addLink(bfen, childBfen);
                if (graph.v[childBfen]?.assigned == null) {
                  graph.assign(childBfen, termEval);
                  graph.v[childBfen]?.inDatabase = true;
                }
                await _backsolveBfen(childBfen);
                break;
              }
            }
          }
        }
        if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return;

        // 2. Check if current position has a proven DTW
        final currentEval = graph.v[bfen]?.effectiveEval;
        if (_isCyborgAttackerWinDtw(currentEval)) {
          await _backsolveBfen(bfen);
          if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return;

          if (_controller.game.history.isEmpty) {
            _stopCyborgMode(
              snackbarMessage: 'Cyborg: Start position solved (${currentEval!.format()})!',
            );
            return;
          }

          setState(() {
            _cyborgStatus = 'DTW found (${currentEval!.format()}) — backtracking...';
          });
          _controller.undoMove();
          if (mounted) setState(_update);
          await Future.delayed(const Duration(milliseconds: 50));
          continue;
        }

        // If position is a proven draw or defender win, pause so human can inspect / press Back
        if (_isCyborgDefenderWinOrDraw(currentEval)) {
          setState(() {
            _isCyborgBusy = false;
            _cyborgWaitingBfen = bfen;
            _cyborgStatus =
                '${currentEval!.format()} — press Back to try another move';
            _update();
          });
          return;
        }

        // 3. Defender's turn (AND node):
        //    Stage 1: Check MultiPV 5 candidates first and play the strongest unproven one immediately.
        //    Stage 2: Once all MultiPV candidates are cleared, run the full 1-ply explore.
        final isDefenderTurn = _controller.game.turn != _cyborgAttackingColor;
        if (isDefenderTurn) {
          final multiPvDef = await _cyborgPickMultiPvDefense(stepSeq);
          if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return;

          if (multiPvDef != null) {
            final historyBfens = _currentHistoryBfens();
            if (historyBfens.contains(multiPvDef.childBfen)) {
              setState(() {
                _isCyborgBusy = false;
                _cyborgWaitingBfen = bfen;
                _cyborgStatus =
                    'Top defense ${multiPvDef.san} repeats position — press Back to try another move';
                _update();
              });
              return;
            }

            setState(() {
              _cyborgStatus = 'Playing MultiPV defense: ${multiPvDef.san}...';
            });
            _controller.makeMoveWithNormalNotation(multiPvDef.san);
            if (mounted) setState(_update);
            await Future.delayed(const Duration(milliseconds: 50));
            continue;
          }

          // All MultiPV candidates are cleared (or no engine MultiPV): run full 1-ply explore
          await _cyborgExploreDefender1Ply(stepSeq);
          if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return;

          await _backsolveBfen(bfen);
          if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return;

          final updatedEval = graph.v[bfen]?.effectiveEval;
          if (_isCyborgAttackerWinDtw(updatedEval)) {
            continue; // Loop will immediately backtrack
          }

          // Pick top unproven defense
          final topDefense = await _pickTopUnprovenDefense();
          if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return;

          if (topDefense == null) {
            // All replies appear proven; re-backsolve and loop
            await _backsolveBfen(bfen);
            if (_isCyborgAttackerWinDtw(graph.v[bfen]?.effectiveEval)) {
              continue;
            }
            setState(() {
              _isCyborgBusy = false;
              _cyborgWaitingBfen = bfen;
              _cyborgStatus = 'No unproven defenses left — press Back or inspect';
              _update();
            });
            return;
          }

          final historyBfens = _currentHistoryBfens();
          if (historyBfens.contains(topDefense.childBfen)) {
            setState(() {
              _isCyborgBusy = false;
              _cyborgWaitingBfen = bfen;
              _cyborgStatus =
                  'Top defense ${topDefense.san} repeats position — press Back to try another move';
              _update();
            });
            return;
          }

          setState(() {
            _cyborgStatus = 'Playing top defense: ${topDefense.san}...';
          });
          _controller.makeMoveWithNormalNotation(topDefense.san);
          if (mounted) setState(_update);
          await Future.delayed(const Duration(milliseconds: 50));
          continue;
        }

        // 4. Attacker's turn (OR node): engage engine as normal and wait for human move
        final colorName = _cyborgAttackingColor == white ? 'White' : 'Black';
        setState(() {
          _isCyborgBusy = false;
          _cyborgWaitingBfen = bfen;
          _cyborgStatus = 'Your turn ($colorName) — make a move or run Mate Solver';
          _update();
        });
        if (_isCyborgAttackerWinDtw(graph.v[bfen]?.effectiveEval)) {
          Future.microtask(() => _wakeCyborgIfDtwFound(bfen));
        }
        return;
      }
    } catch (e, st) {
      print('[cyborg] Error in Cyborg step: $e\n$st');
      if (mounted && _isCyborgMode && stepSeq == _cyborgSeq) {
        setState(() {
          _isCyborgBusy = false;
          _cyborgWaitingBfen = _controller.game.bfen;
          _cyborgStatus = 'Paused due to error — press Back or Stop';
        });
      }
    }
  }

  Future<({String san, String childBfen})?> _cyborgPickMultiPvDefense(int stepSeq) async {
    if (!_engineAvailable) return null;
    final rootBfen = _controller.game.bfen;
    final rootFen = _controller.game.fen;

    if (mounted) {
      setState(() {
        _cyborgStatus = 'Checking MultiPV defenses...';
      });
    }
    _engineEvalPending = true;
    _requestEngineEval();
    await _waitForEngineStabilization();
    if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return null;

    final currentKey = EngineCache.canonicalKey(_variant, rootFen);
    final currentEvals = _engineEvals
        .where((e) =>
            e.fen != null &&
            EngineCache.canonicalKey(_variant, e.fen!) == currentKey &&
            (e.candidateMove == null ||
                EngineCache.isMoveColorConsistentWithFen(rootFen, e.candidateMove!)))
        .toList();

    // Persist the engine evaluation for rootBfen (auto-assign is paused while _isCyborgBusy)
    if (currentEvals.isNotEmpty) {
      final bestEval = currentEvals.first;
      final existingAssigned = graph.v[rootBfen]?.assigned;
      final posEval = _engineEvalToPositionEval(bestEval, _controller.game.turn == white);
      final canAssign = existingAssigned == null ||
          (posEval?.dtw != null && existingAssigned.dtw == null);
      if (posEval != null && canAssign) {
        graph.assign(rootBfen, posEval);
        graph.v[rootBfen]?.inDatabase = true;
      }
    }

    final multiPvMoves = currentEvals
        .where((e) => e.candidateMove != null)
        .map((e) => _uciToSan(e.candidateMove))
        .where((san) => san.isNotEmpty && san != '—')
        .toList();

    if (multiPvMoves.isEmpty) return null;

    final tempGame = _controller.game.copy();
    final candidates = <({String san, String childBfen})>[];
    final seenSans = <String>{};
    for (final san in multiPvMoves) {
      if (!seenSans.add(san)) continue;
      if (tempGame.move(san)) {
        final childBfen = tempGame.bfen;
        final isGameOver = tempGame.gameOver;
        final termEval = tempGame.terminalEvaluation;
        tempGame.undoMove();
        graph.addLink(rootBfen, childBfen);
        if (isGameOver && termEval != null && graph.v[childBfen]?.assigned == null) {
          graph.assign(childBfen, termEval);
          graph.v[childBfen]?.inDatabase = true;
          await _backsolveBfen(childBfen);
        }
        candidates.add((san: san, childBfen: childBfen));
      }
    }

    if (candidates.isEmpty) return null;

    if (graph is CachedGraph) {
      await (graph as CachedGraph).prefetchPositions(candidates.map((c) => c.childBfen));
    }
    if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return null;

    for (final c in candidates) {
      final eval = graph.v[c.childBfen]?.effectiveEval;
      if (!_isCyborgAttackerWinDtw(eval)) {
        return c;
      }
    }
    return null;
  }

  Future<void> _cyborgExploreDefender1Ply(int stepSeq) async {
    final rootBfen = _controller.game.bfen;
    final moves = _controller.game.generateMoves();
    if (moves.isEmpty) return;

    final moveSans = moves.map((m) => _controller.game.moveToSan(m)).toList();
    final tempGame = _controller.game.copy();
    final childBfens = <String>[];
    for (final move in moves) {
      tempGame.makeMove(move);
      childBfens.add(tempGame.bfen);
      tempGame.undoMove();
    }

    if (graph is CachedGraph) {
      await (graph as CachedGraph).prefetchPositions([rootBfen, ...childBfens]);
    }
    if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) return;

    for (int i = 0; i < moves.length; i++) {
      if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) break;

      final move = moves[i];
      final san = moveSans[i];
      final childBfen = childBfens[i];

      tempGame.makeMove(move);
      final isGameOver = tempGame.gameOver;
      final termEval = tempGame.terminalEvaluation;
      tempGame.undoMove();

      graph.addLink(rootBfen, childBfen);

      if (isGameOver) {
        if (termEval != null && graph.v[childBfen]?.assigned == null) {
          graph.assign(childBfen, termEval);
          graph.v[childBfen]?.inDatabase = true;
          await _backsolveBfen(childBfen);
        }
        continue;
      }

      final existingAssigned = graph.v[childBfen]?.assigned;
      final existingComputed = graph.v[childBfen]?.computed;
      if (existingAssigned != null || existingComputed != null) {
        continue;
      }

      if (!_engineAvailable) continue;

      if (mounted) {
        setState(() {
          _cyborgStatus = 'Exploring defender replies (${i + 1}/${moves.length}): $san...';
        });
      }

      _controller.makeMoveWithNormalNotation(san);
      _engineEvalPending = true;
      _requestEngineEval();
      await _waitForEngineStabilization();

      if (!_isCyborgMode || !mounted || stepSeq != _cyborgSeq) {
        if (_controller.game.bfen != rootBfen) {
          _controller.undoMove();
        }
        return;
      }

      if (graph.v[childBfen]?.assigned == null && _engineEvals.isNotEmpty) {
        final bestEval = _engineEvals.first;
        final currentFen = _controller.game.fen;
        final currentKey = EngineCache.canonicalKey(_variant, currentFen);
        if (bestEval.fen != null &&
            EngineCache.canonicalKey(_variant, bestEval.fen!) == currentKey) {
          final posEval =
              _engineEvalToPositionEval(bestEval, _controller.game.turn == white);
          if (posEval != null) {
            graph.assign(childBfen, posEval);
            graph.v[childBfen]?.inDatabase = true;
            await _backsolveBfen(childBfen);
          }
        }
      }

      _controller.undoMove();
    }

    if (_controller.game.bfen != rootBfen) {
      _controller.undoMove();
    }
    if (mounted) {
      setState(_update);
    }
  }

  Future<({String san, String childBfen, PositionEval? eval})?> _pickTopUnprovenDefense() async {
    final moves = _controller.game.generateMoves();
    if (moves.isEmpty) return null;

    final tempGame = _controller.game.copy();
    final candidates = <({String san, String childBfen, PositionEval? eval})>[];
    final childBfens = <String>[];
    final moveSans = <String>[];

    for (final move in moves) {
      moveSans.add(_controller.game.moveToSan(move));
      tempGame.makeMove(move);
      childBfens.add(tempGame.bfen);
      tempGame.undoMove();
    }

    if (graph is CachedGraph) {
      await (graph as CachedGraph).prefetchPositions(childBfens);
    }

    for (int i = 0; i < moves.length; i++) {
      final childBfen = childBfens[i];
      final eval = graph.v[childBfen]?.effectiveEval;
      if (_isCyborgAttackerWinDtw(eval)) continue;
      candidates.add((san: moveSans[i], childBfen: childBfen, eval: eval));
    }

    if (candidates.isEmpty) return null;

    final attackerIsWhite = _cyborgAttackingColor == white;
    candidates.sort((a, b) {
      final aScore = a.eval?.toLegacyScore() ?? 0.0;
      final bScore = b.eval?.toLegacyScore() ?? 0.0;
      // Defender wants the worst score for the attacker
      return attackerIsWhite
          ? aScore.compareTo(bScore)
          : bScore.compareTo(aScore);
    });

    return candidates.first;
  }

  bool _isMoveIrreversible(Move m) {
    if (m.piece == PieceType.pawn) return true;
    if (m.captured != null) return true;
    if ((m.flags &
            (Chess.bitsCapture |
                Chess.bitsEpCapture |
                Chess.bitsPromotion |
                Chess.bitsKsideCastle |
                Chess.bitsQsideCastle |
                Chess.bitsDrop)) !=
        0) {
      return true;
    }
    return false;
  }

  Future<({bool proven, String reason})> _proveMateRecursive({
    required int ply,
    required int maxDepth,
    required PlayerColor attackingColor,
    required Set<String> pathBfens,
    required void Function(String reason) onLeafFailure,
  }) async {
    if (!_isMateSolving || !mounted) {
      onLeafFailure('Search stopped');
      return (proven: false, reason: 'stopped');
    }

    _mateSolverNodesCount++;
    final bfen = _controller.game.bfen;
    final isWhiteToMove = _controller.game.turn == white;
    final isAttackerToMove = _controller.game.turn == attackingColor;

    // 1. Cycle avoidance:
    // If the position is already on the current search path, it is a repetition!
    // A repetition avoids mate, so it fails to prove mate for the attacker.
    if (pathBfens.contains(bfen)) {
      print('[mate-solver] Cycle detected at $bfen (ply $ply)');
      onLeafFailure('Repetition / cycle detected at ply $ply');
      return (proven: false, reason: 'cycle');
    }

    // 2. Terminal Game Over check:
    if (_controller.game.gameOver) {
      final termEval = _controller.game.terminalEvaluation;
      if (termEval != null && (termEval >= 999.0 || termEval <= -999.0)) {
        final isWhiteWin = termEval > 0;
        final isAttackerWin = attackingColor == white ? isWhiteWin : !isWhiteWin;
        if (isAttackerWin) {
          final posEval = PositionEval.fromLegacyScore(termEval);
          if (posEval != null && graph.v[bfen]?.assigned == null) {
            graph.assign(bfen, posEval);
            graph.v[bfen]?.inDatabase = true;
            if (_interactiveBacksolving) {
              if (graph is CachedGraph) {
                await (graph as CachedGraph).solveBfenAsync(bfen);
              } else {
                graph.solveBfen(bfen);
              }
            }
          }
          return (proven: true, reason: 'terminal_win');
        }
      }
      onLeafFailure('Game over (non-mate) at ply $ply');
      return (proven: false, reason: 'terminal_non_win'); // Draw, stalemate, or defender checkmate
    }

    // 3. Transposition check in graph:
    // Only treat a transposition as proven if it already has an exact DTW (do not stop at +Mate without DTW).
    final existingEval = graph.v[bfen]?.effectiveEval;
    if (existingEval != null) {
      final isAttackerWin = attackingColor == white
          ? existingEval.result == GameResult.whiteWins
          : existingEval.result == GameResult.blackWins;
      if (isAttackerWin && existingEval.dtw != null) {
        return (proven: true, reason: 'transposition_win');
      }
      if (existingEval.result == GameResult.draw ||
          (attackingColor == white
              ? existingEval.result == GameResult.blackWins
              : existingEval.result == GameResult.whiteWins)) {
        onLeafFailure('Transposition already proven non-mate at ply $ply');
        return (proven: false, reason: 'transposition_non_win');
      }
    }

    // 4. Wait for FSF evaluation to stabilize at this position:
    await _waitForEngineStabilization();
    if (!_isMateSolving || !mounted) {
      onLeafFailure('Search stopped');
      return (proven: false, reason: 'stopped');
    }

    // 5. Check if FSF confirms mate for the attacker:
    final currentKey = EngineCache.canonicalKey(_variant, _controller.game.fen);
    final currentEvals = _engineEvals
        .where((e) =>
            e.fen != null &&
            EngineCache.canonicalKey(_variant, e.fen!) == currentKey &&
            (e.candidateMove == null ||
                EngineCache.isMoveColorConsistentWithFen(_controller.game.fen, e.candidateMove!)))
        .toList();

    if (currentEvals.isNotEmpty) {
      final bestEval = currentEvals.first;
      if (bestEval.mate != null) {
        final isAttackerMate = attackingColor == white ? bestEval.mate! > 0 : bestEval.mate! < 0;
        if (isAttackerMate) {
          final posEval = _engineEvalToPositionEval(bestEval, isWhiteToMove);
          if (posEval != null &&
              posEval.dtw != null &&
              (attackingColor == white
                  ? posEval.result == GameResult.whiteWins
                  : posEval.result == GameResult.blackWins)) {
            graph.assign(bfen, posEval);
            graph.v[bfen]?.inDatabase = true;
            if (_interactiveBacksolving) {
              if (graph is CachedGraph) {
                await (graph as CachedGraph).solveBfenAsync(bfen);
              } else {
                graph.solveBfen(bfen);
              }
            }
            print('[mate-solver] FSF confirmed mate at $bfen (mate ${bestEval.mate})');
            return (proven: true, reason: 'fsf_mate');
          }
        } else {
          // Defender has forced mate
          print('[mate-solver] Defender has forced mate at $bfen (mate ${bestEval.mate})');
          onLeafFailure('Defender forced mate (M${bestEval.mate!.abs()}) at ply $ply');
          return (proven: false, reason: 'defender_mate');
        }
      } else if (graph.v[bfen]?.assigned == null) {
        // Persist heuristic FSF eval so failed/stopped mate proofs don't leave expanded nodes without an eval
        final posEval = _engineEvalToPositionEval(bestEval, isWhiteToMove);
        if (posEval != null) {
          graph.assign(bfen, posEval);
          graph.v[bfen]?.inDatabase = true;
          if (_interactiveBacksolving) {
            await _backsolveBfen(bfen);
          }
        }
      }
    }

    // 6. Check depth cutoff:
    if (ply >= maxDepth) {
      print('[mate-solver] Depth cutoff ($maxDepth) reached at $bfen without confirmed mate');
      onLeafFailure('Depth cutoff ($maxDepth plies) reached');
      return (proven: false, reason: 'depth_cutoff');
    }

    // 7. Branching (Attacker = OR node backtracking on cycles / Defender = AND node):
    pathBfens.add(bfen);
    try {
      if (isAttackerToMove) {
        final moves = _controller.game.generateMoves();
        if (moves.isEmpty) {
          onLeafFailure('No legal moves at ply $ply');
          return (proven: false, reason: 'no_legal_moves');
        }

        final moveMap = <String, Move>{};
        for (final m in moves) {
          final uci = '${m.fromAlgebraic}${m.toAlgebraic}${m.promotion?.name ?? ''}'.toLowerCase();
          moveMap[uci] = m;
        }

        Move? findMove(String san, String? uci) {
          if (uci != null && moveMap.containsKey(uci.toLowerCase())) {
            return moveMap[uci.toLowerCase()];
          }
          final normSan = _controller.game.normalizeMoveString(san);
          for (final m in moves) {
            final mSan = _controller.game.moveToSan(m);
            if (mSan == san || _controller.game.normalizeMoveString(mSan) == normSan) {
              return m;
            }
          }
          return null;
        }

        final candMap = <String, _AttackerCandidate>{};
        for (final e in currentEvals) {
          if (e.candidateMove == null) continue;
          final san = _uciToSan(e.candidateMove);
          if (san == '—') continue;
          final m = findMove(san, e.candidateMove);
          if (m == null) continue;
          final uci = '${m.fromAlgebraic}${m.toAlgebraic}${m.promotion?.name ?? ''}'.toLowerCase();
          final isIrrev = _isMoveIrreversible(m);
          final int score;
          if (e.mate != null) {
            final isAttackerMate = attackingColor == white ? e.mate! > 0 : e.mate! < 0;
            score = isAttackerMate ? (100000 - e.mate!.abs()) : (-100000 + e.mate!.abs());
          } else if (e.centipawns != null) {
            score = attackingColor == white ? e.centipawns! : -e.centipawns!;
          } else {
            score = 0;
          }
          candMap[uci] = _AttackerCandidate(
            move: m,
            san: san,
            uci: uci,
            score: score,
            isIrreversible: isIrrev,
          );
        }

        // Also check all legal moves for existing higher computed evaluations in graph
        final targetWinResult = attackingColor == white ? GameResult.whiteWins : GameResult.blackWins;
        final tempGame = _controller.game.copy();
        for (final m in moves) {
          final uci = '${m.fromAlgebraic}${m.toAlgebraic}${m.promotion?.name ?? ''}'.toLowerCase();
          tempGame.makeMove(m);
          final childBfen = tempGame.bfen;
          tempGame.undo();
          final childEval = graph.v[childBfen]?.effectiveEval;
          if (childEval != null && childEval.result == targetWinResult) {
            final dtwVal = childEval.dtw ?? 50;
            final score = 200000 - dtwVal;
            final san = _controller.game.moveToSan(m);
            candMap[uci] = _AttackerCandidate(
              move: m,
              san: san,
              uci: uci,
              score: score,
              isIrreversible: _isMoveIrreversible(m),
            );
          }
        }

        if (candMap.isEmpty) {
          onLeafFailure('No candidate moves evaluated at ply $ply');
          return (proven: false, reason: 'no_candidates');
        }

        // Sort by score descending, breaking ties in favor of irreversible moves
        final sortedCands = candMap.values.toList()
          ..sort((a, b) {
            final cmp = b.score.compareTo(a.score);
            if (cmp != 0) return cmp;
            if (a.isIrreversible != b.isIrreversible) {
              return a.isIrreversible ? -1 : 1;
            }
            return 0;
          });

        final candidates = <_AttackerCandidate>[];
        for (int i = 0; i < sortedCands.length; i++) {
          final c = sortedCands[i];
          if (i == 0 || c.score >= 150) {
            candidates.add(c);
          }
        }

        int idx = 0;
        String lastReason = 'no_candidates';

        while (idx < candidates.length) {
          if (!_isMateSolving || !mounted) {
            onLeafFailure('Search stopped');
            return (proven: false, reason: 'stopped');
          }

          final c = candidates[idx];
          final move = c.move;
          final san = c.san;

          final childTempGame = _controller.game.copy();
          childTempGame.makeMove(move);
          final childBfen = childTempGame.bfen;
          graph.addLink(bfen, childBfen);

          if (graph is CachedGraph) {
            await (graph as CachedGraph).prefetchPositions([childBfen]);
          }

          if (mounted) {
            setState(() {
              _mateSolverStatus =
                  'Ply $ply: $san${candidates.length > 1 ? ' (${idx + 1}/${candidates.length})' : ''} (nodes: $_mateSolverNodesCount)';
            });
          }

          final moveSuccess = _controller.makeMoveWithNormalNotation(san);
          if (!moveSuccess) {
            if (move.promotion != null) {
              _controller.makeMoveWithPromotion(
                from: move.fromAlgebraic,
                to: move.toAlgebraic,
                pieceToPromoteTo: move.promotion!.name.toUpperCase(),
              );
            } else {
              _controller.makeMove(
                from: move.fromAlgebraic,
                to: move.toAlgebraic,
              );
            }
          }

          final childResult = await _proveMateRecursive(
            ply: ply + 1,
            maxDepth: maxDepth,
            attackingColor: attackingColor,
            pathBfens: pathBfens,
            onLeafFailure: onLeafFailure,
          );
          _controller.undoMove();

          if (childResult.proven) {
            if (_interactiveBacksolving) {
              if (graph is CachedGraph) {
                await (graph as CachedGraph).solveBfenAsync(bfen);
              } else {
                graph.solveBfen(bfen);
              }
            }
            return (proven: true, reason: 'proven');
          }

          if (childResult.reason == 'stopped') {
            return (proven: false, reason: 'stopped');
          }

          lastReason = childResult.reason;

          // Backtrack on cycle:
          // Re-order remaining candidates to prioritize irreversible moves first
          if (childResult.reason == 'cycle' && idx + 1 < candidates.length) {
            final remaining = candidates.sublist(idx + 1);
            remaining.sort((a, b) {
              if (a.isIrreversible != b.isIrreversible) {
                return a.isIrreversible ? -1 : 1;
              }
              return b.score.compareTo(a.score);
            });
            candidates.replaceRange(idx + 1, candidates.length, remaining);

            _mateSolverCyclesBacktracked++;
            print(
                '[mate-solver] [backtrack] Attacker move $san at ply $ply failed ($lastReason); trying #${idx + 2} candidate ${candidates[idx + 1].san} (score: ${candidates[idx + 1].score}, irrev: ${candidates[idx + 1].isIrreversible})');
            idx++;
            continue;
          }

          break;
        }

        return (proven: false, reason: lastReason);
      } else {
        // DEFENDER (Black): AND-node. Must refute ALL legal moves.
        final moves = _controller.game.generateMoves();
        if (moves.isEmpty) {
          onLeafFailure('No legal moves at ply $ply');
          return (proven: false, reason: 'no_legal_moves');
        }

        final moveSans = moves.map((m) => _controller.game.moveToSan(m)).toList();

        // Order defender moves best-first (defensive order: FSF best defenses first)
        final List<int> indices = List.generate(moves.length, (i) => i);
        final engineCandidateSans = currentEvals
            .map((e) => _uciToSan(e.candidateMove))
            .where((s) => s != '—')
            .toList();

        indices.sort((a, b) {
          final aSan = moveSans[a];
          final bSan = moveSans[b];
          final aIdx = engineCandidateSans.indexOf(aSan);
          final bIdx = engineCandidateSans.indexOf(bSan);
          if (aIdx != -1 && bIdx != -1) return aIdx.compareTo(bIdx);
          if (aIdx != -1) return -1;
          if (bIdx != -1) return 1;
          return 0;
        });

        // Ensure links in graph
        final tempGame = _controller.game.copy();
        final childBfens = <String>[];
        for (final idx in indices) {
          tempGame.makeMove(moves[idx]);
          final childBfen = tempGame.bfen;
          childBfens.add(childBfen);
          graph.addLink(bfen, childBfen);
          tempGame.undo();
        }
        if (graph is CachedGraph) {
          await (graph as CachedGraph).prefetchPositions(childBfens);
        }

        // Test each defense. If ANY defense avoids mate, fail-fast!
        try {
          for (int i = 0; i < indices.length; i++) {
            if (!_isMateSolving || !mounted) {
              onLeafFailure('Search stopped');
              return (proven: false, reason: 'stopped');
            }

            final idx = indices[i];
            final san = moveSans[idx];
            final move = moves[idx];

            _mateSolverPlyProgress[ply] = MateSolverPlyProgress(
              ply: ply,
              current: i + 1,
              total: indices.length,
              moveSan: san,
            );

            if (mounted) {
              setState(() {
                _mateSolverStatus =
                    'Ply $ply: defend $san (${i + 1}/${indices.length}, nodes: $_mateSolverNodesCount)';
              });
            }

            final moveSuccess = _controller.makeMoveWithNormalNotation(san);
            if (!moveSuccess) {
              if (move.promotion != null) {
                _controller.makeMoveWithPromotion(
                  from: move.fromAlgebraic,
                  to: move.toAlgebraic,
                  pieceToPromoteTo: move.promotion!.name.toUpperCase(),
                );
              } else {
                _controller.makeMove(
                  from: move.fromAlgebraic,
                  to: move.toAlgebraic,
                );
              }
            }

            final childResult = await _proveMateRecursive(
              ply: ply + 1,
              maxDepth: maxDepth,
              attackingColor: attackingColor,
              pathBfens: pathBfens,
              onLeafFailure: onLeafFailure,
            );
            _controller.undoMove();

            if (!childResult.proven) {
              print('[mate-solver] Defender move $san refutes line (${childResult.reason})');
              return (proven: false, reason: childResult.reason);
            }
          }
        } finally {
          _mateSolverPlyProgress.remove(ply);
        }

        // All defender moves led to mate!
        if (_interactiveBacksolving) {
          if (graph is CachedGraph) {
            await (graph as CachedGraph).solveBfenAsync(bfen);
          } else {
            graph.solveBfen(bfen);
          }
        }
        return (proven: true, reason: 'proven');
      }
    } finally {
      pathBfens.remove(bfen);
    }
  }

  Future<void> _exploreRecursive({required bool isRoot}) async {
    if (!_isExploring || !mounted) return;

    // Wait for the evaluation of the current position to stabilize at depth 16
    final stabilizationStopwatch = Stopwatch()..start();
    while (_isExploring &&
        mounted &&
        (_engineEvalPending || _engineEvals.isEmpty)) {
      if (stabilizationStopwatch.elapsedMilliseconds > 3000 && !widget.engineService.isSearching) {
        break;
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }
    while (_isExploring && mounted) {
      if (_engineEvals.isNotEmpty) {
        final bestEval = _engineEvals.first;
        final bool isCurrentPos = bestEval.fen == null ||
            EngineCache.canonicalKey(_variant, bestEval.fen!) ==
                EngineCache.canonicalKey(_variant, _controller.game.fen);
        final bool hasReachedTarget = bestEval.mate != null ||
            (bestEval.depth != null &&
                bestEval.depth! >= 16);
        if (isCurrentPos &&
            (hasReachedTarget || !widget.engineService.isSearching)) {
          break;
        }
      }
      if (stabilizationStopwatch.elapsedMilliseconds > 30000) {
        break;
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }

    if (!_isExploring || !mounted) return;

    final knownMoveSans = _getKnownMoveSans();
    final isWhite = _controller.game.turn == white;
    final hasKnownWinningMate = _knownMoves.any((m) =>
        m.score != null && (isWhite ? m.score! >= 999.0 : m.score! <= -999.0));

    // If the side to move already has a winning mate in 1 in known moves, skip exploring weaker alternatives
    if (hasKnownWinningMate) {
      print(
          '[explore] Side to move already has a winning move in graph. Skipping weaker alternatives.');
      return;
    }

    // Check if any candidate move in engine evals is an immediate winning Mate in 1 for the side to move
    String? engineWinningMateSan;
    for (final e in _engineEvals) {
      if (_isWinningMateInOne(e, isWhite)) {
        final san = _uciToSan(e.candidateMove);
        if (san != '—') {
          engineWinningMateSan = san;
          break;
        }
      }
    }

    if (!isRoot) {
      if (knownMoveSans.isEmpty) {
        print(
            '[explore] No branches have been explored from this position. Backing up.');
        return;
      }

      final evaluatedMoveSans = _getEvaluatedMoveSans();

      if (engineWinningMateSan != null &&
          (evaluatedMoveSans.contains(engineWinningMateSan) ||
              evaluatedMoveSans.contains(_controller.game.normalizeMoveString(engineWinningMateSan)))) {
        print(
            '[explore] Winning move ($engineWinningMateSan) already explored from this position. Backing up.');
        return;
      }

      bool hasUnexplored = false;
      if (engineWinningMateSan != null) {
        hasUnexplored = !evaluatedMoveSans.contains(engineWinningMateSan) &&
            !evaluatedMoveSans.contains(_controller.game.normalizeMoveString(engineWinningMateSan));
      } else {
        for (final e in _engineEvals) {
          String san = _uciToSan(e.candidateMove);
          if (san != '—' &&
              !evaluatedMoveSans.contains(san) &&
              !evaluatedMoveSans.contains(_controller.game.normalizeMoveString(san))) {
            hasUnexplored = true;
            break;
          }
        }
        if (!hasUnexplored) {
          for (final m in _knownMoves) {
            if (m.eval == null) {
              hasUnexplored = true;
              break;
            }
          }
        }
      }

      if (!hasUnexplored) {
        print(
            '[explore] All engine moves have been explored from this position. Backing up.');
        return;
      }
    } else {
      final rootEvaluatedSans = _getEvaluatedMoveSans();
      final rootCandidates = <String>{};
      if (engineWinningMateSan != null) {
        final norm = _controller.game.normalizeMoveString(engineWinningMateSan);
        if (!rootEvaluatedSans.contains(engineWinningMateSan) &&
            !rootEvaluatedSans.contains(norm)) {
          rootCandidates.add(norm);
        }
      } else {
        for (final e in _engineEvals) {
          final san = _uciToSan(e.candidateMove);
          if (san != '—') {
            final norm = _controller.game.normalizeMoveString(san);
            if (!rootEvaluatedSans.contains(san) &&
                !rootEvaluatedSans.contains(norm)) {
              rootCandidates.add(norm);
            }
          }
        }
        for (final m in _knownMoves) {
          if (m.eval == null) {
            rootCandidates.add(_controller.game.normalizeMoveString(m.move));
          }
        }
      }
      if (mounted) {
        setState(() {
          _exploreTotal = rootCandidates.length;
          _exploreProgress = 0;
          _exploreStatus = _exploreTotal > 0
              ? "Exploring 0 / $_exploreTotal root moves..."
              : "All root moves already explored";
        });
      }
    }

    final attemptedMoves = <String>{};

    while (_isExploring && mounted) {
      final currentEvaluatedSans = _getEvaluatedMoveSans();
      final currentIsWhite = _controller.game.turn == white;
      final currentHasWinningMate = _knownMoves.any((m) =>
          m.score != null && (currentIsWhite ? m.score! >= 999.0 : m.score! <= -999.0));

      if (currentHasWinningMate) {
        print('[explore] Position resolved with winning move for side to move. Skipping weaker alternatives.');
        break;
      }

      String? nextMoveToExplore;

      // Re-check engine winning mate in 1 in current evals
      String? currentWinningMateSan;
      for (final e in _engineEvals) {
        if (_isWinningMateInOne(e, currentIsWhite)) {
          final san = _uciToSan(e.candidateMove);
          if (san != '—') {
            currentWinningMateSan = san;
            break;
          }
        }
      }

      if (currentWinningMateSan != null) {
        if (currentEvaluatedSans.contains(currentWinningMateSan) ||
            currentEvaluatedSans.contains(_controller.game.normalizeMoveString(currentWinningMateSan)) ||
            attemptedMoves.contains(currentWinningMateSan) ||
            attemptedMoves.contains(_controller.game.normalizeMoveString(currentWinningMateSan))) {
          print(
              '[explore] Winning move ($currentWinningMateSan) already explored. Skipping weaker alternatives.');
          break;
        }
        nextMoveToExplore = currentWinningMateSan;
      } else {
        for (final e in _engineEvals) {
          String san = _uciToSan(e.candidateMove);
          if (san != '—' &&
              !currentEvaluatedSans.contains(san) &&
              !currentEvaluatedSans.contains(_controller.game.normalizeMoveString(san)) &&
              !attemptedMoves.contains(san) &&
              !attemptedMoves.contains(_controller.game.normalizeMoveString(san))) {
            nextMoveToExplore = san;
            break;
          }
        }
        if (nextMoveToExplore == null) {
          for (final m in _knownMoves) {
            if (m.eval == null &&
                !attemptedMoves.contains(m.move) &&
                !attemptedMoves.contains(_controller.game.normalizeMoveString(m.move))) {
              nextMoveToExplore = m.move;
              break;
            }
          }
        }
      }

      if (nextMoveToExplore == null) {
        if (isRoot) {
          print('[explore] No more unexplored moves found at root. Stopping.');
        }
        break;
      }

      attemptedMoves.add(nextMoveToExplore);
      attemptedMoves.add(_controller.game.normalizeMoveString(nextMoveToExplore));

      print(
          '[explore] Choosing to explore unexplored move: $nextMoveToExplore');
      _controller.makeMoveWithNormalNotation(nextMoveToExplore);
      final line = _formatRecentMoves(
          _controller.game.history.length - _exploreRootHistoryLen);
      if (mounted) {
        setState(() {
          _exploreStatus =
              "Exploring ${line.isNotEmpty ? line : nextMoveToExplore}";
        });
      }

      final bfen = _controller.game.bfen;
      if (graph is CachedGraph) {
        final g = _controller.game.copy();
        final children = <String>[];
        for (final m in g.generateMoves()) {
          g.makeMove(m);
          children.add(g.bfen);
          g.undo();
        }
        await (graph as CachedGraph).prefetchPositions([bfen, ...children]);
        if (mounted) {
          setState(_update);
        }
      }
      if (graph.v[bfen]?.assigned == null && graph.v[bfen]?.computed == null) {
        await _waitForEngineStabilization();
        if (graph.v[bfen]?.assigned == null && _engineEvals.isNotEmpty) {
          final bestEval = _engineEvals.first;
          final currentFen = _controller.game.fen;
          final currentKey = EngineCache.canonicalKey(_variant, currentFen);
          if (bestEval.fen != null &&
              EngineCache.canonicalKey(_variant, bestEval.fen!) == currentKey) {
            final posEval = _engineEvalToPositionEval(bestEval, _controller.game.turn == white);
            if (posEval != null) {
              graph.assign(bfen, posEval);
              graph.v[bfen]?.inDatabase = true;
              _exploreNodesEvaluated++;
              if (_interactiveBacksolving) {
                if (graph is CachedGraph) {
                  await (graph as CachedGraph).solveBfenAsync(bfen);
                } else {
                  graph.solveBfen(bfen);
                }
              }
            }
          }
        }
      }

      if (!_isExploring || !mounted) break;
      print(
          '[explore] Evaluation for $nextMoveToExplore completed.');

      // Recursively explore the resulting position
      await _exploreRecursive(isRoot: false);

      if (!_isExploring || !mounted) break;

      print('[explore] Returning to parent position.');
      _controller.undoMove();
      if (isRoot) {
        _exploreProgress++;
        if (_exploreTotal > 0 && _exploreProgress > _exploreTotal) {
          _exploreTotal = _exploreProgress;
        }
        if (mounted) {
          setState(() {
            _exploreStatus =
                "Completed $_exploreProgress / $_exploreTotal root moves";
            _update();
          });
        }
      } else if (mounted) {
        setState(_update);
      }
      await _waitForEngineStabilization();
    }
  }

  Future<void> _waitForEngineStabilization() async {
    if ((!_isExploring && !_isMateSolving && !_isCyborgBusy) || !mounted) return;
    final currentFen = _controller.game.fen;
    final currentKey = EngineCache.canonicalKey(_variant, currentFen);
    if (!_engineEvalPending && _engineEvals.isNotEmpty) {
      final bestEval = _engineEvals.first;
      final bool hasReachedTarget = bestEval.mate != null ||
          (!_isMateSolving && bestEval.isPseudoMate) ||
          (bestEval.depth != null &&
              bestEval.depth! >= 16);
      if (bestEval.fen != null &&
          EngineCache.canonicalKey(_variant, bestEval.fen!) == currentKey &&
          (bestEval.candidateMove == null ||
              EngineCache.isMoveColorConsistentWithFen(currentFen, bestEval.candidateMove!)) &&
          (hasReachedTarget || !widget.engineService.isSearching)) {
        return;
      }
    }
    await Future.delayed(const Duration(milliseconds: 150));
    final stopwatch = Stopwatch()..start();
    while ((_isExploring || _isMateSolving || _isCyborgBusy) && mounted) {
      if (_engineEvals.isNotEmpty) {
        final bestEval = _engineEvals.first;
        final bool isCurrentPos = bestEval.fen != null &&
            EngineCache.canonicalKey(_variant, bestEval.fen!) ==
                EngineCache.canonicalKey(_variant, _controller.game.fen) &&
            (bestEval.candidateMove == null ||
                EngineCache.isMoveColorConsistentWithFen(_controller.game.fen, bestEval.candidateMove!));
        final bool hasReachedTarget = bestEval.mate != null ||
            (!_isMateSolving && bestEval.isPseudoMate) ||
            (bestEval.depth != null &&
                bestEval.depth! >= 16);
        if (isCurrentPos &&
            (hasReachedTarget || !widget.engineService.isSearching)) {
          break;
        }
      }
      if (stopwatch.elapsedMilliseconds > 3000 && !widget.engineService.isSearching) {
        break;
      }
      if (stopwatch.elapsedMilliseconds > 30000) {
        break;
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<void> _pickAndAnalyzeGame() async {
    if (_isPickingFile) return;
    setState(() => _isPickingFile = true);

    try {
      const XTypeGroup typeGroup = XTypeGroup(
        label: 'PGN files',
        extensions: <String>['pgn', 'txt'],
      );
      final XFile? file =
          await openFile(acceptedTypeGroups: <XTypeGroup>[typeGroup]);

      // Debounce window to absorb any residual pointer down / up / click events
      // from double-clicking a file in the native file picker.
      await Future.delayed(const Duration(milliseconds: 300));

      if (file != null && mounted) {
        final String pgnText = await file.readAsString();
        if (pgnText.isNotEmpty && mounted) {
          _analyzeGame(pgnText);
        }
      }
    } finally {
      if (mounted) {
        setState(() => _isPickingFile = false);
      }
    }
  }

  Future<void> _analyzeGame(String pgnText) async {
    final games = PgnParser.parse(pgnText);
    if (games.isEmpty || games.every((g) => g.root.children.isEmpty)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Failed to parse PGN or no moves found')),
        );
      }
      return;
    }

    if (!_engineAvailable) return;

    // Reset UI to start position of first chapter before setting _isExploring
    final firstGame = games.first;
    if (firstGame.variant != null) {
      final pgnVar = firstGame.variant!.toLowerCase();
      DatasetVariant? targetVariant;
      for (final v in DatasetVariant.values) {
        final vName = v.name.toLowerCase();
        final vLabel = v.label.toLowerCase();
        if (vName == pgnVar || vLabel == pgnVar || pgnVar.contains(vName) || pgnVar.contains(vLabel)) {
          targetVariant = v;
          break;
        }
      }
      if (targetVariant != null && targetVariant != _variant) {
        await _setVariant(targetVariant);
      }
    }

    if (firstGame.fen != null && firstGame.fen!.isNotEmpty) {
      _controller.load(firstGame.fen!);
    } else {
      _controller.setGame(_createGameForVariant(_variant));
      _controller.resetBoard();
    }
    _update();

    _analyzeTotal = games.fold(0, (sum, g) => sum + 1 + g.root.totalNodes);
    _analyzeProgress = 0;
    _analyzeTimeText = "";
    _analyzeChapterText = "";
    _analyzeStopwatch.reset();
    _analyzeStopwatch.start();

    setState(() {
      _isExploring = true;
      _isAnalyzingGame = true;
    });
    WakelockPlus.enable();
    print('[analyze] Started analyzing study / game(s) with ${games.length} chapter(s) ($_analyzeTotal total positions)');

    try {
      for (int chapterIndex = 0; chapterIndex < games.length; chapterIndex++) {
        if (!_isExploring || !mounted) break;
        final game = games[chapterIndex];
        final chapterTitle = game.chapterName ?? game.event ?? 'Chapter ${chapterIndex + 1}';
        print('[analyze] Starting $chapterTitle');
        setState(() {
          _analyzeChapterText = chapterTitle;
        });

        // Match variant if specified in PGN header
        if (game.variant != null) {
          final pgnVar = game.variant!.toLowerCase();
          DatasetVariant? targetVariant;
          for (final v in DatasetVariant.values) {
            final vName = v.name.toLowerCase();
            final vLabel = v.label.toLowerCase();
            if (vName == pgnVar || vLabel == pgnVar || pgnVar.contains(vName) || pgnVar.contains(vLabel)) {
              targetVariant = v;
              break;
            }
          }
          if (targetVariant != null && targetVariant != _variant) {
            await _setVariant(targetVariant);
          }
        }

        // Set starting position
        if (game.fen != null && game.fen!.isNotEmpty) {
          _controller.load(game.fen!);
        } else {
          _controller.setGame(_createGameForVariant(_variant));
          _controller.resetBoard();
        }
        _update();

        await _waitForEngineStabilization();
        await _analyzePgnTree(game.root);
      }
    } finally {
      _analyzeStopwatch.stop();
      if (!_isCyborgMode) {
        WakelockPlus.disable();
      }
      if (mounted) {
        setState(() {
          _isExploring = false;
          _isAnalyzingGame = false;
          _analyzeTimeText = "";
          _analyzeChapterText = "";
        });
      }
      print('[analyze] Game/study analysis ended/stopped.');
      if (_interactiveBacksolving) {
        final currentBfen = _controller.game.bfen;
        if (graph is CachedGraph) {
          await (graph as CachedGraph).solveBfenAsync(currentBfen);
        } else {
          graph.solveBfen(currentBfen);
        }
      }
      if (_autosolveAfterExplore) {
        await _solve();
      }
      if (mounted) {
        setState(_update);
      }
    }
  }

  void _recordAnalyzeProgress() {
    _analyzeProgress++;
    final elapsedMs = _analyzeStopwatch.elapsedMilliseconds;
    if (_analyzeProgress > 0 && elapsedMs > 0) {
      final msPerNode = elapsedMs / _analyzeProgress;
      final remainingNodes =
          (_analyzeTotal - _analyzeProgress).clamp(0, _analyzeTotal);
      final remainingMs = (msPerNode * remainingNodes).round();
      final duration = Duration(milliseconds: remainingMs);
      final hours = duration.inHours;
      final minutes = duration.inMinutes % 60;
      final seconds = duration.inSeconds % 60;

      String eta;
      if (hours > 0) {
        eta = "~${hours}h ${minutes}m remaining";
      } else if (minutes > 0) {
        eta = "~${minutes}m ${seconds}s remaining";
      } else {
        eta = "~${seconds}s remaining";
      }
      _analyzeTimeText = "ETA: $eta";
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _analyzePgnTree(PgnNode node) async {
    if (!_isExploring || !mounted) return;

    _recordAnalyzeProgress();

    // Explore/resolve the current position
    await _exploreRecursive(isRoot: true);

    // Recursively traverse each child variation/move
    for (final child in node.children) {
      if (!_isExploring || !mounted) break;
      if (child.san == null) continue;

      print('[analyze] Playing move: ${child.san}');
      final moveSuccess = _controller.makeMoveWithNormalNotation(child.san!);
      if (!moveSuccess) {
        print('[analyze] Warning: Failed to make move ${child.san} from position ${_controller.game.fen}');
        continue;
      }

      await _waitForEngineStabilization();

      // Recurse into child branch
      await _analyzePgnTree(child);

      if (!_isExploring || !mounted) break;

      // Backtrack to parent position
      print('[analyze] Backtracking from move ${child.san}');
      _controller.undoMove();
      await _waitForEngineStabilization();
    }
  }

  void _batchEval() async {
    if (_isBatchEvaluating || !_engineAvailable) return;
    setState(() {
      _isBatchEvaluating = true;
      _evalTotal = graph.v.length;
      _evalProgress = 0;
      _batchTimeText = "";
    });
    WakelockPlus.enable();

    final stopwatch = Stopwatch()..start();
    int lastElapsed = 0;
    final List<int> recentTimes = [];

    final keys = graph.v.keys.where((k) => graph.v[k]!.inDatabase).toList();
    setState(() {
      _evalTotal = keys.length;
    });

    for (String bfen in keys) {
      if (!mounted) break;
      final fen = '$bfen 0 1';
      final evalRaw =
          await widget.engineService.evaluatePositionSync(fen, depth: 16);
      if (evalRaw != null) {
        final isWhiteToMove = graph.v[bfen]!.whiteToMove;
        final eval = evalRaw.asWhitePerspective(whiteToMove: isWhiteToMove);
        final posEval = _engineEvalToPositionEval(eval, isWhiteToMove);
        if (posEval != null) {
          graph.assign(bfen, posEval);
        }
      }
      final currentElapsed = stopwatch.elapsedMilliseconds;
      recentTimes.add(currentElapsed - lastElapsed);
      if (recentTimes.length > 25) {
        recentTimes.removeAt(0);
      }
      lastElapsed = currentElapsed;

      setState(() {
        _evalProgress++;
        if (recentTimes.isNotEmpty) {
          final sum = recentTimes.reduce((a, b) => a + b);
          final msPerEval = sum / recentTimes.length;
          final remainingMs = msPerEval * (_evalTotal - _evalProgress);
          final remaining = Duration(milliseconds: remainingMs.toInt());

          String formatDur(Duration d) =>
              '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

          _batchTimeText =
              "Elapsed: ${formatDur(stopwatch.elapsed)} | ETA: ${formatDur(remaining)}";
        }
      });
    }

    stopwatch.stop();
    final totalElapsed = stopwatch.elapsed;
    print(
        "Batch Evaluation Completed in ${totalElapsed.inMinutes}m ${(totalElapsed.inSeconds % 60)}s");

    WakelockPlus.disable();

    if (mounted) {
      setState(() {
        _isBatchEvaluating = false;
      });
      _solve();
      _requestEngineEval();
    }
  }

  _button(text, action, {String? tooltip}) {
    var child = Text(text, style: _textStyle);
    final button = TextButton(
      style: TextButton.styleFrom(
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onPressed: action,
      child: child,
    );
    if (tooltip != null) {
      return Tooltip(message: tooltip, child: button);
    }
    return button;
  }

  _padded(child) {
    var padding = const EdgeInsets.symmetric(horizontal: 8, vertical: 8);
    return Container(padding: padding, child: child);
  }

  _evaluationWidget({double width = 280.0}) {
    return _textField("Evaluation", _evalController, _updateEval, width: width);
  }

  Set<String> _getKnownMoveSans() {
    final set = <String>{};
    for (final m in _knownMoves) {
      set.add(m.move);
      set.add(_controller.game.normalizeMoveString(m.move));
    }
    return set;
  }

  Set<String> _getEvaluatedMoveSans() {
    final set = <String>{};
    for (final m in _knownMoves) {
      if (m.eval != null) {
        set.add(m.move);
        set.add(_controller.game.normalizeMoveString(m.move));
      }
    }
    return set;
  }

  String _uciToSan(String? uci) {
    if (uci == null || uci.isEmpty) {
      print('[UCI-TO-SAN] uci is null or empty');
      return '—';
    }
    final cleanUci = uci.trim().replaceAll('-', '').toLowerCase();
    final game = _controller.game.copy();
    final moves = game.generateMoves();
    for (final m in moves) {
      final mUci =
          '${m.fromAlgebraic}${m.toAlgebraic}${m.promotion?.name ?? ''}'.toLowerCase();
      final san = game.moveToSan(m);
      if (mUci == cleanUci || san.toLowerCase() == cleanUci) {
        print('[UCI-TO-SAN-MATCH] uci="$uci" -> SAN="$san" (mUci="$mUci")');
        return san;
      }
    }
    print('[UCI-TO-SAN-NO-MATCH] uci="$uci" cleanUci="$cleanUci" fen="${game.fen}" turn="${game.turn}" halfMoves=${game.halfMoves} historyLen=${game.history.length} availableMoves=${moves.map((m) => '${m.fromAlgebraic}${m.toAlgebraic}').toList()}');
    return uci;
  }

  Widget _engineWidget({double width = 280.0}) {
    Widget content;
    final currentFen = _controller.game.fen;
    final currentKey = EngineCache.canonicalKey(_variant, currentFen);
    final validEngineEvals = _engineEvals
        .where((e) =>
            e.fen != null &&
            EngineCache.canonicalKey(_variant, e.fen!) == currentKey &&
            (e.candidateMove == null ||
                EngineCache.isMoveColorConsistentWithFen(currentFen, e.candidateMove!)))
        .toList();

    print('[ENGINE-WIDGET] currentFen="$currentFen" totalEvals=${_engineEvals.length} validEvals=${validEngineEvals.length} candidates=${validEngineEvals.map((e) => "${e.candidateMove} (fen=${e.fen})").toList()}');

    if (validEngineEvals.isEmpty) {
      content = Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (_engineEvalPending)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          if (_engineEvalPending) const SizedBox(width: 8),
          const Expanded(
            child: Text('—', style: TextStyle(fontSize: 20)),
          ),
        ],
      );
    } else {
      final depth = validEngineEvals.first.depth;
      final evaluatedMoveSans = _getEvaluatedMoveSans();
      final rows = validEngineEvals.take(5).map((e) {
        String san = _uciToSan(e.candidateMove);
        String evalStr = 'unknown';
        if (e.mate != null) {
          if (e.mate == 0) {
            double? termScore;
            if (e.fen != null) {
              final g = _createGameForVariant(_variant);
              if (g.load(e.fen!)) {
                termScore = g.terminalEvaluation;
              }
            }
            termScore ??= _controller.game.terminalEvaluation;
            if (termScore != null) {
              evalStr = _formatScore(termScore);
            } else {
              evalStr = '+M0';
            }
          } else {
            evalStr = e.mate! > 0 ? '+M${e.mate!}' : '-M${e.mate!.abs()}';
          }
        } else if (e.centipawns != null) {
          if (e.isPseudoMate) {
            evalStr = e.centipawns! > 0 ? '+Mate' : '-Mate';
          } else {
            final pawns = e.centipawns! / 100.0;
            evalStr = pawns > 0
                ? '+${pawns.toStringAsFixed(2)}'
                : pawns.toStringAsFixed(2);
          }
        }

        final isEvaluated = evaluatedMoveSans.contains(san) ||
            evaluatedMoveSans.contains(_controller.game.normalizeMoveString(san));
        final bool shouldHighlight = !isEvaluated && san != '—';
        return _buildMoveRow(san, evalStr,
            color: shouldHighlight ? Colors.blue : null);
      }).toList();

      content = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (depth != null)
                Text(depth == 100 ? 'Tablebase' : 'Depth $depth',
                    style: const TextStyle(fontSize: 16, color: Colors.black54)),
              if (_engineEvalPending) ...[
                const SizedBox(width: 8),
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ],
            ],
          ),
          const SizedBox(height: 12),
          Table(
            columnWidths: const <int, TableColumnWidth>{
              0: IntrinsicColumnWidth(),
              1: IntrinsicColumnWidth(),
            },
            children: rows,
            defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: width,
          child: InputDecorator(
            decoration: InputDecoration(
              labelText: widget.engineService.isNNUE ? 'Engine (NNUE)' : 'Engine (Classical)',
              border: const OutlineInputBorder(),
              contentPadding: const EdgeInsets.all(12),
            ),
            child: content,
          ),
        ),
      ],
    );
  }

  List<String> _formatRecentMoveTokens(int count) {
    if (count <= 0 || _controller.game.history.isEmpty) return const [];
    final game = _controller.game.copy();
    final reversedMoves = <Move>[];
    for (int i = 0; i < count && game.history.isNotEmpty; i++) {
      final m = game.undoMove();
      if (m == null) break;
      reversedMoves.add(m);
    }

    final parts = <String>[];
    bool isFirst = true;
    while (reversedMoves.isNotEmpty) {
      final move = reversedMoves.removeLast();
      final san = game.moveToSan(move);
      if (move.color == white) {
        parts.add('${game.moveNumber}. $san');
      } else if (isFirst) {
        parts.add('${game.moveNumber}... $san');
      } else {
        parts.add(san);
      }
      isFirst = false;
      game.makeMove(move);
    }
    return parts;
  }

  String _formatRecentMoves(int count) =>
      _formatRecentMoveTokens(count).join(' ');

  @visibleForTesting
  String formatMoveHistory() =>
      _formatRecentMoves(_controller.game.history.length);

  bool get _canNavigateHistory =>
      !_isExploring &&
      !_isAnalyzingGame &&
      !_isExploringHistory &&
      !_isBatchEvaluating &&
      !_isLoadingVariant &&
      !_isPickingFile &&
      !_isSolving &&
      !_isMateSolving &&
      !_isSkippingToLeaf &&
      !_isCyborgBusy &&
      !_isCyborgMode;

  void _jumpToHistoryIndex(int targetLength) {
    if (!_canNavigateHistory) return;
    if (targetLength < 0 || targetLength >= _controller.game.history.length) {
      return;
    }
    final game = _controller.game.copy();
    while (game.history.length > targetLength && game.history.isNotEmpty) {
      game.undoMove();
    }
    _controller.setGame(game);
  }

  Widget _moveHistoryWidget({double width = 280.0}) {
    final tokens = _formatRecentMoveTokens(_controller.game.history.length);
    final canNavigate = _canNavigateHistory;
    return SizedBox(
      width: width,
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: 'Move History',
          border: const OutlineInputBorder(),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          suffixIcon: tokens.isNotEmpty
              ? IconButton(
                  icon: const Icon(Icons.copy, size: 18),
                  tooltip: 'Copy move history',
                  onPressed: _copyMoveHistoryToClipboard,
                )
              : null,
        ),
        child: tokens.isEmpty
            ? const Text(
                '—',
                key: ValueKey('move-history-text'),
                style: TextStyle(fontSize: 20),
              )
            : Wrap(
                key: const ValueKey('move-history-text'),
                spacing: 4,
                runSpacing: 2,
                children: [
                  for (int i = 0; i < tokens.length; i++)
                    Builder(
                      builder: (context) {
                        final isCurrent = i == tokens.length - 1;
                        final canJump = canNavigate && !isCurrent;
                        final textWidget = Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 2,
                            vertical: 1,
                          ),
                          child: Text(
                            tokens[i],
                            style: TextStyle(
                              fontSize: 16,
                              height: 1.3,
                              fontWeight: isCurrent
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                            ),
                          ),
                        );
                        if (!canJump) return textWidget;
                        return Tooltip(
                          message: 'Return to after ${tokens[i]}',
                          child: InkWell(
                            borderRadius: BorderRadius.circular(4),
                            onTap: () => _jumpToHistoryIndex(i + 1),
                            child: textWidget,
                          ),
                        );
                      },
                    ),
                ],
              ),
      ),
    );
  }

  _updateEval(String newEval) {
    String bfen = _controller.game.bfen;
    graph.assign(bfen, _parsePositionEval(newEval));
    graph.v[bfen]?.inDatabase = true;
    if (_interactiveBacksolving) {
      if (graph is CachedGraph) {
        (graph as CachedGraph).solveBfenAsync(bfen).then((_) {
          if (mounted) setState(_update);
        });
      } else {
        graph.solveBfen(bfen);
        if (mounted) {
          setState(_update);
        }
      }
    } else {
      if (mounted) {
        setState(_update);
      }
    }
  }

  _textField(label, TextEditingController controller, onSubmitted, {double width = 280.0}) {
    return SizedBox(
      width: width,
      child: TextField(
        controller: controller,
        decoration: InputDecoration(
          label: Text(label),
          border: const OutlineInputBorder(),
        ),
        onSubmitted: onSubmitted,
      ),
    );
  }

  /// Converts an [EngineEvaluation] (in White's perspective) to a graph database score (+1000.0 to -1000.0).
  ///
  /// In UCI protocol (evaluated from the perspective of the side to move):
  /// - Standard chess and other checkmate variants (Winner makes the final move):
  ///   - Forced Win in M moves (`score mate +M` where M > 0):
  ///     Plies to mate = 2 * M - 1 (e.g. mate +1 -> 1 ply, mate +2 -> 3 plies, mate +18 -> 35 plies).
  ///   - Forced Loss in M moves (`score mate -M` where M > 0):
  ///     Plies to mate = 2 * M (e.g. mate -1 -> 2 plies, mate -2 -> 4 plies, mate -18 -> 36 plies).
  /// - Antichess / Giveaway (Loser makes the final move):
  ///   - Forced Win in M moves (`score mate +M` where M > 0):
  ///     The side to move gives away pieces and opponent makes the final capture on ply 2*M.
  ///     Plies to mate = 2 * M (e.g. mate +1 -> 2 plies, mate +2 -> 4 plies, mate +18 -> 36 plies).
  ///   - Forced Loss in M moves (`score mate -M` where M > 0):
  ///     The losing side makes the final capture on ply 2*M - 1.
  ///     Plies to mate = 2 * M - 1 (e.g. mate -1 -> 1 ply, mate -2 -> 3 plies, mate -18 -> 35 plies).
  ///
  /// Since [eval] has already been converted to White's perspective via [asWhitePerspective]:
  /// - When [whiteToMove] is true:
  ///   - m > 0: White wins -> side to move is winning
  ///   - m < 0: White loses -> side to move is losing
  /// - When [whiteToMove] is false:
  ///   - m < 0: Black wins -> side to move is winning
  ///   - m > 0: Black loses -> side to move is losing
  PositionEval? _engineEvalToPositionEval(EngineEvaluation eval, bool whiteToMove, {DatasetVariant? variant}) {
    variant ??= _variant;
    if (eval.mate != null) {
      final m = eval.mate!;
      if (m == 0) {
        double? termScore;
        if (eval.fen != null) {
          final g = _createGameForVariant(variant);
          if (g.load(eval.fen!)) {
            termScore = g.terminalEvaluation;
          }
        }
        termScore ??= _controller.game.terminalEvaluation;
        return PositionEval.fromLegacyScore(termScore);
      }
      final absM = m.abs();
      final sideToMoveIsWinning = whiteToMove ? (m > 0) : (m < 0);
      final int pliesToMate;
      if (eval.dtw != null) {
        pliesToMate = eval.dtw!;
      } else if (variant == DatasetVariant.antichess) {
        pliesToMate = sideToMoveIsWinning ? (2 * absM) : (2 * absM - 1);
      } else {
        pliesToMate = sideToMoveIsWinning ? (2 * absM - 1) : (2 * absM);
      }
      final result = m > 0 ? GameResult.whiteWins : GameResult.blackWins;
      return PositionEval(result: result, dtw: pliesToMate);
    } else if (eval.centipawns != null) {
      if (eval.isPseudoMate) {
        final isWhiteWin = eval.centipawns! > 0;
        final result = isWhiteWin ? GameResult.whiteWins : GameResult.blackWins;
        return PositionEval(result: result, dtw: eval.dtw);
      }
      return PositionEval(cp: eval.centipawns);
    }
    return null;
  }

  double? _engineEvalToGraphScore(EngineEvaluation eval, bool whiteToMove, {DatasetVariant? variant}) =>
      _engineEvalToPositionEval(eval, whiteToMove, variant: variant)?.toLegacyScore();

  bool _isWinningMateInOne(EngineEvaluation eval, bool isWhiteToMove) {
    if (eval.candidateMove == null) return false;
    if (eval.isPseudoMate || eval.mate == null) return false;
    final posEval = _engineEvalToPositionEval(eval, isWhiteToMove);
    if (posEval == null) return false;
    if (_variant == DatasetVariant.antichess) {
      return isWhiteToMove
          ? (posEval.result == GameResult.whiteWins && posEval.dtw != null && posEval.dtw! <= 2)
          : (posEval.result == GameResult.blackWins && posEval.dtw != null && posEval.dtw! <= 2);
    }
    return isWhiteToMove
        ? (posEval.result == GameResult.whiteWins && posEval.dtw != null && posEval.dtw! <= 1)
        : (posEval.result == GameResult.blackWins && posEval.dtw != null && posEval.dtw! <= 1);
  }

  String _formatScore(dynamic scoreOrEval, {bool wrapInParentheses = false, bool isMoveScore = false}) {
    if (scoreOrEval is PositionEval) {
      final formatted = scoreOrEval.format(isMove: isMoveScore);
      return wrapInParentheses ? '($formatted)' : formatted;
    }
    if (scoreOrEval is! num) return '';
    final double score = scoreOrEval.toDouble();
    const double mateThreshold = Graph.mateThreshold;
    String formatted;
    if (score.abs() >= mateThreshold) {
      final sign = score > 0 ? '+' : '-';
      final pliesRemaining = (1000.0 - score.abs()).round();
      int moves;
      if (isMoveScore) {
        final totalPlies = 1 + pliesRemaining;
        moves = (totalPlies + 1) ~/ 2;
      } else {
        if (pliesRemaining == 0) {
          moves = 0;
        } else {
          moves = (pliesRemaining + 1) ~/ 2;
        }
      }
      formatted = '$sign' 'M$moves';
    } else if (score.abs() >= 150.0) {
      formatted = score > 0 ? '+Mate' : '-Mate';
    } else {
      formatted = score > 0 ? '+${score.toStringAsFixed(2)}' : score.toStringAsFixed(2);
    }
    return wrapInParentheses ? '($formatted)' : formatted;
  }

  @visibleForTesting
  double? engineEvalToGraphScore(EngineEvaluation eval, bool whiteToMove, {DatasetVariant? variant}) =>
      _engineEvalToGraphScore(eval, whiteToMove, variant: variant);

  @visibleForTesting
  PositionEval? engineEvalToPositionEval(EngineEvaluation eval, bool whiteToMove, {DatasetVariant? variant}) =>
      _engineEvalToPositionEval(eval, whiteToMove, variant: variant);

  @visibleForTesting
  String formatScore(dynamic score, {bool wrapInParentheses = false, bool isMoveScore = false}) =>
      _formatScore(score, wrapInParentheses: wrapInParentheses, isMoveScore: isMoveScore);

  @visibleForTesting
  Future<void> waitForEngineStabilization() => _waitForEngineStabilization();

  PositionEval? _parsePositionEval(String text) {
    text = text.trim();
    if (text.isEmpty) return null;

    if (text.startsWith('(') && text.endsWith(')')) {
      text = text.substring(1, text.length - 1).trim();
    }

    final mateRegex = RegExp(r'^([+-]?)M(\d+)$', caseSensitive: false);
    final match = mateRegex.firstMatch(text);
    if (match != null) {
      final sign = match.group(1) == '-' ? -1 : 1;
      final moves = int.parse(match.group(2)!);
      final plies = moves * 2;
      return PositionEval(
        result: sign > 0 ? GameResult.whiteWins : GameResult.blackWins,
        dtw: plies,
      );
    }

    final dtzRegex = RegExp(r'^([+-]?)DTZ\s*(\d+)$', caseSensitive: false);
    final dtzMatch = dtzRegex.firstMatch(text);
    if (dtzMatch != null) {
      final sign = dtzMatch.group(1) == '-' ? -1 : 1;
      return PositionEval(
        result: sign > 0 ? GameResult.whiteWins : GameResult.blackWins,
      );
    }

    final pseudoMateRegex =
        RegExp(r'^([+-]?)Mate(?:\s*\(?DTZ\s*(\d+)\)?)?$', caseSensitive: false);
    final pseudoMatch = pseudoMateRegex.firstMatch(text);
    if (pseudoMatch != null) {
      final sign = pseudoMatch.group(1) == '-' ? -1 : 1;
      return PositionEval(
        result: sign > 0 ? GameResult.whiteWins : GameResult.blackWins,
      );
    }

    final lower = text.trim().toLowerCase();
    if (lower == 'draw' || lower == '1/2-1/2' || lower == '½-½') {
      return const PositionEval(result: GameResult.draw, cp: 0);
    }

    if (text == '0' || text == '0.0' || text == '0.00') {
      return const PositionEval(cp: 0);
    }

    final parsed = double.tryParse(text);
    if (parsed != null) {
      return PositionEval.fromLegacyScore(parsed);
    }

    return null;
  }

  double? _parseScore(String text) => _parsePositionEval(text)?.toLegacyScore();

  @visibleForTesting
  double? parseScore(String text) => _parseScore(text);

  @visibleForTesting
  PositionEval? parsePositionEval(String text) => _parsePositionEval(text);

  @visibleForTesting
  Set<String> getEvaluatedMoveSans() => _getEvaluatedMoveSans();

  @visibleForTesting
  Set<String> getKnownMoveSans() => _getKnownMoveSans();

  @visibleForTesting
  List<MoveInfo> get knownMoves => _knownMoves;

  @visibleForTesting
  int Function(MoveInfo, MoveInfo) compareMoves(PlayerColor turn) => _compare(turn);

  @visibleForTesting
  bool get isExploring => _isExploring;

  @visibleForTesting
  Future<void> startExploring() => _startExploring();

  @visibleForTesting
  bool get isAnalyzingGame => _isAnalyzingGame;

  @visibleForTesting
  Future<void> analyzeGame(String pgnText) => _analyzeGame(pgnText);

  @visibleForTesting
  Future<List<Move>> skipToLeaf() => _skipToLeaf();

  @visibleForTesting
  TextEditingController get evalController => _evalController;

  @visibleForTesting
  String get evalText => _eval;

  Chess _createGameForVariant(DatasetVariant variant) {
    switch (variant) {
      case DatasetVariant.threeCheck:
        return ThreeCheckChess();
      case DatasetVariant.koth:
        return KothChess();
      case DatasetVariant.crazyhouse:
        return CrazyhouseChess();
      case DatasetVariant.antichess:
        return AntichessChess();
      case DatasetVariant.atomic:
        return AtomicChess();
      case DatasetVariant.horde:
        return HordeChess();
      case DatasetVariant.racingKings:
        return RacingKingsChess();
      case DatasetVariant.minihouse:
        return MinihouseChess();
      case DatasetVariant.standard:
        return Chess();
    }
  }
}

class MoveInfo {
  String move;
  PositionEval? eval;

  MoveInfo(this.move, dynamic evalOrScore) {
    if (evalOrScore is PositionEval?) {
      eval = evalOrScore;
    } else if (evalOrScore is num?) {
      eval = PositionEval.fromLegacyScore(evalOrScore?.toDouble());
    }
  }

  double? get score => eval?.toLegacyScore();
}

class MateSolverResult {
  final String title;
  final String message;
  final int nodes;
  final Duration elapsed;
  final bool proven;
  final bool stopped;
  final String? rootBfen;
  final String? rootFen;
  final String? failureBfen;
  final String? failureFen;
  final List<Move>? failureMoves;
  final String? failureReason;
  final int cyclesBacktracked;

  const MateSolverResult({
    required this.title,
    required this.message,
    required this.nodes,
    this.elapsed = Duration.zero,
    this.proven = false,
    this.stopped = false,
    this.rootBfen,
    this.rootFen,
    this.failureBfen,
    this.failureFen,
    this.failureMoves,
    this.failureReason,
    this.cyclesBacktracked = 0,
  });
}

class _AttackerCandidate {
  final Move move;
  final String san;
  final String uci;
  final int score;
  final bool isIrreversible;

  _AttackerCandidate({
    required this.move,
    required this.san,
    required this.uci,
    required this.score,
    required this.isIrreversible,
  });
}

class MateSolverPlyProgress {
  final int ply;
  final int current;
  final int total;
  final String moveSan;

  const MateSolverPlyProgress({
    required this.ply,
    required this.current,
    required this.total,
    required this.moveSan,
  });
}
