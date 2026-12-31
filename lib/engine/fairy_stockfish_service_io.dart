// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../config.dart';
import '../dataset_variant.dart';
import 'engine_service.dart';

class FairyStockfishService implements EngineService {
  FairyStockfishService({
    String? binaryName,
    this.searchDepth = 16,
    this.commandTimeout = const Duration(seconds: 5),
    DatasetVariant initialVariant = DatasetVariant.koth,
    EngineCache? cache,
  })  : binaryName = binaryName ?? Config.engineBinaryName,
        _variant = initialVariant,
        cache = cache ?? EngineCache();

  @override
  final EngineCache cache;

  @override
  List<EngineEvaluation>? getCachedEvaluation(String fen, {int minDepth = 16}) =>
      cache.get(_variant, fen, minDepth: minDepth);

  @override
  void setCachedEvaluation(String fen, List<EngineEvaluation> evals, {bool force = false}) =>
      cache.put(_variant, fen, evals, force: force);

  @override
  void clearCache() => cache.clear();

  @override
  int get cacheSize => cache.size;

  DatasetVariant _variant;

  @override
  DatasetVariant get variant => _variant;

  @override
  bool get isNNUE {
    if (!_useNNUE) return false;
    if (_variant == DatasetVariant.standard) return true;
    return _resolveEvalFilePath() != null;
  }

  @override
  Future<void> setVariant(DatasetVariant variant) async {
    if (_variant == variant) return;
    _variant = variant;
    _activeFen = "";
    _currentEvals.clear();
    _isSearching = false;
    _activeTbFallback = null;
    print('[engine] Configured variant: ${uciVariantForDataset(_variant)}');
    await _restart();
  }

  @override
  Future<void> newGame() async {
    _activeFen = "";
    _currentEvals.clear();
    _isSearching = false;
    _activeTbFallback = null;
    if (!_isStarted || _process == null) return;
    _writeLine('stop');
    _writeLine('ucinewgame');
    await _sendAndWaitFor('isready', 'readyok');
  }

  final String binaryName;
  final int searchDepth;
  final Duration commandTimeout;

  Process? _process;
  StreamSubscription<String>? _stdoutSubscription;
  StreamSubscription<String>? _stderrSubscription;
  final StreamController<String> _stdoutLines =
      StreamController<String>.broadcast();
  final StreamController<List<EngineEvaluation>> _evaluationController =
      StreamController<List<EngineEvaluation>>.broadcast();

  @override
  Stream<List<EngineEvaluation>> get evaluationStream =>
      _evaluationController.stream;

  final List<EngineEvaluation> _currentEvals = [];
  String _activeFen = "";
  String _latestRequestedFen = "";

  Future<void> _evalQueue = Future<void>.value();
  bool _isStarted = false;
  bool _useNNUE = true;
  bool _isDisposed = false;

  /// True while we are waiting for readyok after a stop+isready sequence.
  /// Evaluations received during this window belong to the previous position
  /// and must be discarded.
  bool _waitingForReadyOk = false;

  /// True while Fairy-Stockfish is actively computing a search.
  bool _isSearching = false;
  bool _hasQueuedSearch = false;
  int _inFlightSearches = 0;

  /// Holds tablebase evaluations when tablebase has proven +Mate but lacks DTW,
  /// used as fallback if Stockfish search does not find an exact mate.
  List<EngineEvaluation>? _activeTbFallback;

