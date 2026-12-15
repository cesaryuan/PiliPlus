import 'dart:async';

import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/utils/dlna_proxy_server.dart';
import 'package:PiliPlus/utils/dlna_utils.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:dlna_dart/dlna.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// App-wide singleton controller that preserves the active DLNA casting
/// session, 1-second progress/state polling, and remote controls across page
/// navigations.
class DlnaCastManager {
  DlnaCastManager._();

  static final DlnaCastManager instance = DlnaCastManager._();

  final RxBool isCasting = false.obs;
  final RxBool isConnecting = false.obs;
  final RxBool isSeeking = false.obs;
  final RxBool isPlaying = false.obs;
  final RxString transportState = 'STOPPED'.obs;

  final RxString deviceName = ''.obs;
  final RxnString deviceKey = RxnString();
  final RxString title = ''.obs;
  final RxString qualityDesc = ''.obs;
  final Rx<DlnaCastMode> mode = DlnaCastMode.fmp4Proxy.obs;

  final RxDouble currentPosSec = 0.0.obs;
  final RxDouble totalDurationSec = 0.0.obs;
  final RxInt volume = 50.obs;
  final RxBool isMuted = false.obs;
  final RxInt selectedTrackIndex = 0.obs;

  /// Set to `true` while a UI slider is being dragged so polling does not
  /// overwrite the user's preview position.
  bool isDraggingProgress = false;

  DLNADevice? activeDevice;
  final _currentArgs = Rxn<DlnaCastArgs>();

  /// Source controlled by the remote, including changes on the same device.
  DlnaCastArgs? get currentArgs => _currentArgs.value;
  double _seekBaseSec = 0;
  Timer? _pollTimer;
  bool _isPollingTick = false;

  /// Returns whether [cid] matches the currently casting video.
  bool isCastingCid(int? cid) =>
      isCasting.value && cid != null && currentArgs?.cid == cid;

  /// Resolves the selected source each time so switching live rooms cannot reuse an old URL.
  Future<String?> _fetchDirectUrl(DlnaCastArgs args) async {
    if (args.directUrl != null && args.directUrl!.isNotEmpty) {
      return args.directUrl;
    }
    final cid = args.cid;
    final objectId = args.objectId;
    final playurlType = args.playurlType;
    if (cid == null || objectId == null || playurlType == null) {
      return null;
    }
    final res = await VideoHttp.tvPlayUrl(
      cid: cid,
      objectId: objectId,
      playurlType: playurlType,
      qn: args.qn,
    );
    if (res case Success(:final response)) {
      final first = response.durl?.firstOrNull;
      if (first != null && first.playUrls.isNotEmpty) {
        return VideoUtils.getCdnUrl(first.playUrls);
      }
      SmartDialog.showToast('官方直链不支持投屏');
      return null;
    } else {
      res.toast();
      return null;
    }
  }

