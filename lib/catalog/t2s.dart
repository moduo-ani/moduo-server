/// Traditional → simplified Chinese table for [MoNormalizer.t2s].
///
/// Reads the OpenCC single-character table format (`繁<TAB>简 [简2 …]`, `#` comments); only
/// one-code-point entries are used and the first candidate wins. The table file itself is data
/// with its own license (see `data/README.md`); without it the normalizer skips this step.
library;

import 'dart:io';

Map<int, int> moParseT2s(String text) {
  final out = <int, int>{};
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length < 2) continue;
    final from = parts[0].runes.toList();
    final to = parts[1].runes.toList();
    if (from.length != 1 || to.length != 1 || from[0] == to[0]) continue;
    out.putIfAbsent(from[0], () => to[0]);
  }
  return out;
}

/// Loads [file] when it exists; an empty map otherwise.
Map<int, int> moLoadT2s(File file) => file.existsSync() ? moParseT2s(file.readAsStringSync()) : const {};
