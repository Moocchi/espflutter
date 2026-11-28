import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// A single timed lyric line.
class LyricLine {
  final int timeMs; // timestamp in milliseconds
  final String text;
  LyricLine(this.timeMs, this.text);
}

/// Hasil pencarian lirik.
class LyricsLookupResult {
  /// Baris lirik bertimestamp; null jika tidak ketemu.
  final List<LyricLine>? lines;

  /// true jika gagal karena jaringan (DNS, timeout, rate-limit) -> layak dicoba lagi.
  /// false + lines null = lirik memang tidak ada di LRCLIB.
  final bool networkError;

  const LyricsLookupResult(this.lines, {this.networkError = false});
  bool get found => lines != null && lines!.isNotEmpty;
}

class _NetworkError implements Exception {
  final String message;
  _NetworkError(this.message);
  @override
  String toString() => message;
}

class LyricsService {
  static const String _cacheStorageKey = 'lyrics_cache_v1';
  static const int _maxCacheItems = 100;
  static const int _cacheTtlMs = 7 * 24 * 60 * 60 * 1000;
  static const _headers = {'User-Agent': 'Ganci/1.0 (ESP32 lyrics display)'};

  static final LyricsService _instance = LyricsService._internal();
  factory LyricsService() => _instance;
  LyricsService._internal();

  http.Client _httpClient = http.Client();
  List<LyricLine> _lines = [];
  int _activeIndex = -1;
  final Map<String, List<LyricLine>> _lyricsCache = {};
  final Map<String, int> _cacheUpdatedAt = {};
  final Map<String, Future<LyricsLookupResult>> _inFlight = {};
  bool _storageReady = false;
  bool _storageInitStarted = false;
  Timer? _persistDebounce;

  /// Current prev / active / next strings (empty if not available)
  String get prevLine => _activeIndex > 0 ? _lines[_activeIndex - 1].text : '';
  String get activeLine => _activeIndex >= 0 && _activeIndex < _lines.length
      ? _lines[_activeIndex].text
      : '';
  String get nextLine => _activeIndex >= 0 && _activeIndex < _lines.length - 1
      ? _lines[_activeIndex + 1].text
      : '';

  bool get hasLyrics => _lines.isNotEmpty;
  String? lastError;

  static String keyFor(String track, String artist) =>
      '${track.trim().toLowerCase()}|${artist.trim().toLowerCase()}';

  /// Pasang lirik yang aktif (hanya dipanggil jika hasil masih untuk lagu yang sedang diputar).
  void setLines(List<LyricLine> lines) {
    _lines = List<LyricLine>.from(lines);
    _activeIndex = -1;
  }

  /// Reset lyrics state (call when song changes)
  void clear() {
    _lines = [];
    _activeIndex = -1;
  }

  // ── Pencarian ──────────────────────────────────────────────────────────────
  /// Cari lirik bertimestamp di LRCLIB. TIDAK mengubah lirik aktif — pemanggil yang
  /// memutuskan memakai hasilnya (mencegah hasil lagu lama menimpa lagu baru).
  /// Permintaan untuk lagu yang sama digabung (tidak dobel request).
  Future<LyricsLookupResult> lookup(String track, String artist, {int? durationSec}) {
    final key = keyFor(track, artist);
    final pending = _inFlight[key];
    if (pending != null) return pending;
    // PENTING: callback harus "void". `=> _inFlight.remove(key)` mengembalikan Future ini
    // sendiri, sehingga whenComplete menunggu dirinya sendiri (deadlock, lirik tak pernah
    // terkirim).
    final f = _lookupImpl(track, artist, durationSec).whenComplete(() {
      _inFlight.remove(key);
    });
    _inFlight[key] = f;
    return f;
  }

