import 'dart:async';
import 'dart:io' show Platform;

import 'package:PiliPlus/common/widgets/loading_widget/http_error.dart';
import 'package:PiliPlus/common/widgets/loading_widget/loading_widget.dart';
import 'package:PiliPlus/common/widgets/scaffold/simple_scaffold.dart';
import 'package:PiliPlus/common/widgets/view_sliver_safe_area.dart';
import 'package:PiliPlus/utils/device_utils.dart';
import 'package:PiliPlus/utils/dlna_cast_manager.dart';
import 'package:PiliPlus/utils/dlna_proxy_server.dart';
import 'package:PiliPlus/utils/dlna_utils.dart';
import 'package:PiliPlus/utils/permission_handler.dart';
import 'package:dlna_dart/dlna.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

class DLNAPage extends StatefulWidget {
  const DLNAPage({super.key});

  @override
  State<DLNAPage> createState() => _DLNAPageState();
}

class _DLNAPageState extends State<DLNAPage> {
  final _mgr = DlnaCastManager.instance;
  final _searcher = DLNAManager();
  final Map<String, DLNADevice> _deviceList = {};

  late final DlnaCastArgs _args;
  late DlnaCastMode _selectedMode = _args.hasLocalStream
      ? DlnaCastMode.fmp4Proxy
      : DlnaCastMode.officialDirect;
  late int _selectedTrack = _args.initialTrackIndex;

  Timer? _searchTimer;
  bool _isSearching = false;
  PermissionStatus? _permissionStatus;
  String? _searchError;

  double? _draggingPosSec;
  double? _draggingVolume;

  /// An explicit source (including a new live room) takes priority over the remote.
  DlnaCastArgs _resolveArgs() {
    if (Get.arguments case final DlnaCastArgs castArgs) {
      return castArgs;
    }
    if (Get.parameters['url'] case final String url) {
      return DlnaCastArgs(directUrl: url, title: Get.parameters['title']);
    }
    return _mgr.currentArgs ?? const DlnaCastArgs();
  }

  @override
  void initState() {
    super.initState();
    _args = _resolveArgs();
    // Pre-populate the currently connected device so it's visible immediately.
    if (_mgr.isCasting.value &&
        _mgr.deviceKey.value != null &&
        _mgr.activeDevice != null) {
      _deviceList[_mgr.deviceKey.value!] = _mgr.activeDevice!;
    }
    _onSearch(isInit: true);
  }