  @override
  Future<void> start() async {
    _isDisposed = false;
    if (_isStarted) return;
    if (!Platform.isWindows) return;

    final binaryPath = _resolveBinaryPath();
    if (binaryPath == null) {
      print('[engine] Binary not found: $binaryName');
      return;
    }

    try {
      _process = await Process.start(
        binaryPath,
        const [],
        workingDirectory: File(binaryPath).parent.path,
      );
    } catch (e) {
      print('[engine] Failed to start binary: $e');
      return;
    }

    _stdoutSubscription = _process!.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      if (!line.startsWith('info ')) {
        print('[engine][out] $line');
      }
      _stdoutLines.add(line);
      if (line.trim() == 'readyok') {
        _waitingForReadyOk = false;
      }
      if (line.contains('multipv') || line.contains('pv')) {
        print('[ENGINE-RAW] $line');
      }
      final parsedInfo = parseUciInfo(line);
      if (_isSearching &&
          !_waitingForReadyOk &&
          parsedInfo != null &&
          (parsedInfo.centipawns != null || parsedInfo.mate != null)) {
        if (parsedInfo.candidateMove != null &&
            _activeFen.isNotEmpty &&
            !EngineCache.isMoveColorConsistentWithFen(_activeFen, parsedInfo.candidateMove!)) {
          return;
        }
        final idx = parsedInfo.multipv ?? 1;
        while (_currentEvals.length < idx) {
          _currentEvals.add(const EngineEvaluation());
        }
        final existing = _currentEvals[idx - 1];
        int? dtw;
        if (parsedInfo.mate != null) {
          final m = parsedInfo.mate!;
          final absM = m.abs();
          final sideToMoveIsWinning = m > 0;
          dtw = _variant == DatasetVariant.antichess
              ? (sideToMoveIsWinning ? 2 * absM : 2 * absM - 1)
              : (sideToMoveIsWinning ? 2 * absM - 1 : 2 * absM);
        }

        // If we have an active tablebase fallback (+Mate) and FSF hasn't found mate yet,
        // keep the +Mate score so the evaluation doesn't downgrade to heuristic centipawns.
        final cp = (_activeTbFallback != null && parsedInfo.mate == null)
            ? (existing.isPseudoMate ? existing.centipawns : _activeTbFallback!.first.centipawns)
            : parsedInfo.centipawns;

        _currentEvals[idx - 1] = EngineEvaluation(
          centipawns: cp,
          mate: parsedInfo.mate,
          dtw: dtw ?? existing.dtw,
          depth: parsedInfo.depth ?? existing.depth,
          candidateMove: parsedInfo.candidateMove ?? existing.candidateMove,
          multipv: parsedInfo.multipv ?? existing.multipv,
          fen: _activeFen,
        );
        print('[ENGINE-EVAL-UPDATED] idx=$idx candidateMove=${_currentEvals[idx - 1].candidateMove} cp=${_currentEvals[idx - 1].centipawns} mate=${_currentEvals[idx - 1].mate} depth=${_currentEvals[idx - 1].depth}');
        _evaluationController.add(List.from(_currentEvals));

        if (_activeFen.isNotEmpty && _currentEvals.isNotEmpty) {
          final best = _currentEvals.first;
          if (best.mate != null || (best.depth != null && best.depth! >= 16)) {
            cache.put(_variant, _activeFen, _currentEvals);
          }
        }
      } else if (line.startsWith('bestmove')) {
        if (_inFlightSearches > 0) {
          _inFlightSearches--;
        }
        if (_isSearching &&
            !_waitingForReadyOk &&
            _activeFen.isNotEmpty) {
          if (_currentEvals.isNotEmpty && _currentEvals.first.mate != null) {
            cache.put(_variant, _activeFen, _currentEvals, force: true);
          } else if (_activeTbFallback != null && _activeTbFallback!.isNotEmpty) {
            // Stockfish search did not report an exact mate: restore +Mate from tablebase
            final withDepth = _activeTbFallback!.map((e) => EngineEvaluation(
              centipawns: e.centipawns,
              mate: e.mate,
              dtw: e.dtw,
              depth: EngineService.defaultSearchDepth,
              candidateMove: e.candidateMove,
              multipv: e.multipv,
              fen: _activeFen,
            )).toList();
            _currentEvals.clear();
            _currentEvals.addAll(withDepth);
            cache.put(_variant, _activeFen, _currentEvals, force: true);
          } else if (_currentEvals.isNotEmpty) {
            cache.put(_variant, _activeFen, _currentEvals, force: true);
          }
        }
        _isSearching = false;
        _activeTbFallback = null;
        if (!_waitingForReadyOk) {
          _evaluationController.add(List.from(_currentEvals));
        }
      }
    });
    _stderrSubscription = _process!.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) => print('[engine][err] $line'));

    final currentProcess = _process!;
    currentProcess.exitCode.then((code) async {
      print('[engine] Process exited with code $code');
      if (_process != currentProcess) {
        return;
      }
      _isStarted = false;
      _process = null;

      if (!_isDisposed) {
        if (_useNNUE) {
          print('[engine] Engine exited unexpectedly. Retrying with NNUE disabled...');
          _useNNUE = false;
          await start();
        } else {
          print('[engine] Engine exited unexpectedly even without NNUE. Giving up.');
        }
      }
    });

    try {
      await _sendAndWaitFor('uci', 'uciok');

      if (_variant == DatasetVariant.minihouse) {
        final variantPath = _resolveVariantIniPath();
        if (variantPath != null) {
          _writeLine('setoption name VariantPath value $variantPath');
          print('[engine] Using VariantPath: $variantPath');
        } else {
          print('[engine] Warning: variants.ini not found for minihouse.');
        }
      }

      if (!_useNNUE) {
        _writeLine('setoption name Use NNUE value false');
      }

      final evalFilePath = _useNNUE ? _resolveEvalFilePath() : null;
      if (evalFilePath != null) {
        _writeLine('setoption name EvalFile value $evalFilePath');
        print('[engine] Using EvalFile: $evalFilePath');
      } else {
        if (_variant == DatasetVariant.koth) {
          print('[engine] No kingofthehill*.nnue EvalFile found.');
        } else if (_variant == DatasetVariant.threeCheck) {
          print('[engine] No 3check*.nnue EvalFile found.');
        } else if (_variant == DatasetVariant.crazyhouse) {
          print('[engine] No crazyhouse*.nnue EvalFile found.');
        } else if (_variant == DatasetVariant.antichess) {
          print('[engine] No antichess*.nnue EvalFile found.');
        } else if (_variant == DatasetVariant.atomic) {
          print('[engine] No atomic*.nnue EvalFile found.');
        } else if (_variant == DatasetVariant.horde) {
          print('[engine] No horde*.nnue EvalFile found.');
        } else if (_variant == DatasetVariant.racingKings) {
          print('[engine] No racingkings*.nnue EvalFile found.');
        } else if (_variant == DatasetVariant.minihouse) {
          print('[engine] No minihouse*.nnue EvalFile found.');
        }
      }
      
      // Optimize search settings
      _writeLine('setoption name Threads value 8');
      _writeLine('setoption name Hash value 1024');
      
      _writeLine(
          'setoption name UCI_Variant value ${uciVariantForDataset(_variant)}');
      if (_variant == DatasetVariant.antichess) {
        final antichessTbDir = _resolveAntichessTbPath();
        if (antichessTbDir != null) {
          _writeLine('setoption name SyzygyPath value $antichessTbDir');
          _writeLine('setoption name SyzygyProbeLimit value 4');
          print('[engine] Using SyzygyPath: $antichessTbDir');
        }
      } else if (_variant == DatasetVariant.atomic) {
        final atomicTbPath = _resolveAtomicTbPath();
        if (atomicTbPath != null) {
          _writeLine('setoption name SyzygyPath value $atomicTbPath');
          _writeLine('setoption name SyzygyProbeLimit value 5');
          print('[engine] Using Atomic SyzygyPath: $atomicTbPath');
        }
      }
      await _sendAndWaitFor('isready', 'readyok');
      _isStarted = true;
      print('[engine] Ready: $binaryPath');
      print('[engine] Using variant: ${uciVariantForDataset(_variant)}');

      // Automatically resume search if there is an active FEN
      if (_activeFen.isNotEmpty) {
        print('[engine] Resuming search for active FEN: $_activeFen');
        startSearch(_activeFen);
      }
    } catch (e) {
      print('[engine] Handshake failed: $e');
      await dispose();

      if (_useNNUE) {
        print('[engine] Retrying startup with NNUE disabled...');
        _useNNUE = false;
        await start();
      }
    }
  }

  @override
  Future<void> startSearch(String fen) async {
    _latestRequestedFen = fen;
    _hasQueuedSearch = true;
    _evalQueue = _evalQueue.then((_) async {
      if (_latestRequestedFen != fen) {
        return;
      }
      _hasQueuedSearch = false;
      await _startSearchImpl(fen);
    }).catchError((e) {
      _hasQueuedSearch = false;
      print('[engine] Search error in queue: $e');
    });
  }

  @override
  Future<EngineEvaluation?> evaluatePositionSync(String fen, {int depth = 16}) async {
    final cached = cache.get(_variant, fen, minDepth: depth);
    if (cached != null && cached.isNotEmpty && (cached.first.dtw != null || cached.first.mate != null || cached.first.depth == 100)) {
      return cached.first.copyWithFen(fen);
    }

    List<EngineEvaluation>? tbFallbackEvals;
    if (TablebaseService.instance.isAnyEnabled && TablebaseService.isSupported(_variant, fen)) {
      final tbEvals = await TablebaseService.instance.probe(_variant, fen);
      if (tbEvals != null && tbEvals.isNotEmpty) {
        if (tbEvals.first.dtw != null || !tbEvals.first.isPseudoMate) {
          // Tablebase already has exact DTW (e.g. 1-ply blast / mate) or is a proven Draw
          cache.put(_variant, fen, tbEvals, force: true);
          return tbEvals.first.copyWithFen(fen);
        } else {
          // Tablebase proves a win/loss (+Mate / -Mate) without exact DTW.
          // Save it as fallback while we call FSF to attempt finding the exact mate distance.
          tbFallbackEvals = tbEvals;
        }
      }
    }

    if (cached != null && cached.isNotEmpty) {
      final best = cached.first;
      final hasReachedFullDepth = best.mate != null ||
          (best.depth != null && best.depth! >= depth);
      if (hasReachedFullDepth) {
        return best.copyWithFen(fen);
      }
    }

    if (!_isStarted || _process == null) await start();
    
    _waitingForReadyOk = true;
    _isSearching = false;
    _writeLine('stop');
    _writeLine('isready');
    await _waitForLine('readyok');

    _currentEvals.clear();
    _writeLine('setoption name MultiPV value 1');
    _activeFen = fen;
    _writeLine('position fen $fen');

    EngineEvaluation? lastEval;
    
    final completer = Completer<void>();
    final sub = _stdoutLines.stream.listen((line) {
      if (line.startsWith('info ')) {
        final parsed = parseUciInfo(line);
        if (parsed != null && (parsed.centipawns != null || parsed.mate != null)) {
          if (parsed.candidateMove == null ||
              EngineCache.isMoveColorConsistentWithFen(fen, parsed.candidateMove!)) {
            lastEval = parsed;
          }
        }
      } else if (line.startsWith('bestmove')) {
        if (!completer.isCompleted) completer.complete();
      }
    });

    _isSearching = true;
    _inFlightSearches++;
    _writeLine('go depth $depth');
    
    await completer.future;
    await sub.cancel();
    _isSearching = false;

    _writeLine('setoption name MultiPV value 5');
    if (lastEval != null && lastEval!.mate != null) {
      // FSF reported an exact mate distance! Compute DTW and record it.
      final m = lastEval!.mate!;
      final absM = m.abs();
      final sideToMoveIsWinning = m > 0;
      final dtw = _variant == DatasetVariant.antichess
          ? (sideToMoveIsWinning ? 2 * absM : 2 * absM - 1)
          : (sideToMoveIsWinning ? 2 * absM - 1 : 2 * absM);
      final mateEval = EngineEvaluation(
        centipawns: lastEval!.centipawns,
        mate: lastEval!.mate,
        dtw: dtw,
        depth: lastEval!.depth,
        candidateMove: lastEval!.candidateMove,
        multipv: lastEval!.multipv,
        fen: fen,
      );
      cache.put(_variant, fen, [mateEval], force: true);
      return mateEval;
    }

    // FSF did not report a mate distance.
    // If tablebase proved a win/loss, accept +Mate / -Mate from tablebase!
    if (tbFallbackEvals != null && tbFallbackEvals.isNotEmpty) {
      final withDepth = tbFallbackEvals.map((e) => EngineEvaluation(
        centipawns: e.centipawns,
        mate: e.mate,
        dtw: e.dtw,
        depth: depth,
        candidateMove: e.candidateMove,
        multipv: e.multipv,
        fen: fen,
      )).toList();
      cache.put(_variant, fen, withDepth, force: true);
      return withDepth.first;
    }

    if (lastEval != null) {
      cache.put(_variant, fen, [lastEval!.copyWithFen(fen)], force: true);
    }
    return lastEval;
  }

  @override
  Future<void> dispose() async {
    _isDisposed = true;
    try {
      if (_process != null) {
        _writeLine('quit');
        _process!.kill();
      }
    } catch (_) {}

    await _stdoutSubscription?.cancel();
    await _stderrSubscription?.cancel();
    _stdoutSubscription = null;
    _stderrSubscription = null;
    _process = null;
    _isStarted = false;
    _useNNUE = true;
    _activeFen = "";
    _currentEvals.clear();
    _isSearching = false;
    _waitingForReadyOk = false;
    _hasQueuedSearch = false;
    _inFlightSearches = 0;
    _activeTbFallback = null;
  }

  Future<void> _sendAndWaitFor(String command, String expectedLine) async {
    final future = _waitForLine(expectedLine);
    _writeLine(command);
    await future;
  }

  Future<void> _waitForLine(String expectedLine) async {
    await _stdoutLines.stream
        .firstWhere((line) => line.trim() == expectedLine)
        .timeout(commandTimeout);
  }

  void _writeLine(String line) {
    final process = _process;
    if (process == null) throw StateError('Engine is not running.');
    print('[engine][in] $line');
    process.stdin.writeln(line);
  }

  String? _resolveBinaryPath() {
    final names = <String>[binaryName];
    if (binaryName != 'fairy-stockfish_x86-64-modern.exe') {
      names.add('fairy-stockfish_x86-64-modern.exe');
    }

    final cwd = Directory.current.path;
    final exeDir = File(Platform.resolvedExecutable).parent.path;

    for (final name in names) {
      final candidates = <String>[];
      candidates.add('$cwd\\$name');

      var probe = Directory(cwd);
      for (var i = 0; i < 6; i++) {
        candidates.add('${probe.path}\\$name');
        final parent = probe.parent;
        if (parent.path == probe.path) break;
        probe = parent;
      }

      candidates.add('$exeDir\\$name');

      for (final candidate in candidates) {
        if (File(candidate).existsSync()) return candidate;
      }
    }
    return null;
  }


  String? _resolveAntichessTbPath() {
    final candidates = <String>[];
    final cwd = Directory.current.path;
    candidates.add('$cwd\\data\\tablebases\\antichess');

    var probe = Directory(cwd);
    for (var i = 0; i < 6; i++) {
      candidates.add('${probe.path}\\data\\tablebases\\antichess');
      final parent = probe.parent;
      if (parent.path == probe.path) break;
      probe = parent;
    }

    final exeDir = File(Platform.resolvedExecutable).parent.path;
    candidates.add('$exeDir\\data\\tablebases\\antichess');

    for (final candidate in candidates) {
      if (Directory(candidate).existsSync()) return candidate;
    }
    return null;
  }

  String? _resolveAtomicTbPath() {
    final dirs = <String>[];
    final seen = <String>{};
    void addIfExists(String path) {
      final norm = path.toLowerCase();
      if (!seen.contains(norm) && Directory(path).existsSync()) {
        seen.add(norm);
        dirs.add(path);
      }
    }

    final cwd = Directory.current.path;
    addIfExists('$cwd\\data\\tablebases\\atomic');

    var probe = Directory(cwd);
    for (var i = 0; i < 6; i++) {
      addIfExists('${probe.path}\\data\\tablebases\\atomic');
      final parent = probe.parent;
      if (parent.path == probe.path) break;
      probe = parent;
    }

    final exeDir = File(Platform.resolvedExecutable).parent.path;
    addIfExists('$exeDir\\data\\tablebases\\atomic');
    addIfExists(r'G:\My Drive\Chess\tablebases\atomic');

    if (dirs.isEmpty) return null;
    final sep = Platform.isWindows ? ';' : ':';
    return dirs.join(sep);
  }

  String? _resolveEvalFilePath() {
    final candidates = <Directory>[];
    final cwd = Directory.current.path;
    candidates.add(Directory('$cwd/data/nnue'));
    candidates.add(Directory(cwd));

    var probe = Directory(cwd);
    for (var i = 0; i < 6; i++) {
      candidates.add(Directory('${probe.path}/data/nnue'));
      candidates.add(probe);
      final parent = probe.parent;
      if (parent.path == probe.path) break;
      probe = parent;
    }

    final exeDir = Directory(File(Platform.resolvedExecutable).parent.path);
    candidates.add(Directory('${exeDir.path}/data/nnue'));
    candidates.add(exeDir);

    final seen = <String>{};
    
    RegExp regex;
    if (_variant == DatasetVariant.koth) {
      regex = RegExp(r'^kingofthehill.*\.nnue$', caseSensitive: false);
    } else if (_variant == DatasetVariant.threeCheck) {
      regex = RegExp(r'^3check.*\.nnue$', caseSensitive: false);
    } else if (_variant == DatasetVariant.crazyhouse) {
      regex = RegExp(r'^crazyhouse.*\.nnue$', caseSensitive: false);
    } else if (_variant == DatasetVariant.antichess) {
      regex = RegExp(r'^antichess.*\.nnue$', caseSensitive: false);
    } else if (_variant == DatasetVariant.atomic) {
      regex = RegExp(r'^atomic.*\.nnue$', caseSensitive: false);
    } else if (_variant == DatasetVariant.horde) {
      regex = RegExp(r'^horde.*\.nnue$', caseSensitive: false);
    } else if (_variant == DatasetVariant.racingKings) {
      regex = RegExp(r'^racingkings.*\.nnue$', caseSensitive: false);
    } else if (_variant == DatasetVariant.minihouse) {
      regex = RegExp(r'^minihouse.*\.nnue$', caseSensitive: false);
    } else {
      return null;
    }

    for (final dir in candidates) {
      final dirPath = dir.path;
      if (!seen.add(dirPath)) continue;
      if (!dir.existsSync()) continue;
      final files = dir
          .listSync(followLinks: false)
          .whereType<File>()
          .where((f) => regex.hasMatch(_basename(f.path)))
          .toList();
      if (files.isNotEmpty) {
        return files.first.path;
      }
    }

    return null;
  }

  String? _resolveVariantIniPath() {
    final candidates = <Directory>[];
    final cwd = Directory.current.path;
    candidates.add(Directory(cwd));

    var probe = Directory(cwd);
    for (var i = 0; i < 6; i++) {
      candidates.add(probe);
      final parent = probe.parent;
      if (parent.path == probe.path) break;
      probe = parent;
    }

    final exeDir = Directory(File(Platform.resolvedExecutable).parent.path);
    candidates.add(exeDir);

    final seen = <String>{};
    for (final dir in candidates) {
      final dirPath = dir.path;
      if (!seen.add(dirPath)) continue;
      if (!dir.existsSync()) continue;
      final file = File('${dir.path}${Platform.pathSeparator}variants.ini');
      if (file.existsSync()) {
        return file.path;
      }
    }
    return null;
  }

  String _basename(String path) {
    final normalized = path.replaceAll('\\', '/');
    final parts = normalized.split('/');
    return parts.isEmpty ? path : parts.last;
  }

  Future<void> _stopAndSync({Duration? timeout}) async {
    final effectiveTimeout = timeout ?? const Duration(seconds: 15);
    _waitingForReadyOk = true;
    _isSearching = false;
    try {
      // Wait for any in-flight `go` search to actually emit its `bestmove`
      // before sending `position`/`go` for the next search; `isready` alone
      // can return `readyok` before the previous search finishes stopping.
      if (_inFlightSearches > 0) {
        final bestmoveDone = _stdoutLines.stream
            .where((line) => line.startsWith('bestmove'))
            .take(_inFlightSearches)
            .drain<void>()
            .timeout(effectiveTimeout);
        _writeLine('stop');
        await bestmoveDone;
      }
      final readyFuture = _stdoutLines.stream
          .firstWhere((line) => line.trim() == 'readyok')
          .timeout(effectiveTimeout);
      _writeLine('isready');
      await readyFuture;
    } finally {
      _waitingForReadyOk = false;
    }
  }

  Future<void> _restart({String? resumeFen}) async {
    final fenToResume = resumeFen ?? _activeFen;
    await dispose();
    await start();
    if (fenToResume.isNotEmpty && _isStarted) {
      startSearch(fenToResume);
    }
  }

  Future<void> _startSearchImpl(String fen) async {
    if (!Platform.isWindows) return;

    // If the engine is already actively searching this exact position, let it continue.
    if (_isSearching &&
        _activeFen.isNotEmpty &&
        EngineCache.canonicalKey(_variant, _activeFen) ==
            EngineCache.canonicalKey(_variant, fen)) {
      return;
    }

    final cached = cache.get(_variant, fen, minDepth: 16);
    if (cached != null && cached.isNotEmpty && (cached.first.dtw != null || cached.first.mate != null || cached.first.depth == 100)) {
      if (_isStarted && _process != null && _isSearching) {
        try {
          await _stopAndSync();
        } catch (_) {}
      }
      _activeFen = fen;
      _currentEvals.clear();
      _currentEvals.addAll(cached.map((e) => e.copyWithFen(fen)));
      _evaluationController.add(List.from(_currentEvals));
      return;
    }

    List<EngineEvaluation>? activeTbFallback;
    if (TablebaseService.instance.isAnyEnabled && TablebaseService.isSupported(_variant, fen)) {
      final tbEvals = await TablebaseService.instance.probe(_variant, fen);
      if (tbEvals != null && tbEvals.isNotEmpty) {
        if (tbEvals.first.dtw != null || !tbEvals.first.isPseudoMate) {
          if (_isStarted && _process != null && _isSearching) {
            try {
              await _stopAndSync();
            } catch (_) {}
          }
          _activeFen = fen;
          _currentEvals.clear();
          _currentEvals.addAll(tbEvals);
          cache.put(_variant, fen, tbEvals, force: true);
          _evaluationController.add(List.from(_currentEvals));
          return;
        } else {
          // Tablebase proves a win/loss (+Mate / -Mate) without exact DTW.
          // Save it as fallback while we call FSF to attempt finding the exact mate distance.
          activeTbFallback = tbEvals;
        }
      }
    }

    if (cached != null && cached.isNotEmpty) {
      final best = cached.first;
      final hasReachedFullDepth = best.mate != null ||
          (best.depth != null && best.depth! >= 16);
      if (hasReachedFullDepth) {
        if (_isStarted && _process != null && _isSearching) {
          try {
            await _stopAndSync();
          } catch (_) {}
        }
        _activeFen = fen;
        _currentEvals.clear();
        _currentEvals.addAll(cached.map((e) => e.copyWithFen(fen)));
        _evaluationController.add(List.from(_currentEvals));
        return;
      }
      // Shallow cached evaluation.
      // Populate immediately for UI responsiveness, but proceed to search deeper.
      _activeFen = fen;
      _currentEvals.clear();
      _currentEvals.addAll(cached.map((e) => e.copyWithFen(fen)));
      _evaluationController.add(List.from(_currentEvals));
    } else if (activeTbFallback != null && activeTbFallback.isNotEmpty) {
      // Tablebase proves +Mate / -Mate. Populate immediately for UI responsiveness.
      _activeFen = fen;
      _currentEvals.clear();
      _currentEvals.addAll(activeTbFallback);
      _evaluationController.add(List.from(_currentEvals));
    } else {
      final shallower = cache.get(_variant, fen, minDepth: 0);
      if (shallower != null && shallower.isNotEmpty) {
        _activeFen = fen;
        _currentEvals.clear();
        _currentEvals.addAll(shallower.map((e) => e.copyWithFen(fen)));
        _evaluationController.add(List.from(_currentEvals));
      }
    }

    if (!_isStarted || _process == null) {
      await start();
      if (!_isStarted || _process == null) return;
    }

    try {
      await _stopAndSync();

      final bool isSamePosition = _activeFen.isNotEmpty &&
          EngineCache.canonicalKey(_variant, _activeFen) ==
              EngineCache.canonicalKey(_variant, fen);
      _activeFen = fen;
      _activeTbFallback = activeTbFallback;
      _isSearching = true;
      if (!isSamePosition &&
          (activeTbFallback == null || activeTbFallback.isEmpty) &&
          (cached == null || cached.isEmpty) &&
          (cache.get(_variant, fen, minDepth: 0)?.isEmpty ?? true)) {
        _currentEvals.clear();
        _evaluationController.add([]);
      }
      _writeLine('setoption name MultiPV value 5');
      _writeLine('position fen $fen');
      _inFlightSearches++;
      _writeLine('go depth ${EngineService.defaultSearchDepth}');
    } catch (e) {
      print('[engine] Search start failed: $e');
      await _restart(resumeFen: fen);
    }
  }

  /// Whether the engine process is running and ready for commands.
  @override
  bool get isEngineAvailable => _isStarted && _process != null;

  @override
  bool get isSearching => _isSearching || _waitingForReadyOk || _hasQueuedSearch;
}
