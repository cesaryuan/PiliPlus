import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';

/// Byte range for a single box inside an ISO BMFF buffer.
class Mp4Box {
  final String type;
  final int start;
  final int headerSize;
  final int size;

  const Mp4Box({
    required this.type,
    required this.start,
    required this.headerSize,
    required this.size,
  });

  int get end => start + size;
  int get bodyStart => start + headerSize;
  int get bodySize => size - headerSize;
}

/// A single media fragment (typically one `moof` + `mdat` pair) indexed by `sidx`.
class RemuxSegment {
  final bool isAudio;
  final int srcOffset;
  final int size;
  final double startTimeSec;
  final double durationSec;
  final int startTimeTicks;
  final int timescale;

  int sequenceNumber = 0;
  int virtualStart = 0;
  int virtualEnd = 0;

  RemuxSegment({
    required this.isAudio,
    required this.srcOffset,
    required this.size,
    required this.startTimeSec,
    this.durationSec = 0,
    this.startTimeTicks = 0,
    this.timescale = 1000,
  });
}

/// A single HLS VOD fMP4 media segment containing one video keyframe fragment
/// and all audio fragments overlapping its time window.
class HlsSegmentGroup {
  final int index;
  final double startTimeSec;
  final double durationSec;
  final List<RemuxSegment> segments;
  final int totalBytes;

  const HlsSegmentGroup({
    required this.index,
    required this.startTimeSec,
    required this.durationSec,
    required this.segments,
    required this.totalBytes,
  });
}

/// Pure-Dart ISO BMFF (fMP4) virtual remuxer that combines separate Bilibili
/// DASH video and audio `.m4s` streams into:
/// 1. A single `video/mp4` fMP4 stream with accurate `mvhd`/`tkhd` duration and
///    keyframe-aligned time-seek (`openFromTime`).
/// 2. An HLS v7 VOD playlist (`.m3u8` + `init.mp4` + `seg_N.m4s`) enabling
///    native TV remote seeking without whole-file `moof` scanning.
class DlnaFmp4Remuxer {
  final List<String> videoUrls;
  final List<String> audioUrls;
  final Map<String, String> headers;
  final Uint8List headerBytes;
  final List<RemuxSegment> segments;
  final List<RemuxSegment> videoSegments;
  final List<RemuxSegment> audioSegments;
  final List<HlsSegmentGroup> hlsGroups;
  final double totalDurationSec;
  final int totalLength;

  final HttpClient _httpClient;
  int _videoUrlIndex = 0;
  int _audioUrlIndex = 0;

  DlnaFmp4Remuxer._(
    this._httpClient, {
    required this.videoUrls,
    required this.audioUrls,
    required this.headers,
    required this.headerBytes,
    required this.segments,
    required this.videoSegments,
    required this.audioSegments,
    required this.hlsGroups,
    required this.totalDurationSec,
    required this.totalLength,
  });

  /// Creates and initializes a [DlnaFmp4Remuxer] by fetching only the small
  /// `ftyp + moov + sidx` prefixes of both DASH tracks.
  static Future<DlnaFmp4Remuxer> create({
    required String videoUrl,
    required String audioUrl,
    List<String>? videoBackupUrls,
    List<String>? audioBackupUrls,
    Map? videoSegmentBase,
    Map? audioSegmentBase,
    Map<String, String>? headers,
    HttpClient? httpClient,
  }) async {
    final effectiveHeaders = headers ??
        <String, String>{
          HttpHeaders.refererHeader: HttpString.baseUrl,
          HttpHeaders.userAgentHeader: BrowserUa.pc,
        };
    final client = httpClient ??
        (HttpClient()
          ..connectionTimeout = const Duration(seconds: 15)
          ..idleTimeout = const Duration(seconds: 30)
          ..badCertificateCallback = (_, _, _) => true);

    final vCandidates = _dedupUrls(videoUrl, videoBackupUrls);
    final aCandidates = _dedupUrls(audioUrl, audioBackupUrls);

    try {
      final results = await Future.wait([
        _fetchTrackPrefixWithFailover(
          client,
          vCandidates,
          videoSegmentBase,
          effectiveHeaders,
        ),
        _fetchTrackPrefixWithFailover(
          client,
          aCandidates,
          audioSegmentBase,
          effectiveHeaders,
        ),
      ]);
      final (videoPrefix, vStartIdx) = results[0];
      final (audioPrefix, aStartIdx) = results[1];

      final videoSegments = parseSidxSegments(videoPrefix, isAudio: false);
      final audioSegments = parseSidxSegments(audioPrefix, isAudio: true);

      if (videoSegments.isEmpty) {
        throw const FormatException('Video track has no sidx segments');
      }

      var totalDurationSec = 0.0;
      for (final seg in videoSegments) {
        totalDurationSec += seg.durationSec;
      }

      final headerBytes = buildMergedHeader(
        videoPrefix,
        audioPrefix,
        durationSec: totalDurationSec > 0 ? totalDurationSec : null,
      );

      final segments = <RemuxSegment>[
        ...videoSegments,
        ...audioSegments,
      ]..sort((a, b) {
          final cmp = a.startTimeSec.compareTo(b.startTimeSec);
          if (cmp != 0) return cmp;
          return (a.isAudio ? 1 : 0).compareTo(b.isAudio ? 1 : 0);
        });

      var cursor = headerBytes.length;
      for (var i = 0; i < segments.length; i++) {
        final seg = segments[i]
          ..sequenceNumber = i + 1
          ..virtualStart = cursor
          ..virtualEnd = cursor + segments[i].size - 1;
        cursor += seg.size;
      }

      final hlsGroups = buildHlsSegmentGroups(videoSegments, audioSegments);

      return DlnaFmp4Remuxer._(
        client,
        videoUrls: vCandidates,
        audioUrls: aCandidates,
        headers: effectiveHeaders,
        headerBytes: headerBytes,
        segments: segments,
        videoSegments: videoSegments,
        audioSegments: audioSegments,
        hlsGroups: hlsGroups,
        totalDurationSec: totalDurationSec,
        totalLength: cursor,
      )
        .._videoUrlIndex = vStartIdx
        .._audioUrlIndex = aStartIdx;
    } catch (_) {
      if (httpClient == null) {
        client.close(force: true);
      }
      rethrow;
    }
  }

