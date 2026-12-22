/// Poster files.
///
/// We fetch only the 800-wide rendition of a cover and make the 400 and 200 sizes locally: a
/// third of the upstream requests and traffic of fetching all three, for one pure-Dart image
/// dependency. Files are immutable — the name carries a hash of the large file, so a changed cover
/// gets a new address and clients' old caches simply stop being used:
///
/// ```
/// posters/<id % 1000, 3 digits>/<id>_<hash>_<s|m|l>.jpg     served as  /p/<id>/<hash>/<s|m|l>.jpg
/// posters/placeholder_<s|m|l>.jpg                            served as  /p/placeholder/<s|m|l>.jpg
/// ```
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

/// Size letter → width in pixels.
const moPosterSizes = {'s': 200, 'm': 400, 'l': 800};

/// Largest cover we decode, in pixels. The rendition we fetch is 800 wide; a file of a few dozen
/// kilobytes can still claim tens of thousands of pixels each way, which takes gigabytes to unpack.
const moMaxCoverPixels = 20000000;

class MoPosterError implements Exception {
  MoPosterError(this.message);
  final String message;
  @override
  String toString() => 'MoPosterError($message)';
}

class MoPosterStore {
  MoPosterStore(this.root);

  final Directory root;

  /// JPEG quality of the files we encode ourselves.
  static const quality = 85;

  String fileOf(int id, String hash, String size) =>
      p.join(root.path, (id % 1000).toString().padLeft(3, '0'), '${id}_${hash}_$size.jpg');

  String placeholderOf(String size) => p.join(root.path, 'placeholder_$size.jpg');

  bool has(int id, String hash) => moPosterSizes.keys.every((s) => File(fileOf(id, hash, s)).existsSync());

  /// Checks and stores one cover; returns the hash in its file names. Throws [MoPosterError] when
  /// the bytes are not a whole, decodable image.
  String put(int id, Uint8List bytes) {
    final files = moMakePosterSizes(bytes);
    final hash = sha256.convert(files['l']!).toString().substring(0, 12);
    for (final e in files.entries) {
      _write(fileOf(id, hash, e.key), e.value);
    }
    return hash;
  }

  void remove(int id, String hash) {
    for (final s in moPosterSizes.keys) {
      final f = File(fileOf(id, hash, s));
      if (f.existsSync()) f.deleteSync();
    }
  }

  /// A plain grey 2:3 card in the three sizes, for subjects without a cover.
  void ensurePlaceholder() {
    for (final e in moPosterSizes.entries) {
      final f = File(placeholderOf(e.key));
      if (f.existsSync()) continue;
      final w = e.value, h = (e.value * 3) ~/ 2;
      final card = img.Image(width: w, height: h)..clear(img.ColorRgb8(0xE6, 0xE6, 0xE6));
      _write(f.path, img.encodeJpg(card, quality: quality));
    }
  }

  static void _write(String path, List<int> bytes) {
    final f = File(path);
    f.parent.createSync(recursive: true);
    final tmp = File('$path.tmp');
    tmp.writeAsBytesSync(bytes, flush: true);
    tmp.renameSync(path);
  }
}

/// Decodes a fetched cover and returns the JPEG bytes of the three sizes. The large file is the
/// fetched one when it is already a JPEG no wider than 800 (no second lossy pass); otherwise it is
/// scaled / re-encoded. Smaller images are not scaled up.
Map<String, Uint8List> moMakePosterSizes(Uint8List bytes) {
  if (bytes.length < 64) throw MoPosterError('图片太小（${bytes.length} 字节）');
  final jpeg = bytes[0] == 0xFF && bytes[1] == 0xD8;
  // A truncated JPEG often still decodes (the rest is grey): require the end-of-image marker.
  if (jpeg && !_endsWithEoi(bytes)) throw MoPosterError('JPEG 不完整（没有结束标记）');
  img.Image? image;
  try {
    final decoder = img.findDecoderForData(bytes), info = decoder?.startDecode(bytes);
    if (decoder != null && info != null) {
      _checkSize(info.width, info.height);
      // A GIF gives every frame its own size.
      if (info is img.GifInfo && info.frames.isNotEmpty) _checkSize(info.frames.first.width, info.frames.first.height);
      image = decoder.decode(bytes, frame: 0);
    }
  } on MoPosterError {
    rethrow;
  } on Object catch (e) {
    throw MoPosterError('解不开：$e');
  }
  if (image == null) throw MoPosterError('不是能识别的图片');
  if (image.width < 16 || image.height < 16) throw MoPosterError('图片太小（${image.width}×${image.height}）');
  final large = image.width > moPosterSizes['l']! ? img.copyResize(image, width: moPosterSizes['l']!, interpolation: img.Interpolation.average) : image;
  final out = <String, Uint8List>{
    'l': jpeg && identical(large, image) ? bytes : img.encodeJpg(large, quality: MoPosterStore.quality),
  };
  for (final s in ['m', 's']) {
    final w = moPosterSizes[s]!;
    final scaled = large.width > w ? img.copyResize(large, width: w, interpolation: img.Interpolation.average) : large;
    out[s] = img.encodeJpg(scaled, quality: MoPosterStore.quality);
  }
  return out;
}

void _checkSize(int width, int height) {
  if (width * height > moMaxCoverPixels) throw MoPosterError('图片太大（$width×$height）');
}

bool _endsWithEoi(Uint8List b) {
  // Allow trailing padding after FFD9 (some encoders add zeros or newlines).
  for (var i = b.length - 1; i > 0 && i >= b.length - 512; i--) {
    if (b[i - 1] == 0xFF && b[i] == 0xD9) return true;
  }
  return false;
}
