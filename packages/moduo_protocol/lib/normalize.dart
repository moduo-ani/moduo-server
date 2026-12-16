/// Name normalization shared by the server (index) and, later, the client (query).
///
/// Both sides must call the same function, so that a name typed by the user and
/// a name stored in the catalog meet at the same string. The steps:
///
/// 1. width folding (the common part of NFKC): full-width ASCII to half-width,
///    half-width katakana to full-width, ideographic space to space, Roman
///    numeral characters (Ⅱ) to their ASCII spelling;
/// 2. lower case;
/// 3. traditional to simplified Chinese, character by character (the table is
///    supplied by the caller, see [MoNormalizer.t2s]);
/// 4. katakana to hiragana;
/// 5. season spellings to one marker: 第二季 / 第2期 / Season 2 / 2nd Season /
///    S2 all become `季2`, and the number is also returned separately;
/// 6. standalone Roman numerals (ii, iii, iv ...) to Arabic digits;
/// 7. spaces and punctuation removed (only letters and digits are kept).
library;

/// The result of [MoNormalizer.normalize].
class MoNormalized {
  const MoNormalized(this.text, {this.season});

  /// The normalized string (may be empty when the input had no letters or digits).
  final String text;

  /// The season number found in the name (第二季 → 2), or null.
  final int? season;

  @override
  String toString() => season == null ? text : '$text (season $season)';
}

class MoNormalizer {
  /// [t2s] maps a traditional Chinese character (one code point) to its
  /// simplified form. An empty map skips that step.
  const MoNormalizer({this.t2s = const {}});

  final Map<int, int> t2s;

  /// The marker that season spellings are rewritten to (followed by the number).
  static const seasonMarker = '季';

  MoNormalized normalize(String input) {
    var s = _foldWidth(input).toLowerCase();
    if (t2s.isNotEmpty) s = _mapRunes(s, t2s);
    s = _kanaToHiragana(s);
    int? season;
    s = s.replaceAllMapped(_seasonPattern, (m) {
      final n = _seasonNumber(m as RegExpMatch);
      if (n == null) return m[0]!;
      season ??= n;
      return ' $seasonMarker$n ';
    });
    s = s.replaceAllMapped(_romanToken, (m) => '${m[1]}${_roman[m[2]]}');
    final kept = StringBuffer();
    for (final r in s.runes) {
      if (_isLetterOrDigit(r)) kept.writeCharCode(r);
    }
    return MoNormalized(kept.toString(), season: season);
  }

  // ------------------------------------------------------------------ width

  static String _foldWidth(String s) {
    final out = StringBuffer();
    final runes = s.runes.toList();
    for (var i = 0; i < runes.length; i++) {
      final r = runes[i];
      if (r >= 0xFF01 && r <= 0xFF5E) {
        out.writeCharCode(r - 0xFEE0); // full-width ASCII
      } else if (r == 0x3000) {
        out.write(' ');
      } else if (r >= 0xFF61 && r <= 0xFF9F) {
        // half-width katakana; a following (semi-)voiced mark joins the previous kana
        final full = _halfKana[r - 0xFF61];
        final next = i + 1 < runes.length ? runes[i + 1] : 0;
        if (next == 0xFF9E && _voiced.containsKey(full)) {
          out.writeCharCode(_voiced[full]!);
          i++;
        } else if (next == 0xFF9F && _semiVoiced.containsKey(full)) {
          out.writeCharCode(_semiVoiced[full]!);
          i++;
        } else {
          out.writeCharCode(full);
        }
      } else if (r >= 0x2160 && r <= 0x217F) {
        out.write(' ${_romanChars[(r - 0x2160) % 16]} '); // Ⅰ..Ⅿ, ⅰ..ⅿ
      } else {
        out.writeCharCode(r);
      }
    }
    return out.toString();
  }

  // ------------------------------------------------------------------ kana

  static String _kanaToHiragana(String s) {
    final out = StringBuffer();
    for (final r in s.runes) {
      out.writeCharCode(r >= 0x30A1 && r <= 0x30F6 ? r - 0x60 : r);
    }
    return out.toString();
  }

  static String _mapRunes(String s, Map<int, int> table) {
    final out = StringBuffer();
    for (final r in s.runes) {
      out.writeCharCode(table[r] ?? r);
    }
    return out.toString();
  }

  // ------------------------------------------------------------------ season

  static const _cn = '[一二三四五六七八九十〇零两]+';
  static final _seasonPattern = RegExp(
    '第\\s*(\\d+|$_cn)\\s*[季期]'
    r'|season\s*(\d+)'
    r'|(\d+)\s*(?:st|nd|rd|th)\s*season'
    r'|(?<![a-z0-9])s(\d{1,2})(?![a-z0-9])',
  );

