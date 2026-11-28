import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:ganci/services/network_binding_service.dart';
import 'media_controller_compat.dart';
import 'ble_service.dart';
import 'lyrics_service.dart';

/// Jembatan lagu HP -> Ganci (ESP32): judul, artis, posisi, status, album art & lirik.
///
/// Sinkronisasi SELALU berjalan (tidak tergantung tab mana yang dibuka, dan tetap
/// jalan di background lewat GanciForegroundService). Tab ESP Bridge hanya
/// menentukan kapan UI di aplikasi ikut diperbarui.
class SystemMediaBridgeService {
  static final SystemMediaBridgeService _instance =
      SystemMediaBridgeService._internal();

  factory SystemMediaBridgeService() => _instance;

  SystemMediaBridgeService._internal();

  final BleService _bleService = BleService();
  final LyricsService _lyricsService = LyricsService();
  Timer? _metadataTimer; // cek metadata tiap 2 detik (cadangan event native)
  Timer? _priorityTimer; // posisi + lirik tiap 160ms
  Timer? _mediaEventDebounce;
  bool _priorityBusy = false;
  bool _initialized = false;
  bool _uiVisible = false; // halaman ESP Bridge sedang tampil
  bool _scannerModeActive = false;
  bool _uiBusy = false;
  DateTime _uiBusyHoldUntil = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastUiEmitAt = DateTime.fromMillisecondsSinceEpoch(0);
  StreamSubscription<BleStatus>? _bleStatusSub;
  StreamSubscription<int>? _controlSub;
  Future<void> _metaChain = Future.value();

  // State terkini (yang sudah dikirim ke ESP)
  String _currentTitle = '';
  String _currentArtist = '';
  int _currentDuration = 0;
  int _currentPosition = 0;
  bool _isPlaying = false;
  MediaInfo? _latest;

  // Album art
  String _artSentKey = ''; // lagu|artis|art yang SUDAH diterima ESP
  String _artPendingKey = '';
  String _artFailedKey = '';
  int _artGen = 0;
  int _artFailCount = 0;
  int _artRetryAtMs = 0;

  // Lirik
  String _lyricsSongKey = '';
  String _lyricsInFlightKey = '';
  int _lyricsAttempts = 0;
  int _lyricsRetryAtMs = 0;
  bool _lyricsNotFound = false;
  bool _lyricsTriedWithDuration = false;
  int _songChangedAtMs = 0;
  Timer? _lyricsMsgClear;
  Timer? _lyricsWaitTimer;

  final _mediaUpdateController = StreamController<MediaInfo>.broadcast();
  Stream<MediaInfo> get mediaStream => _mediaUpdateController.stream;
  MediaInfo? _lastEmittedInfo;
  MediaInfo? get currentInfo => _lastEmittedInfo;

  bool _hasPermission = false;
  bool get hasPermission => _hasPermission;

  bool get _connected => _bleService.currentStatus == BleStatus.connected;
  int get _nowMs => DateTime.now().millisecondsSinceEpoch;

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    _hasPermission = await FlutterMediaController.isPermissionGranted();

    // Native memberi tahu setiap lagu/status berubah -> proses seketika.
    FlutterMediaController.setMediaChangedHandler(_onNativeMediaChanged);

    // Perintah tombol dari ESP32 (prev / play-pause / next)
    _controlSub = _bleService.controlStream.listen(_handleEspCommand);

    _bleStatusSub = _bleService.statusStream.listen((status) {
      if (status == BleStatus.connected) {
        // ESP bisa saja baru restart: kirim ulang album art & lirik.
        _artSentKey = '';
        _artPendingKey = '';
        _artFailCount = 0;
        _artRetryAtMs = 0;
        _artGen++;
        unawaited(_onConnected());
      }
    });

