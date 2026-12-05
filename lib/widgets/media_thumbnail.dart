import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../main.dart';
import '../services/esp_ap_transfer_service.dart';
import '../services/media_thumbnail_service.dart';

/// Menampilkan thumbnail gambar untuk file `.bin`, `.qoi`, `.gif`, atau folder
/// media ESP32 (lokal maupun remote di SD Card ESP32 via Wi-Fi AP).
/// Mendukung tap untuk preview layar bulat 240×240.
class MediaThumbnail extends StatefulWidget {
  final String? filePath;
  final String? folderPath;
  final Uint8List? bytes;
  final String? fileName;

  // Mode remote ESP32 (Wi-Fi AP)
  final String? remoteBaseUrl;
  final String? remotePath;
  final int remoteSize;
  final bool remoteIsDir;

  final double size;
  final double borderRadius;
  final bool showFormatBadge;
  final bool enableTapPreview;
  final String? subtitle;

  const MediaThumbnail({
    super.key,
    this.filePath,
    this.folderPath,
    this.bytes,
    this.fileName,
    this.remoteBaseUrl,
    this.remotePath,
    this.remoteSize = 0,
    this.remoteIsDir = false,
    this.size = 44,
    this.borderRadius = 10,
    this.showFormatBadge = true,
    this.enableTapPreview = true,
    this.subtitle,
  });

  @override
  State<MediaThumbnail> createState() => _MediaThumbnailState();
}

class _MediaThumbnailState extends State<MediaThumbnail> {
  Future<Uint8List?>? _thumbFuture;
  String _loadSignature = '';

  bool get _isRemote =>
      widget.remoteBaseUrl != null &&
      widget.remoteBaseUrl!.isNotEmpty &&
      widget.remotePath != null &&
      widget.remotePath!.isNotEmpty;

  bool get _isFolder =>
      (widget.folderPath != null && widget.folderPath!.isNotEmpty) ||
      (_isRemote && widget.remoteIsDir);

  @override
  void initState() {
    super.initState();
    _initFuture();
  }

  @override
  void didUpdateWidget(covariant MediaThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    final newSig = _buildSignature();
    if (newSig != _loadSignature) {
      _initFuture();
    }
  }

  String _buildSignature() {
    return '${widget.filePath ?? ''}|${widget.folderPath ?? ''}|'
        '${widget.remoteBaseUrl ?? ''}|${widget.remotePath ?? ''}|'
        '${widget.remoteSize}|${widget.remoteIsDir}|'
        '${widget.fileName ?? ''}|${widget.bytes?.length ?? 0}|${widget.size}';
  }

  void _initFuture() {
    _loadSignature = _buildSignature();
    final targetDim = (widget.size * 2).round().clamp(64, 128);
    if (_isRemote) {
      _thumbFuture = MediaThumbnailService.getRemoteThumbnail(
        widget.remoteBaseUrl!,
        widget.remotePath!,
        size: widget.remoteSize,
        isDir: widget.remoteIsDir,
        maxDim: targetDim,
      );
    } else if (widget.folderPath != null && widget.folderPath!.isNotEmpty) {
      _thumbFuture = MediaThumbnailService.getFolderThumbnail(
        widget.folderPath!,
        maxDim: targetDim,
      );
    } else if (widget.filePath != null && widget.filePath!.isNotEmpty) {
      _thumbFuture = MediaThumbnailService.getFileThumbnail(
        widget.filePath!,
        maxDim: targetDim,
      );
    } else if (widget.bytes != null && widget.bytes!.isNotEmpty) {
      _thumbFuture = MediaThumbnailService.getBytesThumbnail(
        widget.fileName ?? 'file.bin',
        widget.bytes!,
        maxDim: targetDim,
      );
    } else {
      _thumbFuture = Future.value(null);
    }
  }

  String _resolveFormatLabel() {
    if (_isFolder) return 'DIR';
    final name =
        (widget.fileName ?? widget.remotePath ?? widget.filePath ?? '')
            .toLowerCase();
    if (name.endsWith('.gif')) return 'GIF';
    if (name.endsWith('.qoi')) return 'QOI';
    if (name.endsWith('.bin')) return 'BIN';
    return '';
  }

  Color _badgeColor(String label) {
    switch (label) {
      case 'GIF':
        return const Color(0xFFE056A0);
      case 'QOI':
        return const Color(0xFF0E9F6E);
      case 'BIN':
        return const Color(0xFF6252E7);
      default:
        return const Color(0xFF5F6680);
    }
  }

