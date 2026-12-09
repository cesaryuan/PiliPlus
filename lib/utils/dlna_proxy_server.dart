import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/utils/dlna_fmp4_remuxer.dart';
import 'package:flutter/foundation.dart'
    show ValueNotifier, kDebugMode, debugPrint;

class DlnaProxyStatus {
  final String? proxyUrl;
  final int requestCount;
  final int bytesSent;
  final String? lastError;

  const DlnaProxyStatus({
    this.proxyUrl,
    this.requestCount = 0,
    this.bytesSent = 0,
    this.lastError,
  });

  DlnaProxyStatus copyWith({
    String? proxyUrl,
    int? requestCount,
    int? bytesSent,
    String? lastError,
    bool clearError = false,
  }) {
    return DlnaProxyStatus(
      proxyUrl: proxyUrl ?? this.proxyUrl,
      requestCount: requestCount ?? this.requestCount,
      bytesSent: bytesSent ?? this.bytesSent,
      lastError: clearError ? null : (lastError ?? this.lastError),
    );
  }
}

/// Local LAN HTTP server that serves remuxed Bilibili DASH streams (as either
/// streaming fMP4 with `?t=` time-seek or HLS v7 VOD `.m3u8`) or header-injected
/// single streams to DLNA receivers.
///
/// Kept as a singleton so playback continues smoothly even if the user leaves
/// the DLNA selection page while the TV is playing.
class DlnaProxyServer {
  DlnaProxyServer._();

  static final DlnaProxyServer instance = DlnaProxyServer._();

  static const _dlnaContentFeaturesNoSeek =
      'DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000';
  static const _dlnaContentFeaturesSeek =
      'DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000';

  final ValueNotifier<DlnaProxyStatus> status = ValueNotifier(
    const DlnaProxyStatus(),
  );

  HttpServer? _server;
  int _sessionCounter = 0;

  String? _activeSessionId;
  String? _activeLocalIp;
  DlnaFmp4Remuxer? _remuxer;
  String? _singleStreamUrl;
  HttpClient? _singleStreamClient;
  int _totalBytesSent = 0;
  int _lastNotifiedBytes = 0;

  bool get isRunning => _server != null;
  int? get port => _server?.port;
  double get totalDurationSec => _remuxer?.totalDurationSec ?? 0;

  Future<void> _ensureStarted() async {
    if (_server != null) return;
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    server.autoCompress = false;
    _server = server;
    server.listen(
      _handleRequest,
      onError: (Object err, StackTrace st) {
        if (kDebugMode) {
          debugPrint('DlnaProxyServer error: $err');
        }
      },
    );
  }

  /// Prepares a DASH remux session (combining [videoUrl] + [audioUrl]) and
  /// returns the local LAN URL for [targetDeviceUrl].
  ///
  /// When [useHls] is `true`, returns an HLS v7 VOD `.m3u8` URL so compatible
  /// TV receivers can seek natively via the TV remote. Otherwise returns a
  /// streaming fMP4 `.mp4` URL (supporting mobile-driven `?t=` time-seeking).
  Future<String> startDashSession({
    required String videoUrl,
    required String audioUrl,
    List<String>? videoBackupUrls,
    List<String>? audioBackupUrls,
    Map? videoSegmentBase,
    Map? audioSegmentBase,
    required String targetDeviceUrl,
    bool useHls = false,
  }) async {
    await _ensureStarted();

    final remuxer = await DlnaFmp4Remuxer.create(
      videoUrl: videoUrl,
      audioUrl: audioUrl,
      videoBackupUrls: videoBackupUrls,
      audioBackupUrls: audioBackupUrls,
      videoSegmentBase: videoSegmentBase,
      audioSegmentBase: audioSegmentBase,
    );

    _disposeActiveSession();
    _remuxer = remuxer;
    final sessionId = '${++_sessionCounter}';
    _activeSessionId = sessionId;

    final localIp = await resolveLocalIpForDevice(targetDeviceUrl);
    _activeLocalIp = localIp;

    final url = useHls
        ? 'http://$localIp:${_server!.port}/hls/$sessionId/index.m3u8'
        : 'http://$localIp:${_server!.port}/stream/$sessionId.mp4';
    _totalBytesSent = 0;
    _lastNotifiedBytes = 0;
    status.value = DlnaProxyStatus(proxyUrl: url);
    return url;
  }

