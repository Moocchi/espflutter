import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';

class NetworkBindingService {
  static const MethodChannel _channel = MethodChannel('com.example.ganci/network');

  /// true selama halaman transfer Wi-Fi terbuka. Di luar itu, ikatan ke Wi-Fi ESP
  /// (tanpa internet) boleh dilepas agar pencarian lirik tetap bisa ke internet.
  static bool transferInProgress = false;

  /// Bind traffic aplikasi langsung ke interface Wi-Fi ESP32,
  /// bahkan jika data seluler aktif dan Wi-Fi tidak memiliki internet!
  static Future<Map<String, dynamic>> bindProcessToWifi({
    String ssid = 'Ganci-AP',
    String passphrase = '12345678',
  }) async {
    if (!Platform.isAndroid) {
      return {'success': true, 'bound': false, 'message': 'Hanya berlaku di Android'};
    }
    try {
      final res = await _channel.invokeMethod<Map>('bindProcessToWifi', {
        'ssid': ssid,
        'passphrase': passphrase,
      });
      if (res != null) {
        return Map<String, dynamic>.from(res);
      }
      return {'success': false, 'bound': false};
    } catch (e) {
      if (kDebugMode) print('bindProcessToWifi error: $e');
      return {'success': false, 'bound': false, 'error': e.toString()};
    }
  }

  /// Lepas penguncian jalur Wi-Fi saat keluar dari halaman transfer file
  static Future<bool> unbindProcess() async {
    if (!Platform.isAndroid) return true;
    try {
      final res = await _channel.invokeMethod<bool>('unbindProcess');
      return res ?? true;
    } catch (e) {
      if (kDebugMode) print('unbindProcess error: $e');
      return false;
    }
  }

  /// Periksa apakah aplikasi saat ini sedang terkunci ke Wi-Fi
  static Future<bool> isWifiBound() async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<bool>('isWifiBound');
      return res ?? false;
    } catch (_) {
      return false;
    }
  }
}
