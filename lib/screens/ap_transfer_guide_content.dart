import 'dart:io';

import 'package:flutter/material.dart';
import '../main.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

import 'dart:async';
import '../services/esp_ap_transfer_service.dart';
import '../services/media_thumbnail_service.dart';
import '../services/network_binding_service.dart';
import '../esp_bridge/services/ble_service.dart';
import '../widgets/app_toast.dart';
import '../widgets/media_thumbnail.dart';
import 'package:provider/provider.dart';
import '../providers/app_state.dart';

class ApTransferGuideContent extends StatefulWidget {
  final bool showMenuButton;
  final VoidCallback? onMenuTap;
  final VoidCallback? onNavigateToSettings;

  const ApTransferGuideContent({
    super.key,
    required this.showMenuButton,
    this.onMenuTap,
    this.onNavigateToSettings,
  });

  @override
  State<ApTransferGuideContent> createState() => _ApTransferGuideContentState();
}

class _ApTransferGuideContentState extends State<ApTransferGuideContent> {
  final TextEditingController _targetDirCtrl = TextEditingController(text: '/');
  String? _preferredInitialDirectory;
  StreamSubscription<BleStatus>? _bleSub;

  EspApStatus? _status;
  List<EspFsEntry> _entries = const [];
  List<PlatformFile> _selectedFiles = const [];
  bool _selectedFromFolder = false;
  String? _selectedFolderName;
  bool _loadingStatus = false;
  bool _loadingList = false;
  bool _uploading = false;
  double _uploadProgress = 0.0;
  String _uploadStatus = '';
  bool _isConnected = false;
  bool _hasFetchedListOnce = false;
  bool _obscurePassword = true;
  bool _isWifiConnected = false;
  bool _autoStartedWifiAp = false;

  @override
  void initState() {
    super.initState();
    NetworkBindingService.transferInProgress = true;
    _prepareInitialDirectory();
    _bleSub = BleService().statusStream.listen((status) {
      if (mounted) {
        setState(() {});
      }
    });
    _autoConnectWifiAndRefresh();
  }

  /// Pastikan ESP32 sudah membuka menu Wi-Fi Transfer dan HP terhubung ke Ganci-AP.
  /// Jika Wi-Fi AP ESP32 belum aktif dan Bluetooth tersambung, otomatis kirim perintah
  /// WIFI_ON lewat BLE agar ESP32 langsung membuka menu transfer sendiri!
  Future<bool> _ensureWifiApReady({
    bool triggerViaBle = true,
    bool bindWifi = true,
    void Function(String msg)? onStage,
  }) async {
    final apService = EspApTransferService();

    // 1. Cek cepat apakah Ganci-AP sudah langsung bisa dijangkau
    try {
      final st = await apService
          .getStatus('http://192.168.4.1')
          .timeout(const Duration(milliseconds: 1600));
      if (mounted) {
        setState(() {
          _status = st;
          _isConnected = true;
          _isWifiConnected = true;
        });
      }
      return true;
    } catch (_) {}

    // 2. Belum aktif -> bangunkan menu Wi-Fi Transfer di ESP32 lewat Bluetooth!
    final ble = BleService();
    if (triggerViaBle && ble.currentStatus == BleStatus.connected) {
      onStage?.call('Membuka menu transfer di ESP32...');
      final sent = await ble.setEspWifiAp(true);
      if (sent) {
        _autoStartedWifiAp = true;
        await Future.delayed(const Duration(milliseconds: 900));
      }
    }

    // 3. Ikat koneksi Wi-Fi proses ke Ganci-AP
    if (bindWifi) {
      onStage?.call('Menghubungkan ke Wi-Fi Ganci-AP...');
      try {
        await NetworkBindingService.bindProcessToWifi(
          ssid: 'Ganci-AP',
          passphrase: '12345678',
        );
      } catch (_) {}
    }

    // 4. Tunggu server HTTP ESP32 siap (hingga 4 percobaan singkat)
    for (int attempt = 0; attempt < 4; attempt++) {
      if (!mounted) return false;
      try {
        final st = await apService
            .getStatus('http://192.168.4.1')
            .timeout(const Duration(seconds: 2));
        if (mounted) {
          setState(() {
            _status = st;
            _isConnected = true;
            _isWifiConnected = true;
          });
        }
        return true;
      } catch (_) {
        await Future.delayed(const Duration(milliseconds: 700));
      }
    }

    if (mounted) {
      setState(() => _isWifiConnected = false);
    }
    return false;
  }

  Future<void> _autoConnectWifiAndRefresh() async {
    await _ensureWifiApReady(triggerViaBle: true, bindWifi: true);
    if (mounted) {
      await _refreshAll(showToast: false);
    }
  }

  @override
  void dispose() {
    // Lepas ikatan proses ke Wi-Fi ESP (tanpa internet) saat keluar dari halaman transfer,
    // supaya fitur lain (mis. pencarian lirik) bisa memakai internet lagi.
    NetworkBindingService.transferInProgress = false;
    NetworkBindingService.unbindProcess();
    if (_autoStartedWifiAp && BleService().currentStatus == BleStatus.connected) {
      unawaited(BleService().setEspWifiAp(false));
    }
    _bleSub?.cancel();
    _targetDirCtrl.dispose();
    super.dispose();
  }

  void _toast(String message, {bool isError = false}) {
    // Popup selalu sesuai tema (tidak warna merah) sesuai request user
    AppToast.show(context, message, isError: false);
  }

  Future<void> _prepareInitialDirectory() async {
    if (kIsWeb) return;

    String? candidate;
    if (Platform.isAndroid) {
      candidate = '/storage/emulated/0/Download/image2cpp';
      try {
        await Directory(candidate).create(recursive: true);
      } catch (_) {}
    } else {
      final downloadsDir = await getDownloadsDirectory();
      if (downloadsDir != null) {
        final image2cpp =
            Directory('${downloadsDir.path}${Platform.pathSeparator}image2cpp');
        candidate = image2cpp.path;
        try {
          await image2cpp.create(recursive: true);
        } catch (_) {}
      }
    }

    if (!mounted || candidate == null) return;
    setState(() => _preferredInitialDirectory = candidate);
  }