  static int? _seasonNumber(RegExpMatch m) {
    for (var g = 1; g <= 4; g++) {
      final v = m[g];
      if (v == null) continue;
      final n = int.tryParse(v) ?? _chineseNumber(v);
      if (n == null || n <= 0 || n > 99) return null;
      return n;
    }
    return null;
  }

  static int? _chineseNumber(String s) {
    const d = {'〇': 0, '零': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};
    if (s == '十') return 10;
    if (s.length == 1) return d[s];
    if (s.length == 2 && s[0] == '十') return d[s[1]] == null ? null : 10 + d[s[1]]!;
    if (s.length == 2 && s[1] == '十') return d[s[0]] == null ? null : d[s[0]]! * 10;
    if (s.length == 3 && s[1] == '十') return d[s[0]] == null || d[s[2]] == null ? null : d[s[0]]! * 10 + d[s[2]]!;
    return null;
  }

  // ------------------------------------------------------------------ roman

  static const _romanChars = ['i', 'ii', 'iii', 'iv', 'v', 'vi', 'vii', 'viii', 'ix', 'x', 'xi', 'xii', 'l', 'c', 'd', 'm'];

  /// Only spellings that are hard to mistake for a word: single i / v / x stay as they are.
  static const _roman = {'ii': '2', 'iii': '3', 'iv': '4', 'vi': '6', 'vii': '7', 'viii': '8', 'ix': '9', 'xi': '11', 'xii': '12'};
  static final _romanToken = RegExp(r'(^|[^a-z0-9])(viii|vii|iii|xii|xi|vi|iv|ix|ii)(?![a-z0-9])');

  // ------------------------------------------------------------------ letters

  static bool _isLetterOrDigit(int r) =>
      (r >= 0x30 && r <= 0x39) || // 0-9
      (r >= 0x61 && r <= 0x7A) || // a-z (already lower case)
      (r >= 0xC0 && r <= 0x24F && r != 0xD7 && r != 0xF7) || // Latin-1, Latin Extended
      (r >= 0x370 && r <= 0x3FF) || // Greek
      (r >= 0x400 && r <= 0x4FF) || // Cyrillic
      (r >= 0x3041 && r <= 0x3096) || // hiragana
      r == 0x30FC || // ー (long vowel mark, part of words)
      (r >= 0x3400 && r <= 0x4DBF) || // CJK Ext A
      (r >= 0x4E00 && r <= 0x9FFF) || // CJK
      (r >= 0xF900 && r <= 0xFAFF) || // CJK compatibility
      (r >= 0xAC00 && r <= 0xD7AF) || // Hangul
      (r >= 0x20000 && r <= 0x3134F) || // CJK Ext B..
      r == 0x3005; // 々

  static const _halfKana = [
    0x3002, 0x300C, 0x300D, 0x3001, 0x30FB, 0x30F2, 0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9, 0x30E3, 0x30E5, 0x30E7, 0x30C3, //
    0x30FC, 0x30A2, 0x30A4, 0x30A6, 0x30A8, 0x30AA, 0x30AB, 0x30AD, 0x30AF, 0x30B1, 0x30B3, 0x30B5, 0x30B7, 0x30B9, 0x30BB, //
    0x30BD, 0x30BF, 0x30C1, 0x30C4, 0x30C6, 0x30C8, 0x30CA, 0x30CB, 0x30CC, 0x30CD, 0x30CE, 0x30CF, 0x30D2, 0x30D5, 0x30D8, //
    0x30DB, 0x30DE, 0x30DF, 0x30E0, 0x30E1, 0x30E2, 0x30E4, 0x30E6, 0x30E8, 0x30E9, 0x30EA, 0x30EB, 0x30EC, 0x30ED, 0x30EF, //
    0x30F3, 0x309B, 0x309C,
  ];
  static final _voiced = {
    for (final k in [0x30AB, 0x30AD, 0x30AF, 0x30B1, 0x30B3, 0x30B5, 0x30B7, 0x30B9, 0x30BB, 0x30BD, 0x30BF, 0x30C1, 0x30C4, 0x30C6, 0x30C8, 0x30CF, 0x30D2, 0x30D5, 0x30D8, 0x30DB])
      k: k + 1,
    0x30A6: 0x30F4,
  };
  static final _semiVoiced = {for (final k in [0x30CF, 0x30D2, 0x30D5, 0x30D8, 0x30DB]) k: k + 2};
}

/// Trigrams of a normalized string (what FTS5 `trigram` indexes), for scoring.
Set<String> moTrigrams(String s) {
  final r = s.runes.toList();
  if (r.length < 3) return {s};
  return {for (var i = 0; i + 3 <= r.length; i++) String.fromCharCodes(r.sublist(i, i + 3))};
}

/// Share of the query's trigrams that the candidate also has (0..1).
double moTrigramSimilarity(String query, String candidate) {
  final q = moTrigrams(query);
  if (q.isEmpty) return 0;
  final c = moTrigrams(candidate);
  return q.where(c.contains).length / q.length;
}