    _startPolling();
    unawaited(_bleService.scanAndConnect());
  }

  Future<void> _onConnected() async {
    await syncState();
    if (_lyricsService.hasLyrics) {
      final pos = FlutterMediaController.getEstimatedPositionMs();
      _lyricsService.updatePosition(pos);
      await _bleService.sendLyrics(
        _lyricsService.prevLine,
        _lyricsService.activeLine,
        _lyricsService.nextLine,
      );
    }
    final info = _latest;
    if (info != null) _maybeSendArt(info);
  }

  /// Hanya mengatur pembaruan UI; sinkronisasi ke ESP tetap berjalan.
  Future<void> setBridgeActive(bool active) async {
    _uiVisible = active;
    if (active) {
      await checkPermissionStatus();
      final info = _latest;
      if (info != null) {
        _mediaUpdateController.add(info);
        _lastEmittedInfo = info;
      }
    }
  }

  Future<void> requestPermission() async {
    await FlutterMediaController.requestPermissions();
    _hasPermission = await FlutterMediaController.isPermissionGranted();
  }

  Future<void> checkPermissionStatus() async {
    _hasPermission = await FlutterMediaController.isPermissionGranted();
  }

  void setScannerMode(bool active) {
    _scannerModeActive = active;
  }

  void setUiBusy(bool busy, {int holdMsAfterRelease = 0}) {
    if (_uiBusy == busy) return;
    _uiBusy = busy;
    if (!busy && holdMsAfterRelease > 0) {
      _uiBusyHoldUntil = DateTime.now().add(
        Duration(milliseconds: holdMsAfterRelease),
      );
    } else if (busy) {
      _uiBusyHoldUntil = DateTime.fromMillisecondsSinceEpoch(0);
    }
    if (!busy && _lastEmittedInfo != null && _uiVisible) {
      _mediaUpdateController.add(_lastEmittedInfo!);
      _lastUiEmitAt = DateTime.now();
    }
  }

  bool get _uiCanEmit =>
      _uiVisible && !_uiBusy && !DateTime.now().isBefore(_uiBusyHoldUntil);

  void _onNativeMediaChanged() {
    _mediaEventDebounce?.cancel();
    _mediaEventDebounce = Timer(const Duration(milliseconds: 120), () {
      unawaited(_metadataTick());
    });
  }

  void _startPolling() {
    _metadataTimer?.cancel();
    _priorityTimer?.cancel();

    // ── Priority Timer: posisi + lirik (+ UI) ──────────────────────────
    _priorityTimer = Timer.periodic(const Duration(milliseconds: 160), (_) async {
      // Tidak ada yang perlu dikirim/ditampilkan -> hemat baterai.
      if (!_connected && !_uiCanEmit) return;
      if (_scannerModeActive && !_connected) return;
      if (_priorityBusy) return;
      _priorityBusy = true;
      try {
        final info = await FlutterMediaController.getCurrentMediaInfo();
        _latest = info;
        _emitUi(info);

        // Lagu berganti -> proses metadata seketika (judul, art, lirik).
        if (info.track != _currentTitle || info.artist != _currentArtist) {
          await _enqueueMetadata(info);
          return;
        }
        if (!_connected) return;

        if (_isPlaying != info.isPlaying) {
          _isPlaying = info.isPlaying;
          unawaited(_bleService.sendStatus(_isPlaying));
        }

        final newPos = info.position < 0 ? 0 : info.position;
        if (!_isPlaying && newPos == _currentPosition) return;

        var sentLyricsThisTick = false;
        if (_lyricsService.hasLyrics) {
          final msActualPosition = FlutterMediaController.getEstimatedPositionMs();
          if (_lyricsService.updatePosition(msActualPosition)) {
            sentLyricsThisTick = true;
            unawaited(_bleService.sendLyrics(
              _lyricsService.prevLine,
              _lyricsService.activeLine,
              _lyricsService.nextLine,
            ));
          }
        }

        if (!sentLyricsThisTick && newPos != _currentPosition) {
          _currentPosition = newPos;
          unawaited(_bleService.sendPosition(_currentPosition));
        }
      } catch (_) {
      } finally {
        _priorityBusy = false;
      }
    });

    // ── Metadata Timer: cadangan jika event native terlewat ────────────
    _metadataTimer = Timer.periodic(const Duration(milliseconds: 2000), (_) {
      unawaited(_metadataTick());
    });
  }

  Future<void> _metadataTick() async {
    try {
      _hasPermission = await FlutterMediaController.isPermissionGranted();
      if (!_hasPermission) return;
      final info = await FlutterMediaController.getCurrentMediaInfo();
      _latest = info;
      _emitUi(info);
      await _enqueueMetadata(info);
    } catch (_) {}
  }

  void _emitUi(MediaInfo info) {
    final changed = _lastEmittedInfo == null ||
        _lastEmittedInfo!.track != info.track ||
        _lastEmittedInfo!.artist != info.artist ||
        _lastEmittedInfo!.isPlaying != info.isPlaying ||
        _lastEmittedInfo!.position != info.position ||
        _lastEmittedInfo!.duration != info.duration ||
        _lastEmittedInfo!.artKey != info.artKey;
    if (!changed) return;
    final majorChanged = _lastEmittedInfo == null ||
        _lastEmittedInfo!.track != info.track ||
        _lastEmittedInfo!.artist != info.artist ||
        _lastEmittedInfo!.isPlaying != info.isPlaying ||
        _lastEmittedInfo!.duration != info.duration ||
        _lastEmittedInfo!.artKey != info.artKey;
    final now = DateTime.now();
    if (_uiCanEmit && (majorChanged || now.difference(_lastUiEmitAt).inMilliseconds >= 420)) {
      _mediaUpdateController.add(info);
      _lastUiEmitAt = now;
      _lastEmittedInfo = info;
    } else if (!_uiVisible) {
      _lastEmittedInfo = info;
    }
  }

  /// Proses metadata satu per satu (event native, polling & timer tidak saling balapan).
  Future<void> _enqueueMetadata(MediaInfo info) {
    _metaChain = _metaChain.then((_) => _handleMetadataUpdate(info)).catchError((_) {});
    return _metaChain;
  }

  Future<void> syncState() async {
    if (!_connected) return;
    await _bleService.sendSongInfo(_currentTitle, _currentArtist, _currentDuration);
    await _bleService.sendPosition(_currentPosition);
    await _bleService.sendStatus(_isPlaying);
  }

  Future<void> _handleMetadataUpdate(MediaInfo info) async {
    final songChanged = info.track != _currentTitle || info.artist != _currentArtist;

    if (songChanged) {
      _currentTitle = info.track;
      _currentArtist = info.artist;
      _currentDuration = info.duration > 0 ? info.duration : 0;
      _currentPosition = info.position < 0 ? 0 : info.position;
      if (kDebugMode) print('Song: ${info.track} | artist: ${info.artist}');
      _resetLyricsForCurrentSong();
      if (_connected) {
        await _bleService.sendSongInfo(_currentTitle, _currentArtist, _currentDuration);
      }
    } else if (info.duration > 0 && info.duration != _currentDuration) {
      _currentDuration = info.duration;
      if (_connected) await _bleService.sendDuration(_currentDuration);
    }

    if (info.isPlaying != _isPlaying) {
      _isPlaying = info.isPlaying;
      if (_connected) await _bleService.sendStatus(_isPlaying);
    }

    _maybeSendArt(info);
    _ensureLyrics(info);
  }

  // ── Album art ────────────────────────────────────────────────────────────
  /// Kirim art jika (lagu, art) belum diterima ESP. Dipanggil berkala, jadi art yang
  /// datang terlambat (Spotify sering mengirim judul dulu, gambar belakangan) tetap
  /// terkirim, dan transfer yang gagal dicoba lagi otomatis.
  void _maybeSendArt(MediaInfo info) {
    if (!_connected || info.artKey.isEmpty) return;
    if (info.track != _currentTitle || info.artist != _currentArtist) return;
    final want = '${info.track}|${info.artist}|${info.artKey}';
    if (want == _artSentKey || want == _artPendingKey) return;
    if (want == _artFailedKey && _nowMs < _artRetryAtMs) return;

    _artPendingKey = want;
    final gen = ++_artGen;
    unawaited(() async {
      final bytes = await FlutterMediaController.getAlbumArt565(info.artKey);
      if (gen != _artGen) return;
      if (bytes == null || bytes.length != 240 * 240 * 2) {
        _artPendingKey = '';
        return;
      }
      if (kDebugMode) print('BLE Art: kirim art untuk "${info.track}"');
      final ok = await _bleService.sendAlbumArt(bytes, isCancelled: () => gen != _artGen);
      if (gen != _artGen) return; // sudah digantikan permintaan yang lebih baru
      _artPendingKey = '';
      if (ok) {
        _artSentKey = want;
        _artFailCount = 0;
      } else {
        _artFailCount++;
        _artFailedKey = want;
        _artRetryAtMs = _nowMs + math.min(30000, 2000 << math.min(_artFailCount, 4));
      }
    }());
  }

  // ── Lirik ────────────────────────────────────────────────────────────────
  void _resetLyricsForCurrentSong() {
    _lyricsSongKey = LyricsService.keyFor(_currentTitle, _currentArtist);
    _lyricsService.clear();
    _lyricsAttempts = 0;
    _lyricsRetryAtMs = 0;
    _lyricsNotFound = false;
    _lyricsTriedWithDuration = false;
    _songChangedAtMs = _nowMs;
    _lyricsMsgClear?.cancel();
    if (_connected) unawaited(_bleService.sendLyrics('', '', ''));
  }

  bool _isPlaceholderTrack(String t) =>
      t.isEmpty || t == 'No track playing' || t == 'No permission' || t == 'Unknown Track';

  void _ensureLyrics(MediaInfo info) {
    if (_isPlaceholderTrack(info.track)) return;
    final key = LyricsService.keyFor(info.track, info.artist);
    if (key != _lyricsSongKey) return;
    if (_lyricsService.hasLyrics || _lyricsInFlightKey == key) return;
    if (_lyricsNotFound) {
      // Sekali lagi jika pencarian sebelumnya belum memakai durasi lagu.
      if (!(info.duration > 0 && !_lyricsTriedWithDuration)) return;
    }
    if (_nowMs < _lyricsRetryAtMs) return;

    final durationSec = info.duration > 0 ? info.duration : null;
    // Durasi lagu sering menyusul sesaat setelah judul. Tanpa durasi pencarian bisa
    // salah "tidak ketemu" lalu ketemu belakangan -> tunggu durasi maks. 2,5 dtk dulu.
    if (durationSec == null && _lyricsAttempts == 0) {
      final waited = _nowMs - _songChangedAtMs;
      if (waited < 2500) {
        if (_connected) unawaited(_bleService.sendLyrics('', '...', ''));
        _lyricsWaitTimer?.cancel();
        _lyricsWaitTimer = Timer(Duration(milliseconds: 2600 - waited), () {
          unawaited(_metadataTick());
        });
        return;
      }
    }

    _lyricsInFlightKey = key;
    if (durationSec != null) _lyricsTriedWithDuration = true;
    if (_lyricsAttempts == 0 && _connected) {
      unawaited(_bleService.sendLyrics('', '...', ''));
    }

    _lyricsService.lookup(info.track, info.artist, durationSec: durationSec).then((res) async {
      if (_lyricsInFlightKey == key) _lyricsInFlightKey = '';
      if (key != _lyricsSongKey) return; // lagu sudah ganti -> abaikan hasil lama
      _lyricsAttempts++;

      if (res.found) {
        _lyricsNotFound = false;
        _lyricsMsgClear?.cancel();
        _lyricsService.setLines(res.lines!);
        _lyricsService.updatePosition(FlutterMediaController.getEstimatedPositionMs());
        if (kDebugMode) print('[Lyrics] ketemu ${res.lines!.length} baris untuk "${info.track}"');
        if (_connected) {
          await _bleService.sendLyrics(
            _lyricsService.prevLine,
            _lyricsService.activeLine,
            _lyricsService.nextLine,
          );
        }
        return;
      }

      if (res.networkError) {
        // Internet gagal: lepas ikatan ke Wi-Fi ESP yang tertinggal, lalu coba lagi bertahap.
        await _releaseStaleWifiBinding();
        _lyricsRetryAtMs = _nowMs + math.min(60000, 5000 * (1 << math.min(_lyricsAttempts - 1, 4)));
        if (_lyricsAttempts == 1 && _connected) {
          _showLyricsMessage(key, 'No Internet');
        }
        return;
      }

      _lyricsNotFound = true;
      if (_connected) _showLyricsMessage(key, 'Lyric Not Found');
    });
  }

  void _showLyricsMessage(String key, String msg) {
    unawaited(_bleService.sendLyrics('', msg, ''));
    _lyricsMsgClear?.cancel();
    _lyricsMsgClear = Timer(const Duration(seconds: 10), () {
      if (key == _lyricsSongKey && !_lyricsService.hasLyrics && _connected) {
        unawaited(_bleService.sendLyrics('', '', ''));
      }
    });
  }

  Future<void> _releaseStaleWifiBinding() async {
    if (NetworkBindingService.transferInProgress) return;
    try {
      if (await NetworkBindingService.isWifiBound()) {
        if (kDebugMode) print('[Lyrics] proses masih terikat ke Wi-Fi ESP -> dilepas');
        await NetworkBindingService.unbindProcess();
      }
    } catch (_) {}
  }

  void _handleEspCommand(int command) {
    // 0 = Prev, 1 = Play/Pause, 2 = Next
    switch (command) {
      case 0:
        FlutterMediaController.previousTrack();
        break;
      case 1:
        FlutterMediaController.togglePlayPause();
        break;
      case 2:
        FlutterMediaController.nextTrack();
        break;
    }
  }

  void togglePlayPause() => FlutterMediaController.togglePlayPause();
  void skipNext() => FlutterMediaController.nextTrack();
  void skipPrev() => FlutterMediaController.previousTrack();

  Future<void> seekTo(int positionSeconds) async {
    const channel = MethodChannel('flutter_media_controller');
    await channel.invokeMethod('seekTo', {'position': positionSeconds * 1000});
    _currentPosition = positionSeconds;

    if (_connected) {
      await _bleService.sendPosition(positionSeconds);
      if (_lyricsService.hasLyrics) {
        if (_lyricsService.updatePosition(positionSeconds * 1000)) {
          unawaited(_bleService.sendLyrics(
            _lyricsService.prevLine,
            _lyricsService.activeLine,
            _lyricsService.nextLine,
          ));
        }
      }
    }
  }

  /// Send position to ESP32 only (no media seek) — used during drag
  Future<void> sendPositionToEsp(int positionSeconds) async {
    if (_connected) await _bleService.sendPosition(positionSeconds);
  }

  void dispose() {
    _metadataTimer?.cancel();
    _priorityTimer?.cancel();
    _mediaEventDebounce?.cancel();
    _lyricsMsgClear?.cancel();
    _lyricsWaitTimer?.cancel();
    _bleStatusSub?.cancel();
    _controlSub?.cancel();
    _mediaUpdateController.close();
  }
}
