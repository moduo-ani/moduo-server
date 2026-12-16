/// Builds `test/fixtures/mini-dump.zip` (about 50 anime subjects, with their episodes, relations,
/// staff, characters and voice casts, and the persons and characters those point to; same member
/// names as the real export) and `test/fixtures/bangumi-data-mini.json`
/// from a real Bangumi export and bangumi-data. Run by hand when the fixture needs refreshing:
///
/// ```
/// dart run tool/make_fixture.dart <dump.zip> <bangumi-data.json>
/// ```
///
/// The data is CC BY-SA 3.0 (Bangumi) and CC BY 4.0 (bangumi-data); see test/fixtures/README.md.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:moduo_server/catalog/zip_lines.dart';

/// Always included: the two sample subjects of the self-check, and titles the search tests use.
const _wanted = [400602, 537738, 8, 253, 376703, 568244, 499020];
const _keywords = ['芙莉莲', 'フリーレン', '药屋', '薬屋', '超电磁炮', '進撃の巨人', '某暗部'];
const _target = 50;

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('用法：dart run tool/make_fixture.dart <dump.zip> <bangumi-data.json>');
    exitCode = 64;
    return;
  }
  final zip = await MoZipReader.open(File(args[0]));
  final picked = <int, String>{};
  final fillers = <int, String>{};
  await for (final line in await zip.lines('subject.jsonlines')) {
    if (!line.contains('"type":2')) continue;
    final j = jsonDecode(line) as Map<String, Object?>;
    if (j['type'] != 2 || j['nsfw'] == true) continue;
    final id = (j['id'] as num).toInt();
    final names = '${j['name']} ${j['name_cn']}';
    if (_wanted.contains(id) || (_keywords.any(names.contains) && picked.length < 40)) {
      picked[id] = line;
    } else if (fillers.length < _target && (j['rank'] as num? ?? 0) > 0) {
      fillers[id] = line;
    }
  }
  for (final e in fillers.entries) {
    if (picked.length >= _target) break;
    picked.putIfAbsent(e.key, () => e.value);
  }
  final ids = picked.keys.toSet();
  final episodes = <String>[];
  await for (final line in await zip.lines('episode.jsonlines')) {
    final m = RegExp(r'"subject_id":\s*(\d+)').firstMatch(line);
    if (m != null && ids.contains(int.parse(m[1]!))) episodes.add(line);
  }
  // Relations between the picked anime, and adaptations of them from other subjects (the importer
  // looks at the novels an anime is adapted from to tell light novels apart).
  final relations = <String>[];
  final adaptedFrom = <int, String>{};
  await for (final line in await zip.lines('subject-relations.jsonlines')) {
    final j = jsonDecode(line) as Map<String, Object?>;
    if (!ids.contains(j['subject_id'])) continue;
    if (ids.contains(j['related_subject_id'])) {
      relations.add(line);
    } else if (j['relation_type'] == 1) {
      adaptedFrom[(j['related_subject_id'] as num).toInt()] = line;
    }
  }
  // Of those, the light novels (shortened: no summary, infobox or long tag list).
  final books = <String>[];
  await for (final line in await zip.lines('subject.jsonlines')) {
    if (!line.contains('"type":1') || !line.contains('轻小说')) continue;
    final j = jsonDecode(line) as Map<String, Object?>;
    final id = (j['id'] as num).toInt();
    if (!adaptedFrom.containsKey(id) || j['type'] != 1 || j['platform'] != 1002) continue;
    if (!(j['tags'] as List).any((t) => t is Map && t['name'] == '轻小说')) continue;
    books.add(jsonEncode({...j, 'summary': '', 'infobox': '', 'tags': (j['tags'] as List).take(5).toList()}));
    relations.add(adaptedFrom[id]!);
  }

  // Staff, characters and voice casts of the picked anime, then the persons and characters they need
  // (summaries cut to keep the fixture small).
  final staff = <String>[], chars = <String>[], casts = <String>[];
  final personIds = <int>{}, characterIds = <int>{};
  await for (final line in await zip.lines('subject-persons.jsonlines')) {
    final j = jsonDecode(line) as Map<String, Object?>;
    if (!ids.contains(j['subject_id'])) continue;
    staff.add(line);
    personIds.add((j['person_id'] as num).toInt());
  }
  await for (final line in await zip.lines('subject-characters.jsonlines')) {
    final j = jsonDecode(line) as Map<String, Object?>;
    if (!ids.contains(j['subject_id'])) continue;
    chars.add(line);
    characterIds.add((j['character_id'] as num).toInt());
  }
  await for (final line in await zip.lines('person-characters.jsonlines')) {
    final j = jsonDecode(line) as Map<String, Object?>;
    if (!ids.contains(j['subject_id'])) continue;
    casts.add(line);
    personIds.add((j['person_id'] as num).toInt());
    characterIds.add((j['character_id'] as num).toInt());
  }
  String cut(Map<String, Object?> j) {
    final summary = (j['summary'] as String?) ?? '';
    return jsonEncode({...j, 'summary': summary.length > 80 ? summary.substring(0, 80) : summary});
  }

  final persons = <String>[], characters = <String>[];
  await for (final line in await zip.lines('person.jsonlines')) {
    final j = jsonDecode(line) as Map<String, Object?>;
    if (personIds.contains(j['id'])) persons.add(cut(j));
  }
  await for (final line in await zip.lines('character.jsonlines')) {
    final j = jsonDecode(line) as Map<String, Object?>;
    if (characterIds.contains(j['id'])) characters.add(cut(j));
  }

  final out = File('test/fixtures/mini-dump.zip');
  out.writeAsBytesSync(_zip({
    'subject.jsonlines': [...picked.values, ...books].join('\n'),
    'episode.jsonlines': episodes.join('\n'),
    'subject-relations.jsonlines': relations.join('\n'),
    'person.jsonlines': persons.join('\n'),
    'character.jsonlines': characters.join('\n'),
    'subject-persons.jsonlines': staff.join('\n'),
    'subject-characters.jsonlines': chars.join('\n'),
    'person-characters.jsonlines': casts.join('\n'),
  }));
  stdout.writeln('条目 ${picked.length}（另有轻小说 ${books.length}），章节 ${episodes.length}，关系 ${relations.length}，'
      '制作人员 ${staff.length}，角色 ${chars.length}，配音 ${casts.length}，人物 ${persons.length}，角色资料 ${characters.length}，${out.lengthSync()} 字节');

  final bd = jsonDecode(File(args[1]).readAsStringSync()) as Map<String, Object?>;
  final items = [
    for (final it in (bd['items'] as List))
      if ((it['sites'] as List).any((s) => s['site'] == 'bangumi' && ids.contains(int.tryParse('${s['id']}')))) it,
  ];
  File('test/fixtures/bangumi-data-mini.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert({'items': items}));
  stdout.writeln('bangumi-data ${items.length} 部');
}

