/// 在线字幕面板。
///
/// 移植自兄弟工程 ZY-Player 的字幕面板：打开就按当前片名搜一次，
/// 结果点一条就下载并立即加载；已经挂着字幕时顶部多出一块「当前字幕」，
/// 可以就地微调时间轴（外挂字幕和片源差几秒很常见）。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../data/online_subtitle.dart';
import '../core/subtitle_parser.dart';
import '../models/subtitle.dart';
import '../theme/app_palette.dart';

/// 面板返回：track 为 null 表示用户主动关掉了字幕。
class SubtitlePick {
  const SubtitlePick(this.track);

  final SubtitleTrack? track;
}

/// 偏移显示：+1.5s / -0.8s / 0.0s
String _formatOffset(int ms) {
  final seconds = ms / 1000;
  final sign = seconds > 0 ? '+' : '';
  return '$sign${seconds.toStringAsFixed(1)}s';
}

Future<SubtitlePick?> showSubtitleSearchSheet({
  required BuildContext context,
  required String title,
  SubtitleTrack? current,
  VoidCallback? onOffsetChanged,
}) {
  return showModalBottomSheet<SubtitlePick>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) => SubtitleSearchSheet(
      title: title,
      current: current,
      onOffsetChanged: onOffsetChanged,
    ),
  );
}

class SubtitleSearchSheet extends StatefulWidget {
  /// 播放器标题，用来猜搜索词
  final String title;

  /// 已经加载的字幕（有的话顶部显示出来，可以微调时间轴或关掉）
  final SubtitleTrack? current;

  /// 偏移被改动时回调。播放页据此让画面上的字幕**当场重画**——
  /// 暂停状态下视频控制器不会再发通知，不主动通知就看不到变化。
  final VoidCallback? onOffsetChanged;

  const SubtitleSearchSheet({
    super.key,
    required this.title,
    this.current,
    this.onOffsetChanged,
  });

  @override
  State<SubtitleSearchSheet> createState() => _SubtitleSearchSheetState();
}

class _SubtitleSearchSheetState extends State<SubtitleSearchSheet> {
  late final TextEditingController _query;
  SubtitleTrack? _track;

  bool _loading = false;
  bool _searched = false;
  String? _error;
  String? _downloadingUrl;
  List<OnlineSubtitle> _results = const [];

  /// 长按连发用的计时器，松手 / 面板关闭都要取消
  Timer? _repeatTimer;

  /// 偏移数字刚变过时短暂高亮，给「按到了」一个明确反馈
  bool _flash = false;
  Timer? _flashTimer;

  @override
  void initState() {
    super.initState();
    _track = widget.current;
    _query = TextEditingController(
      text: OnlineSubtitleService.suggestQuery(widget.title),
    );
    // 打开就按当前片名搜一次，省掉用户再点一下
    WidgetsBinding.instance.addPostFrameCallback((_) => _search());
  }

