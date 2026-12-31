import 'dart:io';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

bool _ffiInitialized = false;

DatabaseFactory getPlatformDatabaseFactory() {
  if (Platform.isWindows || Platform.isLinux) {
    if (!_ffiInitialized) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      _ffiInitialized = true;
    }
    return databaseFactoryFfi;
  }
  return databaseFactory;
}

String resolvePlatformDbPath(String dbName) {
  final cleanName = dbName.replaceAll('\\', '/').split('/').last;

  // 1. Direct check for explicit existing path
  if (File(dbName).existsSync()) return File(dbName).absolute.path;

  // Gather candidate root directories (cwd, ascending parents, near executable)
  final candidateRoots = <Directory>[];
  final cwd = Directory.current.path;
  candidateRoots.add(Directory(cwd));

  var probe = Directory(cwd);
  for (var i = 0; i < 6; i++) {
    candidateRoots.add(probe);
    final parent = probe.parent;
    if (parent.path == probe.path) break;
    probe = parent;
  }

  Directory? exeDir;
  try {
    exeDir = File(Platform.resolvedExecutable).parent;
    candidateRoots.add(exeDir);
  } catch (_) {}

  final seen = <String>{};
  final uniqueRoots = candidateRoots.where((d) => seen.add(d.path)).toList();

  // 2. Prefer new data/databases/ layout across all candidate roots first
  for (final root in uniqueRoots) {
    final candidate = File('${root.path}/data/databases/$cleanName');
    if (candidate.existsSync()) return candidate.absolute.path;
  }

  // 3. Fallback to legacy data/<name> or bare <name>
  for (final root in uniqueRoots) {
    final candidateLegacy = File('${root.path}/data/$cleanName');
    if (candidateLegacy.existsSync()) return candidateLegacy.absolute.path;
    final candidateBare = File('${root.path}/$cleanName');
    if (candidateBare.existsSync()) return candidateBare.absolute.path;
  }

  if (exeDir != null) {
    final candidateAsset =
        File('${exeDir.path}/data/flutter_assets/data/$cleanName');
    if (candidateAsset.existsSync()) return candidateAsset.absolute.path;
  }

  // 4. Default fallback: create/use data/databases/ subdirectory
  final defaultDataDir = Directory('data/databases');
  if (!defaultDataDir.existsSync()) {
    try {
      defaultDataDir.createSync(recursive: true);
    } catch (_) {}
  }
  return File('data/databases/$cleanName').absolute.path;
}
