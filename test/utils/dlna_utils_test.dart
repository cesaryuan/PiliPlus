import 'dart:convert';

import 'package:PiliPlus/utils/dlna_cast_manager.dart';
import 'package:PiliPlus/utils/dlna_utils.dart';
import 'package:dlna_dart/dlna.dart';
import 'package:dlna_dart/xmlParser.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// Records the URIs a TV receives when the user switches between sources.
class _RecordingTv extends DLNADevice {
  _RecordingTv() : super(DeviceInfo('http://192.0.2.1', '', 'Test TV', []));

  final sources = <String>[];

  /// Capture transport commands without a physical receiver.
  @override
  Future<String> request(String action, List<int> data) async {
    if (action == 'SetAVTransportURI') sources.add(utf8.decode(data));
    return '';
  }
}

DLNADevice deviceWithControlUrl(String path) => DLNADevice(
  DeviceInfo(
    'http://192.0.2.1:49152',
    'urn:schemas-upnp-org:device:MediaRenderer:1',
    'Test TV',
    [
      {
        'serviceType': 'urn:schemas-upnp-org:service:AVTransport:1',
        'serviceId': 'urn:upnp-org:serviceId:AVTransport',
        'controlURL': path,
      },
    ],
  ),
);

void main() {
  testWidgets('switch from a video to two live rooms on the same receiver', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: FlutterSmartDialog.init(),
        home: const Scaffold(),
      ),
    );
    final tv = _RecordingTv();
    final manager = DlnaCastManager.instance;
    const sources = [
      DlnaCastArgs(
        directUrl: 'https://example.com/video',
        cid: 1,
        durationSec: 60,
      ),
      DlnaCastArgs(directUrl: 'https://example.com/live-a.m3u8'),
      DlnaCastArgs(directUrl: 'https://example.com/live-b.m3u8'),
    ];
    for (final source in sources) {
      await manager.castToDevice(
        key: tv.info.URLBase,
        device: tv,
        args: source,
      );
    }
    expect(tv.sources, hasLength(3));
    for (final (index, source) in sources.indexed) {
      expect(tv.sources[index], contains(source.directUrl!));
    }
    expect(manager.totalDurationSec.value, 0);
    await manager.stopCasting();
    SmartDialog.dismiss(status: SmartStatus.allToast);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
  });

  test('legacy Lebo control URL resolves before sending a cast request', () {
    final device = deviceWithControlUrl(
      '_urn:schemas-upnp-org:service:AVTransport_control',
    );
    expect(() => device.controlURL('AVTransport'), throwsFormatException);

    normalizeLegacyDlnaControlUrls(device);

    expect(
      device.controlURL('AVTransport'),
      'http://192.0.2.1:49152/_urn:schemas-upnp-org:service:AVTransport_control',
    );
    normalizeLegacyDlnaControlUrls(device);
    expect(
      device.info.serviceList.single['controlURL'],
      './_urn:schemas-upnp-org:service:AVTransport_control',
    );
  });

  test('standard control URLs retain their original resolution', () {
    for (final path in [
      '/upnp/control/AVTransport',
      'upnp/control/AVTransport',
      'http://192.0.2.2:1234/control',
      'https://example.com/control',
    ]) {
      final device = deviceWithControlUrl(path);
      final original = device.controlURL('AVTransport');
      normalizeLegacyDlnaControlUrls(device);
      expect(device.info.serviceList.single['controlURL'], path);
      expect(device.controlURL('AVTransport'), original);
    }
  });

  test('all legacy services use the port advertised by the receiver', () {
    final device = DLNADevice(
      DeviceInfo(
        'http://192.0.2.1:54321',
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        'Test TV',
        [
          for (final service in ['AVTransport', 'RenderingControl'])
            {
              'serviceType': 'urn:schemas-upnp-org:service:$service:1',
              'serviceId': 'urn:upnp-org:serviceId:$service',
              'controlURL': '_urn:schemas-upnp-org:service:${service}_control',
            },
        ],
      ),
    );
    normalizeLegacyDlnaControlUrls(device);
    for (final service in ['AVTransport', 'RenderingControl']) {
      expect(
        device.controlURL(service),
        'http://192.0.2.1:54321/_urn:schemas-upnp-org:service:${service}_control',
      );
    }
  });

  test('DIDL metadata stays escaped inside the SOAP text argument', () {
    final soap = XmlText.setPlayURLXml(
      'https://example.com/video.mp4?a=1&b=2',
      title: 'Test & TV',
      type: VideoMime.mp4,
    );
    expect(soap, contains('<CurrentURIMetaData>&lt;DIDL-Lite'));
    expect(soap, isNot(contains('<CurrentURIMetaData><DIDL-Lite')));
    expect(soap, contains('Test &amp;amp; TV'));
  });
}
