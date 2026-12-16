/// Streams the lines of one file inside a zip archive without reading the archive into memory.
///
/// The Bangumi export is a ~450 MB zip whose largest member is ~1 GB of JSON Lines, so the
/// central directory is read once, and each member is inflated as a stream straight from a
/// file range. Only stored (0) and deflate (8) members are supported; ZIP64 is not (the export
/// does not need it today, and an oversized member is reported instead of read wrongly).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class MoZipEntry {
  const MoZipEntry({
    required this.name,
    required this.method,
    required this.compressedSize,
    required this.size,
    required this.localHeaderOffset,
  });
  final String name;
  final int method;
  final int compressedSize;
  final int size;
  final int localHeaderOffset;
}

class MoZipFormatException implements Exception {
  const MoZipFormatException(this.message);
  final String message;
  @override
  String toString() => 'MoZipFormatException: $message';
}

class MoZipReader {
  MoZipReader._(this.file, this.entries);

  final File file;
  final Map<String, MoZipEntry> entries;

  static Future<MoZipReader> open(File file) async {
    final raf = await file.open();
    try {
      final length = await raf.length();
      final tail = length < 65557 ? length : 65557;
      await raf.setPosition(length - tail);
      final buf = await raf.read(tail);
      var eocd = -1;
      for (var i = buf.length - 22; i >= 0; i--) {
        if (buf[i] == 0x50 && buf[i + 1] == 0x4b && buf[i + 2] == 0x05 && buf[i + 3] == 0x06) {
          eocd = i;
          break;
        }
      }
      if (eocd < 0) throw const MoZipFormatException('没有找到中央目录（不是 zip，或者文件不完整）');
      final e = ByteData.sublistView(buf, eocd);
      final count = e.getUint16(10, Endian.little);
      final cdSize = e.getUint32(12, Endian.little);
      final cdOffset = e.getUint32(16, Endian.little);
      if (cdOffset == 0xFFFFFFFF || count == 0xFFFF) throw const MoZipFormatException('ZIP64 不支持');
      await raf.setPosition(cdOffset);
      final cd = await raf.read(cdSize);
      final d = ByteData.sublistView(cd);
      final entries = <String, MoZipEntry>{};
      var p = 0;
      for (var i = 0; i < count; i++) {
        if (d.getUint32(p, Endian.little) != 0x02014b50) throw const MoZipFormatException('中央目录损坏');
        final method = d.getUint16(p + 10, Endian.little);
        final csize = d.getUint32(p + 20, Endian.little);
        final usize = d.getUint32(p + 24, Endian.little);
        final nameLen = d.getUint16(p + 28, Endian.little);
        final extraLen = d.getUint16(p + 30, Endian.little);
        final commentLen = d.getUint16(p + 32, Endian.little);
        final offset = d.getUint32(p + 42, Endian.little);
        final name = utf8.decode(cd.sublist(p + 46, p + 46 + nameLen), allowMalformed: true);
        if (csize == 0xFFFFFFFF || usize == 0xFFFFFFFF || offset == 0xFFFFFFFF) {
          throw MoZipFormatException('$name 用了 ZIP64，不支持');
        }
        entries[name] = MoZipEntry(name: name, method: method, compressedSize: csize, size: usize, localHeaderOffset: offset);
        p += 46 + nameLen + extraLen + commentLen;
      }
      return MoZipReader._(file, entries);
    } finally {
      await raf.close();
    }
  }

  /// The raw (decompressed) bytes of [name] as a stream.
  Future<Stream<List<int>>> bytes(String name) async {
    final e = entries[name];
    if (e == null) throw MoZipFormatException('zip 里没有 $name');
    final raf = await file.open();
    int start;
    try {
      await raf.setPosition(e.localHeaderOffset);
      final h = ByteData.sublistView(await raf.read(30));
      if (h.getUint32(0, Endian.little) != 0x04034b50) throw MoZipFormatException('$name 的本地文件头损坏');
      start = e.localHeaderOffset + 30 + h.getUint16(26, Endian.little) + h.getUint16(28, Endian.little);
    } finally {
      await raf.close();
    }
    final raw = file.openRead(start, start + e.compressedSize);
    return switch (e.method) {
      0 => raw,
      8 => raw.transform(ZLibDecoder(raw: true)),
      _ => throw MoZipFormatException('$name 的压缩方式 ${e.method} 不支持'),
    };
  }

  /// The lines of [name] (UTF-8), empty lines skipped.
  Future<Stream<String>> lines(String name) async =>
      (await bytes(name)).transform(utf8.decoder).transform(const LineSplitter()).where((l) => l.isNotEmpty);
}