  Future<void> _openPreview(BuildContext context) async {
    final displayName = widget.fileName ??
        (widget.remotePath ?? widget.folderPath ?? widget.filePath ?? '')
            .replaceAll('\\', '/')
            .split('/')
            .last;

    if (_isRemote) {
      await showMediaPreviewDialog(
        context,
        title: displayName,
        subtitle: widget.subtitle,
        remoteBaseUrl: widget.remoteBaseUrl,
        remotePath: widget.remotePath,
        remoteSize: widget.remoteSize,
        isFolderCover: widget.remoteIsDir,
      );
      return;
    }

    final isFolder = widget.folderPath != null && widget.folderPath!.isNotEmpty;
    String? targetPath = widget.filePath;
    if (isFolder) {
      targetPath = await MediaThumbnailService.findFirstMediaInDirectory(
        widget.folderPath!,
      );
    }
    if (!context.mounted) return;
    if (targetPath == null && (widget.bytes == null || widget.bytes!.isEmpty)) {
      return;
    }

    await showMediaPreviewDialog(
      context,
      title: displayName,
      subtitle: widget.subtitle,
      filePath: targetPath,
      bytes: widget.bytes,
      isFolderCover: isFolder,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isFolder = _isFolder;
    final formatLabel = _resolveFormatLabel();

    return FutureBuilder<Uint8List?>(
      future: _thumbFuture,
      builder: (context, snapshot) {
        final bmpBytes = snapshot.data;
        final isLoading = snapshot.connectionState == ConnectionState.waiting;

        Widget content;
        if (bmpBytes != null && bmpBytes.isNotEmpty) {
          content = ClipRRect(
            borderRadius: BorderRadius.circular(widget.borderRadius),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Container(color: Colors.black),
                Image.memory(
                  bmpBytes,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.medium,
                  errorBuilder: (_, __, ___) => _fallbackIcon(isFolder),
                ),
                if (isFolder)
                  Positioned(
                    right: 2,
                    bottom: 2,
                    child: Container(
                      padding: const EdgeInsets.all(2.5),
                      decoration: BoxDecoration(
                        color: const Color(0xFF6252E7),
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(color: Colors.white, width: 1),
                      ),
                      child: const Icon(
                        Icons.folder_rounded,
                        size: 10,
                        color: Colors.white,
                      ),
                    ),
                  )
                else if (widget.showFormatBadge &&
                    widget.size >= 38 &&
                    formatLabel.isNotEmpty)
                  Positioned(
                    right: 2,
                    bottom: 2,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 3.5,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: _badgeColor(formatLabel).withValues(alpha: 0.9),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        formatLabel,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 7.5,
                          fontWeight: FontWeight.w700,
                          height: 1.1,
                          letterSpacing: 0.2,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        } else if (isLoading) {
          content = Container(
            decoration: BoxDecoration(
              color: const Color(0xFFECEAF8),
              borderRadius: BorderRadius.circular(widget.borderRadius),
            ),
            child: Center(
              child: SizedBox(
                width: widget.size * 0.34,
                height: widget.size * 0.34,
                child: const CircularProgressIndicator(
                  strokeWidth: 1.8,
                  color: Color(0xFF6252E7),
                ),
              ),
            ),
          );
        } else {
          content = _fallbackIcon(isFolder);
        }

        final box = Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(widget.borderRadius),
            border: Border.all(
              color: bmpBytes != null
                  ? const Color(0xFFC9C3FF)
                  : Colors.transparent,
              width: 1,
            ),
          ),
          child: content,
        );

        final canTap = widget.enableTapPreview &&
            (bmpBytes != null || (_isRemote && !isLoading));
        if (!canTap) {
          return box;
        }

        return GestureDetector(
          onTap: () => _openPreview(context),
          child: box,
        );
      },
    );
  }

  Widget _fallbackIcon(bool isFolder) {
    return Container(
      decoration: BoxDecoration(
        color: isFolder
            ? const Color(0xFFEFECFF)
            : const Color(0xFFF1F2F8),
        borderRadius: BorderRadius.circular(widget.borderRadius),
      ),
      child: Icon(
        isFolder ? Icons.folder_rounded : Icons.insert_drive_file_rounded,
        color: isFolder
            ? const Color(0xFF6252E7)
            : const Color(0xFF5F6680),
        size: widget.size * 0.54,
      ),
    );
  }
}

class _PreviewPayload {
  final Uint8List? bmpBytes;
  final Uint8List? animatedGifBytes;