  /// Builds a keyframe-aligned time-seek URL (`?t=...`) for the currently
  /// active fMP4 remux session without re-fetching `moov`/`sidx`.
  ({String url, double actualStartSec})? buildSeekStreamUrl(double targetSec) {
    final remuxer = _remuxer;
    final sessionId = _activeSessionId;
    final localIp = _activeLocalIp;
    final server = _server;
    if (remuxer == null ||
        sessionId == null ||
        localIp == null ||
        server == null) {
      return null;
    }
    final actualStartSec = remuxer.resolveSeekStartSec(targetSec);
    final url = actualStartSec <= 0
        ? 'http://$localIp:${server.port}/stream/$sessionId.mp4'
        : 'http://$localIp:${server.port}/stream/$sessionId.mp4?t=${actualStartSec.toStringAsFixed(3)}';
    return (url: url, actualStartSec: actualStartSec);
  }

  /// Prepares a direct reverse-proxy session for a single-URL stream (injects
  /// Bilibili `Referer` & `User-Agent` and forwards `Range` headers).
  Future<String> startSingleStreamSession({
    required String url,
    required String targetDeviceUrl,
  }) async {
    await _ensureStarted();

    _disposeActiveSession();
    _singleStreamUrl = url;
    _singleStreamClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 30)
      ..badCertificateCallback = (_, _, _) => true;
    final sessionId = '${++_sessionCounter}';
    _activeSessionId = sessionId;

