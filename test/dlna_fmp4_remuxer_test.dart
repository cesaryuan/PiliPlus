import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/utils/dlna_fmp4_remuxer.dart';
import 'package:PiliPlus/utils/dlna_proxy_server.dart';
import 'package:PiliPlus/utils/dlna_utils.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _box(String type, List<int> payload) {
  final size = 8 + payload.length;
  final out = Uint8List(size);
  ByteData.sublistView(out).setUint32(0, size);
  for (var i = 0; i < 4; i++) {
    out[4 + i] = type.codeUnitAt(i);
  }
  out.setRange(8, size, payload);
  return out;
}

Uint8List _buildMvhdV0({int nextTrackId = 2, int duration = 0}) {
  final payload = Uint8List(100);
  ByteData.sublistView(payload)
    ..setUint32(12, 1000) // timescale
    ..setUint32(16, duration) // duration
    ..setUint32(96, nextTrackId); // next_track_ID
  return _box('mvhd', payload);
}

Uint8List _buildTrakV0({required int trackId, int duration = 0}) {
  final tkhdPayload = Uint8List(84);
  ByteData.sublistView(tkhdPayload)
    ..setUint32(12, trackId)
    ..setUint32(20, duration);
  final tkhd = _box('tkhd', tkhdPayload);
  return _box('trak', tkhd);
}

Uint8List _buildTrex({required int trackId}) {
  final payload = Uint8List(24);
  ByteData.sublistView(payload)
    ..setUint32(4, trackId)
    ..setUint32(8, 1);
  return _box('trex', payload);
}

Uint8List _buildMoofMdat({
  required int seqNum,
  required int trackId,
  required int baseDecodeTime,
  required List<int> mdatPayload,
}) {
  final mfhdPayload = Uint8List(8);
  ByteData.sublistView(mfhdPayload).setUint32(4, seqNum);
  final mfhd = _box('mfhd', mfhdPayload);

  final tfhdPayload = Uint8List(8);
  ByteData.sublistView(tfhdPayload)
    ..setUint32(0, 0x00020000) // version=0, flags=default-base-is-moof
    ..setUint32(4, trackId);
  final tfhd = _box('tfhd', tfhdPayload);

  final tfdtPayload = Uint8List(8);
  ByteData.sublistView(tfdtPayload)
    ..setUint32(0, 0) // version=0
    ..setUint32(4, baseDecodeTime);
  final tfdt = _box('tfdt', tfdtPayload);

  final traf = _box('traf', [...tfhd, ...tfdt]);
  final moof = _box('moof', [...mfhd, ...traf]);
  final mdat = _box('mdat', mdatPayload);
  return Uint8List.fromList([...moof, ...mdat]);
}

Uint8List _buildSyntheticFmp4({
  required int trackId,
  required List<(int durationMs, List<int> payload)> fragments,
}) {
  final ftyp = _box('ftyp', 'iso5\x00\x00\x00\x01iso5dash'.codeUnits);
  final moov = _box('moov', [
    ..._buildMvhdV0(nextTrackId: 2, duration: 0),
    ..._buildTrakV0(trackId: trackId, duration: 0),
    ..._box('mvex', _buildTrex(trackId: trackId)),
  ]);

  final fragBytes = <Uint8List>[];
  var currentMs = 0;
  for (var i = 0; i < fragments.length; i++) {
    fragBytes.add(
      _buildMoofMdat(
        seqNum: i + 1,
        trackId: trackId,
        baseDecodeTime: currentMs,
        mdatPayload: fragments[i].$2,
      ),
    );
    currentMs += fragments[i].$1;
  }

  // Build sidx v0
  final sidxPayload = BytesBuilder();
  final header = Uint8List(24);
  ByteData.sublistView(header)
    ..setUint32(0, 0) // version=0, flags=0
    ..setUint32(4, trackId) // reference_ID
    ..setUint32(8, 1000) // timescale = 1000
    ..setUint32(12, 0) // earliest_presentation_time
    ..setUint32(16, 0) // first_offset
    ..setUint16(20, 0) // reserved
    ..setUint16(22, fragments.length);
  sidxPayload.add(header);

  for (var i = 0; i < fragments.length; i++) {
    final entry = Uint8List(12);
    ByteData.sublistView(entry)
      ..setUint32(0, fragBytes[i].length)
      ..setUint32(4, fragments[i].$1)
      ..setUint32(8, 0x90000000);
    sidxPayload.add(entry);
  }
  final sidx = _box('sidx', sidxPayload.takeBytes());

  final full = BytesBuilder()
    ..add(ftyp)
    ..add(moov)
    ..add(sidx);
  for (final f in fragBytes) {
    full.add(f);
  }
  return full.takeBytes();
}

