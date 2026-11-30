import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:provider/provider.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';

import '../core/hls_relay.dart';
import '../core/pip.dart';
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
  late final Player _player = _createPlayer();
  late final VideoController _video = VideoController(_player);

  /// 给 media_kit 加大解复用缓存：不少直播源的分片交付比片长还慢，
  /// 默认缓存几秒根本撑不住，一抖就断流。
  Player _createPlayer() {
    final player = Player(
      configuration: const PlayerConfiguration(title: 'CineHub 直播'),
    );
    try {
      final platform = player.platform;
      if (platform is NativePlayer) {
        platform.setProperty('cache', 'yes').ignore();
        platform.setProperty('demuxer-readahead-secs', '20').ignore();
        platform.setProperty('demuxer-max-bytes', '64MiB').ignore();
        platform.setProperty('demuxer-max-back-bytes', '16MiB').ignore();
        platform.setProperty('network-timeout', '20').ignore();
      }
    } catch (_) {
      // 属性设不上就按默认来，不影响播放。
    }
    return player;
  }

  /// HLS 清单中转：修正 302 之后的相对分片地址（详见 core/hls_relay.dart）。
  HlsRelay? _relay;

  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _hideTimer;

  late int _index;
  int _mirror = 0;
  bool _loading = true;
  String? _error;
  bool _controlsVisible = true;

  /// 是否已经真正出过画面。出了画面之后的缓冲不再盖全屏转圈，
  /// 否则直播这种偶尔抖动一下的流会一直有个圈在中间转。
  bool _started = false;

  /// 断流自动重连的次数，避免死循环。
  int _reconnectAttempt = 0;
  Timer? _reconnectTimer;

  /// 每次打开算一个会话号：迟到的回调（探测完 / 定时器）对不上就直接丢弃。
  int _session = 0;

  /// 启动看门狗：地址被接受但没有真正出画面时，自动换下一条线路。
  Timer? _watchdog;

  /// 左侧上下滑 = 亮度，右侧上下滑 = 音量。
  final VolumeController _volumeController = VolumeController.instance;
  double _brightness = 1;
  double _volume = 1;
  int _dragSide = 0;
  double _dragStartY = 0;
  double _dragStartValue = 1;
  bool _dragging = false;
  IconData _hudIcon = Icons.brightness_6_rounded;
  String _hudText = '';
  double _hudValue = 0;
  Timer? _hudTimer;

  bool get _mobile =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  /// 只有手机才强制横屏。平板本来就够宽，强制横屏反而会在返回后
  /// 把整个应用锁在竖屏里（两边留黑边，像手机界面）。
  bool _forceLandscape = false;
  bool _immersiveApplied = false;

  /// 画中画：支持的设备上给一个按钮，进小窗后自动收起控件。
  bool _pipSupported = false;
  bool _inPip = false;

  LiveChannel get _channel => widget.channels[_index];

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, widget.channels.length - 1).toInt();
    _bindStreams();
    ScreenWake.acquire();
    if (_mobile) {
      final shortestSide = MediaQuery.of(context).size.shortestSide;
      _forceLandscape = shortestSide < 600;
      if (_forceLandscape) {
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      }
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      _immersiveApplied = true;
    }
    _open();
    _scheduleHide();
    _loadAvLevels();
    _setupPip();
  }

  /// 画中画：和点播播放页共用同一套原生通道。
  Future<void> _setupPip() async {
    Pip.listen((inPip) {
      if (!mounted) return;
      setState(() {
        _inPip = inPip;
        if (inPip) _controlsVisible = false;
      });
      if (inPip) _hideTimer?.cancel();
    });
    final supported = await Pip.isSupported();
    if (!mounted) return;
    setState(() => _pipSupported = supported);
  }

  Future<void> _enterPip() async {
    if (!_pipSupported) return;
    final ok = await Pip.enter(aspectRatio: 16 / 9);
    if (!mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(const SnackBar(
          content: Text('这台设备不支持画中画，或系统里给影枢关闭了小窗权限'),
          duration: Duration(seconds: 3),
        ));
    }
  }

  void _toggleFavorite() {
    final app = context.read<AppState>();
    final wasFavorite = app.isLiveFavorite(_channel);
    app.toggleLiveFavorite(_channel);
    setState(() {}); // 按钮图标要立刻变成实心星
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(
            wasFavorite ? '已取消收藏：${_channel.name}' : '已收藏：${_channel.name}'),
        duration: const Duration(seconds: 2),
      ));
  }

  /// 读一次当前的亮度和音量，滑动时从这里往上加减。
  Future<void> _loadAvLevels() async {
    try {
      _brightness = (await ScreenBrightness.instance.application).clamp(0.0, 1.0);
    } catch (_) {}
    try {
      _volume = (await _volumeController.getVolume()).clamp(0.0, 1.0);
    } catch (_) {}
  }

  void _onVerticalDragStart(DragStartDetails details) {
    final width = MediaQuery.of(context).size.width;
    _dragSide = details.localPosition.dx < width / 2 ? 1 : 2;
    _dragStartY = details.localPosition.dy;
    _dragStartValue = _dragSide == 1 ? _brightness : _volume;
    _dragging = true;
    _hideTimer?.cancel();
    if (!_controlsVisible) setState(() => _controlsVisible = true);
  }

  void _onVerticalDragUpdate(DragUpdateDetails details) {
    if (!_dragging) return;
    final height = MediaQuery.of(context).size.height;
    final dy = (details.localPosition.dy - _dragStartY) / (height <= 0 ? 1 : height);
    final next = (_dragStartValue - dy * 1.4).clamp(0.0, 1.0);
    if (_dragSide == 1) {
      _brightness = next;
      unawaited(
        ScreenBrightness.instance
            .setApplicationScreenBrightness(next)
            .catchError((_) {}),
      );
      _showHud(Icons.brightness_6_rounded, '亮度 ${(next * 100).round()}%', next);
    } else {
      _volume = next;
      unawaited(_volumeController.setVolume(next).catchError((_) {}));
      _showHud(Icons.volume_up_rounded, '音量 ${(next * 100).round()}', next);
    }
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    _dragging = false;
    _dragSide = 0;
    _scheduleHide();
  }

  void _showHud(IconData icon, String text, double value) {
    setState(() {
      _hudIcon = icon;
      _hudText = text;
      _hudValue = value;
    });
    _hudTimer?.cancel();
    _hudTimer = Timer(const Duration(milliseconds: 700), () {
      if (!mounted) return;
      setState(() => _hudText = '');
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _hudTimer?.cancel();
    _watchdog?.cancel();
    _reconnectTimer?.cancel();
    _relay?.dispose();
    _relay = null;
    for (final sub in _subs) {
      sub.cancel();
    }
    _player.dispose();
    ScreenWake.release();
    Pip.clearListener();
    if (_immersiveApplied) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    // 恢复成「系统说了算」的四方向，别把平板锁死在竖屏
    if (_forceLandscape) {
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
    super.dispose();
  }

  void _bindStreams() {
    _subs.add(_player.stream.playing.listen((value) {
      if (!mounted) return;
      if (value) {
        _watchdog?.cancel();
        _reconnectTimer?.cancel();
        _reconnectAttempt = 0;
        if (!_started || _loading || _error != null) {
          setState(() {
            _started = true;
            _error = null;
            _loading = false;
          });
        }
      }
    }));
    // 位置一旦往前走就说明真的出画面了（个别流不报 playing）
    _subs.add(_player.stream.position.listen((value) {
      if (!mounted || _started) return;
      if (value > Duration.zero) {
        setState(() {
          _started = true;
          _loading = false;
          _error = null;
        });
        _watchdog?.cancel();
      }
    }));
    _subs.add(_player.stream.buffering.listen((value) {
      if (!mounted) return;
      // 只在还没出过画面时才盖转圈
      if (value && !_started) setState(() => _loading = true);
    }));
    // libmpv 的报错：换下一个镜像地址；全挂了才把错误给用户看
    _subs.add(_player.stream.error.listen((message) {
      if (!mounted || message.isEmpty) return;
      if (_started) {
        _scheduleReconnect();
      } else {
        _tryNextMirror(message);
      }
    }));
  }

  /// 播到一半断了：先原地重连几次，不行再换线路，不直接弹「重试」挡画面。
  void _scheduleReconnect() {
    if (_reconnectTimer?.isActive == true) return;
    if (_reconnectAttempt >= 3) {
      _reconnectAttempt = 0;
      _tryNextMirror('断流重连失败');
      return;
    }
    _reconnectAttempt++;
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(
          content: Text('信号中断，正在重连（第 $_reconnectAttempt 次）'),
          duration: const Duration(seconds: 2),
        ));
    }
    _reconnectTimer = Timer(const Duration(seconds: 2), () {
      if (!mounted) return;
      _open(resetStart: false);
    });
  }

  /// 打开当前频道的可用线路。
  ///
  /// 直播源里同一个频道往往挂了好几条地址，其中不少早就失效了（TVBox 的
  /// live.txt / iptv.php 这种尤其明显）。与其让 libmpv 在死链上一直转圈，
  /// 不如先用一次轻量 HTTP 请求探一遍，直接跳到有响应的那条。
  Future<void> _open({bool resetStart = true}) async {
    final session = ++_session;
    _watchdog?.cancel();
    if (resetStart) {
      _started = false;
      _reconnectAttempt = 0;
      _reconnectTimer?.cancel();
    }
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
      _loading = !_started;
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
      // m3u8 走本地清单中转：把 302 之后的相对分片地址改写成绝对地址，
      // 顺带每次刷新时重新走一遍签名链路。直链 / 非 HLS 不动。
      final previousRelay = _relay;
      _relay = null;
      await previousRelay?.dispose();
      final relay = await HlsRelay.start(target, userAgent: userAgent);
      if (!mounted || session != _session) {
        await relay?.dispose();
        return;
      }
      _relay = relay;
      final playUrl = relay?.playlistUrl ?? target;
      await _player.open(
        Media(playUrl,
            httpHeaders: userAgent.isEmpty ? null : {'User-Agent': userAgent}),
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

  /// 20 秒还没出画面就换线路：有些地址连接不断开，只是永远不吐数据。
  ///
  /// 原来给的是 12 秒，但中转类源（入口 → CDN 多跳）第一个分片经常要十几秒
  /// 才下完，12 秒会把还能播的线路误判成死链。
  void _startWatchdog(int session) {
    _watchdog?.cancel();
    _watchdog = Timer(const Duration(seconds: 20), () {
      if (!mounted || session != _session) return;
      if (_started) return;
      _tryNextMirror('启动超时');
    });
  }

  /// 一条线路挂了就换下一条；全部试完才显示失败。
  void _tryNextMirror(String reason) {
    _watchdog?.cancel();
    _reconnectTimer?.cancel();
    _started = false;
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
    _goToChannel((next + widget.channels.length) % widget.channels.length);
  }

  /// 切到指定下标的频道（频道面板、上一个/下一个共用）。
  void _goToChannel(int index) {
    if (index == _index) return;
    setState(() {
      _index = index;
      _mirror = 0;
      _started = false;
      _reconnectAttempt = 0;
    });
    _reconnectTimer?.cancel();
    _open();
  }

  /// 频道面板：按分组列出全部频道，点一下直接切，不用退回列表页。
  Future<void> _showChannelSheet() async {
    final selected = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: const Color(0xFF0B1220),
      showDragHandle: true,
      isScrollControlled: true,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.75,
      ),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => _ChannelSheet(
        channels: widget.channels,
        currentIndex: _index,
      ),
    );
    if (selected != null && mounted) _goToChannel(selected);
  }

  void _retry() {
    _reconnectTimer?.cancel();
    _reconnectAttempt = 0;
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
        onVerticalDragStart: _onVerticalDragStart,
        onVerticalDragUpdate: _onVerticalDragUpdate,
        onVerticalDragEnd: _onVerticalDragEnd,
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
            if (_loading && !_started)
              const Center(child: CircularProgressIndicator()),
            if (_error != null && !_started)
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
              opacity: _controlsVisible && !_inPip ? 1 : 0,
              duration: const Duration(milliseconds: 200),
              child: IgnorePointer(
                ignoring: !_controlsVisible || _inPip,
                child: Column(
                  children: [
                    _topBar(total),
                    const Spacer(),
                    _bottomBar(),
                  ],
                ),
              ),
            ),
            if (_hudText.isNotEmpty) _hud(),
          ],
        ),
      ),
    );
  }

  /// 亮度/音量的临时提示条：顶部居中一小块，滑动结束 0.7 秒后自动消失。
  Widget _hud() {
    return Positioned(
      top: 88,
      left: 0,
      right: 0,
      child: IgnorePointer(
        child: Center(
          child: Container(
            width: 190,
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 11),
            decoration: BoxDecoration(
              color: const Color(0xE610141C),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.white10),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(_hudIcon, size: 16, color: Colors.white70),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _hudText,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: _hudValue,
                    minHeight: 4,
                    backgroundColor: Colors.white24,
                    valueColor: const AlwaysStoppedAnimation(Color(0xFF8FB6FF)),
                  ),
                ),
              ],
            ),
          ),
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
                  '${_channel.group} · ${_index + 1}/${widget.channels.length}'
                  '${_started ? '' : ' · 连接中'}',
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
    final favorite = context.watch<AppState>().isLiveFavorite(_channel);
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xCC000000), Color(0x00000000)],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(10, 24, 10, 14),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          _BarButton(
            icon: Icons.skip_previous,
            label: '上一个',
            onTap: () => _switchChannel(-1),
          ),
          _BarButton(
            icon: Icons.view_list_outlined,
            label: '频道',
            onTap: _showChannelSheet,
            emphasized: true,
          ),
          _BarButton(
            icon: favorite ? Icons.star_rounded : Icons.star_border_rounded,
            label: favorite ? '已收藏' : '收藏',
            onTap: _toggleFavorite,
            emphasized: favorite,
          ),
          if (_pipSupported)
            _BarButton(
              icon: Icons.picture_in_picture_alt_outlined,
              label: '画中画',
              onTap: _enterPip,
            ),
          _BarButton(
            icon: Icons.refresh,
            label: '重播',
            onTap: _retry,
          ),
          _BarButton(
            icon: Icons.skip_next,
            label: '下一个',
            onTap: () => _switchChannel(1),
          ),
        ],
      ),
    );
  }
}