  static List<String> _dedupUrls(String primary, List<String>? backups) {
    final result = <String>[];
    void addIfValid(String? u) {
      if (u != null && u.isNotEmpty && !result.contains(u)) {
        result.add(u);
      }
    }

    addIfValid(primary);
    if (backups != null) {
      for (final b in backups) {
        addIfValid(b);
      }
    }
    return result;
  }

  void close() {
    _httpClient.close(force: true);
  }

  /// Resolves a requested seek timestamp [targetSec] to the actual keyframe
  /// boundary start time in [videoSegments].
  double resolveSeekStartSec(double targetSec) {
    if (targetSec <= 0 || videoSegments.isEmpty) return 0;
    var chosen = videoSegments.first;
    for (final v in videoSegments) {
      if (v.startTimeSec <= targetSec) {
        chosen = v;
      } else {
        break;
      }
    }
    return chosen.startTimeSec;
  }

  /// Plans a time-shifted fMP4 stream starting at the keyframe at or before
  /// [targetSec]. Returns `(actualStartSec, contentLength, stream)`.
  ///
  /// Each emitted fragment's `tfdt.baseMediaDecodeTime` is shifted by the
  /// starting segment's timestamp so the TV sees a clean stream starting at 0s.
  ({double actualStartSec, int contentLength, Stream<List<int>> stream})
      planStreamFromTime(double targetSec) {
    if (targetSec <= 0 || videoSegments.isEmpty) {
      return (
        actualStartSec: 0.0,
        contentLength: totalLength,
        stream: openRange(0, totalLength - 1),
      );
    }

    var vStartIdx = 0;
    for (var i = 0; i < videoSegments.length; i++) {
      if (videoSegments[i].startTimeSec <= targetSec) {
        vStartIdx = i;
      } else {
        break;
      }
    }
    final actualStartSec = videoSegments[vStartIdx].startTimeSec;
    final vBaseTicks = videoSegments[vStartIdx].startTimeTicks;

    var aStartIdx = 0;
    if (audioSegments.isNotEmpty) {
      for (var i = 0; i < audioSegments.length; i++) {
        if (audioSegments[i].startTimeSec <= actualStartSec) {
          aStartIdx = i;
        } else {
          break;
        }
      }
    }
    final aBaseTicks =
        audioSegments.isNotEmpty ? audioSegments[aStartIdx].startTimeTicks : 0;

    final selected = <RemuxSegment>[
      ...videoSegments.sublist(vStartIdx),
      if (audioSegments.isNotEmpty) ...audioSegments.sublist(aStartIdx),
    ]..sort((a, b) {
        final cmp = a.startTimeSec.compareTo(b.startTimeSec);
        if (cmp != 0) return cmp;
        return (a.isAudio ? 1 : 0).compareTo(b.isAudio ? 1 : 0);
      });

    var remainingBytes = headerBytes.length;
    for (final seg in selected) {
      remainingBytes += seg.size;
    }

    Stream<List<int>> generate() async* {
      yield headerBytes;
      yield* _streamSegmentsWithPrefetch(
        selected,
        seqNumOf: (i) => i + 1,
        tfdtSubtractOf: (seg) => seg.isAudio ? aBaseTicks : vBaseTicks,
      );
    }

    return (
      actualStartSec: actualStartSec,
      contentLength: remainingBytes,
      stream: generate(),
    );
  }

  /// Generates an HLS v7 VOD playlist (`.m3u8`) referencing `init.mp4` and
  /// `seg_<index>.m4s` relative to the playlist URL.
  String buildHlsPlaylist() {
    var maxDur = 1;
    for (final g in hlsGroups) {
      final c = g.durationSec.ceil();
      if (c > maxDur) maxDur = c;
    }

    final sb = StringBuffer()
      ..writeln('#EXTM3U')
      ..writeln('#EXT-X-VERSION:7')
      ..writeln('#EXT-X-TARGETDURATION:$maxDur')
      ..writeln('#EXT-X-MEDIA-SEQUENCE:0')
      ..writeln('#EXT-X-PLAYLIST-TYPE:VOD')
      ..writeln('#EXT-X-INDEPENDENT-SEGMENTS')
      ..writeln('#EXT-X-MAP:URI="init.mp4"');

    for (final g in hlsGroups) {
      final dur = g.durationSec > 0 ? g.durationSec : 1.0;
      sb
        ..writeln('#EXTINF:${dur.toStringAsFixed(3)},')
        ..writeln('seg_${g.index}.m4s');
    }
    sb.writeln('#EXT-X-ENDLIST');
    return sb.toString();
  }