  Future<bool> _refreshStatus({bool showToast = true}) async {
    setState(() => _loadingStatus = true);
    try {
      // 1. Cek via Wi-Fi HTTP terlebih dahulu (Super Cepat)
      try {
        final apService = EspApTransferService();
        final status = await apService.getStatus('http://192.168.4.1').timeout(const Duration(seconds: 3));
        if (mounted) {
          setState(() {
            _status = status;
            _isConnected = true;
            _isWifiConnected = true;
          });
          if (showToast) _toast('Wi-Fi Ganci-AP Terhubung!');
          return true;
        }
      } catch (_) {
        _isWifiConnected = false;
      }

      // 2. Jika Wi-Fi belum tersambung, coba via BLE jika aktif
      final ble = BleService();
      if (ble.currentStatus == BleStatus.connected) {
        final sysJson = await ble.fetchSysInfo();
        if (sysJson != null && mounted) {
          setState(() {
            _status = EspApStatus.fromJson(sysJson);
            _isConnected = true;
          });
          if (showToast) _toast('Status BLE OK');
          return true;
        }
        if (mounted) setState(() => _isConnected = true);
        if (showToast) _toast('BLE Terhubung');
        return true;
      }

      if (mounted) setState(() => _isConnected = false);
      if (showToast) _toast('Belum terhubung ke Wi-Fi Ganci-AP', isError: true);
      return false;
    } catch (e) {
      if (showToast) {
        _toast('Status gagal', isError: true);
      }
      return false;
    } finally {
      if (mounted) setState(() => _loadingStatus = false);
    }
  }

  Future<bool> _refreshList({bool showToast = true}) async {
    setState(() => _loadingList = true);
    try {
      // 1. Coba via Wi-Fi HTTP terlebih dahulu
      try {
        final apService = EspApTransferService();
        final list = await apService.listFiles('http://192.168.4.1').timeout(const Duration(seconds: 3));
        if (mounted) {
          setState(() {
            _entries = list;
            _hasFetchedListOnce = true;
            _isConnected = true;
            _isWifiConnected = true;
          });
          if (showToast) _toast('Daftar file diperbarui via Wi-Fi');
          return true;
        }
      } catch (_) {
        // Fallback
      }

      // 2. Fallback via BLE jika aktif
      final ble = BleService();
      if (ble.currentStatus == BleStatus.connected) {
        final bleList = await ble.listFiles();
        if (mounted) {
          setState(() {
            _entries = bleList;
            _hasFetchedListOnce = true;
            _isConnected = true;
          });
        }
        if (showToast) _toast('Daftar file diperbarui via BLE');
        return true;
      }

      if (mounted) setState(() => _isConnected = false);
      return false;
    } catch (e) {
      if (showToast) {
        _toast('List gagal', isError: true);
      }
      return false;
    } finally {
      if (mounted) setState(() => _loadingList = false);
    }
  }

  Future<void> _refreshAll({bool showToast = true}) async {
    final statusOk = await _refreshStatus(showToast: false);
    if (statusOk) {
      await _refreshList(showToast: false);
      if (showToast) {
        _toast(_isWifiConnected ? 'Wi-Fi Terhubung (Siap Transfer)' : 'BLE Terhubung');
      }
    } else {
      if (showToast) _toast('Hubungkan ke Wi-Fi Ganci-AP untuk transfer cepat', isError: true);
    }
  }

  Future<void> _pickFiles() async {
    List<PlatformFile>? pickedFiles;

    if (!kIsWeb && Platform.isAndroid) {
      final granted = await _ensureAndroidFileAccessPermission();
      if (!granted) {
        _toast('Izin akses file dibutuhkan', isError: true);
        return;
      }
      pickedFiles = await _pickFilesCustomAndroid();
    } else {
      final result = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        withData: true,
        type: FileType.custom,
        allowedExtensions: const ['bin', 'qoi', 'gif'],
        initialDirectory: _preferredInitialDirectory,
      );
      pickedFiles = result?.files;
    }

    if (pickedFiles == null || pickedFiles.isEmpty) return;
    