void main() {
  test('buildMergedHeader merges video/audio tracks and patches mvhd/tkhd duration', () {
    final videoFile = _buildSyntheticFmp4(
      trackId: 1,
      fragments: [
        (2000, [1, 2, 3, 4]),
      ],
    );
    final audioFile = _buildSyntheticFmp4(
      trackId: 1,
      fragments: [
        (2000, [9, 8, 7]),
      ],
    );

    final merged = DlnaFmp4Remuxer.buildMergedHeader(
      videoFile,
      audioFile,
      durationSec: 120.5,
    );
    final top = DlnaFmp4Remuxer.parseTopLevelBoxes(merged);
    expect(top.map((b) => b.type), ['ftyp', 'moov']);

    final moovChildren = DlnaFmp4Remuxer.parseChildBoxes(merged, top[1]);
    expect(moovChildren.map((b) => b.type), ['mvhd', 'trak', 'trak', 'mvex']);

    final mvhd = moovChildren[0];
    expect(ByteData.sublistView(merged).getUint32(mvhd.bodyStart + 16), 120500);
    expect(ByteData.sublistView(merged).getUint32(mvhd.bodyStart + 96), 3);

    final vTrakChildren = DlnaFmp4Remuxer.parseChildBoxes(
      merged,
      moovChildren[1],
    );
    final aTrakChildren = DlnaFmp4Remuxer.parseChildBoxes(
      merged,
      moovChildren[2],
    );
    expect(
      ByteData.sublistView(merged).getUint32(vTrakChildren[0].bodyStart + 12),
      1,
    );
    expect(
      ByteData.sublistView(merged).getUint32(vTrakChildren[0].bodyStart + 20),
      120500,
    );
    expect(
      ByteData.sublistView(merged).getUint32(aTrakChildren[0].bodyStart + 12),
      2,
    );
    expect(
      ByteData.sublistView(merged).getUint32(aTrakChildren[0].bodyStart + 20),
      120500,
    );

    final mvexChildren = DlnaFmp4Remuxer.parseChildBoxes(
      merged,
      moovChildren[3],
    );
    expect(mvexChildren.map((b) => b.type), ['mehd', 'trex', 'trex']);
    expect(
      ByteData.sublistView(merged).getUint32(mvexChildren[0].bodyStart + 4),
      120500,
    );
    expect(
      ByteData.sublistView(merged).getUint32(mvexChildren[1].bodyStart + 4),
      1,
    );
    expect(
      ByteData.sublistView(merged).getUint32(mvexChildren[2].bodyStart + 4),
      2,
    );
  });

  test('parseByteRange handles standard, open-ended, suffix, and invalid ranges', () {
    expect(DlnaProxyServer.parseByteRange('bytes=0-99', 1000), (0, 99));
    expect(DlnaProxyServer.parseByteRange('bytes=500-', 1000), (500, 999));
    expect(DlnaProxyServer.parseByteRange('bytes=-100', 1000), (900, 999));
    expect(DlnaProxyServer.parseByteRange('bytes=900-5000', 1000), (900, 999));
    expect(DlnaProxyServer.parseByteRange('bytes=1000-', 1000), isNull);
    expect(DlnaProxyServer.parseByteRange('bytes=200-100', 1000), isNull);
  });

  test('DLNA XML and time helpers parse and format accurately', () {
    const xml = '''
<s:Envelope><s:Body><u:GetPositionInfoResponse>
  <TrackDuration>00:12:34</TrackDuration>
  <RelTime>00:01:05</RelTime>
</u:GetPositionInfoResponse></s:Body></s:Envelope>''';
    expect(extractDlnaXmlTag(xml, 'RelTime'), '00:01:05');
    expect(extractDlnaXmlTag(xml, 'TrackDuration'), '00:12:34');
    expect(parseDlnaTimeToSec('00:01:05'), 65.0);
    expect(parseDlnaTimeToSec('01:02:03.5'), 3723.5);
    expect(formatDlnaTime(3723), '01:02:03');
    expect(formatDisplayTime(65), '01:05');
    expect(formatDisplayTime(3723), '1:02:03');
  });

  test('DlnaFmp4Remuxer supports time-seek tfdt shifting and HLS VOD playlist', () async {
    final videoFile = _buildSyntheticFmp4(
      trackId: 1,
      fragments: [
        (2000, List.generate(32, (i) => 0x10 + i)),
        (2000, List.generate(40, (i) => 0x20 + i)),
        (2000, List.generate(36, (i) => 0x30 + i)),
      ],
    );
    final audioFile = _buildSyntheticFmp4(
      trackId: 1,
      fragments: [
        (2000, List.generate(24, (i) => 0xA0 + i)),
        (2000, List.generate(28, (i) => 0xB0 + i)),
        (2000, List.generate(26, (i) => 0xC0 + i)),
      ],
    );

    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final data = req.uri.path == '/video.m4s' ? videoFile : audioFile;
      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
      final parsed = rangeHeader != null
          ? DlnaProxyServer.parseByteRange(rangeHeader, data.length)
          : (0, data.length - 1);
      final (start, end) = parsed!;
      req.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentLengthHeader, '${end - start + 1}')
        ..add(data.sublist(start, end + 1));
      await req.response.close();
    });

    try {
      final base = 'http://127.0.0.1:${upstream.port}';
      final remuxer = await DlnaFmp4Remuxer.create(
        videoUrl: '$base/video.m4s',
        audioUrl: '$base/audio.m4s',
      );
      try {
        expect(remuxer.totalDurationSec, closeTo(6.0, 0.001));

        // Verify HLS VOD playlist
        final m3u8 = remuxer.buildHlsPlaylist();
        expect(m3u8, contains('#EXT-X-VERSION:7'));
        expect(m3u8, contains('#EXT-X-PLAYLIST-TYPE:VOD'));
        expect(m3u8, contains('#EXT-X-MAP:URI="init.mp4"'));
        expect(m3u8, contains('seg_0.m4s'));
        expect(m3u8, contains('seg_2.m4s'));
        expect(m3u8, contains('#EXT-X-ENDLIST'));

        // Verify time-seek to 2.5s aligns to 2.0s and shifts tfdt to 0
        final plan = remuxer.planStreamFromTime(2.5);
        expect(plan.actualStartSec, closeTo(2.0, 0.001));

        final builder = BytesBuilder();
        await for (final chunk in plan.stream) {
          builder.add(chunk);
        }
        final seekBytes = builder.takeBytes();
        expect(seekBytes.length, plan.contentLength);

        final boxes = DlnaFmp4Remuxer.parseTopLevelBoxes(seekBytes);
        // ftyp, moov, plus 4 remaining fragments (v1, a1, v2, a2) -> 2 + 8 = 10 boxes
        expect(boxes.length, 10);
        // First emitted video moof should have seq=1, trackId=1, tfdt=0
        final firstMoof = boxes[2];
        final moofChildren = DlnaFmp4Remuxer.parseChildBoxes(seekBytes, firstMoof);
        final mfhd = moofChildren[0];
        final traf = moofChildren[1];
        final trafChildren = DlnaFmp4Remuxer.parseChildBoxes(seekBytes, traf);
        final tfhd = trafChildren[0];
        final tfdt = trafChildren[1];
        final bd = ByteData.sublistView(seekBytes);
        expect(bd.getUint32(mfhd.bodyStart + 4), 1);
        expect(bd.getUint32(tfhd.bodyStart + 4), 1);
        expect(bd.getUint32(tfdt.bodyStart + 4), 0);
      } finally {
        remuxer.close();
      }
    } finally {
      await upstream.close(force: true);
    }
  });
}