  Future<void> _onSearch({bool isInit = false}) async {
    if (_isSearching) return;
    _isSearching = true;
    _permissionStatus = null;
    _searchError = null;
    if (!isInit && mounted) {
      _deviceList.clear();
      if (_mgr.isCasting.value &&
          _mgr.deviceKey.value != null &&
          _mgr.activeDevice != null) {
        _deviceList[_mgr.deviceKey.value!] = _mgr.activeDevice!;
      }
      setState(() {});
    }
    try {
      // PiliPlus targets API 37; older systems do not require this permission.
      if (Platform.isAndroid && DeviceUtils.sdkInt >= 37) {
        final status = await Permission.accessLocalNetwork.request();
        if (!mounted) return;
        _permissionStatus = status;
        if (!status.isGranted) return;
      }
      final deviceManager = await _searcher.start();
      if (!mounted) return;
      _searchTimer = Timer(const Duration(seconds: 20), _searcher.stop);
      await for (final deviceList in deviceManager.devices.stream) {
        if (mounted) {
          _deviceList.addAll(deviceList);
          setState(() {});
        }
      }
    } catch (_) {
      _searchError = '搜索设备失败，请检查网络后重试';
    } finally {
      _searchTimer?.cancel();
      _searchTimer = null;
      _searcher.stop();
      if (mounted) {
        setState(() {
          _isSearching = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _searchTimer?.cancel();
    _searchTimer = null;
    _searcher.stop();
    // Do NOT stop DlnaCastManager or DlnaProxyServer so casting and polling
    // stay alive when returning to the video page.
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = ColorScheme.of(context);
    return SimpleScaffold(
      appBar: AppBar(
        title: const Text('投屏'),
        actions: [
          Obx(
            () => _mgr.isCasting.value || DlnaProxyServer.instance.isRunning
                ? IconButton(
                    tooltip: '停止投屏',
                    onPressed: _mgr.stopCasting,
                    icon: const Icon(Icons.stop_circle_outlined),
                  )
                : const SizedBox.shrink(),
          ),
          IconButton(
            tooltip: '搜索',
            onPressed: _onSearch,
            icon: const Icon(Icons.refresh),
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          if (_isSearching) linearLoading,
          SliverToBoxAdapter(child: _buildModeBanner(colorScheme)),
          SliverToBoxAdapter(
            child: Obx(
              () => _mgr.isCasting.value
                  ? _buildRemoteControlCard(colorScheme)
                  : const SizedBox.shrink(),
            ),
          ),
          ViewSliverSafeArea(sliver: _buildBody(colorScheme)),
        ],
      ),
    );
  }

  Widget _buildModeBanner(ColorScheme colorScheme) {
    return Obx(() {
      final activeArgs = _args;
      final active = _mgr.isCasting.value && identical(_mgr.currentArgs, _args);
      final mode = active ? _mgr.mode.value : _selectedMode;
      final track = active ? _mgr.selectedTrackIndex.value : _selectedTrack;
      final qaLabel = activeArgs.videoTracks.isEmpty
          ? (activeArgs.qualityDesc ?? '当前画质')
          : activeArgs.videoTracks[track].label;

      final availableModes = <DlnaCastMode>[
        if (activeArgs.hasLocalStream) DlnaCastMode.fmp4Proxy,
        if (activeArgs.isDash) DlnaCastMode.hlsProxy,
        if (activeArgs.canFallbackToDirect) DlnaCastMode.officialDirect,
      ];

      final subtitle = switch (mode) {
        DlnaCastMode.fmp4Proxy => '本地实时混流，兼容性最佳；如遇闪烁或卡顿可尝试下方切换 AVC 编码',
        DlnaCastMode.hlsProxy => 'HLS 点播代理，支持电视遥控器直接拖动进度（若电视不支持请切回高清代理）',
        DlnaCastMode.officialDirect =>
          activeArgs.cid == null
              ? '把当前直播地址发送到电视播放'
              : 'B站 TV 官方直链（普通账号通常最高 720P，断开应用后可继续播放）',
      };

      final titleText = switch (mode) {
        DlnaCastMode.fmp4Proxy => '高清代理 · $qaLabel',
        DlnaCastMode.hlsProxy => 'HLS 代理 · $qaLabel',
        DlnaCastMode.officialDirect =>
          activeArgs.cid == null ? '直播投屏' : '官方直链投屏',
      };

      return Container(
        margin: const EdgeInsets.fromLTRB(16, 12, 16, 6),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  mode == DlnaCastMode.officialDirect
                      ? Icons.cast_connected
                      : Icons.hd_outlined,
                  color: colorScheme.primary,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    titleText,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: colorScheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (availableModes.length > 1) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final m in availableModes)
                    ChoiceChip(
                      label: Text(
                        switch (m) {
                          DlnaCastMode.fmp4Proxy => '高清代理',
                          DlnaCastMode.hlsProxy => 'HLS 代理',
                          DlnaCastMode.officialDirect => '官方直链',
                        },
                        style: const TextStyle(fontSize: 12),
                      ),
                      selected: mode == m,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => active
                          ? _mgr.switchMode(m)
                          : setState(() => _selectedMode = m),
                    ),
                ],
              ),
            ],
            if (mode != DlnaCastMode.officialDirect &&
                activeArgs.videoTracks.length > 1) ...[
              const SizedBox(height: 8),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (var i = 0; i < activeArgs.videoTracks.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: Text(
                            activeArgs.videoTracks[i].label,
                            style: const TextStyle(fontSize: 11),
                          ),
                          selected: track == i,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => active
                              ? _mgr.switchTrack(i)
                              : setState(() => _selectedTrack = i),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            if (mode != DlnaCastMode.officialDirect)
              ValueListenableBuilder<DlnaProxyStatus>(
                valueListenable: DlnaProxyServer.instance.status,
                builder: (context, st, _) {
                  if (st.proxyUrl == null) return const SizedBox.shrink();
                  final mb = (st.bytesSent / (1024 * 1024)).toStringAsFixed(1);
                  final statusText = st.lastError != null
                      ? '代理异常: ${st.lastError}'
                      : st.requestCount > 0
                      ? '电视已连接 · 已传输 $mb MB'
                      : '等待电视连接 (${st.proxyUrl})';
                  return Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      statusText,
                      style: TextStyle(
                        fontSize: 11,
                        color: st.lastError != null
                            ? colorScheme.error
                            : colorScheme.primary,
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      );
    });
  }

  Widget _buildRemoteControlCard(ColorScheme colorScheme) {
    return Obx(() {
      final displayPos = _draggingPosSec ?? _mgr.currentPosSec.value;
      final totalDur = _mgr.totalDurationSec.value;
      final maxDur = totalDur > 0
          ? totalDur
          : (displayPos > 0 ? displayPos : 1.0);
      final sliderPos = displayPos.clamp(0.0, maxDur);
      final displayVol = (_draggingVolume ?? _mgr.volume.value.toDouble())
          .clamp(0.0, 100.0);
      final playing = _mgr.isPlaying.value;
      final muted = _mgr.isMuted.value;
      final titleText = _mgr.title.value;

      final stateLabel = switch (_mgr.transportState.value) {
        'PLAYING' => '播放中',
        'PAUSED_PLAYBACK' => '已暂停',
        'TRANSITIONING' => '缓冲中',
        'STOPPED' => '已停止',
        _ => playing ? '播放中' : '已暂停',
      };

      return Container(
        margin: const EdgeInsets.fromLTRB(16, 6, 16, 8),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: colorScheme.primaryContainer.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: colorScheme.primary.withValues(alpha: 0.25),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.tv, color: colorScheme.primary, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _mgr.deviceName.value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: colorScheme.onSurface,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: colorScheme.primary.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    stateLabel,
                    style: TextStyle(
                      fontSize: 11,
                      color: colorScheme.primary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
            if (titleText.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                titleText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  formatDisplayTime(sliderPos),
                  style: TextStyle(
                    fontSize: 12,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                Expanded(
                  child: Slider(
                    value: sliderPos,
                    max: maxDur,
                    onChanged: totalDur > 0
                        ? (v) {
                            _mgr.isDraggingProgress = true;
                            setState(() {
                              _draggingPosSec = v;
                            });
                          }
                        : null,
                    onChangeEnd: totalDur > 0
                        ? (v) {
                            setState(() {
                              _draggingPosSec = null;
                            });
                            _mgr.seekTo(v);
                          }
                        : null,
                  ),
                ),
                Text(
                  totalDur > 0 ? formatDisplayTime(totalDur) : '--:--',
                  style: TextStyle(
                    fontSize: 12,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                IconButton(
                  tooltip: '快退 15 秒',
                  onPressed: totalDur > 0
                      ? () => _mgr.seekTo(_mgr.currentPosSec.value - 15)
                      : null,
                  icon: const Icon(Icons.replay_10),
                ),
                IconButton.filled(
                  tooltip: playing ? '暂停' : '播放',
                  onPressed: _mgr.togglePlayPause,
                  iconSize: 30,
                  icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                ),
                IconButton(
                  tooltip: '快进 15 秒',
                  onPressed: totalDur > 0
                      ? () => _mgr.seekTo(_mgr.currentPosSec.value + 15)
                      : null,
                  icon: const Icon(Icons.forward_10),
                ),
                IconButton(
                  tooltip: '退出投屏',
                  onPressed: _mgr.stopCasting,
                  icon: const Icon(Icons.stop_circle_outlined),
                ),
              ],
            ),
            const Divider(height: 16),
            Row(
              children: [
                IconButton(
                  tooltip: muted ? '取消静音' : '静音',
                  visualDensity: VisualDensity.compact,
                  onPressed: _mgr.toggleMute,
                  icon: Icon(
                    muted || displayVol == 0
                        ? Icons.volume_off
                        : Icons.volume_up,
                    size: 20,
                  ),
                ),
                IconButton(
                  tooltip: '减小音量',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _mgr.setVolume(_mgr.volume.value - 5),
                  icon: const Icon(Icons.remove, size: 18),
                ),
                Expanded(
                  child: Slider(
                    value: displayVol,
                    max: 100,
                    divisions: 100,
                    label: '${displayVol.round()}%',
                    onChanged: (v) {
                      setState(() {
                        _draggingVolume = v;
                      });
                    },
                    onChangeEnd: (v) {
                      setState(() {
                        _draggingVolume = null;
                      });
                      _mgr.setVolume(v.round());
                    },
                  ),
                ),
                IconButton(
                  tooltip: '增大音量',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _mgr.setVolume(_mgr.volume.value + 5),
                  icon: const Icon(Icons.add, size: 18),
                ),
                SizedBox(
                  width: 30,
                  child: Text(
                    '${displayVol.round()}',
                    textAlign: TextAlign.end,
                    style: TextStyle(
                      fontSize: 12,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    });
  }

  Widget _buildBody(ColorScheme colorScheme) {
    if (!_isSearching && _deviceList.isEmpty) {
      if (_permissionStatus case final status? when !status.isGranted) {
        final permanentlyDenied = status.isPermanentlyDenied;
        return HttpError(
          errMsg: permanentlyDenied
              ? '局域网权限未授权，请在系统设置中允许附近的设备，返回后点击搜索'
              : '需要局域网权限才能搜索投屏设备',
          btnText: permanentlyDenied ? '前往设置' : '授予权限',
          onReload: permanentlyDenied ? openAppSettings : _onSearch,
        );
      }
      return HttpError(
        errMsg: _searchError ?? '没有设备',
        onReload: _onSearch,
      );
    }
    if (_deviceList.isNotEmpty) {
      final keys = _deviceList.keys.toList();
      return SliverList.builder(
        itemCount: keys.length,
        itemBuilder: (context, index) {
          final key = keys[index];
          final device = _deviceList[key]!;
          return Obx(() {
            final isCurr = _mgr.isCasting.value && key == _mgr.deviceKey.value;
            return ListTile(
              title: Text(
                device.info.friendlyName,
                style: isCurr ? TextStyle(color: colorScheme.primary) : null,
              ),
              subtitle: Text(key),
              trailing: isCurr
                  ? Icon(Icons.check, color: colorScheme.primary)
                  : null,
              onTap: () {
                final sameSource = identical(_mgr.currentArgs, _args);
                if (isCurr && sameSource) return;
                _mgr.castToDevice(
                  key: key,
                  device: device,
                  args: _args,
                  targetMode: sameSource ? _mgr.mode.value : _selectedMode,
                  trackIndex: sameSource
                      ? _mgr.selectedTrackIndex.value
                      : _selectedTrack,
                );
              },
            );
          });
        },
      );
    }
    return const SliverToBoxAdapter();
  }
}