  /// Streams a single HLS fMP4 segment group (`seg_<index>.m4s`), patching
  /// `mfhd.sequence_number` and `tfhd.track_ID` while preserving original
  /// `tfdt` timestamps.
  Stream<List<int>> openHlsSegment(int groupIndex) async* {
    if (groupIndex < 0 || groupIndex >= hlsGroups.length) return;
    final group = hlsGroups[groupIndex];
    yield* _streamSegmentsWithPrefetch(group.segments);
  }

  /// Groups video and audio `sidx` segments into HLS media segments aligned to
  /// each video keyframe segment boundary.
  static List<HlsSegmentGroup> buildHlsSegmentGroups(
    List<RemuxSegment> videoSegments,
    List<RemuxSegment> audioSegments,
  ) {
    final groups = <HlsSegmentGroup>[];
    var aIdx = 0;

    for (var i = 0; i < videoSegments.length; i++) {
      final vSeg = videoSegments[i];
      final isLast = i == videoSegments.length - 1;
      final nextVStart = isLast
          ? double.infinity
          : videoSegments[i + 1].startTimeSec;

      final segs = <RemuxSegment>[vSeg];
      var bytes = vSeg.size;

      while (aIdx < audioSegments.length &&
          audioSegments[aIdx].startTimeSec < nextVStart) {
        final aSeg = audioSegments[aIdx];
        segs.add(aSeg);
        bytes += aSeg.size;
        aIdx++;
      }

      groups.add(
        HlsSegmentGroup(
          index: i,
          startTimeSec: vSeg.startTimeSec,
          durationSec: vSeg.durationSec,
          segments: segs,
          totalBytes: bytes,
        ),
      );
    }

    return groups;
  }

  /// Streams the virtual merged fMP4 bytes in `[start, end]` (inclusive).
  Stream<List<int>> openRange(int start, int end) async* {
    if (start < 0 || end < start || start >= totalLength) {
      return;
    }
    final clampedEnd = end >= totalLength ? totalLength - 1 : end;
    var pos = start;

    // 1. Merged ftyp + moov header.
    if (pos < headerBytes.length) {
      final headerEnd =
          clampedEnd < headerBytes.length ? clampedEnd + 1 : headerBytes.length;
      yield Uint8List.sublistView(headerBytes, pos, headerEnd);
      pos = headerEnd;
    }

    if (pos > clampedEnd || segments.isEmpty) {
      return;
    }

    // 2. Fast sequential full-stream path with 2-segment concurrent prefetch
    // to eliminate CDN RTT gaps between interleaved video/audio fragments.
    if (pos == headerBytes.length && clampedEnd == totalLength - 1) {
      yield* _streamSegmentsWithPrefetch(segments);
      return;
    }

    // 3. Binary-search first segment overlapping `pos`.
    var segIdx = _findSegmentIndex(pos);
    while (segIdx < segments.length && pos <= clampedEnd) {
      final seg = segments[segIdx];
      final localStart = pos - seg.virtualStart;
      final localEnd =
          (clampedEnd < seg.virtualEnd ? clampedEnd : seg.virtualEnd) -
              seg.virtualStart;

      yield* _streamPatchedSegment(seg, localStart, localEnd);

      pos = seg.virtualStart + localEnd + 1;
      segIdx++;
    }
  }

  /// Streams [segs] sequentially while prefetching up to 2 upcoming segments
  /// concurrently so video and audio fragments download in parallel with zero
  /// inter-segment RTT stalls.
  Stream<List<int>> _streamSegmentsWithPrefetch(
    List<RemuxSegment> segs, {
    int Function(int index)? seqNumOf,
    int Function(RemuxSegment seg)? tfdtSubtractOf,
  }) async* {
    if (segs.isEmpty) return;
    const prefetchDepth = 2;
    final inFlight = <int, Future<Uint8List>>{};

    void schedule(int index) {
      if (index >= segs.length || inFlight.containsKey(index)) return;
      final seg = segs[index];
      final seq = seqNumOf != null ? seqNumOf(index) : seg.sequenceNumber;
      final sub = tfdtSubtractOf != null ? tfdtSubtractOf(seg) : 0;
      inFlight[index] = _fetchAndPatchSegment(
        seg,
        sequenceNumber: seq,
        tfdtSubtractTicks: sub,
      );
    }

    for (var i = 0; i < prefetchDepth && i < segs.length; i++) {
      schedule(i);
    }

    for (var i = 0; i < segs.length; i++) {
      schedule(i + prefetchDepth - 1);
      final bytes = await inFlight.remove(i)!;
      schedule(i + prefetchDepth);
      yield bytes;
    }
  }

  Future<Uint8List> _fetchAndPatchSegment(
    RemuxSegment seg, {
    required int sequenceNumber,
    int tfdtSubtractTicks = 0,
  }) async {
    final bytes = await _fetchBytesWithFailover(
      isAudio: seg.isAudio,
      start: seg.srcOffset,
      end: seg.srcOffset + seg.size - 1,
    );
    patchAllMoofsInBuffer(
      bytes,
      startSequenceNumber: sequenceNumber,
      trackId: seg.isAudio ? 2 : 1,
      tfdtSubtractTicks: tfdtSubtractTicks,
    );
    return bytes;
  }

