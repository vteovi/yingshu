import 'dart:async';
import 'dart:io';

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

  /// 每次打开算一个会话号：迟到的回调（探测完 / 定时器）对不上就直接丢弃。
  int _session = 0;

  /// 启动看门狗：地址被接受但没有真正出画面时，自动换下一条线路。
  Timer? _watchdog;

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
    _watchdog?.cancel();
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
      if (value) _watchdog?.cancel();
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

  /// 打开当前频道的可用线路。
  ///
  /// 直播源里同一个频道往往挂了好几条地址，其中不少早就失效了（TVBox 的
  /// live.txt / iptv.php 这种尤其明显）。与其让 libmpv 在死链上一直转圈，
  /// 不如先用一次轻量 HTTP 请求探一遍，直接跳到有响应的那条。
  Future<void> _open() async {
    final session = ++_session;
    _watchdog?.cancel();
    final userAgent = context.read<AppState>().userAgent;
    final urls = _channel.urls;
    if (urls.isEmpty) {
      setState(() {
        _loading = false;
        _error = '这个频道没有可用的播放地址';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });

    String target = urls[_mirror % urls.length];
    if (urls.length > 1) {
      var found = false;
      for (var step = 0; step < urls.length; step++) {
        final candidate = (_mirror + step) % urls.length;
        if (await _probe(urls[candidate], userAgent)) {
          _mirror = candidate;
          target = urls[candidate];
          found = true;
          break;
        }
      }
      if (!mounted || session != _session) return;
      if (!found) {
        setState(() {
          _loading = false;
          _error = '这个频道的 ${urls.length} 条线路都没有响应（可能是地址已失效或只在特定网络可用）';
        });
        return;
      }
    }

    try {
      await _player.open(
        Media(target, httpHeaders: userAgent.isEmpty ? null : {'User-Agent': userAgent}),
        play: true,
      );
      if (!mounted || session != _session) return;
      setState(() => _loading = false);
      _scheduleHide();
      _startWatchdog(session);
    } catch (error) {
      if (!mounted || session != _session) return;
      _tryNextMirror('$error');
    }
  }

  /// 试一遍地址是不是活的：能拿到 2xx/3xx 就算可用。
  ///
  /// m3u8 本身只有几百字节，GET 一次不会真的开始拉流，开销可以忽略。
  Future<bool> _probe(String url, String userAgent) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.getUrl(Uri.parse(url));
      if (userAgent.isNotEmpty) request.headers.set('User-Agent', userAgent);
      request.headers.set('Accept', '*/*');
      final response = await request.close().timeout(const Duration(seconds: 6));
      final code = response.statusCode;
      await response.drain<void>();
      return code >= 200 && code < 400;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 12 秒还没出画面就换线路：有些地址连接不断开，只是永远不吐数据。
  void _startWatchdog(int session) {
    _watchdog?.cancel();
    _watchdog = Timer(const Duration(seconds: 12), () {
      if (!mounted || session != _session) return;
      if (_playing || _player.state.position > Duration.zero) return;
      _tryNextMirror('启动超时');
    });
  }

  /// 一条线路挂了就换下一条；全部试完才显示失败。
  void _tryNextMirror(String reason) {
    _watchdog?.cancel();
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