  const _PreviewPayload({this.bmpBytes, this.animatedGifBytes});
}

/// Dialog preview bulat 240×240 (menyerupai layar bundar ESP32 GC9A01A).
/// Untuk `.gif` lokal maupun remote, animasi GIF langsung diputar.
Future<void> showMediaPreviewDialog(
  BuildContext context, {
  required String title,
  String? subtitle,
  String? filePath,
  Uint8List? bytes,
  String? remoteBaseUrl,
  String? remotePath,
  int remoteSize = 0,
  bool isFolderCover = false,
}) async {
  final t = GanciTheme.of(context);
  final lower = (filePath ?? title).toLowerCase();
  final isLocalGifFile = lower.endsWith('.gif') &&
      filePath != null &&
      filePath.isNotEmpty &&
      File(filePath).existsSync();

  final isRemote = remoteBaseUrl != null &&
      remoteBaseUrl.isNotEmpty &&
      remotePath != null &&
      remotePath.isNotEmpty;

  final Future<_PreviewPayload> payloadFuture = isLocalGifFile
      ? Future.value(const _PreviewPayload())
      : isRemote
          ? () async {
              final RemoteMediaBytes? raw =
                  await MediaThumbnailService.getRemoteRawMedia(
                remoteBaseUrl,
                remotePath,
                size: remoteSize,
                isDir: isFolderCover,
                allowLarge: true,
              );
              if (raw == null || raw.bytes.isEmpty) {
                return const _PreviewPayload();
              }
              if (raw.resolvedName.toLowerCase().endsWith('.gif')) {
                return _PreviewPayload(animatedGifBytes: raw.bytes);
              }
              final bmp = await MediaThumbnailService.getBytesThumbnail(
                raw.resolvedName,
                raw.bytes,
                maxDim: 240,
              );
              return _PreviewPayload(bmpBytes: bmp);
            }()
          : (filePath != null && filePath.isNotEmpty)
              ? MediaThumbnailService.getFileThumbnail(filePath, maxDim: 240)
                  .then((b) => _PreviewPayload(bmpBytes: b))
              : (bytes != null && bytes.isNotEmpty)
                  ? MediaThumbnailService.getBytesThumbnail(
                      title,
                      bytes,
                      maxDim: 240,
                    ).then((b) => _PreviewPayload(bmpBytes: b))
                  : Future.value(const _PreviewPayload());

  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: t.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: Text(
        title,
        style: TextStyle(
          color: t.textPrimary,
          fontSize: 16,
          fontWeight: FontWeight.w700,
          fontFamily: 'Inter',
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 224,
            height: 224,
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xFF15161E),
              border: Border.all(
                color: t.primary.withValues(alpha: 0.45),
                width: 2,
              ),
              boxShadow: [
                BoxShadow(
                  color: t.primary.withValues(alpha: 0.16),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: ClipOval(
              child: isLocalGifFile
                  ? Image.file(
                      File(filePath),
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                    )
                  : FutureBuilder<_PreviewPayload>(
                      future: payloadFuture,
                      builder: (context, snap) {
                        if (snap.connectionState == ConnectionState.waiting) {
                          return const Center(
                            child: CircularProgressIndicator(strokeWidth: 2),
                          );
                        }
                        final payload = snap.data;
                        final gifBytes = payload?.animatedGifBytes;
                        if (gifBytes != null && gifBytes.isNotEmpty) {
                          return Image.memory(
                            gifBytes,
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                          );
                        }
                        final data = payload?.bmpBytes;
                        if (data == null || data.isEmpty) {
                          return const Center(
                            child: Icon(
                              Icons.broken_image_outlined,
                              color: Colors.white54,
                              size: 40,
                            ),
                          );
                        }
                        return Image.memory(
                          data,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                        );
                      },
                    ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            isFolderCover
                ? 'Preview frame pertama folder'
                : (subtitle ?? 'Preview layar bulat 240×240'),
            style: TextStyle(
              color: t.textSecondary,
              fontSize: 12,
              fontFamily: 'Inter',
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('Tutup'),
        ),
      ],
    ),
  );
}