    final localIp = await resolveLocalIpForDevice(targetDeviceUrl);
    _activeLocalIp = localIp;
    final proxyUrl = 'http://$localIp:${_server!.port}/proxy/$sessionId.mp4';
    _totalBytesSent = 0;
    _lastNotifiedBytes = 0;
    status.value = DlnaProxyStatus(proxyUrl: proxyUrl);
    return proxyUrl;
  }

  /// Stops the active session and shuts down the HTTP server.
  Future<void> stop() async {
    _disposeActiveSession();
    status.value = const DlnaProxyStatus();
    final server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: true);
    }
  }

  void _disposeActiveSession() {
    _activeSessionId = null;
    _activeLocalIp = null;
    _remuxer?.close();
    _remuxer = null;
    _singleStreamUrl = null;
    _singleStreamClient?.close(force: true);
    _singleStreamClient = null;
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response..bufferOutput = false;
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }

      final path = request.uri.path;
      final sessionId = _activeSessionId;
      if (sessionId == null) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final remuxer = _remuxer;
      if (remuxer != null) {
        if (path == '/stream/$sessionId.mp4') {
          _recordRequest();
          await _serveRemuxedStream(request, remuxer);
          return;
        }

        final hlsPrefix = '/hls/$sessionId/';
        if (path.startsWith(hlsPrefix)) {
          _recordRequest();
          final sub = path.substring(hlsPrefix.length);
          await _serveHlsResource(request, remuxer, sub);
          return;
        }
      }

      if (path == '/proxy/$sessionId.mp4' &&
          _singleStreamUrl != null &&
          _singleStreamClient != null) {
        _recordRequest();
        await _serveSingleStream(
          request,
          _singleStreamUrl!,
          _singleStreamClient!,
        );
        return;
      }

      response.statusCode = HttpStatus.notFound;
      await response.close();
    } catch (e) {
      final isClientDisconnect =
          e is SocketException ||
          e.toString().contains('Broken pipe') ||
          e.toString().contains('Connection reset');
      if (!isClientDisconnect) {
        status.value = status.value.copyWith(lastError: '$e');
      }
      if (kDebugMode) {
        debugPrint('DlnaProxyServer request ended: $e');
      }
      try {
        await response.close();
      } catch (_) {}
    }
  }

  void _recordRequest() {
    status.value = status.value.copyWith(
      requestCount: status.value.requestCount + 1,
      clearError: true,
    );
  }

  Future<void> _serveRemuxedStream(
    HttpRequest request,
    DlnaFmp4Remuxer remuxer,
  ) async {
    final response = request.response;
    final tParam = request.uri.queryParameters['t'];
    final startSec = tParam != null ? (double.tryParse(tParam) ?? 0.0) : 0.0;

    final plan = remuxer.planStreamFromTime(startSec);

    // Deliberately advertise `Accept-Ranges: none` for streaming fMP4:
    // FFmpeg / IJKPlayer / TV MP4 demuxers otherwise scan every `moof` box from
    // start to EOF via hundreds of tiny HTTP Range requests before playing
    // frame 1, causing the TV to hang at 0 KB/s or time out.
    response.statusCode = HttpStatus.ok;
    response.headers
      ..set(HttpHeaders.contentTypeHeader, 'video/mp4')
      ..set(HttpHeaders.acceptRangesHeader, 'none')
      ..set(HttpHeaders.contentLengthHeader, plan.contentLength.toString())
      ..set('transferMode.dlna.org', 'Streaming')
      ..set('contentFeatures.dlna.org', _dlnaContentFeaturesNoSeek);

    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    await response.addStream(
      plan.stream.map((chunk) {
        _recordBytesSent(chunk.length);
        return chunk;
      }),
    );
    await response.close();
  }

  Future<void> _serveHlsResource(
    HttpRequest request,
    DlnaFmp4Remuxer remuxer,
    String resource,
  ) async {
    final response = request.response;

    if (resource == 'index.m3u8') {
      final playlistBytes = utf8.encode(remuxer.buildHlsPlaylist());
      response.statusCode = HttpStatus.ok;
      response.headers
        ..set(
          HttpHeaders.contentTypeHeader,
          'application/vnd.apple.mpegurl; charset=utf-8',
        )
        ..set(HttpHeaders.contentLengthHeader, playlistBytes.length.toString())
        ..set(HttpHeaders.cacheControlHeader, 'no-cache');
      if (request.method != 'HEAD') {
        response.add(playlistBytes);
        _recordBytesSent(playlistBytes.length);
      }
      await response.close();
      return;
    }

    if (resource == 'init.mp4') {
      final header = remuxer.headerBytes;
      response.statusCode = HttpStatus.ok;
      response.headers
        ..set(HttpHeaders.contentTypeHeader, 'video/mp4')
        ..set(HttpHeaders.contentLengthHeader, header.length.toString());
      if (request.method != 'HEAD') {
        response.add(header);
        _recordBytesSent(header.length);
      }
      await response.close();
      return;
    }

    if (resource.startsWith('seg_') && resource.endsWith('.m4s')) {
      final idxStr = resource.substring(4, resource.length - 4);
      final idx = int.tryParse(idxStr);
      if (idx == null || idx < 0 || idx >= remuxer.hlsGroups.length) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final group = remuxer.hlsGroups[idx];
      response.statusCode = HttpStatus.ok;
      response.headers
        ..set(HttpHeaders.contentTypeHeader, 'video/mp4')
        ..set(HttpHeaders.contentLengthHeader, group.totalBytes.toString());
      if (request.method == 'HEAD') {
        await response.close();
        return;
      }
      await response.addStream(
        remuxer.openHlsSegment(idx).map((chunk) {
          _recordBytesSent(chunk.length);
          return chunk;
        }),
      );
      await response.close();
      return;
    }

    response.statusCode = HttpStatus.notFound;
    await response.close();
  }

  Future<void> _serveSingleStream(
    HttpRequest request,
    String upstreamUrl,
    HttpClient client,
  ) async {
    final response = request.response;
    final upstreamReq = request.method == 'HEAD'
        ? await client.headUrl(Uri.parse(upstreamUrl))
        : await client.getUrl(Uri.parse(upstreamUrl));

    upstreamReq.headers
      ..set(HttpHeaders.refererHeader, HttpString.baseUrl)
      ..set(HttpHeaders.userAgentHeader, BrowserUa.pc);

    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    if (rangeHeader != null && rangeHeader.isNotEmpty) {
      upstreamReq.headers.set(HttpHeaders.rangeHeader, rangeHeader);
    }

    final upstreamRes = await upstreamReq.close();
    response.statusCode = upstreamRes.statusCode;
    response.headers
      ..set(
        HttpHeaders.contentTypeHeader,
        upstreamRes.headers.value(HttpHeaders.contentTypeHeader) ?? 'video/mp4',
      )
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set('transferMode.dlna.org', 'Streaming')
      ..set('contentFeatures.dlna.org', _dlnaContentFeaturesSeek);

    final contentLength = upstreamRes.headers.value(
      HttpHeaders.contentLengthHeader,
    );
    if (contentLength != null) {
      response.headers.set(HttpHeaders.contentLengthHeader, contentLength);
    }
    final contentRange = upstreamRes.headers.value(
      HttpHeaders.contentRangeHeader,
    );
    if (contentRange != null) {
      response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
    }

    if (request.method == 'HEAD') {
      await upstreamRes.drain<void>();
      await response.close();
      return;
    }

    await response.addStream(
      upstreamRes.map((chunk) {
        _recordBytesSent(chunk.length);
        return chunk;
      }),
    );
    await response.close();
  }

  void _recordBytesSent(int delta) {
    _totalBytesSent += delta;
    if (_totalBytesSent - _lastNotifiedBytes >= 262144 ||
        _lastNotifiedBytes == 0) {
      _lastNotifiedBytes = _totalBytesSent;
      status.value = status.value.copyWith(bytesSent: _totalBytesSent);
    }
  }

  /// Parses an HTTP `Range: bytes=...` header against [totalLength].
  /// Returns `(start, end)` inclusive, or `null` if unsatisfiable.
  static (int, int)? parseByteRange(String header, int totalLength) {
    if (totalLength <= 0) return null;
    final trimmed = header.trim();
    if (!trimmed.startsWith('bytes=')) return null;
    final spec = trimmed.substring(6).split(',').first.trim();
    final dash = spec.indexOf('-');
    if (dash < 0) return null;

    final startPart = spec.substring(0, dash).trim();
    final endPart = spec.substring(dash + 1).trim();

    if (startPart.isEmpty) {
      final suffix = int.tryParse(endPart);
      if (suffix == null || suffix <= 0) return null;
      final start = suffix >= totalLength ? 0 : totalLength - suffix;
      return (start, totalLength - 1);
    }

    final start = int.tryParse(startPart);
    if (start == null || start < 0 || start >= totalLength) return null;

    if (endPart.isEmpty) {
      return (start, totalLength - 1);
    }

    final end = int.tryParse(endPart);
    if (end == null || end < start) return null;
    return (start, end >= totalLength ? totalLength - 1 : end);
  }

  /// Resolves the best local LAN IPv4 address reachable by [targetDeviceUrl],
  /// preferring an interface in the same `/24` or `/16` subnet as the receiver.
  static Future<String> resolveLocalIpForDevice(String targetDeviceUrl) async {
    final targetHost = Uri.tryParse(targetDeviceUrl)?.host;
    final targetParts = targetHost?.split('.');

    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );

    final candidates = <String>[];
    for (final iface in interfaces) {
      for (final addr in iface.addresses) {
        if (!addr.isLoopback && !addr.isLinkLocal) {
          candidates.add(addr.address);
        }
      }
    }

    if (candidates.isEmpty) {
      throw const SocketException('未找到可用的局域网 IP 地址');
    }

    if (targetParts != null && targetParts.length == 4) {
      for (final ip in candidates) {
        final parts = ip.split('.');
        if (parts.length == 4 &&
            parts[0] == targetParts[0] &&
            parts[1] == targetParts[1] &&
            parts[2] == targetParts[2]) {
          return ip;
        }
      }
      for (final ip in candidates) {
        final parts = ip.split('.');
        if (parts.length == 4 &&
            parts[0] == targetParts[0] &&
            parts[1] == targetParts[1]) {
          return ip;
        }
      }
    }

    for (final ip in candidates) {
      if (_isPrivateIpv4(ip)) return ip;
    }

    return candidates.first;
  }

  static bool _isPrivateIpv4(String ip) {
    if (ip.startsWith('192.168.') || ip.startsWith('10.')) return true;
    if (ip.startsWith('172.')) {
      final parts = ip.split('.');
      if (parts.length == 4) {
        final second = int.tryParse(parts[1]) ?? 0;
        return second >= 16 && second <= 31;
      }
    }
    return false;
  }
}
