import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'esp_ap_transfer_service.dart';

/// Decode dan cache thumbnail untuk file media ESP32 (.bin, .qoi, .gif)
/// baik dari penyimpanan lokal HP maupun Remote SD Card ESP32 via Wi-Fi AP,
/// serta cover frame pertama untuk folder animasi.
class MediaThumbnailService {
  MediaThumbnailService._();

  static const int _maxCacheEntries = 220;
  static const int _maxRemoteRawEntries = 24;
  static const int _maxAutoRemoteBytes = 4 * 1024 * 1024; // 4 MB

  static final LinkedHashMap<String, Uint8List?> _cache =
      LinkedHashMap<String, Uint8List?>();
  static final Map<String, Future<Uint8List?>> _inFlight = {};

  static final LinkedHashMap<String, RemoteMediaBytes?> _remoteRawCache =
      LinkedHashMap<String, RemoteMediaBytes?>();
  static final Map<String, Future<RemoteMediaBytes?>> _remoteRawInFlight = {};

  // Antrean serial untuk download HTTP dari ESP32 WebServer (single-threaded)
  static Future<void> _remoteQueue = Future.value();
  static bool _remotePaused = false;

  /// Jeda antrean download thumbnail remote saat sedang upload file ke ESP32
  /// agar WebServer single-thread ESP32 tidak bentrok.
  static void setRemotePaused(bool paused) {
    _remotePaused = paused;
  }

  /// Hapus seluruh cache.
  static void clearCache() {
    _cache.clear();
    _remoteRawCache.clear();
  }

  /// Hapus cache thumbnail remote (dipanggil setelah upload/delete di ESP32).
  static void clearRemoteCache() {
    _cache.removeWhere((key, _) => key.startsWith('remote|'));
    _remoteRawCache.clear();
  }

  static bool hasCached(String key) => _cache.containsKey(key);
  static Uint8List? getCached(String key) => _cache[key];