  Future<LyricsLookupResult> _lookupImpl(String track, String artist, int? durationSec) async {
    lastError = null;
    await _ensureStorageReady();

    final title = track.trim();
    final artistRaw = artist.trim();
    if (title.isEmpty) return const LyricsLookupResult(null);

    final cacheKey = keyFor(title, artistRaw);
    final cached = _lyricsCache[cacheKey];
    if (cached != null && cached.isNotEmpty) return LyricsLookupResult(List<LyricLine>.from(cached));

    final nTitle = normalizeTrackTitle(title);
    final pArtist = normalizeArtist(artistRaw);
    final dur = (durationSec != null && durationSec > 0) ? durationSec : null;

    try {
      // 1) Direct GET (paling presisi): kombinasi judul asli/normal x artis utama/asli.
      final getCombos = <List<String>>[
        [title, pArtist],
        if (nTitle != title) [nTitle, pArtist],
        if (pArtist != artistRaw && artistRaw.isNotEmpty) [title, artistRaw],
      ];
      for (final c in getCombos) {
        if (c[1].isEmpty) continue;
        final lines = await _get(c[0], c[1], dur) ?? (dur != null ? await _get(c[0], c[1], null) : null);
        if (lines != null) return _remember(cacheKey, lines);
      }

      // 2) Search: pilih hasil terbaik (judul, artis, durasi) — bukan sekadar hasil pertama.
      final searches = <Map<String, String>>[
        if (pArtist.isNotEmpty) {'track_name': nTitle, 'artist_name': pArtist},
        if (pArtist.isNotEmpty && nTitle != title) {'track_name': title, 'artist_name': pArtist},
        if (pArtist.isNotEmpty) {'q': '$pArtist $nTitle'},
        {'q': nTitle},
      ];
      for (final params in searches) {
        final lines = await _search(params, nTitle, pArtist, dur);
        if (lines != null) return _remember(cacheKey, lines);
      }
      return const LyricsLookupResult(null);
    } on _NetworkError catch (e) {
      lastError = e.message;
      _resetHttpClient();
      return const LyricsLookupResult(null, networkError: true);
    }
  }