  int _findSegmentIndex(int virtualOffset) {
    var lo = 0;
    var hi = segments.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final seg = segments[mid];
      if (virtualOffset < seg.virtualStart) {
        hi = mid - 1;
      } else if (virtualOffset > seg.virtualEnd) {
        lo = mid + 1;
      } else {
        return mid;
      }
    }
    return lo;
  }

  /// Streams `[localStart, localEnd]` (inclusive) from a single segment,
  /// patching `mfhd.sequence_number`, `tfhd.track_ID`, and optionally
  /// `tfdt.baseMediaDecodeTime` inside `moof` boxes without changing box sizes.
  Stream<List<int>> _streamPatchedSegment(
    RemuxSegment seg,
    int localStart,
    int localEnd, {
    int? overrideSeqNum,
    int tfdtSubtractTicks = 0,
  }) async* {
    final targetTrackId = seg.isAudio ? 2 : 1;
    final seqNum = overrideSeqNum ?? seg.sequenceNumber;

    // Fast path: most requests start at offset 0 of a segment (sequential stream).
    if (localStart == 0) {
      final response = await _openUpstreamRangeWithFailover(
        isAudio: seg.isAudio,
        rangeStart: seg.srcOffset,
        rangeEnd: seg.srcOffset + localEnd,
      );

      final headerBuf = BytesBuilder(copy: false);
      int? moofSize;
      var moofPatched = false;

      await for (final chunk in response) {
        if (chunk.isEmpty) continue;

        if (!moofPatched) {
          headerBuf.add(chunk);
          if (moofSize == null && headerBuf.length >= 8) {
            final probe = headerBuf.toBytes();
            final box = _readBoxHeader(probe, 0, probe.length);
            if (box != null && box.type == 'moof' && box.size >= 8) {
              moofSize = box.size;
            } else {
              moofPatched = true;
              yield probe;
              headerBuf.clear();
              continue;
            }
          }

          if (moofSize != null && headerBuf.length >= moofSize) {
            final buffered = headerBuf.toBytes();
            headerBuf.clear();

            final moofBytes = Uint8List.fromList(buffered.sublist(0, moofSize));
            patchMoofBox(
              moofBytes,
              sequenceNumber: seqNum,
              trackId: targetTrackId,
              tfdtSubtractTicks: tfdtSubtractTicks,
            );
            yield moofBytes;
            moofPatched = true;

            if (buffered.length > moofSize) {
              yield Uint8List.sublistView(buffered, moofSize);
            }
          }
        } else {
          yield chunk;
        }
      }

      if (!moofPatched && headerBuf.length > 0) {
        final partial = headerBuf.toBytes();
        if (moofSize != null && moofSize > partial.length) {
          final fullMoof = await _fetchBytesWithFailover(
            isAudio: seg.isAudio,
            start: seg.srcOffset,
            end: seg.srcOffset + moofSize - 1,
          );
          patchMoofBox(
            fullMoof,
            sequenceNumber: seqNum,
            trackId: targetTrackId,
            tfdtSubtractTicks: tfdtSubtractTicks,
          );
          yield Uint8List.sublistView(fullMoof, 0, partial.length);
        } else {
          yield partial;
        }
      }
      return;
    }

    // Random-access path (`localStart > 0`).
    final probe = await _fetchBytesWithFailover(
      isAudio: seg.isAudio,
      start: seg.srcOffset,
      end: seg.srcOffset + 7,
    );
    final box = _readBoxHeader(probe, 0, probe.length);
    final moofSize =
        (box != null && box.type == 'moof' && box.size >= 8) ? box.size : 0;

    var cursor = localStart;
    if (cursor < moofSize) {
      final fullMoof = await _fetchBytesWithFailover(
        isAudio: seg.isAudio,
        start: seg.srcOffset,
        end: seg.srcOffset + moofSize - 1,
      );
      patchMoofBox(
        fullMoof,
        sequenceNumber: seqNum,
        trackId: targetTrackId,
        tfdtSubtractTicks: tfdtSubtractTicks,
      );
      final sliceEnd = localEnd < moofSize ? localEnd + 1 : moofSize;
      yield Uint8List.sublistView(fullMoof, cursor, sliceEnd);
      cursor = sliceEnd;
    }

    if (cursor <= localEnd) {
      final response = await _openUpstreamRangeWithFailover(
        isAudio: seg.isAudio,
        rangeStart: seg.srcOffset + cursor,
        rangeEnd: seg.srcOffset + localEnd,
      );
      await for (final chunk in response) {
        if (chunk.isNotEmpty) {
          yield chunk;
        }
      }
    }
  }

  Future<HttpClientResponse> _openUpstreamRangeWithFailover({
    required bool isAudio,
    required int rangeStart,
    required int rangeEnd,
  }) async {
    final urls = isAudio ? audioUrls : videoUrls;
    final startIdx = isAudio ? _audioUrlIndex : _videoUrlIndex;
    Object? lastError;

    for (var attempt = 0; attempt < urls.length; attempt++) {
      final idx = (startIdx + attempt) % urls.length;
      final url = urls[idx];
      try {
        final response = await _openUpstreamRange(url, rangeStart, rangeEnd);
        if (isAudio) {
          _audioUrlIndex = idx;
        } else {
          _videoUrlIndex = idx;
        }
        return response;
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError!;
  }

  Future<Uint8List> _fetchBytesWithFailover({
    required bool isAudio,
    required int start,
    required int end,
  }) async {
    final response = await _openUpstreamRangeWithFailover(
      isAudio: isAudio,
      rangeStart: start,
      rangeEnd: end,
    );
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<HttpClientResponse> _openUpstreamRange(
    String url,
    int rangeStart,
    int rangeEnd,
  ) async {
    final request = await _httpClient.getUrl(Uri.parse(url));
    headers.forEach(request.headers.set);
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-$rangeEnd');
    final response = await request.close();
    if (response.statusCode != HttpStatus.partialContent &&
        response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw HttpException(
        'Upstream returned HTTP ${response.statusCode}',
        uri: Uri.parse(url),
      );
    }
    return response;
  }

  // ---------------------------------------------------------------------------
  // Static ISO BMFF parsing & box manipulation helpers (public for unit tests)
  // ---------------------------------------------------------------------------

  static Future<(Uint8List, int)> _fetchTrackPrefixWithFailover(
    HttpClient client,
    List<String> urls,
    Map? segmentBase,
    Map<String, String> headers,
  ) async {
    Object? lastError;
    for (var i = 0; i < urls.length; i++) {
      try {
        final data = await _fetchTrackPrefix(
          client,
          urls[i],
          segmentBase,
          headers,
        );
        return (data, i);
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError!;
  }

  static Future<Uint8List> _fetchTrackPrefix(
    HttpClient client,
    String url,
    Map? segmentBase,
    Map<String, String> headers,
  ) async {
    final hintedEnd = _parseSegmentBaseEnd(segmentBase);
    if (hintedEnd != null && hintedEnd > 0) {
      return _fetchBytes(client, url, 0, hintedEnd, headers);
    }

    var data = await _fetchBytes(client, url, 0, 65535, headers);
    final boxes = parseTopLevelBoxes(data);
    final sidx = _findBox(boxes, 'sidx');
    if (sidx != null && sidx.end > data.length) {
      final rest = await _fetchBytes(
        client,
        url,
        data.length,
        sidx.end - 1,
        headers,
      );
      final combined = Uint8List(sidx.end)
        ..setRange(0, data.length, data)
        ..setRange(data.length, sidx.end, rest);
      data = combined;
    }
    return data;
  }

  static int? _parseSegmentBaseEnd(Map? segmentBase) {
    if (segmentBase == null) return null;
    final indexRange =
        (segmentBase['indexRange'] ?? segmentBase['index_range']) as String?;
    if (indexRange != null && indexRange.contains('-')) {
      final parts = indexRange.split('-');
      final end = int.tryParse(parts.last.trim());
      if (end != null && end > 0) return end;
    }
    return null;
  }

  static Future<Uint8List> _fetchBytes(
    HttpClient client,
    String url,
    int start,
    int end,
    Map<String, String> headers,
  ) async {
    final request = await client.getUrl(Uri.parse(url));
    headers.forEach(request.headers.set);
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    final response = await request.close();
    if (response.statusCode != HttpStatus.partialContent &&
        response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw HttpException(
        'Failed to fetch prefix (HTTP ${response.statusCode})',
        uri: Uri.parse(url),
      );
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// Merges the `ftyp` and `moov` boxes from a video fMP4 prefix and an audio
  /// fMP4 prefix into a single dual-track `ftyp + moov` header (video = track 1,
  /// audio = track 2), patching `mvhd` and `tkhd` durations when [durationSec]
  /// is known so TV receivers display an accurate, stable total duration.
  static Uint8List buildMergedHeader(
    Uint8List videoPrefix,
    Uint8List audioPrefix, {
    double? durationSec,
  }) {
    final vBoxes = parseTopLevelBoxes(videoPrefix);
    final aBoxes = parseTopLevelBoxes(audioPrefix);

    final ftypBox = _findBox(vBoxes, 'ftyp');
    final vMoovBox = _findBox(vBoxes, 'moov');
    final aMoovBox = _findBox(aBoxes, 'moov');
    if (ftypBox == null || vMoovBox == null || aMoovBox == null) {
      throw const FormatException('Missing ftyp or moov box in DASH init');
    }

    final ftypBytes = _sliceBox(videoPrefix, ftypBox);
    final vChildren = parseChildBoxes(videoPrefix, vMoovBox);
    final aChildren = parseChildBoxes(audioPrefix, aMoovBox);

    final mvhdBox = _findBox(vChildren, 'mvhd');
    final vTrakBox = _findBox(vChildren, 'trak');
    final aTrakBox = _findBox(aChildren, 'trak');
    final vMvexBox = _findBox(vChildren, 'mvex');
    final aMvexBox = _findBox(aChildren, 'mvex');

    if (mvhdBox == null || vTrakBox == null || aTrakBox == null) {
      throw const FormatException('Missing mvhd or trak box in moov');
    }

    final mvhdBytes = _sliceBox(videoPrefix, mvhdBox);
    final mvhdTimescale = _readMvhdTimescale(mvhdBytes);
    final movieDurationTicks = (durationSec != null &&
            durationSec > 0 &&
            mvhdTimescale > 0)
        ? (durationSec * mvhdTimescale).round()
        : null;
    _patchMvhd(mvhdBytes, nextTrackId: 3, durationTicks: movieDurationTicks);

    final vTrakBytes = _sliceBox(videoPrefix, vTrakBox);
    _patchTrak(vTrakBytes, trackId: 1, durationTicks: movieDurationTicks);

    final aTrakBytes = _sliceBox(audioPrefix, aTrakBox);
    _patchTrak(aTrakBytes, trackId: 2, durationTicks: movieDurationTicks);

    // Build merged mvex box.
    final mvexPayload = BytesBuilder(copy: false);
    if (vMvexBox != null) {
      final vMvexChildren = parseChildBoxes(videoPrefix, vMvexBox);
      final mehdBox = _findBox(vMvexChildren, 'mehd');
      if (mehdBox != null) {
        final mehdBytes = _sliceBox(videoPrefix, mehdBox);
        if (movieDurationTicks != null) {
          _patchMehdDuration(mehdBytes, movieDurationTicks);
        }
        mvexPayload.add(mehdBytes);
      } else if (movieDurationTicks != null) {
        mvexPayload.add(_buildMehd(movieDurationTicks));
      }
      final vTrexBox = _findBox(vMvexChildren, 'trex');
      if (vTrexBox != null) {
        final vTrexBytes = _sliceBox(videoPrefix, vTrexBox);
        _patchTrexTrackId(vTrexBytes, 1);
        mvexPayload.add(vTrexBytes);
      } else {
        mvexPayload.add(_buildDefaultTrex(1));
      }
    } else {
      if (movieDurationTicks != null) {
        mvexPayload.add(_buildMehd(movieDurationTicks));
      }
      mvexPayload.add(_buildDefaultTrex(1));
    }

    if (aMvexBox != null) {
      final aMvexChildren = parseChildBoxes(audioPrefix, aMvexBox);
      final aTrexBox = _findBox(aMvexChildren, 'trex');
      if (aTrexBox != null) {
        final aTrexBytes = _sliceBox(audioPrefix, aTrexBox);
        _patchTrexTrackId(aTrexBytes, 2);
        mvexPayload.add(aTrexBytes);
      } else {
        mvexPayload.add(_buildDefaultTrex(2));
      }
    } else {
      mvexPayload.add(_buildDefaultTrex(2));
    }

    final mvexBoxBytes = _wrapBox('mvex', mvexPayload.takeBytes());

    final moovPayload = BytesBuilder(copy: false)
      ..add(mvhdBytes)
      ..add(vTrakBytes)
      ..add(aTrakBytes)
      ..add(mvexBoxBytes);
    final moovBoxBytes = _wrapBox('moov', moovPayload.takeBytes());

    final result = BytesBuilder(copy: false)
      ..add(ftypBytes)
      ..add(moovBoxBytes);
    return result.takeBytes();
  }

  /// Parses `sidx` (Segment Index) box from [prefix] into a list of
  /// [RemuxSegment] entries with exact byte offsets, durations, and timestamps.
  static List<RemuxSegment> parseSidxSegments(
    Uint8List prefix, {
    required bool isAudio,
  }) {
    final boxes = parseTopLevelBoxes(prefix);
    final sidx = _findBox(boxes, 'sidx');
    if (sidx == null || sidx.end > prefix.length) {
      return const [];
    }

    final bd = ByteData.sublistView(prefix, sidx.start, sidx.end);
    var pos = sidx.headerSize;
    if (pos + 12 > bd.lengthInBytes) return const [];

    final version = bd.getUint8(pos);
    pos += 4; // version(1) + flags(3)
    pos += 4; // reference_ID(4)
    final timescale = bd.getUint32(pos);
    pos += 4;
    if (timescale == 0) return const [];

    int earliestPresentationTime;
    int firstOffset;
    if (version == 0) {
      if (pos + 8 > bd.lengthInBytes) return const [];
      earliestPresentationTime = bd.getUint32(pos);
      pos += 4;
      firstOffset = bd.getUint32(pos);
      pos += 4;
    } else {
      if (pos + 16 > bd.lengthInBytes) return const [];
      earliestPresentationTime = _readUint64(bd, pos);
      pos += 8;
      firstOffset = _readUint64(bd, pos);
      pos += 8;
    }

    if (pos + 4 > bd.lengthInBytes) return const [];
    pos += 2; // reserved(2)
    final referenceCount = bd.getUint16(pos);
    pos += 2;

    var currentOffset = sidx.end + firstOffset;
    var currentTimeTicks = earliestPresentationTime;
    final segments = <RemuxSegment>[];

    for (var i = 0; i < referenceCount; i++) {
      if (pos + 12 > bd.lengthInBytes) break;
      final field0 = bd.getUint32(pos);
      final referencedSize = field0 & 0x7FFFFFFF;
      final subsegmentDuration = bd.getUint32(pos + 4);
      pos += 12;

      segments.add(
        RemuxSegment(
          isAudio: isAudio,
          srcOffset: currentOffset,
          size: referencedSize,
          startTimeSec: currentTimeTicks / timescale,
          durationSec: subsegmentDuration / timescale,
          startTimeTicks: currentTimeTicks,
          timescale: timescale,
        ),
      );
      currentOffset += referencedSize;
      currentTimeTicks += subsegmentDuration;
    }

    return segments;
  }

  /// Patches every `moof` box in [buffer] (handles segments that contain
  /// multiple `moof+mdat` pairs) without altering box sizes.
  static void patchAllMoofsInBuffer(
    Uint8List buffer, {
    required int startSequenceNumber,
    required int trackId,
    int tfdtSubtractTicks = 0,
  }) {
    final boxes = parseTopLevelBoxes(buffer);
    var seq = startSequenceNumber;
    for (final box in boxes) {
      if (box.type == 'moof' && box.end <= buffer.length) {
        patchMoofBox(
          Uint8List.sublistView(buffer, box.start, box.end),
          sequenceNumber: seq++,
          trackId: trackId,
          tfdtSubtractTicks: tfdtSubtractTicks,
        );
      }
    }
  }

  /// Patches `mfhd.sequence_number`, `traf -> tfhd.track_ID`, and optionally
  /// `traf -> tfdt.baseMediaDecodeTime` (subtracting [tfdtSubtractTicks])
  /// in-place inside a `moof` box buffer without altering its byte length.
  static void patchMoofBox(
    Uint8List moofBytes, {
    required int sequenceNumber,
    required int trackId,
    int tfdtSubtractTicks = 0,
  }) {
    final moofHeader = _readBoxHeader(moofBytes, 0, moofBytes.length);
    if (moofHeader == null || moofHeader.type != 'moof') return;

    final children = parseBoxesInRange(
      moofBytes,
      moofHeader.bodyStart,
      moofHeader.end <= moofBytes.length ? moofHeader.end : moofBytes.length,
    );

    final bd = ByteData.sublistView(moofBytes);
    for (final child in children) {
      if (child.type == 'mfhd' && child.bodySize >= 8) {
        bd.setUint32(child.bodyStart + 4, sequenceNumber);
      } else if (child.type == 'traf') {
        final trafChildren = parseBoxesInRange(
          moofBytes,
          child.bodyStart,
          child.end <= moofBytes.length ? child.end : moofBytes.length,
        );
        for (final tc in trafChildren) {
          if (tc.type == 'tfhd' && tc.bodySize >= 8) {
            bd.setUint32(tc.bodyStart + 4, trackId);
          } else if (tc.type == 'tfdt' && tfdtSubtractTicks > 0) {
            final version = moofBytes[tc.bodyStart];
            if (version == 0 && tc.bodySize >= 8) {
              final oldVal = bd.getUint32(tc.bodyStart + 4);
              final newVal =
                  oldVal > tfdtSubtractTicks ? oldVal - tfdtSubtractTicks : 0;
              bd.setUint32(tc.bodyStart + 4, newVal);
            } else if (version == 1 && tc.bodySize >= 12) {
              final oldVal = _readUint64(bd, tc.bodyStart + 4);
              final newVal =
                  oldVal > tfdtSubtractTicks ? oldVal - tfdtSubtractTicks : 0;
              _writeUint64(bd, tc.bodyStart + 4, newVal);
            }
          }
        }
      }
    }
  }

  static List<Mp4Box> parseTopLevelBoxes(Uint8List data) =>
      parseBoxesInRange(data, 0, data.length);

  static List<Mp4Box> parseChildBoxes(Uint8List data, Mp4Box parent) =>
      parseBoxesInRange(
        data,
        parent.bodyStart,
        parent.end <= data.length ? parent.end : data.length,
      );

  static List<Mp4Box> parseBoxesInRange(Uint8List data, int start, int end) {
    final boxes = <Mp4Box>[];
    var pos = start;
    while (pos + 8 <= end) {
      final box = _readBoxHeader(data, pos, end);
      if (box == null || box.size < box.headerSize) break;
      boxes.add(box);
      if (box.end <= pos || box.end > end) break;
      pos = box.end;
    }
    return boxes;
  }

  static Mp4Box? _readBoxHeader(Uint8List data, int offset, int limit) {
    if (offset + 8 > limit) return null;
    final bd = ByteData.sublistView(data);
    var size = bd.getUint32(offset);
    final type = String.fromCharCodes(data.sublist(offset + 4, offset + 8));
    var headerSize = 8;

    if (size == 1) {
      if (offset + 16 > limit) return null;
      size = _readUint64(bd, offset + 8);
      headerSize = 16;
    } else if (size == 0) {
      size = limit - offset;
    }

    return Mp4Box(
      type: type,
      start: offset,
      headerSize: headerSize,
      size: size,
    );
  }

  static Mp4Box? _findBox(List<Mp4Box> boxes, String type) {
    for (final b in boxes) {
      if (b.type == type) return b;
    }
    return null;
  }

  static Uint8List _sliceBox(Uint8List data, Mp4Box box) =>
      Uint8List.fromList(data.sublist(box.start, box.end));

  static Uint8List _wrapBox(String type, Uint8List payload) {
    final totalSize = 8 + payload.length;
    final out = Uint8List(totalSize);
    ByteData.sublistView(out).setUint32(0, totalSize);
    for (var i = 0; i < 4; i++) {
      out[4 + i] = type.codeUnitAt(i);
    }
    out.setRange(8, totalSize, payload);
    return out;
  }

  static int _readMvhdTimescale(Uint8List mvhdBytes) {
    final box = _readBoxHeader(mvhdBytes, 0, mvhdBytes.length);
    if (box == null || box.bodySize < 20) return 0;
    final version = mvhdBytes[box.bodyStart];
    final timescaleOffset =
        version == 1 ? box.bodyStart + 4 + 8 + 8 : box.bodyStart + 4 + 4 + 4;
    if (timescaleOffset + 4 > mvhdBytes.length) return 0;
    return ByteData.sublistView(mvhdBytes).getUint32(timescaleOffset);
  }

  static void _patchMvhd(
    Uint8List mvhdBytes, {
    required int nextTrackId,
    int? durationTicks,
  }) {
    final box = _readBoxHeader(mvhdBytes, 0, mvhdBytes.length);
    if (box == null || box.bodySize < 20) return;
    final version = mvhdBytes[box.bodyStart];
    final bd = ByteData.sublistView(mvhdBytes);

    if (durationTicks != null && durationTicks > 0) {
      if (version == 1) {
        final durOff = box.bodyStart + 4 + 8 + 8 + 4;
        if (durOff + 8 <= mvhdBytes.length) {
          _writeUint64(bd, durOff, durationTicks);
        }
      } else {
        final durOff = box.bodyStart + 4 + 4 + 4 + 4;
        if (durOff + 4 <= mvhdBytes.length) {
          bd.setUint32(
            durOff,
            durationTicks > 0xFFFFFFFF ? 0xFFFFFFFF : durationTicks,
          );
        }
      }
    }

    final nextTrackOffset = version == 1
        ? box.bodyStart + 4 + 8 + 8 + 4 + 8 + 4 + 2 + 10 + 36 + 24
        : box.bodyStart + 4 + 4 + 4 + 4 + 4 + 4 + 2 + 10 + 36 + 24;
    if (nextTrackOffset + 4 <= mvhdBytes.length) {
      bd.setUint32(nextTrackOffset, nextTrackId);
    }
  }

  static void _patchTrak(
    Uint8List trakBytes, {
    required int trackId,
    int? durationTicks,
  }) {
    final trakBox = _readBoxHeader(trakBytes, 0, trakBytes.length);
    if (trakBox == null) return;
    final children = parseChildBoxes(trakBytes, trakBox);
    final tkhd = _findBox(children, 'tkhd');
    if (tkhd == null || tkhd.bodySize < 24) return;

    final version = trakBytes[tkhd.bodyStart];
    final bd = ByteData.sublistView(trakBytes);

    final trackIdOffset = version == 1
        ? tkhd.bodyStart + 4 + 8 + 8
        : tkhd.bodyStart + 4 + 4 + 4;
    if (trackIdOffset + 4 <= tkhd.end) {
      bd.setUint32(trackIdOffset, trackId);
    }

    if (durationTicks != null && durationTicks > 0) {
      if (version == 1) {
        // creation(8)+mod(8)+trackId(4)+reserved(4) -> duration(8)
        final durOff = tkhd.bodyStart + 4 + 8 + 8 + 4 + 4;
        if (durOff + 8 <= tkhd.end) {
          _writeUint64(bd, durOff, durationTicks);
        }
      } else {
        // creation(4)+mod(4)+trackId(4)+reserved(4) -> duration(4)
        final durOff = tkhd.bodyStart + 4 + 4 + 4 + 4 + 4;
        if (durOff + 4 <= tkhd.end) {
          bd.setUint32(
            durOff,
            durationTicks > 0xFFFFFFFF ? 0xFFFFFFFF : durationTicks,
          );
        }
      }
    }
  }

  static void _patchMehdDuration(Uint8List mehdBytes, int durationTicks) {
    final box = _readBoxHeader(mehdBytes, 0, mehdBytes.length);
    if (box == null || box.bodySize < 8) return;
    final version = mehdBytes[box.bodyStart];
    final bd = ByteData.sublistView(mehdBytes);
    if (version == 1 && box.bodySize >= 12) {
      _writeUint64(bd, box.bodyStart + 4, durationTicks);
    } else if (version == 0 && box.bodySize >= 8) {
      bd.setUint32(
        box.bodyStart + 4,
        durationTicks > 0xFFFFFFFF ? 0xFFFFFFFF : durationTicks,
      );
    }
  }

  static Uint8List _buildMehd(int durationTicks) {
    final payload = Uint8List(8);
    ByteData.sublistView(payload).setUint32(
      4,
      durationTicks > 0xFFFFFFFF ? 0xFFFFFFFF : durationTicks,
    );
    return _wrapBox('mehd', payload);
  }

  static void _patchTrexTrackId(Uint8List trexBytes, int trackId) {
    final box = _readBoxHeader(trexBytes, 0, trexBytes.length);
    if (box == null || box.bodySize < 8) return;
    ByteData.sublistView(trexBytes).setUint32(box.bodyStart + 4, trackId);
  }

  static Uint8List _buildDefaultTrex(int trackId) {
    final payload = Uint8List(24);
    ByteData.sublistView(payload)
      ..setUint32(4, trackId) // track_ID
      ..setUint32(8, 1); // default_sample_description_index
    return _wrapBox('trex', payload);
  }

  static int _readUint64(ByteData bd, int offset) {
    final high = bd.getUint32(offset);
    final low = bd.getUint32(offset + 4);
    return (high * 0x100000000) + low;
  }

  static void _writeUint64(ByteData bd, int offset, int value) {
    final high = (value ~/ 0x100000000) & 0xFFFFFFFF;
    final low = value & 0xFFFFFFFF;
    bd
      ..setUint32(offset, high)
      ..setUint32(offset + 4, low);
  }
}