  @override
  void dispose() {
    _stopRepeat();
    _flashTimer?.cancel();
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final keyword = _query.text.trim();
    if (keyword.isEmpty) {
      setState(() {
        _error = '请输入片名关键词';
        _results = const [];
        _searched = true;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _searched = true;
      _results = const [];
    });
    try {
      final list = await OnlineSubtitleService.search(keyword);
      if (!mounted) return;
      setState(() {
        _results = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _friendly(e);
        _loading = false;
      });
    }
  }

  Future<void> _pick(OnlineSubtitle item) async {
    if (_downloadingUrl != null) return;
    setState(() {
      _downloadingUrl = item.downloadUrl;
      _error = null;
    });
    try {
      final text = await OnlineSubtitleService.downloadText(item);
      final track = SubtitleParser.parse(
        text,
        title: item.fileName,
        format: item.format,
      );
      if (track == null) {
        throw SubtitleException('字幕内容解析不出来，换一条试试');
      }
      if (!mounted) return;
      Navigator.of(context).pop(SubtitlePick(track));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _friendly(e);
        _downloadingUrl = null;
      });
    }
  }

  String _friendly(Object e) {
    if (e is SubtitleException) return e.message;
    final text = e.toString();
    return text.startsWith('Exception: ') ? text.substring(11) : text;
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          // 平板 / 桌面全屏播放时，弹窗贴满整屏会很难看
          constraints: const BoxConstraints(maxWidth: 640),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 12, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '查找在线字幕',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: palette.textPrimary,
                          ),
                        ),
                      ),
                      if (_track != null)
                        TextButton(
                          onPressed: () =>
                              Navigator.of(context).pop(const SubtitlePick(null)),
                          child: const Text('关闭字幕'),
                        ),
                    ],
                  ),
                ),

                // 已加载的字幕：就地微调时间轴
                if (_track != null) _buildCurrentTrack(palette),

                // 关键词
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _query,
                          keyboardType: TextInputType.text,
                          textInputAction: TextInputAction.search,
                          onSubmitted: (_) => _search(),
                          decoration: const InputDecoration(
                            labelText: '片名关键词',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed:
                            _loading || _downloadingUrl != null ? null : _search,
                        child: const Text('搜索'),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 10),
                Divider(height: 1, color: palette.border),

                Flexible(child: _buildBody(palette)),

                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 6, 20, 12),
                  child: Text(
                    '字幕来自迅雷字幕库，选中后立即加载，不必重新播放',
                    style: TextStyle(fontSize: 11.5, color: palette.textFaint),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 已加载的字幕：文件名 + 时间轴微调。
  Widget _buildCurrentTrack(AppPalette palette) {
    final track = _track!;
    final primary = Theme.of(context).colorScheme.primary;
    return Container(
      margin: const EdgeInsets.fromLTRB(20, 0, 20, 12),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        border: Border.all(color: palette.border),
        borderRadius: BorderRadius.circular(10),
        color: palette.surfaceHigh,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '当前字幕：${track.title}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 13, color: palette.textPrimary),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _stepButton('提前 0.5s', () => _nudge(-500), palette),
              const SizedBox(width: 8),
              // 点中间的数值直接归零；改动瞬间高亮一下，表示已经写进去了
              InkWell(
                onTap: () => _nudge(-track.offsetMs),
                borderRadius: BorderRadius.circular(6),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  decoration: BoxDecoration(
                    color: _flash
                        ? primary.withValues(alpha: 0.18)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _formatOffset(track.offsetMs),
                    style: TextStyle(
                      fontSize: 12.5,
                      color: _flash ? primary : palette.textSecondary,
                      fontWeight: _flash ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _stepButton('延后 0.5s', () => _nudge(500), palette),
              const Spacer(),
              Text('${track.length} 条',
                  style: TextStyle(fontSize: 11.5, color: palette.textFaint)),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '单击 0.5 秒、按住连续调整；改完立即生效，画面上的字幕会跟着挪',
            style: TextStyle(
              fontSize: 10.5,
              color: palette.textFaint,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }

  /// 改偏移并立刻通知播放页重画字幕。
  void _nudge(int deltaMs) {
    final track = _track;
    if (track == null || deltaMs == 0) return;
    final next = (track.offsetMs + deltaMs).clamp(-120000, 120000);
    // 已经顶到上限就别再重建了，长按按着不放时这里是空转
    if (next == track.offsetMs) return;
    setState(() {
      track.offsetMs = next;
      _flash = true;
    });
    widget.onOffsetChanged?.call();
    _flashTimer?.cancel();
    _flashTimer = Timer(const Duration(milliseconds: 260), () {
      if (!mounted) return;
      setState(() => _flash = false);
    });
  }

  /// 长按连发：先等 200ms 再以 90ms 的间隔重复，约 5 秒/秒。
  void _startRepeat(VoidCallback step) {
    _stopRepeat();
    step();
    _repeatTimer = Timer(const Duration(milliseconds: 200), () {
      _repeatTimer =
          Timer.periodic(const Duration(milliseconds: 90), (_) => step());
    });
  }

  void _stopRepeat() {
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  /// 「提前 / 延后」按钮：单击一步，长按连发，松手即停。
  Widget _stepButton(String label, VoidCallback onStep, AppPalette palette) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onStep,
      onLongPressStart: (_) => _startRepeat(onStep),
      onLongPressEnd: (_) => _stopRepeat(),
      onLongPressCancel: _stopRepeat,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: Border.all(color: palette.border),
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(label,
            style: TextStyle(fontSize: 12, color: palette.textPrimary)),
      ),
    );
  }

  Widget _buildBody(AppPalette palette) {
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
        child: Row(
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 10),
            Text('正在搜索字幕…',
                style: TextStyle(fontSize: 13, color: palette.textSecondary)),
          ],
        ),
      );
    }

    if (_downloadingUrl != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
        child: Row(
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 10),
            Text('正在下载字幕…',
                style: TextStyle(fontSize: 13, color: palette.textSecondary)),
          ],
        ),
      );
    }

    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline,
                size: 16, color: Theme.of(context).colorScheme.error),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _error!,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (_results.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
        child: Text(
          _searched ? '没有找到匹配的字幕，换个片名再试' : '输入片名后点搜索',
          style: TextStyle(fontSize: 12.5, color: palette.textSecondary),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '找到 ${_results.length} 条，点任意一条下载并加载',
              style: TextStyle(fontSize: 12, color: palette.textSecondary),
            ),
          ),
        ),
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 268),
            child: ListView.separated(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              itemCount: _results.length,
              separatorBuilder: (_, __) =>
                  Divider(height: 1, indent: 20, endIndent: 20, color: palette.border),
              itemBuilder: (context, index) {
                final item = _results[index];
                final meta = [
                  if (item.languageName.isNotEmpty) item.languageName,
                  item.format.toUpperCase(),
                ].join(' · ');
                return InkWell(
                  onTap: () => _pick(item),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 20, vertical: 9),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.fileName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 13.5, color: palette.textPrimary),
                        ),
                        if (meta.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            meta,
                            style: TextStyle(
                                fontSize: 11.5, color: palette.textFaint),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