/// A minimal zip writer (deflate, no ZIP64).
List<int> _zip(Map<String, String> files) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  for (final e in files.entries) {
    final name = utf8.encode(e.key);
    final data = utf8.encode(e.value);
    final packed = ZLibEncoder(raw: true, level: 9).convert(data);
    final crc = _crc32(data);
    final offset = out.length;
    final local = ByteData(30)
      ..setUint32(0, 0x04034b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, 0x0800, Endian.little) // UTF-8 names
      ..setUint16(8, 8, Endian.little)
      ..setUint32(14, crc, Endian.little)
      ..setUint32(18, packed.length, Endian.little)
      ..setUint32(22, data.length, Endian.little)
      ..setUint16(26, name.length, Endian.little);
    out
      ..add(local.buffer.asUint8List())
      ..add(name)
      ..add(packed);
    final c = ByteData(46)
      ..setUint32(0, 0x02014b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, 20, Endian.little)
      ..setUint16(8, 0x0800, Endian.little)
      ..setUint16(10, 8, Endian.little)
      ..setUint32(16, crc, Endian.little)
      ..setUint32(20, packed.length, Endian.little)
      ..setUint32(24, data.length, Endian.little)
      ..setUint16(28, name.length, Endian.little)
      ..setUint32(42, offset, Endian.little);
    central
      ..add(c.buffer.asUint8List())
      ..add(name);
  }
  final cdOffset = out.length;
  final cd = central.takeBytes();
  out.add(cd);
  final end = ByteData(22)
    ..setUint32(0, 0x06054b50, Endian.little)
    ..setUint16(8, files.length, Endian.little)
    ..setUint16(10, files.length, Endian.little)
    ..setUint32(12, cd.length, Endian.little)
    ..setUint32(16, cdOffset, Endian.little);
  out.add(end.buffer.asUint8List());
  return out.takeBytes();
}

final _crcTable = List<int>.generate(256, (n) {
  var c = n;
  for (var k = 0; k < 8; k++) {
    c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
  }
  return c;
});

int _crc32(List<int> data) {
  var c = 0xFFFFFFFF;
  for (final b in data) {
    c = _crcTable[(c ^ b) & 0xFF] ^ (c >> 8);
  }
  return c ^ 0xFFFFFFFF;
}