/// 播放页底部的一个图标按钮（深色底上保持白字）。
class _BarButton extends StatelessWidget {
  const _BarButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.emphasized = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final color = emphasized ? const Color(0xFF8FB6FF) : Colors.white;
    return TextButton(
      onPressed: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: color, size: 22),
          const SizedBox(height: 3),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 11,
              fontWeight: emphasized ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}

/// 频道面板：按分组铺开全部频道，点哪个就切哪个。
class _ChannelSheet extends StatelessWidget {
  const _ChannelSheet({required this.channels, required this.currentIndex});

  final List<LiveChannel> channels;
  final int currentIndex;

  @override
  Widget build(BuildContext context) {
    // 保持原始顺序，按分组切段
    final groups = <String, List<MapEntry<int, LiveChannel>>>{};
    for (var i = 0; i < channels.length; i++) {
      final channel = channels[i];
      if (channel.name.isEmpty) continue;
      groups.putIfAbsent(channel.group, () => <MapEntry<int, LiveChannel>>[])
          .add(MapEntry<int, LiveChannel>(i, channel));
    }

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 6),
            child: Row(
              children: [
                const Text(
                  '选择频道',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '共 ${channels.length} 个',
                  style: const TextStyle(fontSize: 11, color: Colors.white54),
                ),
                const Spacer(),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close, size: 18, color: Colors.white54),
                ),
              ],
            ),
          ),
          Flexible(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
              children: [
                for (final entry in groups.entries) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(2, 10, 2, 8),
                    child: Text(
                      entry.key,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Colors.white70,
                      ),
                    ),
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final item in entry.value)
                        _ChannelChip(
                          name: item.value.name,
                          selected: item.key == currentIndex,
                          onTap: () => Navigator.of(context).pop(item.key),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ChannelChip extends StatelessWidget {
  const _ChannelChip({
    required this.name,
    required this.selected,
    required this.onTap,
  });

  final String name;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? const Color(0x334D8DFF) : const Color(0xFF151B26),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: selected ? const Color(0xFF4D8DFF) : Colors.transparent,
              width: 0.8,
            ),
          ),
          child: Text(
            name,
            style: TextStyle(
              fontSize: 12.5,
              color: selected
                  ? const Color(0xFF9CC0FF)
                  : const Color(0xCCFFFFFF),
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}