  static void _putCache(String key, Uint8List? data) {
    _cache.remove(key);
    _cache[key] = data;
    while (_cache.length > _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  static void _putRemoteRawCache(String key, RemoteMediaBytes? data) {
    _remoteRawCache.remove(key);
    _remoteRawCache[key] = data;
    while (_remoteRawCache.length > _maxRemoteRawEntries) {
      _remoteRawCache.remove(_remoteRawCache.keys.first);
    }
  }

  static Future<T> _enqueueRemote<T>(Future<T> Function() job) {
    final completer = Completer<T>();
    _remoteQueue = _remoteQueue.then((_) async {
      try {
        completer.complete(await job());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  /// Cari file media pertama (.qoi / .bin / .gif) di dalam [dirPath] untuk
  /// dijadikan cover thumbnail folder.
  static Future<String?> findFirstMediaInDirectory(String dirPath) async {
    try {
      final dir = Directory(dirPath);
      if (!await dir.exists()) return null;

      final mediaPaths = <String>[];
      await for (final entity in dir.list(recursive: false, followLinks: false)) {
        if (entity is! File) continue;
        final lower = entity.path.toLowerCase();
        if (lower.endsWith('.qoi') ||
            lower.endsWith('.bin') ||
            lower.endsWith('.gif')) {
          mediaPaths.add(entity.path);
          if (mediaPaths.length >= 24) break;
        }
      }
      if (mediaPaths.isEmpty) return null;
      mediaPaths.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      return mediaPaths.first;
    } catch (_) {
      return null;
    }
  }

  /// Ambil thumbnail BMP untuk file lokal di [path] (ukuran target [maxDim] px).
  static Future<Uint8List?> getFileThumbnail(
    String path, {
    int maxDim = 96,
  }) async {
    try {
      final file = File(path);
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
        return null;
      }

      final cacheKey =
          '$path|${stat.modified.millisecondsSinceEpoch}|${stat.size}|$maxDim';
      if (_cache.containsKey(cacheKey)) {
        return _cache[cacheKey];
      }

      final existing = _inFlight[cacheKey];
      if (existing != null) return existing;

      final future = _decodeFileToBmp(path, maxDim).then((result) {
        _putCache(cacheKey, result);
        _inFlight.remove(cacheKey);
        return result;
      }).catchError((_) {
        _putCache(cacheKey, null);
        _inFlight.remove(cacheKey);
        return null;
      });

      _inFlight[cacheKey] = future;
      return future;
    } catch (_) {
      return null;
    }
  }

  /// Ambil thumbnail BMP untuk folder lokal (frame/file media pertama di dalamnya).
  static Future<Uint8List?> getFolderThumbnail(
    String dirPath, {
    int maxDim = 96,
  }) async {
    final firstMedia = await findFirstMediaInDirectory(dirPath);
    if (firstMedia == null) return null;
    return getFileThumbnail(firstMedia, maxDim: maxDim);
  }

  /// Ambil thumbnail BMP dari bytes di memori (fallback ketika path tidak tersedia).
  static Future<Uint8List?> getBytesThumbnail(
    String fileName,
    Uint8List bytes, {
    int maxDim = 96,
  }) async {
    if (bytes.isEmpty) return null;
    final cacheKey = 'mem|$fileName|${bytes.length}|$maxDim';
    if (_cache.containsKey(cacheKey)) return _cache[cacheKey];

    final existing = _inFlight[cacheKey];
    if (existing != null) return existing;

    final future = compute(
      _decodeBytesToBmpIsolate,
      _DecodeBytesArgs(fileName: fileName, bytes: bytes, maxDim: maxDim),
    ).then((result) {
      _putCache(cacheKey, result);
      _inFlight.remove(cacheKey);
      return result;
    }).catchError((_) {
      _putCache(cacheKey, null);
      _inFlight.remove(cacheKey);
      return null;
    });

    _inFlight[cacheKey] = future;
    return future;
  }

  /// Ambil raw bytes media dari ESP32 via Wi-Fi AP secara terantre (1 koneksi per waktu).
  static Future<RemoteMediaBytes?> getRemoteRawMedia(
    String baseUrl,
    String remotePath, {
    required int size,
    required bool isDir,
    bool allowLarge = false,
  }) async {
    if (!isDir && !allowLarge && size > _maxAutoRemoteBytes) {
      return null;
    }
    if (_remotePaused && !allowLarge) {
      return null;
    }

    final rawKey = 'raw|$baseUrl|$remotePath|$size|$isDir';
    if (_remoteRawCache.containsKey(rawKey)) {
      return _remoteRawCache[rawKey];
    }

    final existing = _remoteRawInFlight[rawKey];
    if (existing != null) return existing;

    final future = _enqueueRemote(() async {
      if (_remotePaused && !allowLarge) return null;
      final service = EspApTransferService();
      return service.fetchFileBytes(baseUrl, remotePath);
    }).then((result) {
      // Hanya cache hasil yang sukses; jika null (mis. Wi-Fi sempat putus), boleh coba lagi nanti
      if (result != null) {
        _putRemoteRawCache(rawKey, result);
      }
      _remoteRawInFlight.remove(rawKey);
      return result;
    }).catchError((_) {
      _remoteRawInFlight.remove(rawKey);
      return null;
    });

    _remoteRawInFlight[rawKey] = future;
    return future;
  }

  /// Ambil thumbnail BMP untuk file/folder remote di SD Card ESP32 via Wi-Fi AP.
  static Future<Uint8List?> getRemoteThumbnail(
    String baseUrl,
    String remotePath, {
    required int size,
    required bool isDir,
    int maxDim = 96,
    bool allowLarge = false,
  }) async {
    final cacheKey = 'remote|$baseUrl|$remotePath|$size|$isDir|$maxDim';
    if (_cache.containsKey(cacheKey)) {
      return _cache[cacheKey];
    }

    final existing = _inFlight[cacheKey];
    if (existing != null) return existing;

    final future = () async {
      final raw = await getRemoteRawMedia(
        baseUrl,
        remotePath,
        size: size,
        isDir: isDir,
        allowLarge: allowLarge,
      );
      if (raw == null || raw.bytes.isEmpty) return null;
      return compute(
        _decodeBytesToBmpIsolate,
        _DecodeBytesArgs(
          fileName: raw.resolvedName,
          bytes: raw.bytes,
          maxDim: maxDim,
        ),
      );
    }().then((result) {
      if (result != null) {
        _putCache(cacheKey, result);
      }
      _inFlight.remove(cacheKey);
      return result;
    }).catchError((_) {
      _inFlight.remove(cacheKey);
      return null;
    });

    _inFlight[cacheKey] = future;
    return future;
  }

  static Future<Uint8List?> _decodeFileToBmp(String path, int maxDim) async {
    final bytes = await File(path).readAsBytes();
    if (bytes.isEmpty) return null;
    return compute(
      _decodeBytesToBmpIsolate,
      _DecodeBytesArgs(fileName: path, bytes: bytes, maxDim: maxDim),
    );
  }

  /// Decode langsung untuk keperluan test / pemakaian sinkron.
  static Uint8List? decodeBytesToBmpSync(
    String fileName,
    Uint8List bytes, {
    int maxDim = 96,
  }) {
    return _decodeBytesToBmpIsolate(
      _DecodeBytesArgs(fileName: fileName, bytes: bytes, maxDim: maxDim),
    );
  }
}

class _DecodeBytesArgs {
  final String fileName;
  final Uint8List bytes;
  final int maxDim;

  const _DecodeBytesArgs({
    required this.fileName,
    required this.bytes,
    required this.maxDim,
  });
}

class _DecodedRgba {
  final int width;
  final int height;
  final Uint8List rgba; // width * height * 4 (R, G, B, A)

  const _DecodedRgba(this.width, this.height, this.rgba);
}

Uint8List? _decodeBytesToBmpIsolate(_DecodeBytesArgs args) {
  final bytes = args.bytes;
  if (bytes.isEmpty) return null;

  final lower = args.fileName.toLowerCase();
  _DecodedRgba? decoded;

  // 1. Cek magic QOI ("qoif") terlebih dahulu (berlaku untuk .qoi maupun .bin yang ternyata QOI)
  if (_hasQoiMagic(bytes)) {
    decoded = _decodeQoi(bytes);
  } else if (lower.endsWith('.gif') || _hasGifMagic(bytes)) {
    decoded = _decodeGifFirstFrame(bytes);
  } else if (lower.endsWith('.qoi')) {
    decoded = _decodeQoi(bytes);
  } else if (lower.endsWith('.bin')) {
    // Fast-path langsung ke BMP untuk .bin beresolusi besar (mis. 1080x1080 = 2.22 MB)
    // tanpa alokasi buffer RGBA puluhan MB!
    final directBmp = _decodeBinDirectToBmp(bytes, maxDim: args.maxDim);
    if (directBmp != null) return directBmp;
    decoded = _decodeBin(bytes);
  } else {
    decoded = _decodeStandardImage(bytes);
  }

  if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
    return null;
  }

  return _encodeRgbaToBmp24(decoded, maxDim: args.maxDim);
}

bool _hasQoiMagic(Uint8List bytes) {
  return bytes.length >= 14 &&
      bytes[0] == 0x71 && // 'q'
      bytes[1] == 0x6F && // 'o'
      bytes[2] == 0x69 && // 'i'
      bytes[3] == 0x66; // 'f'
}

bool _hasGifMagic(Uint8List bytes) {
  return bytes.length >= 6 &&
      bytes[0] == 0x47 && // 'G'
      bytes[1] == 0x49 && // 'I'
      bytes[2] == 0x46; // 'F'
}

/// Decoder QOI murni (sesuai spesifikasi QOI & QoiEncoder di app ini).
_DecodedRgba? _decodeQoi(Uint8List bytes) {
  if (!_hasQoiMagic(bytes)) return null;

  final width =
      (bytes[4] << 24) | (bytes[5] << 16) | (bytes[6] << 8) | bytes[7];
  final height =
      (bytes[8] << 24) | (bytes[9] << 16) | (bytes[10] << 8) | bytes[11];
  final channels = bytes[12];
  if (width <= 0 ||
      height <= 0 ||
      width > 4096 ||
      height > 4096 ||
      (channels != 3 && channels != 4)) {
    return null;
  }

  final totalPixels = width * height;
  final out = Uint8List(totalPixels * 4);
  final index = Uint8List(64 * 4);

  int r = 0, g = 0, b = 0, a = 255;
  int run = 0;
  int p = 14;
  final dataEnd = bytes.length > 8 ? bytes.length - 8 : bytes.length;

  for (int px = 0; px < totalPixels; px++) {
    if (run > 0) {
      run--;
    } else if (p < dataEnd) {
      final b1 = bytes[p++];
      if (b1 == 0xFE) {
        if (p + 2 < bytes.length) {
          r = bytes[p++];
          g = bytes[p++];
          b = bytes[p++];
        }
        final hashPos = ((r * 3 + g * 5 + b * 7 + a * 11) & 63) * 4;
        index[hashPos] = r;
        index[hashPos + 1] = g;
        index[hashPos + 2] = b;
        index[hashPos + 3] = a;
      } else if (b1 == 0xFF) {
        if (p + 3 < bytes.length) {
          r = bytes[p++];
          g = bytes[p++];
          b = bytes[p++];
          a = bytes[p++];
        }
        final hashPos = ((r * 3 + g * 5 + b * 7 + a * 11) & 63) * 4;
        index[hashPos] = r;
        index[hashPos + 1] = g;
        index[hashPos + 2] = b;
        index[hashPos + 3] = a;
      } else {
        final tag = b1 & 0xC0;
        if (tag == 0x00) {
          final idx = (b1 & 0x3F) * 4;
          r = index[idx];
          g = index[idx + 1];
          b = index[idx + 2];
          a = index[idx + 3];
        } else if (tag == 0x40) {
          r = (r + ((b1 >> 4) & 0x03) - 2) & 0xFF;
          g = (g + ((b1 >> 2) & 0x03) - 2) & 0xFF;
          b = (b + (b1 & 0x03) - 2) & 0xFF;
          final hashPos = ((r * 3 + g * 5 + b * 7 + a * 11) & 63) * 4;
          index[hashPos] = r;
          index[hashPos + 1] = g;
          index[hashPos + 2] = b;
          index[hashPos + 3] = a;
        } else if (tag == 0x80) {
          if (p < bytes.length) {
            final b2 = bytes[p++];
            final vg = (b1 & 0x3F) - 32;
            r = (r + vg - 8 + ((b2 >> 4) & 0x0F)) & 0xFF;
            g = (g + vg) & 0xFF;
            b = (b + vg - 8 + (b2 & 0x0F)) & 0xFF;
          }
          final hashPos = ((r * 3 + g * 5 + b * 7 + a * 11) & 63) * 4;
          index[hashPos] = r;
          index[hashPos + 1] = g;
          index[hashPos + 2] = b;
          index[hashPos + 3] = a;
        } else {
          run = b1 & 0x3F;
        }
      }
    }

    final outOff = px * 4;
    out[outOff] = r;
    out[outOff + 1] = g;
    out[outOff + 2] = b;
    out[outOff + 3] = a;
  }

  return _DecodedRgba(width, height, out);
}

/// Fast-path langsung dari raw `.bin` beresolusi besar (mis. 1080×1080 RGB565 = 2.33 MB)
/// ke 24-bit BMP kecil tanpa mengalokasikan buffer RGBA besar di memori.
Uint8List? _decodeBinDirectToBmp(Uint8List bytes, {required int maxDim}) {
  final fSize = bytes.length;
  if (fSize <= 230464 || maxDim <= 0) return null;

  // 1. Cek RGB565 persegi besar (hingga 4096x4096, mis. 1080x1080 = 2,332,800 byte)
  if (fSize % 2 == 0) {
    final pixels = fSize ~/ 2;
    final dim = math.sqrt(pixels).round();
    if (dim > 240 && dim <= 4096 && dim * dim == pixels) {
      return _downsampleRgb565SquareToBmp24(bytes, 0, dim, maxDim: maxDim);
    }
  }

  // 2. Cek RGB888 persegi besar (hingga 4096x4096)
  if (fSize % 3 == 0) {
    final pixels = fSize ~/ 3;
    final dim = math.sqrt(pixels).round();
    if (dim > 240 && dim <= 4096 && dim * dim == pixels) {
      return _downsampleRgb888SquareToBmp24(bytes, 0, dim, maxDim: maxDim);
    }
  }

  // 3. Cek RGBA8888 persegi besar (hingga 4096x4096)
  if (fSize % 4 == 0) {
    final pixels = fSize ~/ 4;
    final dim = math.sqrt(pixels).round();
    if (dim > 240 && dim <= 4096 && dim * dim == pixels) {
      return _downsampleRgba8888SquareToBmp24(bytes, 0, dim, maxDim: maxDim);
    }
  }

  return null;
}

Uint8List _allocBmp24(int dstW, int dstH) {
  final rowStride = (dstW * 3 + 3) & ~3;
  final imageSize = rowStride * dstH;
  final fileSize = 54 + imageSize;
  final bmp = Uint8List(fileSize);
  final bd = ByteData.sublistView(bmp);

  bmp[0] = 0x42; // 'B'
  bmp[1] = 0x4D; // 'M'
  bd.setUint32(2, fileSize, Endian.little);
  bd.setUint32(6, 0, Endian.little);
  bd.setUint32(10, 54, Endian.little);

  bd.setUint32(14, 40, Endian.little);
  bd.setInt32(18, dstW, Endian.little);
  bd.setInt32(22, dstH, Endian.little);
  bd.setUint16(26, 1, Endian.little);
  bd.setUint16(28, 24, Endian.little);
  bd.setUint32(30, 0, Endian.little);
  bd.setUint32(34, imageSize, Endian.little);
  bd.setInt32(38, 2835, Endian.little);
  bd.setInt32(42, 2835, Endian.little);
  return bmp;
}

Uint8List _downsampleRgb565SquareToBmp24(
  Uint8List bytes,
  int start,
  int dim, {
  required int maxDim,
}) {
  final dst = math.min(dim, maxDim);
  final rowStride = (dst * 3 + 3) & ~3;
  final bmp = _allocBmp24(dst, dst);

  for (int dy = 0; dy < dst; dy++) {
    final imgY = dst - 1 - dy;
    final y0 = (imgY * dim) ~/ dst;
    final y1 = math.max(y0 + 1, ((imgY + 1) * dim) ~/ dst).clamp(1, dim);
    final stepY = math.max(1, (y1 - y0) ~/ 4);
    final rowOffset = 54 + dy * rowStride;

    for (int dx = 0; dx < dst; dx++) {
      final x0 = (dx * dim) ~/ dst;
      final x1 = math.max(x0 + 1, ((dx + 1) * dim) ~/ dst).clamp(1, dim);
      final stepX = math.max(1, (x1 - x0) ~/ 4);

      int sumR = 0, sumG = 0, sumB = 0, count = 0;
      for (int sy = y0; sy < y1; sy += stepY) {
        final rowBase = start + sy * dim * 2;
        for (int sx = x0; sx < x1; sx += stepX) {
          final s = rowBase + sx * 2;
          final val = (bytes[s] << 8) | bytes[s + 1];
          final r5 = (val >> 11) & 0x1F;
          final g6 = (val >> 5) & 0x3F;
          final b5 = val & 0x1F;
          sumR += (r5 << 3) | (r5 >> 2);
          sumG += (g6 << 2) | (g6 >> 4);
          sumB += (b5 << 3) | (b5 >> 2);
          count++;
        }
      }
      final d = rowOffset + dx * 3;
      bmp[d] = sumB ~/ count;
      bmp[d + 1] = sumG ~/ count;
      bmp[d + 2] = sumR ~/ count;
    }
  }
  return bmp;
}

Uint8List _downsampleRgb888SquareToBmp24(
  Uint8List bytes,
  int start,
  int dim, {
  required int maxDim,
}) {
  final dst = math.min(dim, maxDim);
  final rowStride = (dst * 3 + 3) & ~3;
  final bmp = _allocBmp24(dst, dst);

  for (int dy = 0; dy < dst; dy++) {
    final imgY = dst - 1 - dy;
    final y0 = (imgY * dim) ~/ dst;
    final y1 = math.max(y0 + 1, ((imgY + 1) * dim) ~/ dst).clamp(1, dim);
    final stepY = math.max(1, (y1 - y0) ~/ 4);
    final rowOffset = 54 + dy * rowStride;

    for (int dx = 0; dx < dst; dx++) {
      final x0 = (dx * dim) ~/ dst;
      final x1 = math.max(x0 + 1, ((dx + 1) * dim) ~/ dst).clamp(1, dim);
      final stepX = math.max(1, (x1 - x0) ~/ 4);

      int sumR = 0, sumG = 0, sumB = 0, count = 0;
      for (int sy = y0; sy < y1; sy += stepY) {
        final rowBase = start + sy * dim * 3;
        for (int sx = x0; sx < x1; sx += stepX) {
          final s = rowBase + sx * 3;
          sumR += bytes[s];
          sumG += bytes[s + 1];
          sumB += bytes[s + 2];
          count++;
        }
      }
      final d = rowOffset + dx * 3;
      bmp[d] = sumB ~/ count;
      bmp[d + 1] = sumG ~/ count;
      bmp[d + 2] = sumR ~/ count;
    }
  }
  return bmp;
}

Uint8List _downsampleRgba8888SquareToBmp24(
  Uint8List bytes,
  int start,
  int dim, {
  required int maxDim,
}) {
  final dst = math.min(dim, maxDim);
  final rowStride = (dst * 3 + 3) & ~3;
  final bmp = _allocBmp24(dst, dst);

  for (int dy = 0; dy < dst; dy++) {
    final imgY = dst - 1 - dy;
    final y0 = (imgY * dim) ~/ dst;
    final y1 = math.max(y0 + 1, ((imgY + 1) * dim) ~/ dst).clamp(1, dim);
    final stepY = math.max(1, (y1 - y0) ~/ 4);
    final rowOffset = 54 + dy * rowStride;

    for (int dx = 0; dx < dst; dx++) {
      final x0 = (dx * dim) ~/ dst;
      final x1 = math.max(x0 + 1, ((dx + 1) * dim) ~/ dst).clamp(1, dim);
      final stepX = math.max(1, (x1 - x0) ~/ 4);

      int sumR = 0, sumG = 0, sumB = 0, count = 0;
      for (int sy = y0; sy < y1; sy += stepY) {
        final rowBase = start + sy * dim * 4;
        for (int sx = x0; sx < x1; sx += stepX) {
          final s = rowBase + sx * 4;
          final a = bytes[s + 3];
          sumR += (bytes[s] * a) ~/ 255;
          sumG += (bytes[s + 1] * a) ~/ 255;
          sumB += (bytes[s + 2] * a) ~/ 255;
          count++;
        }
      }
      final d = rowOffset + dx * 3;
      bmp[d] = sumB ~/ count;
      bmp[d + 1] = sumG ~/ count;
      bmp[d + 2] = sumR ~/ count;
    }
  }
  return bmp;
}

/// Decoder file .bin mentah milik ESP32 Ganci:
/// - RGBA 32-bit 240x240 (230400..230464 byte)
/// - RGB  24-bit 240x240 (172800..172864 byte)
/// - RGB565 16-bit Big-Endian 240x240 (115200..172799 byte)
/// - 1-bit Mono 240x240 (7200..9999 byte)
/// - Fallback resolusi persegi lain hingga 4096x4096 (RGB565 / RGB888 / RGBA8888 / 1-bit)
_DecodedRgba? _decodeBin(Uint8List bytes) {
  final fSize = bytes.length;
  if (fSize <= 0) return null;

  // 1. 240x240 32-bit RGBA
  if (fSize >= 230400 && fSize <= 230400 + 64) {
    final start = fSize - 230400;
    return _DecodedRgba(240, 240, Uint8List.sublistView(bytes, start, fSize));
  }

  // 2. 240x240 24-bit RGB
  if (fSize >= 172800 && fSize <= 172800 + 64) {
    final start = fSize - 172800;
    final out = Uint8List(240 * 240 * 4);
    for (int i = 0; i < 57600; i++) {
      final s = start + i * 3;
      final d = i * 4;
      out[d] = bytes[s];
      out[d + 1] = bytes[s + 1];
      out[d + 2] = bytes[s + 2];
      out[d + 3] = 255;
    }
    return _DecodedRgba(240, 240, out);
  }

  // 3. 240x240 16-bit RGB565 (Big-Endian sesuai ImageProcessor._horizontal565 & media_bin.cpp)
  if (fSize >= 115200 && fSize < 172800) {
    final start = fSize - 115200;
    return _decodeRgb565Square(bytes, start, 240);
  }

  // 4. 240x240 1-bit Monochrome
  if (fSize >= 7200 && fSize < 10000) {
    final start = fSize - 7200;
    return _decodeMono1BitSquare(bytes, start, 240);
  }

  // 5. Fallback: RGB565 persegi dengan resolusi kustom (mis. 128x128 .. 4096x4096)
  if (fSize >= 512 && fSize % 2 == 0) {
    final pixels = fSize ~/ 2;
    final dim = math.sqrt(pixels).round();
    if (dim >= 16 && dim <= 4096 && dim * dim == pixels) {
      return _decodeRgb565Square(bytes, 0, dim);
    }
  }

  // 6. Fallback: RGB888 persegi kustom
  if (fSize >= 768 && fSize % 3 == 0) {
    final pixels = fSize ~/ 3;
    final dim = math.sqrt(pixels).round();
    if (dim >= 16 && dim <= 4096 && dim * dim == pixels) {
      final out = Uint8List(pixels * 4);
      for (int i = 0; i < pixels; i++) {
        final s = i * 3;
        final d = i * 4;
        out[d] = bytes[s];
        out[d + 1] = bytes[s + 1];
        out[d + 2] = bytes[s + 2];
        out[d + 3] = 255;
      }
      return _DecodedRgba(dim, dim, out);
    }
  }

  // 7. Fallback: RGBA8888 persegi kustom
  if (fSize >= 1024 && fSize % 4 == 0) {
    final pixels = fSize ~/ 4;
    final dim = math.sqrt(pixels).round();
    if (dim >= 16 && dim <= 4096 && dim * dim == pixels) {
      return _DecodedRgba(dim, dim, bytes);
    }
  }

  // 8. Fallback: 1-bit mono persegi kustom (mis. 128x128 = 2048 byte)
  if (fSize >= 32) {
    final pixels = fSize * 8;
    final dim = math.sqrt(pixels).round();
    if (dim >= 16 && dim <= 4096 && dim * dim == pixels) {
      return _decodeMono1BitSquare(bytes, 0, dim);
    }
  }

  return null;
}

_DecodedRgba _decodeRgb565Square(Uint8List bytes, int start, int dim) {
  final total = dim * dim;
  final out = Uint8List(total * 4);
  for (int i = 0; i < total; i++) {
    final s = start + i * 2;
    final val = (bytes[s] << 8) | bytes[s + 1];
    final r5 = (val >> 11) & 0x1F;
    final g6 = (val >> 5) & 0x3F;
    final b5 = val & 0x1F;
    final d = i * 4;
    out[d] = (r5 << 3) | (r5 >> 2);
    out[d + 1] = (g6 << 2) | (g6 >> 4);
    out[d + 2] = (b5 << 3) | (b5 >> 2);
    out[d + 3] = 255;
  }
  return _DecodedRgba(dim, dim, out);
}

_DecodedRgba _decodeMono1BitSquare(Uint8List bytes, int start, int dim) {
  final total = dim * dim;
  final out = Uint8List(total * 4);
  for (int i = 0; i < total; i++) {
    final byteIdx = start + (i >> 3);
    final bitIdx = 7 - (i & 7);
    final on = ((bytes[byteIdx] >> bitIdx) & 1) != 0;
    final v = on ? 255 : 0;
    final d = i * 4;
    out[d] = v;
    out[d + 1] = v;
    out[d + 2] = v;
    out[d + 3] = 255;
  }
  return _DecodedRgba(dim, dim, out);
}

_DecodedRgba? _decodeGifFirstFrame(Uint8List bytes) {
  try {
    final decoder = img.GifDecoder();
    final info = decoder.startDecode(bytes);
    if (info == null || info.numFrames == 0) return null;
    final frame0 = decoder.decodeFrame(0);
    if (frame0 == null) return null;
    return _imageToRgba(frame0);
  } catch (_) {
    return null;
  }
}

_DecodedRgba? _decodeStandardImage(Uint8List bytes) {
  try {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    return _imageToRgba(decoded);
  } catch (_) {
    return null;
  }
}

_DecodedRgba _imageToRgba(img.Image image) {
  final w = image.width;
  final h = image.height;
  final out = Uint8List(w * h * 4);
  int dst = 0;
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w; x++) {
      final p = image.getPixel(x, y);
      out[dst++] = p.r.toInt();
      out[dst++] = p.g.toInt();
      out[dst++] = p.b.toInt();
      out[dst++] = image.numChannels >= 4 ? p.a.toInt() : 255;
    }
  }
  return _DecodedRgba(w, h, out);
}

/// Encode buffer RGBA menjadi 24-bit BMP siap tampil untuk `Image.memory`,
/// dengan downscale cepat ke [maxDim] jika gambar lebih besar.
Uint8List _encodeRgbaToBmp24(_DecodedRgba src, {required int maxDim}) {
  final srcW = src.width;
  final srcH = src.height;
  int dstW = srcW;
  int dstH = srcH;

  if (maxDim > 0 && (srcW > maxDim || srcH > maxDim)) {
    if (srcW >= srcH) {
      dstW = maxDim;
      dstH = math.max(1, (srcH * maxDim / srcW).round());
    } else {
      dstH = maxDim;
      dstW = math.max(1, (srcW * maxDim / srcH).round());
    }
  }

  final rowStride = (dstW * 3 + 3) & ~3;
  final bmp = _allocBmp24(dstW, dstH);

  final rgba = src.rgba;
  final useBox = dstW < srcW || dstH < srcH;

  for (int dy = 0; dy < dstH; dy++) {
    final imgY = dstH - 1 - dy;
    final rowOffset = 54 + dy * rowStride;

    if (!useBox) {
      final srcRow = imgY * srcW;
      for (int dx = 0; dx < dstW; dx++) {
        final s = (srcRow + dx) * 4;
        final a = rgba[s + 3];
        final r = (rgba[s] * a) ~/ 255;
        final g = (rgba[s + 1] * a) ~/ 255;
        final b = (rgba[s + 2] * a) ~/ 255;
        final d = rowOffset + dx * 3;
        bmp[d] = b;
        bmp[d + 1] = g;
        bmp[d + 2] = r;
      }
    } else {
      final y0 = (imgY * srcH) ~/ dstH;
      final y1 = math.max(y0 + 1, ((imgY + 1) * srcH) ~/ dstH).clamp(1, srcH);
      for (int dx = 0; dx < dstW; dx++) {
        final x0 = (dx * srcW) ~/ dstW;
        final x1 = math.max(x0 + 1, ((dx + 1) * srcW) ~/ dstW).clamp(1, srcW);
        int sumR = 0, sumG = 0, sumB = 0, count = 0;
        for (int sy = y0; sy < y1; sy++) {
          final rowBase = sy * srcW;
          for (int sx = x0; sx < x1; sx++) {
            final s = (rowBase + sx) * 4;
            final a = rgba[s + 3];
            sumR += (rgba[s] * a) ~/ 255;
            sumG += (rgba[s + 1] * a) ~/ 255;
            sumB += (rgba[s + 2] * a) ~/ 255;
            count++;
          }
        }
        final d = rowOffset + dx * 3;
        bmp[d] = sumB ~/ count;
        bmp[d + 1] = sumG ~/ count;
        bmp[d + 2] = sumR ~/ count;
      }
    }
  }

  return bmp;
}
