import 'package:PiliPlus/utils/dlna_cast_manager.dart';
import 'package:PiliPlus/utils/dlna_utils.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// Pure-black casting overlay shown in place of the local video player while
/// DLNA casting is active, allowing progress/volume/play control and quick
/// return to the full `/dlna` remote page.
class DlnaCastingOverlay extends StatefulWidget {
  final double width;
  final double height;
  final int? currentPageCid;
  final VoidCallback onCastCurrentVideo;

  const DlnaCastingOverlay({
    super.key,
    required this.width,
    required this.height,
    required this.currentPageCid,
    required this.onCastCurrentVideo,
  });

  @override
  State<DlnaCastingOverlay> createState() => _DlnaCastingOverlayState();
}

class _DlnaCastingOverlayState extends State<DlnaCastingOverlay> {
  double? _draggingSec;

  @override
  Widget build(BuildContext context) {
    final mgr = DlnaCastManager.instance;
    return Container(
      width: widget.width,
      height: widget.height,
      color: Colors.black,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Obx(() {
        final isSameVideo = mgr.isCastingCid(widget.currentPageCid);
        final pos = _draggingSec ?? mgr.currentPosSec.value;
        final dur = mgr.totalDurationSec.value;
        final maxDur = dur > 0 ? dur : (pos > 0 ? pos : 1.0);
        final sliderPos = pos.clamp(0.0, maxDur);
        final playing = mgr.isPlaying.value;
        final vol = mgr.volume.value;

        return Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            // Top bar: back + TV status + open full remote
            Row(
              children: [
                IconButton(
                  tooltip: '返回',
                  visualDensity: VisualDensity.compact,
                  onPressed: Get.back,
                  icon: const Icon(
                    Icons.arrow_back,
                    color: Colors.white,
                    size: 20,
                  ),
                ),
                const Icon(Icons.tv, color: Colors.white70, size: 16),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '正在投屏 · ${mgr.deviceName.value}'
                    '${mgr.qualityDesc.value.isNotEmpty ? ' · ${mgr.qualityDesc.value}' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () => Get.toNamed('/dlna'),
                  icon: const Icon(Icons.settings_remote, size: 16),
                  label: const Text('遥控器', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),

            // Middle: transport & quick volume or switch-video prompt
            if (!isSameVideo && widget.currentPageCid != null)
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: widget.onCastCurrentVideo,
                    icon: const Icon(Icons.cast, size: 16),
                    label: const Text('投屏当前视频', style: TextStyle(fontSize: 12)),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white70,
                      side: const BorderSide(color: Colors.white24),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: mgr.stopCasting,
                    child: const Text('退出投屏', style: TextStyle(fontSize: 12)),
                  ),
                ],
              )
            else
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    tooltip: '减小电视音量',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => mgr.setVolume(vol - 5),
                    icon: const Icon(
                      Icons.volume_down,
                      color: Colors.white70,
                      size: 20,
                    ),
                  ),
                  IconButton(
                    tooltip: '快退 15 秒',
                    visualDensity: VisualDensity.compact,
                    onPressed: dur > 0
                        ? () => mgr.seekTo(mgr.currentPosSec.value - 15)
                        : null,
                    icon: const Icon(
                      Icons.replay_10,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton.filled(
                    tooltip: playing ? '暂停' : '播放',
                    visualDensity: VisualDensity.compact,
                    onPressed: mgr.togglePlayPause,
                    icon: Icon(
                      playing ? Icons.pause : Icons.play_arrow,
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: '快进 15 秒',
                    visualDensity: VisualDensity.compact,
                    onPressed: dur > 0
                        ? () => mgr.seekTo(mgr.currentPosSec.value + 15)
                        : null,
                    icon: const Icon(
                      Icons.forward_10,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                  IconButton(
                    tooltip: '增大电视音量',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => mgr.setVolume(vol + 5),
                    icon: const Icon(
                      Icons.volume_up,
                      color: Colors.white70,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 6),
                  TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.redAccent.shade100,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: mgr.stopCasting,
                    child: const Text('退出', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),

            // Bottom: live synced progress slider
            Row(
              children: [
                Text(
                  formatDisplayTime(sliderPos),
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 11,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2.5,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 6,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 12,
                      ),
                    ),
                    child: Slider(
                      value: sliderPos,
                      max: maxDur,
                      onChanged: dur > 0
                          ? (v) {
                              mgr.isDraggingProgress = true;
                              setState(() {
                                _draggingSec = v;
                              });
                            }
                          : null,
                      onChangeEnd: dur > 0
                          ? (v) {
                              setState(() {
                                _draggingSec = null;
                              });
                              mgr.seekTo(v);
                            }
                          : null,
                    ),
                  ),
                ),
                Text(
                  dur > 0 ? formatDisplayTime(dur) : '--:--',
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 11,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ],
        );
      }),
    );
  }
}