  LyricsLookupResult _remember(String key, List<LyricLine> lines) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _lyricsCache[key] = List<LyricLine>.from(lines);
    _cacheUpdatedAt[key] = nowMs;
    _trimCache();
    _schedulePersistCache();
    return LyricsLookupResult(lines);
  }

  void _resetHttpClient() {
    try {
      _httpClient.close();
    } catch (_) {}
    _httpClient = http.Client();
  }

  Future<http.Response> _httpGet(Uri uri) async {
    if (kDebugMode) print('[Lyrics] GET $uri');
    try {
      final res = await _httpClient.get(uri, headers: _headers).timeout(const Duration(seconds: 8));
      if (res.statusCode == 429 || res.statusCode >= 500) {
        throw _NetworkError('HTTP ${res.statusCode}');
      }
      return res;
    } on _NetworkError {
      rethrow;
    } catch (e) {
      if (_isNetworkError(e)) throw _NetworkError(e.toString());
      rethrow;
    }
  }

  /// /api/get — cocok persis judul & artis (+ durasi ±2 dtk jika ada).
  Future<List<LyricLine>?> _get(String track, String artist, int? durationSec) async {
    final query = <String, String>{'track_name': track, 'artist_name': artist};
    if (durationSec != null) query['duration'] = durationSec.toString();
    try {
      final res = await _httpGet(Uri.https('lrclib.net', '/api/get', query));
      if (res.statusCode != 200) return null;
      final json = jsonDecode(utf8.decode(res.bodyBytes));
      if (json is! Map) return null;
      return _linesFromItem(json);
    } on _NetworkError {
      rethrow;
    } catch (e) {
      if (kDebugMode) print('[Lyrics] get error: $e');
      return null;
    }
  }

  /// /api/search — ambil hasil dengan skor kecocokan tertinggi.
  Future<List<LyricLine>?> _search(Map<String, String> params, String nTitle, String pArtist, int? durationSec) async {
    try {
      final res = await _httpGet(Uri.https('lrclib.net', '/api/search', params));
      if (res.statusCode != 200) return null;
      final data = jsonDecode(utf8.decode(res.bodyBytes));
      if (data is! List) return null;

      final wantTitle = _norm(nTitle);
      final wantArtist = _norm(pArtist);

      int bestScore = -1;
      List<LyricLine>? best;
      for (final item in data) {
        if (item is! Map) continue;
        final lines = _linesFromItem(item);
        if (lines == null) continue;

        final gotTitle = _norm(normalizeTrackTitle(item['trackName']?.toString() ?? ''));
        final gotArtist = _norm(item['artistName']?.toString() ?? '');
        int titleSim = 0;
        if (gotTitle.isNotEmpty && gotTitle == wantTitle) {
          titleSim = 3;
        } else if (gotTitle.isNotEmpty && wantTitle.isNotEmpty &&
            (gotTitle.contains(wantTitle) || wantTitle.contains(gotTitle))) {
          titleSim = 2;
        }
        if (titleSim == 0) continue;

        final artistSim = (wantArtist.isNotEmpty && gotArtist.isNotEmpty &&
                (gotArtist.contains(wantArtist) || wantArtist.contains(gotArtist)))
            ? 2
            : 0;

        int durScore = 0;
        final itemDur = (item['duration'] as num?)?.round();
        if (durationSec != null && itemDur != null) {
          final diff = (itemDur - durationSec).abs();
          durScore = diff <= 2 ? 3 : diff <= 5 ? 2 : diff <= 10 ? 1 : -3;
        }

        // Wajib cocok artis atau durasi agar tidak salah lagu. Jika artis tidak
        // diketahui, judul harus sama persis.
        if (wantArtist.isEmpty) {
          if (titleSim < 3 && durScore < 2) continue;
        } else if (artistSim == 0 && durScore < 2) {
          continue;
        }

        final score = titleSim * 2 + artistSim * 2 + durScore;
        if (score > bestScore) {
          bestScore = score;
          best = lines;
        }
      }
      if (best != null && kDebugMode) print('[Lyrics] search match score=$bestScore');
      return best;
    } on _NetworkError {
      rethrow;
    } catch (e) {
      if (kDebugMode) print('[Lyrics] search error: $e');
      return null;
    }
  }

  List<LyricLine>? _linesFromItem(Map item) {
    final synced = item['syncedLyrics'] as String?;
    if (synced != null && synced.isNotEmpty) {
      final parsed = _parseLrc(synced);
      if (parsed.isNotEmpty) return parsed;
    }
    if (item['instrumental'] == true) {
      return [LyricLine(0, '(Instrumental)')];
    }
    return null;
  }

  /// Deteksi apakah error adalah masalah jaringan (DNS, timeout, socket).
  static bool _isNetworkError(Object e) {
    final msg = e.toString().toLowerCase();
    return msg.contains('socketexception') ||
        msg.contains('failed host lookup') ||
        msg.contains('connection refused') ||
        msg.contains('connection reset') ||
        msg.contains('connection closed') ||
        msg.contains('network is unreachable') ||
        msg.contains('handshake') ||
        msg.contains('timeout') ||
        msg.contains('clientexception');
  }

  /// Huruf kecil, buang tanda baca & spasi (huruf non-Latin dipertahankan).
  static String _norm(String s) =>
      s.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), '');

  /// Bersihkan judul dari tambahan seperti (feat. X), [Live], - Remastered 2011, (Official Video).
  static String normalizeTrackTitle(String track) {
    var t = track.trim();
    t = t.replaceAll(RegExp(r'\s*\([^)]*\)'), '');
    t = t.replaceAll(RegExp(r'\s*\[[^\]]*\]'), '');
    t = t.replaceAll(RegExp(r'\s*【[^】]*】'), '');
    t = t.replaceAll(
        RegExp(r'\s+[-–—|]\s+.*\b(remaster(ed)?|live|version|edit|mix|mono|stereo|radio|acoustic|single|ep|from|official|video|audio|lyrics?|mv)\b.*$',
            caseSensitive: false),
        '');
    t = t.replaceAll(RegExp(r'\s+(feat|ft)\.?\s+.*$', caseSensitive: false), '');
    t = t.trim();
    return t.isEmpty ? track.trim() : t;
  }

  /// Ambil artis utama: "A, B" / "A & B" / "A feat. B" / "A x B" / "A - Topic" -> "A".
  static String normalizeArtist(String artist) {
    var a = artist.trim();
    a = a.replaceAll(RegExp(r'\s+-\s+Topic$', caseSensitive: false), '');
    a = a.replaceAll(RegExp(r'VEVO$', caseSensitive: false), '');
    a = a.split(RegExp(r'\s*[,;/•、]\s*')).first;
    a = a.split(RegExp(r'\s+&\s+')).first;
    a = a.split(RegExp(r'\s+(feat|ft)\.?\s+', caseSensitive: false)).first;
    a = a.split(RegExp(r'\s+x\s+', caseSensitive: false)).first;
    return a.trim();
  }

  /// Parse LRC format: `[mm:ss.xx] Lyric text`
  List<LyricLine> _parseLrc(String lrc) {
    final lines = <LyricLine>[];
    // Matches: [01:23.45] or [01:23.456] or [01:23]
    final regex = RegExp(r'\[(\d+):(\d+)(?:[.:](\d+))?\](.*)');

    for (final line in lrc.split('\n')) {
      final match = regex.firstMatch(line.trim());
      if (match != null) {
        final minutes = int.parse(match.group(1)!);
        final seconds = int.parse(match.group(2)!);
        final centis = match.group(3);
        int ms = (minutes * 60 + seconds) * 1000;
        if (centis != null) {
          final centiVal = int.parse(centis.padRight(3, '0').substring(0, 3));
          ms += centiVal;
        }
        final text = match.group(4)!.trim();
        if (text.isNotEmpty) {
          lines.add(LyricLine(ms, text));
        }
      }
    }
    lines.sort((a, b) => a.timeMs.compareTo(b.timeMs));
    return lines;
  }

  // ── Cache (SharedPreferences) ──────────────────────────────────────────────
  Future<void> _ensureStorageReady() async {
    if (_storageReady) return;
    if (_storageInitStarted) {
      while (!_storageReady) {
        await Future.delayed(const Duration(milliseconds: 20));
      }
      return;
    }

    _storageInitStarted = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheStorageKey);
      if (raw == null || raw.isEmpty) return;

      final decoded = jsonDecode(raw);
      if (decoded is! List) return;

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      for (final item in decoded) {
        if (item is! Map) continue;
        final key = item['k']?.toString();
        final updatedAt = item['u'];
        final linesRaw = item['l'];
        if (key == null || updatedAt is! int || linesRaw is! List) continue;
        if (nowMs - updatedAt > _cacheTtlMs) continue;

        final lines = <LyricLine>[];
        for (final row in linesRaw) {
          if (row is! List || row.length != 2) continue;
          final ms = row[0];
          final text = row[1];
          if (ms is int && text is String && text.isNotEmpty) {
            lines.add(LyricLine(ms, text));
          }
        }

        if (lines.isNotEmpty) {
          _lyricsCache[key] = lines;
          _cacheUpdatedAt[key] = updatedAt;
        }
      }

      _trimCache();
    } catch (e) {
      if (kDebugMode) print('[Lyrics] cache load failed: $e');
    } finally {
      _storageReady = true;
    }
  }

  void _trimCache() {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final expiredKeys = <String>[];
    for (final entry in _cacheUpdatedAt.entries) {
      if (nowMs - entry.value > _cacheTtlMs) expiredKeys.add(entry.key);
    }
    for (final key in expiredKeys) {
      _cacheUpdatedAt.remove(key);
      _lyricsCache.remove(key);
    }

    if (_lyricsCache.length <= _maxCacheItems) return;

    final sorted = _cacheUpdatedAt.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    while (_lyricsCache.length > _maxCacheItems && sorted.isNotEmpty) {
      final removeKey = sorted.removeAt(0).key;
      _cacheUpdatedAt.remove(removeKey);
      _lyricsCache.remove(removeKey);
    }
  }

  void _schedulePersistCache() {
    _persistDebounce?.cancel();
    _persistDebounce = Timer(const Duration(milliseconds: 400), () {
      unawaited(_persistCache());
    });
  }

  Future<void> _persistCache() async {
    if (!_storageReady) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = <Map<String, dynamic>>[];
      final entries = _cacheUpdatedAt.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      for (final entry in entries.take(_maxCacheItems)) {
        final lines = _lyricsCache[entry.key];
        if (lines == null || lines.isEmpty) continue;
        payload.add({
          'k': entry.key,
          'u': entry.value,
          'l': lines.map((e) => [e.timeMs, e.text]).toList(),
        });
      }
      await prefs.setString(_cacheStorageKey, jsonEncode(payload));
    } catch (e) {
      if (kDebugMode) print('[Lyrics] cache persist failed: $e');
    }
  }

  // ── Seeking ────────────────────────────────────────────────────────────────
  /// Call on every position update (positionMs = current playback position in ms).
  /// Returns [true] if the active line changed (caller should push to ESP32).
  bool updatePosition(int positionMs) {
    if (_lines.isEmpty) return false;
    int newIndex = -1;
    for (int i = 0; i < _lines.length; i++) {
      if (_lines[i].timeMs <= positionMs) {
        newIndex = i;
      } else {
        break;
      }
    }
    if (newIndex != _activeIndex) {
      _activeIndex = newIndex;
      return true;
    }
    return false;
  }
}