    setState(() {
      _selectedFiles = pickedFiles!;
      _selectedFromFolder = false;
      _selectedFolderName = null;
    });
  }

  Future<List<PlatformFile>?> _pickFilesCustomAndroid() async {
    final root = Directory('/storage/emulated/0');
    final fallback = _preferredInitialDirectory ?? root.path;
    Directory currentDir = Directory(fallback);
    if (!await currentDir.exists()) {
      currentDir = root;
    }

    if (!mounted) return null;

    Set<String> selectedPaths = {};
    String? cachedDirPath;
    List<FileSystemEntity> cachedEntities = [];
    Map<String, String> cachedSizes = {};

    void loadDirectory(Directory dir) {
      if (cachedDirPath == dir.path) return;
      cachedDirPath = dir.path;
      cachedSizes = {};
      try {
        cachedEntities = dir
            .listSync(followLinks: false)
            .where((e) {
              if (e is Directory) return true;
              if (e is File) {
                final path = e.path.toLowerCase();
                if (path.endsWith('.qoi') ||
                    path.endsWith('.bin') ||
                    path.endsWith('.gif')) {
                  return true;
                }
              }
              return false;
            })
            .toList()
          ..sort((a, b) {
            if (a is Directory && b is File) return -1;
            if (a is File && b is Directory) return 1;
            return a.path.toLowerCase().compareTo(b.path.toLowerCase());
          });
        for (final e in cachedEntities) {
          if (e is Directory) {
            cachedSizes[e.path] = _formatBytes(_getFolderSizeSync(e));
          } else if (e is File) {
            try {
              cachedSizes[e.path] = _formatBytes(e.lengthSync());
            } catch (_) {
              cachedSizes[e.path] = '';
            }
          }
        }
      } catch (_) {
        cachedEntities = [];
      }
    }

    return showDialog<List<PlatformFile>>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            loadDirectory(currentDir);
            final entities = cachedEntities;
            final canGoUp = currentDir.path != root.path;

            return Theme(
              data: Theme.of(context).copyWith(
                checkboxTheme: CheckboxThemeData(
                  fillColor: WidgetStateProperty.resolveWith((states) {
                    if (states.contains(WidgetState.selected)) return Theme.of(context).colorScheme.primary;
                    return Colors.transparent;
                  }),
                ),
              ),
              child: AlertDialog(
                backgroundColor: Theme.of(context).dialogTheme.backgroundColor,
                surfaceTintColor: Colors.transparent,
                title: const Text('Pilih File/Folder (.qoi/.bin/.gif)', style: TextStyle(color: Color(0xFF3F4670), fontSize: 18, fontWeight: FontWeight.bold)),
                content: SizedBox(
                width: 460,
                height: 440,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF7F5FF),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFC9C3FF)),
                      ),
                      child: Text(
                        currentDir.path,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF4C42CF),
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          onPressed: canGoUp
                              ? () {
                                  final parent = currentDir.parent;
                                  setDialogState(() => currentDir = parent);
                                }
                              : null,
                          icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                          label: const Text('Naik'),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          onPressed: () {
                            setDialogState(() => currentDir = Directory(root.path));
                          },
                          icon: const Icon(Icons.home_rounded, size: 18),
                          label: const Text('Root'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Ketuk thumbnail untuk preview layar bulat',
                      style: TextStyle(fontSize: 11, color: Color(0xFF7B819A)),
                    ),
                    const SizedBox(height: 6),
                    Expanded(
                      child: entities.isEmpty
                          ? const Center(
                              child: Text(
                                'Kosong atau tidak ada file QOI/BIN/GIF.',
                                style: TextStyle(color: Color(0xFF5F6680)),
                              ),
                            )
                          : ListView.builder(
                              itemCount: entities.length,
                              itemBuilder: (context, index) {
                                final entity = entities[index];
                                final name = entity.path.split('/').last;
                                final isDir = entity is Directory;
                                final sizeStr = cachedSizes[entity.path] ?? '';

                                if (isDir) {
                                  final isSelected = selectedPaths.contains(entity.path);
                                  return ListTile(
                                    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                    leading: MediaThumbnail(
                                      folderPath: entity.path,
                                      fileName: name,
                                      size: 44,
                                      borderRadius: 10,
                                      subtitle: sizeStr.isNotEmpty ? 'Folder • $sizeStr' : 'Folder',
                                    ),
                                    title: Text(
                                      name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                                    ),
                                    subtitle: Text(
                                      sizeStr.isNotEmpty ? 'Folder • $sizeStr' : 'Folder',
                                      style: const TextStyle(color: Color(0xFF5F6680), fontSize: 12),
                                    ),
                                    trailing: Checkbox(
                                      value: isSelected,
                                      onChanged: (val) {
                                        setDialogState(() {
                                          if (val == true) {
                                            selectedPaths.add(entity.path);
                                          } else {
                                            selectedPaths.remove(entity.path);
                                          }
                                        });
                                      },
                                    ),
                                    onTap: () {
                                      setDialogState(() => currentDir = entity);
                                    },
                                  );
                                } else {
                                  final isSelected = selectedPaths.contains(entity.path);
                                  return ListTile(
                                    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                    leading: MediaThumbnail(
                                      filePath: entity.path,
                                      fileName: name,
                                      size: 44,
                                      borderRadius: 10,
                                      subtitle: sizeStr,
                                    ),
                                    title: Text(
                                      name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                                    ),
                                    subtitle: Text(
                                      sizeStr,
                                      style: const TextStyle(color: Color(0xFF5F6680), fontSize: 12),
                                    ),
                                    trailing: Checkbox(
                                      value: isSelected,
                                      onChanged: (val) {
                                        setDialogState(() {
                                          if (val == true) {
                                            selectedPaths.add(entity.path);
                                          } else {
                                            selectedPaths.remove(entity.path);
                                          }
                                        });
                                      },
                                    ),
                                    onTap: () {
                                      setDialogState(() {
                                        if (!isSelected) {
                                          selectedPaths.add(entity.path);
                                        } else {
                                          selectedPaths.remove(entity.path);
                                        }
                                      });
                                    },
                                  );
                                }
                              },
                            ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Batal'),
                ),
                FilledButton(
                  onPressed: selectedPaths.isEmpty 
                    ? null 
                    : () async {
                        List<PlatformFile> result = [];
                        for (String path in selectedPaths) {
                          if (FileSystemEntity.isDirectorySync(path)) {
                             final dir = Directory(path);
                             final folderName = dir.path.split('/').last;
                             try {
                               final files = dir.listSync();
                               for (final f in files) {
                                 if (f is File) {
                                   final fName = f.path.split('/').last;
                                   final ext = fName.split('.').last.toLowerCase();
                                   if (ext == 'qoi' || ext == 'bin' || ext == 'gif') {
                                     result.add(PlatformFile(
                                       name: '$folderName/$fName',
                                       size: f.lengthSync(),
                                       path: f.path,
                                     ));
                                   }
                                 }
                               }
                             } catch (_) {}
                          } else if (FileSystemEntity.isFileSync(path)) {
                             final f = File(path);
                             final fName = f.path.split('/').last;
                             result.add(PlatformFile(
                               name: fName,
                               size: f.lengthSync(),
                               path: f.path,
                             ));
                          }
                        }
                        Navigator.of(dialogContext).pop(result);
                      },
                  child: Text('Pilih (${selectedPaths.length})'),
                ),
              ],
            ));
          },
        );
      },
    );
  }

  Future<void> _pickFolderFiles() async {
    final folderPath = await _pickFolderPath();

    if (folderPath == null || folderPath.isEmpty) return;

    final files = await _collectUploadableFilesFromFolder(folderPath);
    if (!mounted) return;

    if (files.isEmpty) {
      _toast('Folder tidak berisi .qoi/.bin/.gif', isError: true);
      return;
    }

    final normalized = folderPath.replaceAll('\\', '/');
    final parts = normalized.split('/');
    final folderName = parts.isNotEmpty ? parts.last : normalized;

    setState(() {
      _selectedFiles = files;
      _selectedFromFolder = true;
      _selectedFolderName = folderName;
    });
    _toast('Folder $folderName dipilih (${files.length} file)');
  }

  Future<String?> _pickFolderPath() async {
    if (!kIsWeb && Platform.isAndroid) {
      final granted = await _ensureAndroidFileAccessPermission();
      if (!granted) {
        _toast('Izin akses file dibutuhkan', isError: true);
        return null;
      }
      return _pickFolderPathCustomAndroid();
    }

    return FilePicker.platform.getDirectoryPath(
      initialDirectory: _preferredInitialDirectory,
      dialogTitle: 'Pilih folder berisi .qoi/.bin/.gif',
    );
  }

  Future<bool> _ensureAndroidFileAccessPermission() async {
    final manageStatus = await Permission.manageExternalStorage.status;
    if (manageStatus.isGranted) return true;

    final manageRequest = await Permission.manageExternalStorage.request();
    if (manageRequest.isGranted) return true;

    final storageStatus = await Permission.storage.status;
    if (storageStatus.isGranted) return true;

    final storageRequest = await Permission.storage.request();
    if (storageRequest.isGranted) return true;

    if (mounted) {
      final bool? openSettings = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Perlu Akses File'),
          content: const Text(
            'Aplikasi membutuhkan izin untuk membaca dan mengupload media (.qoi/.bin/.gif) dari penyimpanan Anda.\n\n'
            'Silakan izinkan akses file di pengaturan aplikasi (Perizinan -> File dan media).',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Tutup'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Buka Settings'),
            ),
          ],
        ),
      );

      if (openSettings == true) {
        await openAppSettings();
      }
    }
    return false;
  }

  Future<String?> _pickFolderPathCustomAndroid() async {
    final root = Directory('/storage/emulated/0');
    final fallback = _preferredInitialDirectory ?? root.path;
    Directory currentDir = Directory(fallback);
    if (!await currentDir.exists()) {
      currentDir = root;
    }

    if (!mounted) return null;

    return showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            List<Directory> dirs = [];
            try {
              dirs = currentDir
                  .listSync(followLinks: false)
                  .whereType<Directory>()
                  .toList()
                ..sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));
            } catch (_) {
              dirs = [];
            }

            final canGoUp = currentDir.path != root.path;

            return AlertDialog(
              title: const Text('Pilih Folder Upload'),
              content: SizedBox(
                width: 460,
                height: 420,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF7F5FF),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFC9C3FF)),
                      ),
                      child: Text(
                        currentDir.path,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF4C42CF),
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          onPressed: canGoUp
                              ? () {
                                  final parent = currentDir.parent;
                                  setDialogState(() => currentDir = parent);
                                }
                              : null,
                          icon: const Icon(Icons.arrow_upward_rounded),
                          label: const Text('Naik'),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          onPressed: () {
                            setDialogState(() => currentDir = Directory(root.path));
                          },
                          icon: const Icon(Icons.home_rounded),
                          label: const Text('Root'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: dirs.isEmpty
                          ? const Center(
                              child: Text(
                                'Folder kosong atau tidak bisa diakses.',
                                style: TextStyle(color: Color(0xFF5F6680)),
                              ),
                            )
                          : ListView.builder(
                              itemCount: dirs.length,
                              itemBuilder: (context, index) {
                                final dir = dirs[index];
                                final name = dir.path.split('/').last;
                                return ListTile(
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                  leading: MediaThumbnail(
                                    folderPath: dir.path,
                                    fileName: name,
                                    size: 40,
                                    borderRadius: 9,
                                  ),
                                  title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                  onTap: () {
                                    setDialogState(() => currentDir = dir);
                                  },
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Batal'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(currentDir.path),
                  child: const Text('Gunakan Folder Ini'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<List<PlatformFile>> _collectUploadableFilesFromFolder(
    String folderPath,
  ) async {
    final directory = Directory(folderPath);
    if (!await directory.exists()) return const [];

    const allowedExt = {'qoi', 'bin', 'gif'};
    final List<PlatformFile> selected = [];

    await for (final entity in directory.list(recursive: false, followLinks: false)) {
      if (entity is! File) continue;
      final path = entity.path;
      final dot = path.lastIndexOf('.');
      if (dot < 0 || dot == path.length - 1) continue;

      final ext = path.substring(dot + 1).toLowerCase();
      if (!allowedExt.contains(ext)) continue;

      final fileName = path.split(RegExp(r'[\\/]')).last;
      final length = await entity.length();
      selected.add(
        PlatformFile(
          name: fileName,
          size: length,
          path: path,
        ),
      );
    }

    return selected;
  }

  Future<void> _uploadSelected() async {
    if (_selectedFiles.isEmpty) {
      _toast('Pilih file dulu', isError: true);
      return;
    }

    if (_status != null) {
      int totalBytes = 0;
      for (final f in _selectedFiles) {
        totalBytes += f.size;
      }
      double totalMb = totalBytes / (1024 * 1024);
      if (totalMb > _status!.fsFreeMb) {
        _toast('Gagal: Butuh ${totalMb.toStringAsFixed(1)}MB, sisa memori ESP32 hanya ${_status!.fsFreeMb.toStringAsFixed(1)}MB');
        return;
      }
    }

    // Cek apakah ada nama file yang sama dengan yang sudah ada di ESP32
    if (_entries.isNotEmpty) {
      final existingNames = _entries.map((e) {
        String n = e.name.toLowerCase().trim();
        if (n.startsWith('/')) n = n.substring(1);
        return n;
      }).toSet();

      final duplicates = _selectedFiles.where((f) {
        String n = f.name.toLowerCase().trim();
        if (n.startsWith('/')) n = n.substring(1);
        return existingNames.contains(n);
      }).toList();

      if (duplicates.isNotEmpty) {
        final dupNames = duplicates.map((f) => f.name).join('\n• ');
        final confirm = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (c) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: Colors.orange),
                SizedBox(width: 8),
                Text('File Sudah Ada'),
              ],
            ),
            content: Text(
              'File berikut sudah ada di ESP32:\n\n• $dupNames\n\n'
              'Apakah Anda ingin menghapus dan mentransfer ulang (Replace)?'
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Batal'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(c, true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: GanciColors.primary,
                  foregroundColor: Colors.white,
                ),
                child: const Text('Hapus & Transfer Ulang'),
              ),
            ],
          ),
        );

        if (confirm != true) {
          _toast('Pengiriman dibatalkan');
          return;
        }

        // Hapus file lama yang duplikat terlebih dahulu sebelum kirim ulang
        for (final dup in duplicates) {
          try {
            if (_isWifiConnected) {
              await EspApTransferService().deletePath('http://192.168.4.1', dup.name);
            } else {
              await BleService().deleteFile(dup.name);
            }
          } catch (_) {}
        }
      }
    }

    setState(() {
      _uploading = true;
      _uploadProgress = 0.0;
      _uploadStatus = 'Menyiapkan transfer ke ESP32...';
    });
    MediaThumbnailService.setRemotePaused(true);
    final effectiveTargetDir = _buildEffectiveTargetDirectory();
    final filesToSend = List<PlatformFile>.from(_selectedFiles);
    final ble = BleService();
    bool uploaded = false;
    String usedChannel = 'Wi-Fi';

    try {
      // 1. Coba jalur cepat Wi-Fi AP (otomatis bangunkan menu transfer di ESP32 lewat BLE jika belum dibuka!)
      final wifiReady = await _ensureWifiApReady(
        triggerViaBle: true,
        bindWifi: true,
        onStage: (msg) {
          if (mounted) setState(() => _uploadStatus = msg);
        },
      );

      if (wifiReady) {
        try {
          if (mounted) {
            setState(() => _uploadStatus = 'Mengirim via Wi-Fi...');
          }
          final apService = EspApTransferService();
          await apService.uploadFiles(
            'http://192.168.4.1',
            filesToSend,
            targetDirectory: effectiveTargetDir,
            onProgress: (current, total, progress, fileName) {
              if (mounted) {
                setState(() {
                  _uploadProgress = progress;
                  _uploadStatus = 'File $current dari $total: $fileName (${(progress * 100).toStringAsFixed(0)}%)';
                });
              }
            },
          );
          uploaded = true;
          usedChannel = 'Wi-Fi';
        } catch (e) {
          if (e.toString().contains('Dibatalkan')) rethrow;
          // Wi-Fi sempat gagal -> lanjut fallback mulus ke Bluetooth jika tersambung
          if (kDebugMode) print('Wi-Fi upload fallback ke BLE: $e');
        }
      }

      // 2. Fallback otomatis lewat Bluetooth (BLE): ESP32 langsung deteksi & buka layar terima file!
      if (!uploaded && ble.currentStatus == BleStatus.connected) {
        if (mounted) {
          setState(() {
            _uploadProgress = 0.0;
            _uploadStatus = 'Mengirim lewat Bluetooth...';
          });
        }
        await ble.uploadFilesBle(
          filesToSend,
          targetDirectory: effectiveTargetDir,
          onProgress: (current, total, progress) {
            if (mounted) {
              final fName = (current - 1 < filesToSend.length)
                  ? filesToSend[current - 1].name
                  : '';
              setState(() {
                _uploadProgress = progress;
                _uploadStatus = 'BT File $current/$total: $fName (${(progress * 100).toStringAsFixed(0)}%)';
              });
            }
          },
        );
        uploaded = true;
        usedChannel = 'Bluetooth';
      }

      if (!mounted) return;
      if (uploaded) {
        MediaThumbnailService.clearRemoteCache();
        _toast('Upload $usedChannel berhasil (${filesToSend.length} file)!');
        Provider.of<AppState>(context, listen: false).incrementFilesSynced(filesToSend.length);
        setState(() {
          _selectedFiles = const [];
          _selectedFromFolder = false;
          _selectedFolderName = null;
        });
        await _refreshAll(showToast: false);
      } else {
        _toast('Sambungkan Bluetooth atau Wi-Fi Ganci-AP dulu');
      }
    } catch (e) {
      if (e.toString().contains('Dibatalkan')) {
        _toast('Upload dibatalkan');
      } else {
        if (kDebugMode) print('Upload error: $e');
        _toast('Sambungkan Bluetooth atau Wi-Fi Ganci-AP lalu coba lagi');
      }
    } finally {
      MediaThumbnailService.setRemotePaused(false);
      if (mounted) setState(() => _uploading = false);
    }
  }

  String _buildEffectiveTargetDirectory() {
    final rawTarget = _targetDirCtrl.text.trim();
    final base = rawTarget.isEmpty ? '/' : rawTarget;
    if (!_selectedFromFolder || _selectedFolderName == null || _selectedFolderName!.isEmpty) {
      return base;
    }

    final folder = _selectedFolderName!.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    String normalized = base;
    if (!normalized.startsWith('/')) normalized = '/$normalized';
    if (normalized.endsWith('/')) normalized = normalized.substring(0, normalized.length - 1);
    if (normalized.isEmpty) normalized = '/';

    if (normalized == '/') return '/$folder';
    return '$normalized/$folder';
  }

  Future<void> _deleteEntry(EspFsEntry entry) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(entry.isDir ? 'Hapus Folder?' : 'Hapus File?'),
        content: Text('Yakin ingin menghapus ${entry.name}${entry.isDir ? ' beserta seluruh isinya' : ''}?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Batal')),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text('Hapus', style: TextStyle(color: GanciColors.error)),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    
    setState(() => _loadingList = true);
    bool success = false;

    // 1. Coba hapus via Wi-Fi AP jika terhubung
    if (_isWifiConnected) {
      try {
        await NetworkBindingService.bindProcessToWifi(ssid: 'Ganci-AP', passphrase: '12345678');
        final apService = EspApTransferService();
        await apService.deletePath('http://192.168.4.1', entry.name);
        success = true;
      } catch (e) {
        debugPrint('Gagal hapus via Wi-Fi: $e');
        // Fallback ke BLE jika gagal
        final ble = BleService();
        if (ble.currentStatus == BleStatus.connected) {
          success = await ble.deleteFile(entry.name);
        }
      }
    } else {
      // 2. Fallback hapus via BLE
      final ble = BleService();
      if (ble.currentStatus == BleStatus.connected) {
        success = await ble.deleteFile(entry.name);
      }
    }

    if (success) {
      MediaThumbnailService.clearRemoteCache();
      _toast('${entry.isDir ? 'Folder' : 'File'} ${entry.name} berhasil dihapus');
      await _refreshList(showToast: false);
      await _refreshStatus(showToast: false);
    } else {
      _toast('Gagal menghapus ${entry.isDir ? 'folder' : 'file'}');
      setState(() => _loadingList = false);
    }
  }

  Future<void> _deleteAll() async {
    if (_entries.isEmpty) {
      _toast('Tidak ada file untuk dihapus');
      return;
    }

    final confirm = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Hapus Semua File?'),
        content: Text('Yakin ingin menghapus semua (${_entries.length}) file di ESP32?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Batal')),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text('Hapus Semua', style: TextStyle(color: GanciColors.error)),
          ),
        ],
      ),
    );
    if (confirm != true) return;

    setState(() => _loadingList = true);
    int deletedCount = 0;

    if (_isWifiConnected) {
      try {
        await NetworkBindingService.bindProcessToWifi(ssid: 'Ganci-AP', passphrase: '12345678');
        final apService = EspApTransferService();
        for (final entry in _entries) {
          try {
            await apService.deletePath('http://192.168.4.1', entry.name);
            deletedCount++;
          } catch (_) {}
        }
      } catch (_) {}
    } else {
      final ble = BleService();
      if (ble.currentStatus == BleStatus.connected) {
        for (final entry in _entries) {
          if (await ble.deleteFile(entry.name)) {
            deletedCount++;
          }
        }
      }
    }

    if (deletedCount > 0) {
      MediaThumbnailService.clearRemoteCache();
      _toast('$deletedCount file berhasil dihapus');
      await _refreshList(showToast: false);
      await _refreshStatus(showToast: false);
    } else {
      _toast('Gagal menghapus file');
      setState(() => _loadingList = false);
    }
  }

  Color _tempColor(double tempC) {
    if (tempC < 50) return GanciColors.success;
    if (tempC < 70) return GanciColors.warning;
    return GanciColors.error;
  }

  Widget _buildUsageBar(
    GanciTheme t, {
    required IconData icon,
    required String label,
    required double used,
    required double total,
    required String unit,
    required Color color,
  }) {
    final ratio = total > 0 ? (used / total).clamp(0.0, 1.0) : 0.0;
    final pct = (ratio * 100).toStringAsFixed(0);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: t.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: t.glassBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(icon, color: color, size: 15),
                  const SizedBox(width: 6),
                  Text(label, style: TextStyle(color: t.outline, fontSize: 12, fontWeight: FontWeight.w600, fontFamily: 'Inter')),
                ],
              ),
              Text('$pct% Used', style: TextStyle(color: t.textSecondary, fontSize: 11, fontWeight: FontWeight.w500)),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(5),
            child: LinearProgressIndicator(
              value: ratio,
              backgroundColor: t.surfaceBright,
              color: color,
              minHeight: 8,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('Used: ${used.toStringAsFixed(unit == "MB" ? 2 : 0)} $unit', style: TextStyle(color: t.textSecondary, fontSize: 11, fontFamily: 'JetBrains Mono')),
              Text('Total: ${total.toStringAsFixed(unit == "MB" ? 2 : 0)} $unit', style: TextStyle(color: t.textSecondary, fontSize: 11, fontFamily: 'JetBrains Mono')),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GanciTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _ApHeaderSection(
          showMenuButton: widget.showMenuButton,
          onMenuTap: widget.onMenuTap,
          title: 'Transfer File Wi-Fi (Super Cepat)',
        ),
        const SizedBox(height: 24),
        LayoutBuilder(
          builder: (context, constraints) {
            final isDesktop = constraints.maxWidth >= 768;
            if (isDesktop) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 1,
                    child: _buildLeftColumn(t),
                  ),
                  const SizedBox(width: 24),
                  Expanded(
                    flex: 2,
                    child: _buildRightColumn(t),
                  ),
                ],
              );
            } else {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildLeftColumn(t),
                  const SizedBox(height: 24),
                  _buildRightColumn(t),
                ],
              );
            }
          },
        ),
      ],
    );
  }

  Widget _buildLeftColumn(GanciTheme t) {
    final bleConnected = BleService().currentStatus == BleStatus.connected;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Connection Card (Hanya muncul jika Wi-Fi belum terhubung)
        if (!_isWifiConnected) ...[
          _GlassCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: t.primaryContainer,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.wifi_rounded, color: Colors.white, size: 18),
                    ),
                    const SizedBox(width: 12),
                    Text('Wi-Fi Belum Terhubung', style: TextStyle(color: t.textPrimary, fontSize: 18, fontWeight: FontWeight.w600, fontFamily: 'Inter')),
                  ],
                ),
                const SizedBox(height: 12),
                Text('Hubungkan HP kamu ke Wi-Fi ESP32 untuk transfer file super cepat (< 1 detik). Data seluler tetap aman!', style: TextStyle(color: t.textSecondary, fontSize: 13, fontFamily: 'Inter')),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: t.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: t.glassBorder),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('• SSID: Ganci-AP', style: TextStyle(color: t.textPrimary, fontSize: 13, fontWeight: FontWeight.bold, fontFamily: 'JetBrains Mono')),
                      const SizedBox(height: 4),
                      Text('• Password: 12345678', style: TextStyle(color: t.textPrimary, fontSize: 13, fontWeight: FontWeight.bold, fontFamily: 'JetBrains Mono')),
                      const SizedBox(height: 4),
                      Text('• IP Server: 192.168.4.1', style: TextStyle(color: t.textSecondary, fontSize: 12, fontFamily: 'JetBrains Mono')),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: t.primary,
                    foregroundColor: Colors.white,
                    minimumSize: const Size(double.infinity, 44),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () async {
                    _toast('Membuka menu transfer & menghubungkan Wi-Fi...');
                    await _ensureWifiApReady(triggerViaBle: true, bindWifi: true);
                    await _refreshAll();
                  },
                  icon: const Icon(Icons.wifi_find_rounded, size: 18),
                  label: const Text('Konek Wi-Fi Ganci-AP Sekarang', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
        // ── ESP32 Status Dashboard ──────────────────────────────────────
        _GlassCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header row with title + connection badge
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      Icon(Icons.developer_board_rounded, color: t.primary, size: 22),
                      const SizedBox(width: 8),
                      Text('ESP32 Status', style: TextStyle(color: t.textPrimary, fontSize: 18, fontWeight: FontWeight.w700, fontFamily: 'Inter')),
                    ],
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: ((_isConnected || _isWifiConnected) ? GanciColors.success : GanciColors.error).withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: ((_isConnected || _isWifiConnected) ? GanciColors.success : GanciColors.error).withValues(alpha: 0.3),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 7, height: 7,
                          decoration: BoxDecoration(
                            color: (_isConnected || _isWifiConnected) ? GanciColors.success : GanciColors.error,
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: ((_isConnected || _isWifiConnected) ? GanciColors.success : GanciColors.error).withValues(alpha: 0.5),
                                blurRadius: 6,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          (_isConnected || _isWifiConnected) ? 'Connected' : 'Disconnected',
                          style: TextStyle(
                            color: (_isConnected || _isWifiConnected) ? GanciColors.success : GanciColors.error,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),

              // Wi-Fi status row
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: t.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: t.glassBorder),
                ),
                child: Row(
                  children: [
                    Icon(Icons.wifi_rounded, color: _isWifiConnected ? GanciColors.success : t.outline, size: 18),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _isWifiConnected ? 'Wi-Fi: Ganci-AP (192.168.4.1)' : 'Wi-Fi: Belum Terhubung',
                        style: TextStyle(color: _isWifiConnected ? GanciColors.success : t.textSecondary, fontSize: 13, fontFamily: 'JetBrains Mono', fontWeight: _isWifiConnected ? FontWeight.w600 : FontWeight.normal),
                      ),
                    ),
                    Icon(
                      _isWifiConnected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                      color: _isWifiConnected ? GanciColors.success : t.outline,
                      size: 18,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),

              // BLE status row
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: t.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: t.glassBorder),
                ),
                child: Row(
                  children: [
                    Icon(Icons.bluetooth_rounded, color: bleConnected ? GanciColors.success : t.outline, size: 18),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        bleConnected ? 'Bluetooth BLE Terhubung (Low Power)' : 'BLE Standby / Idle',
                        style: TextStyle(color: t.textSecondary, fontSize: 13, fontFamily: 'JetBrains Mono'),
                      ),
                    ),
                    Icon(
                      bleConnected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                      color: bleConnected ? GanciColors.success : t.outline,
                      size: 18,
                    ),
                  ],
                ),
              ),

              // Stats section - only if connected + data available
              if (_status != null) ...[
                const SizedBox(height: 16),
                // Temperature + RAM Heap row
                Row(
                  children: [
                    // Temperature card
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: t.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: t.glassBorder),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.thermostat_rounded, color: _tempColor(_status!.tempC), size: 16),
                                const SizedBox(width: 6),
                                Text('Suhu', style: TextStyle(color: t.outline, fontSize: 11, fontWeight: FontWeight.w600, fontFamily: 'Inter')),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '${_status!.tempC.toStringAsFixed(1)}°C',
                              style: TextStyle(color: t.textPrimary, fontSize: 22, fontWeight: FontWeight.w700, fontFamily: 'JetBrains Mono'),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _status!.tempC < 50 ? 'Normal' : _status!.tempC < 70 ? 'Warm' : 'Hot!',
                              style: TextStyle(color: _tempColor(_status!.tempC), fontSize: 11, fontWeight: FontWeight.w500),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    // Free Heap card
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: t.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: t.glassBorder),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.memory_rounded, color: t.primary, size: 16),
                                const SizedBox(width: 6),
                                Text('Free Heap', style: TextStyle(color: t.outline, fontSize: 11, fontWeight: FontWeight.w600, fontFamily: 'Inter')),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '${_status!.ramFreeKb.toStringAsFixed(0)} KB',
                              style: TextStyle(color: t.textPrimary, fontSize: 22, fontWeight: FontWeight.w700, fontFamily: 'JetBrains Mono'),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'of ${_status!.ramTotalKb.toStringAsFixed(0)} KB total',
                              style: TextStyle(color: t.outline, fontSize: 11, fontWeight: FontWeight.w500),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),

                // RAM Usage Bar
                const SizedBox(height: 12),
                _buildUsageBar(
                  t,
                  icon: Icons.memory_rounded,
                  label: 'RAM',
                  used: _status!.ramTotalKb - _status!.ramFreeKb,
                  total: _status!.ramTotalKb,
                  unit: 'KB',
                  color: t.primary,
                ),

                // SD Card Storage Bar
                const SizedBox(height: 10),
                () {
                  final isGb = _status!.fsTotalMb >= 1000.0;
                  final used = isGb ? (_status!.fsUsedMb / 1024.0) : _status!.fsUsedMb;
                  final total = isGb ? (_status!.fsTotalMb / 1024.0) : _status!.fsTotalMb;
                  final unit = isGb ? 'GB' : 'MB';
                  return _buildUsageBar(
                    t,
                    icon: Icons.sd_storage_rounded,
                    label: 'SD Card',
                    used: used,
                    total: total,
                    unit: unit,
                    color: const Color(0xFF7C6DD8),
                  );
                }(),
              ],

              // No stats available message
              if (_isConnected && _status == null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: GanciColors.warning.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: GanciColors.warning.withValues(alpha: 0.2)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.info_outline_rounded, color: GanciColors.warning, size: 16),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Statistik tidak tersedia di mode ini',
                          style: TextStyle(color: t.textSecondary, fontSize: 12, fontFamily: 'Inter'),
                        ),
                      ),
                    ],
                  ),
                ),
              ],

              const SizedBox(height: 16),
              // Refresh button
              ElevatedButton.icon(
                onPressed: _loadingStatus || _loadingList ? null : _refreshAll,
                style: ElevatedButton.styleFrom(
                  backgroundColor: t.surfaceContainerHigh,
                  foregroundColor: t.primary,
                  minimumSize: const Size(double.infinity, 48),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  elevation: 0,
                ),
                icon: _loadingStatus || _loadingList
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.refresh_rounded),
                label: Text(_loadingStatus || _loadingList ? 'Checking...' : 'Refresh / Test', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildRightColumn(GanciTheme t) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Upload Section
        Container(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.7),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: t.outlineVariant, style: BorderStyle.solid, width: 2), // dashed not natively supported without package, using solid
            boxShadow: [
              BoxShadow(
                color: t.primary.withOpacity(0.05),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Column(
            children: [
              Container(
                width: 64, height: 64,
                decoration: BoxDecoration(
                  color: t.surfaceContainerHigh,
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.cloud_upload_outlined, color: t.primary, size: 32),
              ),
              const SizedBox(height: 16),
              Text('Upload Files to ESP32', style: TextStyle(color: t.textPrimary, fontSize: 18, fontWeight: FontWeight.w600, fontFamily: 'Inter')),
              const SizedBox(height: 8),
              Text('Select pre-processed .h, .bin, or raw image files to transfer directly to SPIFFS storage.', textAlign: TextAlign.center, style: TextStyle(color: t.textSecondary, fontSize: 14)),
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _uploading ? null : _pickFiles,
                      style: OutlinedButton.styleFrom(
                        side: BorderSide(color: t.outlineVariant),
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                      icon: const Icon(Icons.attach_file),
                      label: const Text('Pick File', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: _uploading ? null : _uploadSelected,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: t.primary,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        elevation: 2,
                      ),
                      icon: _uploading 
                        ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                        : const Icon(Icons.send),
                      label: Text(_uploading ? 'Uploading...' : 'Upload Now', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                    ),
                  ),
                ],
              ),
              if (_uploading) ...[
                const SizedBox(height: 24),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      _uploadStatus,
                      style: TextStyle(color: t.textPrimary, fontSize: 14, fontWeight: FontWeight.w500),
                    ),
                    TextButton(
                      onPressed: () {
                        BleService().cancelUpload();
                        setState(() {
                          _selectedFiles = const [];
                        });
                      },
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text('Batal', style: TextStyle(color: GanciColors.error, fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: LinearProgressIndicator(
                    value: _uploadProgress,
                    minHeight: 12,
                    backgroundColor: t.outlineVariant.withOpacity(0.5),
                    color: t.primary,
                  ),
                ),
              ],
              if (_selectedFiles.isNotEmpty) ...[
                const SizedBox(height: 16),
                _buildPreviewExpandedUI(t),
              ]
            ],
          ),
        ),
        const SizedBox(height: 24),
        // File List Section
        Container(
          decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.7),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white.withOpacity(0.5)),
            boxShadow: [
              BoxShadow(
                color: t.primary.withOpacity(0.05),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Column(
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: t.surfaceContainerLow,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
                  border: Border(bottom: BorderSide(color: t.outlineVariant.withOpacity(0.3))),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.folder_open_outlined, color: t.outline, size: 20),
                        const SizedBox(width: 8),
                        Text('Remote SPIFFS Files', style: TextStyle(color: t.textPrimary, fontSize: 18, fontWeight: FontWeight.w600, fontFamily: 'Inter')),
                      ],
                    ),
                    Row(
                      children: [
                        IconButton(
                          onPressed: _entries.isEmpty || _loadingList ? null : _deleteAll,
                          icon: Icon(Icons.delete_sweep, color: t.outline, size: 20),
                          tooltip: 'Delete All',
                        ),
                        IconButton(
                          onPressed: _loadingList ? null : _refreshList,
                          icon: Icon(Icons.refresh, color: t.outline, size: 20),
                          tooltip: 'Refresh List',
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.all(16),
                constraints: const BoxConstraints(minHeight: 300),
                child: Stack(
                  children: [
                    if (_entries.isEmpty && !_loadingList)
                      Center(
                        child: Text(
                          _hasFetchedListOnce ? 'Storage ESP32 kosong.' : 'Belum ambil list. Tekan Refresh dulu.',
                          style: TextStyle(color: t.outline, fontSize: 14),
                        ),
                      )
                    else if (_entries.isNotEmpty)
                      ListView.builder(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: _entries.length,
                        itemBuilder: (context, index) {
                          final entry = _entries[index];
                          final lowerName = entry.name.toLowerCase();
                          final isImage = lowerName.endsWith('.bin') || lowerName.endsWith('.gif') || lowerName.endsWith('.qoi');
                          final isCode = lowerName.endsWith('.h') || lowerName.endsWith('.json');
                          final canRemotePreview = _isWifiConnected && (entry.isDir || isImage);

                          IconData iconData = Icons.insert_drive_file_outlined;
                          Color iconColor = t.outline;
                          if (entry.isDir) {
                            iconData = Icons.folder;
                            iconColor = t.primary;
                          } else if (isImage) {
                            iconData = Icons.image_outlined;
                            iconColor = t.primary;
                          } else if (isCode) {
                            iconData = Icons.code;
                            iconColor = GanciColors.warning;
                          }

                          final extIdx = entry.name.lastIndexOf('.');
                          final nameNoExt = extIdx != -1 ? entry.name.substring(0, extIdx) : entry.name;
                          final ext = extIdx != -1 ? entry.name.substring(extIdx) : '';
                          final displayExt = nameNoExt.length > 20 ? ' $ext' : ext;

                          return Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: Colors.transparent),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Row(
                                    children: [
                                      if (canRemotePreview)
                                        MediaThumbnail(
                                          remoteBaseUrl: 'http://192.168.4.1',
                                          remotePath: entry.name,
                                          remoteSize: entry.size,
                                          remoteIsDir: entry.isDir,
                                          fileName: entry.name,
                                          size: 42,
                                          borderRadius: 10,
                                          subtitle: entry.isDir
                                              ? 'Folder di ESP32'
                                              : _formatBytes(entry.size),
                                        )
                                      else
                                        Container(
                                          width: 42,
                                          height: 42,
                                          decoration: BoxDecoration(
                                            color: t.surfaceContainerLow,
                                            borderRadius: BorderRadius.circular(10),
                                          ),
                                          child: Icon(iconData, color: iconColor, size: 22),
                                        ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                Flexible(
                                                  child: Text(
                                                    nameNoExt,
                                                    style: TextStyle(color: t.textPrimary, fontSize: 14, fontWeight: FontWeight.w500),
                                                    overflow: TextOverflow.ellipsis,
                                                  ),
                                                ),
                                                Text(
                                                  displayExt,
                                                  style: TextStyle(color: t.textPrimary, fontSize: 14, fontWeight: FontWeight.w500),
                                                ),
                                              ],
                                            ),
                                            Text(entry.isDir ? 'Directory' : _formatBytes(entry.size), style: TextStyle(color: t.outline, fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.5)),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                IconButton(
                                  icon: Icon(Icons.delete_outline, color: t.outline, size: 20),
                                  hoverColor: GanciColors.error.withOpacity(0.1),
                                  color: GanciColors.error,
                                  onPressed: () => _deleteEntry(entry),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    if (_loadingList)
                      Positioned.fill(
                        child: Container(
                          color: Colors.white.withOpacity(0.6),
                          child: const Center(child: CircularProgressIndicator()),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPreviewExpandedUI(GanciTheme t) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: t.surfaceContainerLow,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: t.glassBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('Antrean Upload (${_selectedFiles.length} file)', style: TextStyle(fontWeight: FontWeight.w600, color: t.textPrimary, fontSize: 13, fontFamily: 'Inter')),
              InkWell(
                onTap: () => setState(() => _selectedFiles = []),
                child: Text('Clear All', style: TextStyle(color: GanciColors.error, fontSize: 13, fontWeight: FontWeight.w600)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ..._selectedFiles.map((f) {
             return Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: t.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    MediaThumbnail(
                      filePath: f.path,
                      bytes: f.bytes,
                      fileName: f.name,
                      size: 40,
                      borderRadius: 8,
                      subtitle: _formatBytes(f.size),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            f.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.textPrimary, fontFamily: 'Inter'),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _formatBytes(f.size),
                            style: TextStyle(fontSize: 11, color: t.textSecondary, fontFamily: 'Inter'),
                          ),
                        ],
                      ),
                    ),
                    InkWell(
                      onTap: () {
                        setState(() {
                          _selectedFiles.remove(f);
                        });
                      },
                      child: Icon(Icons.close_rounded, size: 18, color: GanciColors.error),
                    ),
                  ],
                ),
              );
          }),
        ],
      ),
    );
  }

  int _getFolderSizeSync(Directory dir) {
    int total = 0;
    try {
      for (var e in dir.listSync(recursive: true, followLinks: false)) {
        if (e is File) {
          final ext = e.path.split('.').last.toLowerCase();
          if (ext == 'qoi' || ext == 'bin' || ext == 'gif') {
            total += e.lengthSync();
          }
        }
      }
    } catch (_) {}
    return total;
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}

class _ApHeaderSection extends StatelessWidget {
  final bool showMenuButton;
  final VoidCallback? onMenuTap;
  final String title;
  final String? subtitle;

  const _ApHeaderSection({required this.showMenuButton, this.onMenuTap, required this.title, this.subtitle});

  @override
  Widget build(BuildContext context) {
    final t = GanciTheme.of(context);
    return Row(
      children: [
        if (showMenuButton)
          Container(
            decoration: BoxDecoration(
              color: t.surfaceContainer,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: t.outlineVariant.withOpacity(0.5)),
            ),
            child: IconButton(
              onPressed: onMenuTap ?? () => Scaffold.of(context).openDrawer(),
              icon: const Icon(Icons.menu_rounded),
              color: t.textSecondary,
            ),
          )
        else
          Icon(Icons.menu_rounded, color: t.outline),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: TextStyle(color: t.textPrimary, fontSize: 26, fontWeight: FontWeight.w700, fontFamily: 'Inter', letterSpacing: -0.3)),
              if (subtitle != null) ...[
                const SizedBox(height: 4),
                Text(subtitle!, style: TextStyle(color: t.textSecondary, fontSize: 14, fontFamily: 'Inter')),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _GlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;

  const _GlassCard({required this.child, this.padding});

  @override
  Widget build(BuildContext context) {
    final t = GanciTheme.of(context);
    return Container(
      padding: padding ?? const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.7),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white.withOpacity(0.5)),
        boxShadow: [
          BoxShadow(
            color: t.primary.withOpacity(0.05),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: child,
    );
  }
}