  /// Starts or switches casting to [device] using [args].
  Future<void> castToDevice({
    required String key,
    required DLNADevice device,
    required DlnaCastArgs args,
    DlnaCastMode? targetMode,
    double? startFromSec,
    int? trackIndex,
  }) async {
    if (isConnecting.value) return;
    isConnecting.value = true;

    final isNewVideo = !identical(currentArgs, args);

    final effectiveTrackIdx =
        trackIndex ??
        (isNewVideo ? args.initialTrackIndex : selectedTrackIndex.value);
    final chosenMode =
        targetMode ??
        (args.hasLocalStream
            ? (isCasting.value ? mode.value : DlnaCastMode.fmp4Proxy)
            : DlnaCastMode.officialDirect);

    final loadingMsg = switch (chosenMode) {
      DlnaCastMode.fmp4Proxy => '正在准备高清代理流...',
      DlnaCastMode.hlsProxy => '正在准备 HLS 高清流...',
      DlnaCastMode.officialDirect => '正在连接设备...',
    };
    SmartDialog.showLoading(msg: loadingMsg);

    try {
      var effectiveMode = chosenMode;
      var seekBase = 0.0;
      final desiredStart =
          startFromSec ??
          (isNewVideo
              ? ((args.initialPositionSec ?? 0) > 5
                    ? args.initialPositionSec!
                    : 0.0)
              : (currentPosSec.value > 5 ? currentPosSec.value : 0.0));

      String? videoUrl = args.videoUrl;
      List<String>? videoBackups = args.videoBackupUrls;
      Map? videoSegBase = args.videoSegmentBase;
      String? trackLabel = args.qualityDesc;

      if (args.videoTracks.isNotEmpty) {
        final safeIdx = effectiveTrackIdx.clamp(0, args.videoTracks.length - 1);
        final track = args.videoTracks[safeIdx];
        videoUrl = track.url;
        videoBackups = track.backupUrls;
        videoSegBase = track.segmentBase;
        trackLabel = track.label;
      }

      String? castUrl;
      if (effectiveMode != DlnaCastMode.officialDirect &&
          videoUrl != null &&
          videoUrl.isNotEmpty) {
        try {
          if (args.audioUrl != null && args.audioUrl!.isNotEmpty) {
            final useHls = effectiveMode == DlnaCastMode.hlsProxy;
            castUrl = await DlnaProxyServer.instance.startDashSession(
              videoUrl: videoUrl,
              audioUrl: args.audioUrl!,
              videoBackupUrls: videoBackups,
              audioBackupUrls: args.audioBackupUrls,
              videoSegmentBase: videoSegBase,
              audioSegmentBase: args.audioSegmentBase,
              targetDeviceUrl: key,
              useHls: useHls,
            );
            final remuxDur = DlnaProxyServer.instance.totalDurationSec;
            if (remuxDur > 0) {
              totalDurationSec.value = remuxDur;
            } else if ((args.durationSec ?? 0) > 0) {
              totalDurationSec.value = args.durationSec!;
            }
            if (!useHls && desiredStart > 5) {
              final seekInfo = DlnaProxyServer.instance.buildSeekStreamUrl(
                desiredStart,
              );
              if (seekInfo != null) {
                castUrl = seekInfo.url;
                seekBase = seekInfo.actualStartSec;
              }
            }
          } else {
            castUrl = await DlnaProxyServer.instance.startSingleStreamSession(
              url: videoUrl,
              targetDeviceUrl: key,
            );
            if ((args.durationSec ?? 0) > 0) {
              totalDurationSec.value = args.durationSec!;
            }
          }
        } catch (e) {
          if (kDebugMode) {
            debugPrint('Local remux proxy failed, falling back: $e');
          }
          if (args.canFallbackToDirect) {
            SmartDialog.showToast('高清代理初始化失败，已自动回退官方直链');
            castUrl = await _fetchDirectUrl(args);
            if (castUrl != null) {
              effectiveMode = DlnaCastMode.officialDirect;
            }
          } else {
            SmartDialog.showToast('高清代理初始化失败：$e');
          }
        }
      } else {
        castUrl = await _fetchDirectUrl(args);
        if ((args.durationSec ?? 0) > 0) {
          totalDurationSec.value = args.durationSec!;
        }
      }

      if (castUrl == null || castUrl.isEmpty) {
        return;
      }

      if (kDebugMode) {
        debugPrint('DLNA casting ($effectiveMode)');
      }

      normalizeLegacyDlnaControlUrls(device);
      if (activeDevice != null && activeDevice != device) {
        try {
          await activeDevice?.stop();
        } catch (_) {}
      }

      await device.setUrl(castUrl, title: args.title ?? '');
      await device.play();
      if (effectiveMode == DlnaCastMode.officialDirect) {
        await DlnaProxyServer.instance.stop();
        totalDurationSec.value = args.durationSec ?? 0;
      }

      // Pause local player so phone does not render video while casting.
      args.onCastStarted?.call();

      activeDevice = device;
      _currentArgs.value = args;
      deviceKey.value = key;
      deviceName.value = device.info.friendlyName;
      title.value = args.title ?? '';
      qualityDesc.value = trackLabel ?? '';
      mode.value = effectiveMode;
      selectedTrackIndex.value = args.videoTracks.isNotEmpty
          ? effectiveTrackIdx.clamp(0, args.videoTracks.length - 1)
          : 0;
      _seekBaseSec = seekBase;
      currentPosSec.value = seekBase;
      isPlaying.value = true;
      transportState.value = 'PLAYING';
      isCasting.value = true;

      if (effectiveMode != DlnaCastMode.fmp4Proxy && desiredStart > 5) {
        unawaited(
          Future<void>.delayed(const Duration(seconds: 2), () async {
            if (!isCasting.value ||
                activeDevice != device ||
                !identical(currentArgs, args)) {
              return;
            }
            try {
              await device.seek(formatDlnaTime(desiredStart));
            } catch (_) {}
          }),
        );
      }

      _startPolling(device);
      unawaited(_fetchInitialVolume(device));

      final toastMsg = switch (effectiveMode) {
        DlnaCastMode.fmp4Proxy => '已开始高清代理投屏 (${trackLabel ?? '当前画质'})',
        DlnaCastMode.hlsProxy => '已开始 HLS 高清投屏 (${trackLabel ?? '当前画质'})',
        DlnaCastMode.officialDirect => '已开始官方直链投屏',
      };
      SmartDialog.showToast(toastMsg);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('DLNA cast error: $e');
      }
      SmartDialog.showToast('投屏失败，请重试或切换投屏模式');
    } finally {
      SmartDialog.dismiss();
      isConnecting.value = false;
    }
  }

  /// Restart the active cast in another mode at its current position.
  Future<void> switchMode(DlnaCastMode nextMode) async {
    if (isConnecting.value || nextMode == mode.value) return;
    final dev = activeDevice;
    final key = deviceKey.value;
    final args = currentArgs;
    if (dev != null && key != null && args != null) {
      await castToDevice(
        key: key,
        device: dev,
        args: args,
        targetMode: nextMode,
        startFromSec: currentPosSec.value,
      );
    }
  }

  /// Switch the active receiver to another DASH track at its current position.
  Future<void> switchTrack(int trackIndex) async {
    if (isConnecting.value) return;
    final dev = activeDevice;
    final key = deviceKey.value;
    final args = currentArgs;
    if (args == null ||
        trackIndex < 0 ||
        trackIndex >= args.videoTracks.length) {
      return;
    }
    if (dev != null &&
        key != null &&
        mode.value != DlnaCastMode.officialDirect) {
      await castToDevice(
        key: key,
        device: dev,
        args: args,
        targetMode: mode.value,
        startFromSec: currentPosSec.value,
        trackIndex: trackIndex,
      );
    }
  }

  void _startPolling(DLNADevice device) {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _pollDeviceState(device);
    });
  }

  Future<void> _pollDeviceState(DLNADevice device) async {
    if (_isPollingTick ||
        isSeeking.value ||
        !isCasting.value ||
        activeDevice != device) {
      return;
    }
    final source = currentArgs;
    _isPollingTick = true;
    try {
      final posXml = await device.position();
      final relSec = parseDlnaTimeToSec(extractDlnaXmlTag(posXml, 'RelTime'));
      final durSec = parseDlnaTimeToSec(
        extractDlnaXmlTag(posXml, 'TrackDuration'),
      );

      String? stateStr;
      try {
        final transportXml = await device.getTransportInfo();
        stateStr = extractDlnaXmlTag(transportXml, 'CurrentTransportState');
      } catch (_) {}

      if (!isCasting.value ||
          activeDevice != device ||
          !identical(source, currentArgs)) {
        return;
      }

      if (durSec != null && durSec > 0 && totalDurationSec.value <= 0) {
        totalDurationSec.value = durSec;
      }
      if (relSec != null && !isDraggingProgress) {
        final computed = mode.value == DlnaCastMode.fmp4Proxy
            ? _seekBaseSec + relSec
            : relSec;
        currentPosSec.value = totalDurationSec.value > 0
            ? computed.clamp(0.0, totalDurationSec.value)
            : computed;
      }
      if (stateStr != null && stateStr.isNotEmpty) {
        transportState.value = stateStr;
        isPlaying.value = stateStr == 'PLAYING' || stateStr == 'TRANSITIONING';
      }
    } catch (_) {
      // Ignore transient SOAP errors.
    } finally {
      _isPollingTick = false;
    }
  }

  Future<void> _fetchInitialVolume(DLNADevice device) async {
    try {
      final volXml = await device.getVolume();
      final volStr = extractDlnaXmlTag(volXml, 'CurrentVolume');
      final vol = int.tryParse(volStr ?? '');
      bool? muted;
      try {
        final muteXml = await device.getMute();
        final muteStr = extractDlnaXmlTag(muteXml, 'CurrentMute');
        if (muteStr != null) {
          muted = muteStr == '1' || muteStr.toLowerCase() == 'true';
        }
      } catch (_) {}

      if (!isCasting.value || activeDevice != device) return;
      if (vol != null) volume.value = vol.clamp(0, 100);
      if (muted != null) isMuted.value = muted;
    } catch (_) {}
  }

  Future<void> togglePlayPause() async {
    final device = activeDevice;
    if (device == null) return;
    try {
      if (isPlaying.value) {
        await device.pause();
        isPlaying.value = false;
        transportState.value = 'PAUSED_PLAYBACK';
      } else {
        await device.play();
        isPlaying.value = true;
        transportState.value = 'PLAYING';
      }
    } catch (_) {
      SmartDialog.showToast('操作失败');
    }
  }

  Future<void> seekTo(double targetSec) async {
    final device = activeDevice;
    if (device == null || isSeeking.value) return;
    final maxDur = totalDurationSec.value;
    final clamped = maxDur > 0
        ? targetSec.clamp(0.0, maxDur)
        : (targetSec < 0 ? 0.0 : targetSec);

    isSeeking.value = true;
    isDraggingProgress = false;
    currentPosSec.value = clamped;

    try {
      if (mode.value == DlnaCastMode.fmp4Proxy &&
          (currentArgs?.isDash ?? false)) {
        final seekInfo = DlnaProxyServer.instance.buildSeekStreamUrl(clamped);
        if (seekInfo != null) {
          await device.setUrl(seekInfo.url, title: title.value);
          await device.play();
          _seekBaseSec = seekInfo.actualStartSec;
          currentPosSec.value = seekInfo.actualStartSec;
          isPlaying.value = true;
          transportState.value = 'PLAYING';
        }
      } else {
        await device.seek(formatDlnaTime(clamped));
      }
    } catch (_) {
      SmartDialog.showToast('电视端暂不支持直接跳转进度');
    } finally {
      isSeeking.value = false;
    }
  }

  Future<void> setVolume(int newVol) async {
    final device = activeDevice;
    if (device == null) return;
    final clamped = newVol.clamp(0, 100);
    volume.value = clamped;
    if (clamped > 0 && isMuted.value) {
      isMuted.value = false;
    }
    try {
      await device.volume(clamped);
    } catch (_) {
      SmartDialog.showToast('音量调节失败');
    }
  }

  Future<void> toggleMute() async {
    final device = activeDevice;
    if (device == null) return;
    final nextMuted = !isMuted.value;
    isMuted.value = nextMuted;
    try {
      await device.mute(nextMuted);
    } catch (_) {
      SmartDialog.showToast('静音切换失败');
    }
  }

  /// Stop the receiver and release the LAN server even if the receiver disconnects.
  Future<void> stopCasting() async {
    if (isConnecting.value) return;
    isConnecting.value = true;
    _pollTimer?.cancel();
    _pollTimer = null;

    try {
      if (currentPosSec.value > 0) {
        currentArgs?.onCastProgressSync?.call(
          Duration(milliseconds: (currentPosSec.value * 1000).round()),
        );
      }
      try {
        await activeDevice?.stop();
      } catch (_) {
        try {
          await activeDevice?.pause();
        } catch (_) {}
      }
    } finally {
      try {
        await DlnaProxyServer.instance.stop();
      } finally {
        activeDevice = null;
        _currentArgs.value = null;
        deviceKey.value = null;
        deviceName.value = '';
        _seekBaseSec = 0;
        isPlaying.value = false;
        transportState.value = 'STOPPED';
        isCasting.value = false;
        isConnecting.value = false;
      }
    }
    SmartDialog.showToast('已停止投屏');
  }
}
