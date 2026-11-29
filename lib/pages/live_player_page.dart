import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:provider/provider.dart';

import '../core/screen_wake.dart';
import '../models/live_channel.dart';
import '../state/app_state.dart';

/// 直播播放页：轻量、只放「换台 / 换线路」这些直播真正要用的操作。
///
/// 用 media_kit（libmpv）而不是手机端的 video_player：电视直播的地址里
/// m3u8 / flv / ts 混杂，还经常要自定义 UA，libmpv 对这些的兼容性最好。
class LivePlayerPage extends StatefulWidget {
  const LivePlayerPage({
    super.key,
    required this.group,
    required this.channels,
    required this.initialIndex,
  });

  /// 当前分组名（只用于顶栏展示）。
  final String group;

  /// 同一分组下的频道列表，用于「上一个 / 下一个」。
  final List<LiveChannel> channels;

  final int initialIndex;

  @override
  State<LivePlayerPage> createState() => _LivePlayerPageState();
}

class _LivePlayerPageState extends State<LivePlayerPage> {
  late final Player _player = Player();
  late final VideoController _video = VideoController(_player);

  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _hideTimer;

  late int _index;
  int _mirror = 0;
  bool _loading = true;
  bool _playing = false;
  String? _error;
  bool _controlsVisible = true;

  bool get _mobile =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  LiveChannel get _channel => widget.channels[_index];

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, widget.channels.length - 1).toInt();
    _bindStreams();
    ScreenWake.acquire();
    if (_mobile) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    _open();
    _scheduleHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    for (final sub in _subs) {
      sub.cancel();
    }
    _player.dispose();
    ScreenWake.release();
    if (_mobile) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeLeft,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    super.dispose();
  }

  void _bindStreams() {
    _subs.add(_player.stream.playing.listen((value) {
      if (!mounted) return;
      setState(() => _playing = value);
    }));
    _subs.add(_player.stream.buffering.listen((value) {
      if (!mounted) return;
      if (value) setState(() => _loading = true);
    }));
    // libmpv 的报错：换下一个镜像地址；全挂了才把错误给用户看
    _subs.add(_player.stream.error.listen((message) {
      if (!mounted || message.isEmpty) return;
      _tryNextMirror(message);
    }));
  }

  Future<void> _open() async {
    final userAgent = context.read<AppState>().userAgent;
    final urls = _channel.urls;
    if (urls.isEmpty) {
      setState(() {
        _loading = false;
        _error = '这个频道没有可用的播放地址';
      });
      return;
    }
    final url = urls[_mirror % urls.length];
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await _player.open(
        Media(url, httpHeaders: userAgent.isEmpty ? null : {'User-Agent': userAgent}),
        play: true,
      );
      if (!mounted) return;
      setState(() => _loading = false);
      _scheduleHide();
    } catch (error) {
      if (!mounted) return;
      _tryNextMirror('$error');
    }
  }

  /// 一条线路挂了就换下一条；全部试完才显示失败。
  void _tryNextMirror(String reason) {
    final total = _channel.urls.length;
    if (_mirror + 1 < total) {
      _mirror++;
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(SnackBar(
            content: Text('当前线路不可用，正在换下一条（${_mirror + 1}/$total）'),
            duration: const Duration(seconds: 2),
          ));
      }
      _open();
      return;
    }
    setState(() {
      _loading = false;
      _error = total > 1 ? '这个频道的所有线路都打不开' : '这个频道暂时无法播放';
    });
  }

  void _switchChannel(int offset) {
    if (widget.channels.length <= 1) return;
    final next = (_index + offset) % widget.channels.length;
    setState(() {
      _index = (next + widget.channels.length) % widget.channels.length;
      _mirror = 0;
    });
    _open();
  }

  void _retry() {
    _mirror = 0;
    _open();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (!mounted) return;
      setState(() => _controlsVisible = false);
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _scheduleHide();
  }

  @override
  Widget build(BuildContext context) {
    final total = _channel.urls.length;
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggleControls,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Center(
              child: Video(
                controller: _video,
                controls: NoVideoControls,
                fit: BoxFit.contain,
              ),
            ),
            if (_loading) const Center(child: CircularProgressIndicator()),
            if (_error != null)
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.live_tv_outlined,
                          size: 40, color: Colors.white54),
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white70),
                      ),
                      const SizedBox(height: 16),
                      FilledButton.tonal(
                        onPressed: _retry,
                        child: const Text('重试'),
                      ),
                    ],
                  ),
                ),
              ),
            AnimatedOpacity(
              opacity: _controlsVisible ? 1 : 0,
              duration: const Duration(milliseconds: 200),
              child: IgnorePointer(
                ignoring: !_controlsVisible,
                child: Column(
                  children: [
                    _topBar(total),
                    const Spacer(),
                    _bottomBar(),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topBar(int total) {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xCC000000), Color(0x00000000)],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(4, 6, 12, 22),
      child: Row(
        children: [
          IconButton(
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.arrow_back, color: Colors.white),
            tooltip: '返回',
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _channel.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  '${widget.group} · ${_index + 1}/${widget.channels.length}'
                  '${_playing ? '' : ' · 加载中'}',
                  style: const TextStyle(color: Colors.white60, fontSize: 11),
                ),
              ],
            ),
          ),
          if (total > 1)
            TextButton.icon(
              onPressed: () {
                setState(() => _mirror = (_mirror + 1) % total);
                _open();
              },
              icon: const Icon(Icons.swap_horiz, size: 18, color: Colors.white),
              label: Text(
                '线路 ${_mirror % total + 1}/$total',
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
        ],
      ),
    );
  }

  Widget _bottomBar() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xCC000000), Color(0x00000000)],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 14),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          TextButton.icon(
            onPressed: () => _switchChannel(-1),
            icon: const Icon(Icons.skip_previous, color: Colors.white),
            label: const Text('上一个', style: TextStyle(color: Colors.white)),
          ),
          TextButton.icon(
            onPressed: _retry,
            icon: const Icon(Icons.refresh, color: Colors.white),
            label: const Text('重播', style: TextStyle(color: Colors.white)),
          ),
          TextButton.icon(
            onPressed: () => _switchChannel(1),
            icon: const Icon(Icons.skip_next, color: Colors.white),
            label: const Text('下一个', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }
}
