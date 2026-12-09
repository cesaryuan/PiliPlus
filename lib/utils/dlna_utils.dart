import 'dart:ui' show VoidCallback;

import 'package:dlna_dart/dlna.dart';
import 'package:flutter/foundation.dart' show ValueChanged;

enum DlnaCastMode {
  /// Local HTTP proxy with real-time fMP4 remuxing (best TV compatibility,
  /// mobile-driven `?t=` time-seeking).
  fmp4Proxy,

  /// Local HTTP proxy with HLS v7 VOD `.m3u8` + fMP4 segments (enables native
  /// TV remote seeking on receivers that support fMP4-in-HLS).
  hlsProxy,

  /// Official Bilibili `/x/tv/playurl` direct URL (no local proxy required,
  /// usually capped at 720P for non-TV VIP accounts).
  officialDirect,
}

/// A selectable DASH video track (quality + codec) for DLNA casting.
class DlnaVideoTrackOption {
  final String label;
  final String url;
  final List<String> backupUrls;
  final Map? segmentBase;
  final int qualityCode;

  const DlnaVideoTrackOption({
    required this.label,
    required this.url,
    required this.backupUrls,
    this.segmentBase,
    required this.qualityCode,
  });
}

/// Arguments passed to `DLNAPage` when casting a video.
class DlnaCastArgs {
  final String? title;
  final String? qualityDesc;

  /// Local high-quality stream URLs for local HTTP proxy / fMP4 remuxing.
  final String? videoUrl;
  final String? audioUrl;
  final List<String>? videoBackupUrls;
  final List<String>? audioBackupUrls;
  final Map? videoSegmentBase;
  final Map? audioSegmentBase;

  /// All available DASH video tracks (sorted by quality/compatibility) so the
  /// user can switch quality or codec (e.g. HEVC/HDR -> 1080P AVC) if a TV
  /// flickers or stutters on a specific codec.
  final List<DlnaVideoTrackOption> videoTracks;
  final int initialTrackIndex;

  /// Playback position & total duration from local player.
  final double? initialPositionSec;
  final double? durationSec;

  /// Callbacks to pause local playback when casting starts and sync progress
  /// back when casting stops.
  final VoidCallback? onCastStarted;
  final ValueChanged<Duration>? onCastProgressSync;

  /// Official TV direct stream URL (if already fetched) and fallback API params.
  final String? directUrl;
  final int? cid;
  final int? objectId;
  final int? playurlType;
  final int? qn;

  const DlnaCastArgs({
    this.title,
    this.qualityDesc,
    this.videoUrl,
    this.audioUrl,
    this.videoBackupUrls,
    this.audioBackupUrls,
    this.videoSegmentBase,
    this.audioSegmentBase,
    this.videoTracks = const [],
    this.initialTrackIndex = 0,
    this.initialPositionSec,
    this.durationSec,
    this.onCastStarted,
    this.onCastProgressSync,
    this.directUrl,
    this.cid,
    this.objectId,
    this.playurlType,
    this.qn,
  });

  bool get hasLocalStream => videoUrl != null && videoUrl!.isNotEmpty;
  bool get isDash => hasLocalStream && audioUrl != null && audioUrl!.isNotEmpty;
  bool get canFallbackToDirect =>
      (directUrl != null && directUrl!.isNotEmpty) ||
      (cid != null && objectId != null && playurlType != null);
}

/// Treat legacy Lebo control URLs as relative paths, not URI schemes.
void normalizeLegacyDlnaControlUrls(DLNADevice device) {
  for (final service in device.info.serviceList) {
    final path = service['controlURL'];
    if (path is String && path.startsWith('_urn:schemas-upnp-org:service:')) {
      service['controlURL'] = './$path';
    }
  }
}

/// Extracts a simple XML tag value (case-insensitive, ignores namespaces).
String? extractDlnaXmlTag(String xml, String tagName) {
  final reg = RegExp(
    '<[^>]*:?$tagName(?:\\s[^>]*)?>([^<]*)</[^>]*:?$tagName>',
    caseSensitive: false,
  );
  return reg.firstMatch(xml)?.group(1)?.trim();
}

/// Parses a DLNA `HH:MM:SS` (or `HH:MM:SS.fff`) time string into seconds.
double? parseDlnaTimeToSec(String? text) {
  if (text == null || text.isEmpty || text == 'NOT_IMPLEMENTED') return null;
  final parts = text.split(':');
  if (parts.length != 3) return null;
  final h = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  final s = double.tryParse(parts[2]);
  if (h == null || m == null || s == null) return null;
  return h * 3600 + m * 60 + s;
}

/// Formats seconds as `HH:MM:SS` for DLNA `AVTransport.Seek`.
String formatDlnaTime(double seconds) {
  final total = seconds.isFinite && seconds > 0 ? seconds.round() : 0;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  return '${h.toString().padLeft(2, '0')}:'
      '${m.toString().padLeft(2, '0')}:'
      '${s.toString().padLeft(2, '0')}';
}

/// Formats seconds as `MM:SS` (or `H:MM:SS` if >= 1 hour) for UI display.
String formatDisplayTime(double seconds) {
  final total = seconds.isFinite && seconds > 0 ? seconds.round() : 0;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  if (h > 0) {
    return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}
