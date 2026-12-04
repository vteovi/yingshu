import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:video_player/video_player.dart';
import 'package:volume_controller/volume_controller.dart';

import '../core/constants.dart';
import '../core/hls_probe.dart';
import '../core/pip.dart';
import '../core/play_resolver.dart';
import '../core/screen_wake.dart';
import '../core/speed_meter.dart';
import '../core/video_size_watcher.dart';
import '../models/episode.dart';
import '../models/subtitle.dart';
import '../state/app_state.dart';
import '../theme/app_palette.dart';
import '../widgets/subtitle_sheet.dart';

/// 播放页配色：视频页恒为深色底，所以这里的文字/图标不跟随应用主题，
/// 统一用白系颜色，保证在暗画面上也看得清。
const Color _kText = Color(0xFFFFFFFF);
const Color _kTextDim = Color(0xE6FFFFFF);
const Color _kTextFaint = Color(0x99FFFFFF);
const Color _kAccent = Color(0xFF8FB6FF);

/// 单页播放器：video_player（Android 侧 ExoPlayer），支持 HLS / 直链 / 倍速 / 连播 / 断点续播。
///
/// 进入即沉浸式全屏（隐藏状态栏与导航栏），并按视频比例自动横/竖屏。
/// 手势：左右半屏上下滑调亮度 / 音量，左右滑调播放进度，双击播放暂停，
/// 双指上下滑调速，长按 2 倍速。
class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.sourceId,
    required this.sourceName,
    required this.vodId,
    required this.vodName,
    this.vodPic = '',
    required this.groupName,
    required this.episodes,
    required this.initialIndex,
    this.initialPosition,
  });

  final String sourceId;
  final String sourceName;
  final String vodId;
  final String vodName;
  final String vodPic;
  final String groupName;
  final List<Episode> episodes;
  final int initialIndex;
  final Duration? initialPosition;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  VideoPlayerController? _controller;
  VoidCallback? _listener;

  AppState? _state;
  Timer? _hideTimer;
  Timer? _saveTimer;
  Timer? _hudTimer;

  final PlayResolver _resolver = PlayResolver();
  final VolumeController _volumeController = VolumeController.instance;

  int _index = 0;
  double _rate = 1.0;

  /// 是否正处于「长按加速」状态，松手要还原 [_rate]。
  bool _boosting = false;

  /// 实时下载速度（字节/秒），null 表示还没测到。
  SpeedMeter? _speedMeter;
  double? _speedBps;
  bool _controlsVisible = true;
  bool _dragging = false;
  double _dragValue = 0;
  bool _buffering = false;
  bool _completedOnce = false;
  String? _error;

  /// 换集 / 重开后自增，用来丢弃上一个控制器残留的异步回调。
  int _session = 0;

  // ---------------------------------------------------------------- 手势状态
  final Map<int, Offset> _pointerPositions = <int, Offset>{};
  bool get _twoFinger => _pointerPositions.length >= 2;
  double? _twoFingerLastY;
  double _speedAccum = 0;

  bool _gyrating = false;
  int _gestureSide = 0; // 0 无 / 1 亮度 / 2 音量
  double _gestureStartY = 0;
  double _gestureStartValue = 1;
  double _brightness = 1;
  double _volume = 1;

  // ------------------------------------------------------- 横向滑动调进度
  /// 是否正处于「横向滑动调进度」中（松手才真正 seek）。
  bool _seeking = false;
  double _seekStartX = 0;
  double _seekStartMs = 0;
  double _seekPreviewMs = 0;

  IconData? _hudIcon;
  String? _hudText;
  double? _hudLevel;

  // ---------------------------------------------------------------- 画面比例
  double? _aspectOverride;
  String _aspectLabel = '自适应';

  /// 播放内核当前真实画面尺寸。
  ///
  /// `video_player` 只上报第一帧的宽高，同一个播放器里分辨率变了不会更新，
  /// 所以「16:9 片头广告接 9:16 正片」这类源会一直按广告比例布局、把正片拉横。
  /// 这里换成双通道：初帧比例做兜底，Android 侧 ExoPlayer 的
  /// `onVideoSizeChanged` 推送过来后以真实尺寸为准（见 core/video_size_watcher.dart）。
  Size? _liveSize;
  StreamSubscription<VideoSizeUpdate>? _liveSizeSub;

  // ---------------------------------------------------------------- 画中画
  bool _pipSupported = false;
  bool _inPip = false;

  // ---------------------------------------------------------------- 外挂字幕
  /// 当前挂载的外挂字幕；null = 没挂字幕。
  ///
  /// 字幕是 App 自己在画面上叠加的文字层，不走播放内核的字幕轨道，
  /// 所以换片源、切线路都不受原生播放器实现影响。
  SubtitleTrack? _subtitle;

  /// 面板里调一次时间轴偏移就自增一次，用来让字幕层立刻重画 ——
  /// 暂停状态下视频控制器不会再发通知，不主动通知就看不到变化。
  final ValueNotifier<int> _subtitleRev = ValueNotifier<int>(0);

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, widget.episodes.length - 1).toInt();
    // 先取一次状态：屏幕方向设置要在进沉浸式时就生效
    _state = context.read<AppState>();
    _enterImmersive();
    _loadSystemLevels();
    _openCurrent(seekTo: widget.initialPosition);
    _scheduleHide();
    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) => _saveProgress());
    _setupPip();
    // 播放全程别让系统锁屏
    ScreenWake.acquire();
  }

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

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _state ??= context.read<AppState>();
  }

  VideoPlayerValue get _value =>
      _controller?.value ?? const VideoPlayerValue(duration: Duration.zero);

  Duration get _position => _value.position;
  Duration get _duration => _value.duration;
  bool get _playing => _value.isPlaying;

  /// 当前画面应有的宽高比：优先用播放内核推送的真实尺寸（分辨率切换后会自动更新），
  /// 取不到时退回初帧比例。
  double get _naturalAspect {
    final live = _liveSize;
    if (live != null && live.width > 0 && live.height > 0) {
      return live.aspectRatio;
    }
    final ratio = _value.aspectRatio;
    return ratio > 0 ? ratio : 16 / 9;
  }

  // ------------------------------------------------------------------ 全屏

  Future<void> _enterImmersive() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    // 「跟随视频」要等片源加载出真实比例再定方向，这里先不动，避免闪一下横屏
    if (_orientationMode == PlayerOrientation.video) return;
    await _applyOrientation(1.0);
  }

  PlayerOrientation get _orientationMode =>
      _state?.playerOrientation ?? PlayerOrientation.video;

  /// 手动旋转：null＝听设置，true＝锁横屏，false＝锁竖屏。
  ///
  /// 点一次「旋转画面」就临时接管方向，再点一次翻回来；用户重新选画面比例时清空。
  bool? _manualLandscape;

  Future<void> _toggleRotation() async {
    final size = MediaQuery.of(context).size;
    final isLandscape = size.width > size.height;
    final toLandscape = !isLandscape;
    _manualLandscape = toLandscape;
    _showControls();
    await _applyOrientation(toLandscape ? 16 / 9 : 9 / 16);
    if (!mounted) return;
    _showHud(
      toLandscape ? Icons.stay_current_landscape_rounded : Icons.stay_current_portrait_rounded,
      toLandscape ? '已切到横屏播放' : '已切到竖屏播放',
      null,
    );
  }

  /// 按设置决定屏幕方向：
  /// - 自动旋转：强制允许竖/横四方向，不管系统有没有开旋转锁；
  /// - 跟随系统：不表态（空列表＝交给系统），系统锁竖屏就一直是竖屏；
  /// - 跟随视频：宽屏视频锁横屏、竖屏视频锁竖屏；
  /// - 手动旋转过的话优先执行手动结果。
  Future<void> _applyOrientation(double aspectRatio) async {
    final manual = _manualLandscape;
    if (manual != null) {
      await SystemChrome.setPreferredOrientations(
        manual
            ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
            : const [DeviceOrientation.portraitUp],
      );
      return;
    }
    switch (_orientationMode) {
      case PlayerOrientation.auto:
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.portraitUp,
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        return;
      case PlayerOrientation.system:
        await SystemChrome.setPreferredOrientations(const []);
        return;
      case PlayerOrientation.video:
        final landscape = aspectRatio >= 1.25;
        await SystemChrome.setPreferredOrientations(
          landscape
              ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
              : const [DeviceOrientation.portraitUp],
        );
    }
  }

  Future<void> _loadSystemLevels() async {
    try {
      _brightness = (await ScreenBrightness.instance.application).clamp(0.0, 1.0);
    } catch (_) {}
    try {
      _volume = (await _volumeController.getVolume()).clamp(0.0, 1.0);
    } catch (_) {}
  }

  // ------------------------------------------------------------------ 播放

  Future<void> _openCurrent({Duration? seekTo, int attempt = 0}) async {
    final session = ++_session;
    final episode = widget.episodes[_index];
    final userAgent = attempt == 0 ? kPlayerUserAgent : kDefaultUserAgent;
    await _releaseController();
    if (!mounted) return;

    setState(() {
      _error = null;
      _completedOnce = false;
      _buffering = true;
      // 换集/换线路：真实画面尺寸作废，等新播放器报上来
      _liveSize = null;
    });

    // 网页播放页 → 抓页面里的 m3u8；直链 / m3u8 原样返回。
    var url = episode.url;
    try {
      url = await _resolver.resolve(episode.url, userAgent: userAgent);
    } catch (_) {
      url = episode.url;
    }
    if (!mounted || session != _session) return;
    final resolved = url;

    final controller = VideoPlayerController.networkUrl(
      Uri.parse(resolved),
      httpHeaders: {
        'User-Agent': userAgent,
        'Accept': '*/*',
      },
    );
    _controller = controller;
    void listener() {
      if (!mounted || session != _session) return;
      final value = controller.value;
      if (value.hasError && _error == null) {
        final message = _describe(value.errorDescription ?? '未知错误');
        setState(() {
          _error = message;
          _buffering = false;
        });
        return;
      }
      if (value.isBuffering != _buffering) {
        setState(() => _buffering = value.isBuffering);
      } else {
        setState(() {});
      }
      if (value.isCompleted && !_completedOnce) {
        _completedOnce = true;
        _onCompleted();
      }
    }

    _listener = listener;
    controller.addListener(listener);

    try {
      await controller.initialize();
      if (!mounted || session != _session) return;
      _watchVideoSize(controller, session);
      await controller.setPlaybackSpeed(_rate);
      if (seekTo != null && seekTo > const Duration(seconds: 3)) {
        await controller.seekTo(seekTo);
      }
      await controller.play();
      if (!mounted || session != _session) return;
      setState(() => _buffering = false);
      _startSpeedMeter(resolved);
      await _applyOrientation(controller.value.aspectRatio);

      if (seekTo == null) {
        // 有些源的 m3u8 把广告拼在正片前面，探测到就跳过去
        unawaited(_skipIntroAd(resolved, session));
      }
    } catch (e) {
      if (!mounted || session != _session) return;
      // 第一遍用手机 UA，失败后换成桌面 UA 再试一次（不少 CDN 只认桌面 UA）
      if (attempt < 1) {
        unawaited(Future<void>.delayed(const Duration(milliseconds: 300), () {
          if (mounted && session == _session) _openCurrent(seekTo: seekTo, attempt: attempt + 1);
        }));
        return;
      }
      setState(() {
        _error = _describe(e);
        _buffering = false;
      });
    }
  }

  Future<void> _releaseController() async {
    _stopSpeedMeter();
    unawaited(_liveSizeSub?.cancel());
    _liveSizeSub = null;
    final old = _controller;
    final listener = _listener;
    _controller = null;
    _listener = null;
    if (old != null) {
      if (listener != null) old.removeListener(listener);
      try {
        await old.dispose();
      } catch (_) {}
    }
  }

  /// 订阅这个播放器实例的「真实画面尺寸」推送。
  ///
  /// 同一路流中途换片源（片头广告 16:9 → 正片 9:16）时，ExoPlayer 会报新的宽高，
  /// 这里立刻改布局比例，正片就不会再被广告的比例拉伸；
  /// 「跟随视频」方向模式下顺带把屏幕也转到匹配的方向。
  void _watchVideoSize(VideoPlayerController controller, int session) {
    // playerId 在 video_player 里被标了 @visibleForTesting（其实一直是公共字段），
    // 这里需要它和 Android 侧的播放器实例对上号，只能忽略这条 lint。
    // ignore: invalid_use_of_visible_for_testing_member
    final playerId = controller.playerId;
    if (playerId <= 0) return;
    unawaited(_liveSizeSub?.cancel());
    _liveSizeSub = VideoSizeWatcher.watch(playerId).listen((update) {
      if (!mounted || session != _session) return;
      final previous = _liveSize;
      final size = Size(update.width.toDouble(), update.height.toDouble());
      final changedShape = previous == null ||
          (previous.aspectRatio - size.aspectRatio).abs() >= 0.02;
      setState(() => _liveSize = size);
      if (changedShape && _aspectOverride == null) {
        unawaited(_applyOrientation(size.aspectRatio));
      }
      if (changedShape && _inPip) {
        // 小窗里换片源：让系统重排小窗比例（横的广告 → 竖的正片），
        // 否则正片会被塞进 16:9 的小窗，左右各留一条黑边。
        unawaited(Pip.updateAspect(aspectRatio: _aspectOverride ?? size.aspectRatio));
      }
    });
  }

  String _describe(Object error) {
    final text = error.toString();
    if (text.contains('403')) return '片源地址拒绝了请求（403），可能该源已失效或需要特定 UA';
    if (text.contains('404')) return '片源地址不存在（404）';
    if (text.contains('Source error')) {
      return '片源无法加载（Source error）：该线路可能失效，或地址不是真正的视频流。换个线路再试。';
    }
    return text.replaceFirst('Exception: ', '');
  }

  /// 探测并跳过片头广告（只处理 `#EXT-X-DISCONTINUITY` 拼接的广告段）。
  Future<void> _skipIntroAd(String url, int session) async {
    final state = _state;
    if (state == null || !state.skipIntroAd) return;
    HlsIntro? intro;
    try {
      intro = await probeHlsIntro(url, userAgent: kPlayerUserAgent);
    } catch (_) {
      return;
    }
    if (intro == null || !intro.worthSkipping) return;
    if (!mounted || session != _session) return;

    final current = _position;
    if (current > intro.adDuration + const Duration(seconds: 15)) return;

    try {
      await _controller?.seekTo(intro.adDuration + const Duration(milliseconds: 800));
    } catch (_) {
      return;
    }
    if (mounted && session == _session) {
      _toast('已跳过片头广告 ${intro.adDuration.inSeconds} 秒');
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 3),
        behavior: SnackBarBehavior.floating,
      ));
  }

  Future<void> _switchEpisode(int index) async {
    if (index < 0 || index >= widget.episodes.length || index == _index) return;
    await _saveProgress();
    if (!mounted) return;
    setState(() {
      _index = index;
      // 字幕是按单集时间轴压的，换集必须清掉，否则会把上一集的台词
      // 显示在新一集上
      _subtitle = null;
    });
    await _openCurrent();
    await _saveProgress();
  }

  void _onCompleted() {
    if (!mounted) return;
    final autoNext = _state?.autoPlayNext ?? true;
    if (autoNext && _index < widget.episodes.length - 1) {
      _switchEpisode(_index + 1);
    } else {
      _showControls();
    }
  }

  Future<void> _saveProgress() async {
    final state = _state;
    if (state == null || !state.rememberProgress) return;
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final episode = widget.episodes[_index];
    await state.saveProgress(
      sourceId: widget.sourceId,
      sourceName: widget.sourceName,
      vodId: widget.vodId,
      vodName: widget.vodName,
      vodPic: widget.vodPic,
      groupName: widget.groupName,
      episodeName: episode.name,
      episodeUrl: episode.url,
      episodeIndex: _index,
      position: _position,
      duration: _duration,
    );
  }

  // ------------------------------------------------------------------ 手势

  void _onPointerDown(PointerDownEvent event) {
    _pointerPositions[event.pointer] = event.localPosition;
    if (_twoFinger) {
      _twoFingerLastY = null;
      _speedAccum = 0;
      _gyrating = false;
    }
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (!_pointerPositions.containsKey(event.pointer)) return;
    _pointerPositions[event.pointer] = event.localPosition;
    if (!_twoFinger) return;

    final ys = _pointerPositions.values.map((o) => o.dy).toList();
    final average = ys.reduce((a, b) => a + b) / ys.length;
    final last = _twoFingerLastY;
    _twoFingerLastY = average;
    if (last == null) return;
    _speedAccum += average - last;
    while (_speedAccum.abs() >= 34) {
      final up = _speedAccum < 0;
      _speedAccum += up ? 34 : -34;
      _changeRate(up ? 0.25 : -0.25);
    }
  }

  void _onPointerUp(PointerEvent event) {
    _pointerPositions.remove(event.pointer);
    if (_pointerPositions.length < 2) {
      _twoFingerLastY = null;
      _speedAccum = 0;
    }
  }

  Future<void> _changeRate(double delta) async {
    final next = (_rate + delta).clamp(0.5, 3.0);
    if ((next - _rate).abs() < 0.001) return;
    setState(() => _rate = next);
    await _applySpeed(next);
    _showHud(Icons.speed_rounded, '${next.toStringAsFixed(2)}× 倍速', null);
  }

  /// 长按加速：松开恢复用户自己调的速度。
  ///
  /// 倍率来自设置（默认 2×，可调到 8×），每次长按现取，改完设置不用重进播放页。
  double get _boostRate => _state?.boostRate ?? kDefaultBoostRate;

  void _onLongPressStart(LongPressStartDetails details) {
    if (_controller == null) return;
    final rate = _boostRate;
    _boosting = true;
    _hideTimer?.cancel();
    _applySpeed(rate);
    _showHud(
      Icons.fast_forward_rounded,
      '${rate.toStringAsFixed(rate % 1 == 0 ? 0 : 2)}× 倍速（长按中）',
      null,
    );
  }

  void _onLongPressEnd(LongPressEndDetails details) {
    if (!_boosting) return;
    _boosting = false;
    _applySpeed(_rate);
    _showHud(
      Icons.speed_rounded,
      _rate == 1.0 ? '恢复正常速度' : '${_rate.toStringAsFixed(2)}× 倍速',
      null,
    );
  }

  Future<void> _applySpeed(double value) async {
    try {
      await _controller?.setPlaybackSpeed(value);
    } catch (_) {}
  }

  // ------------------------------------------------------------ 实时下载速度

  void _startSpeedMeter(String url) {
    _stopSpeedMeter();
    final state = _state;
    if (state == null || !state.showSpeedMeter) return;
    final meter = SpeedMeter(
      url: url,
      userAgent: kPlayerUserAgent,
      onSample: (bps) {
        if (!mounted) return;
        setState(() => _speedBps = bps);
      },
    );
    _speedMeter = meter;
    unawaited(meter.start());
  }

  void _stopSpeedMeter() {
    final meter = _speedMeter;
    _speedMeter = null;
    if (meter != null) unawaited(meter.stop());
    _speedBps = null;
  }

  void _onVerticalDragStart(DragStartDetails details) {
    if (_twoFinger) return;
    final width = MediaQuery.of(context).size.width;
    _gestureSide = details.localPosition.dx < width / 2 ? 1 : 2;
    _gestureStartY = details.localPosition.dy;
    _gestureStartValue = _gestureSide == 1 ? _brightness : _volume;
    _gyrating = true;
    _hideTimer?.cancel();
    setState(() => _controlsVisible = true);
  }

  void _onVerticalDragUpdate(DragUpdateDetails details) {
    if (!_gyrating || _twoFinger) return;
    final height = math.max(MediaQuery.of(context).size.height, 1.0);
    final dy = (details.localPosition.dy - _gestureStartY) / height;
    final next = (_gestureStartValue - dy * 1.4).clamp(0.0, 1.0);
    if (_gestureSide == 1) {
      _brightness = next;
      unawaited(ScreenBrightness.instance.setApplicationScreenBrightness(next).catchError((_) {}));
      _showHud(Icons.brightness_6_rounded, '亮度 ${(next * 100).round()}%', next);
    } else if (_gestureSide == 2) {
      _volume = next;
      unawaited(_volumeController.setVolume(next).catchError((_) {}));
      _showHud(Icons.volume_up_rounded, '音量 ${(next * 100).round()}', next);
    }
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    _gyrating = false;
    _gestureSide = 0;
    _scheduleHide();
  }

  // ------------------------------------------------------------ 横向滑动调进度

  /// 滑满一个屏幕宽度对应的进度跨度：按时长自适应，短时间歇剧短一点，长片长一点。
  Duration get _seekSpan {
    final total = _duration.inMilliseconds;
    if (total <= 0) return const Duration(seconds: 90);
    return Duration(milliseconds: (total / 4).clamp(30000, 300000).round());
  }

  void _onHorizontalDragStart(DragStartDetails details) {
    if (_twoFinger || _controller == null || _duration <= Duration.zero) return;
    _hideTimer?.cancel();
    setState(() {
      _controlsVisible = true;
      _seeking = true;
      _seekStartX = details.localPosition.dx;
      _seekStartMs = _position.inMilliseconds.toDouble();
      _seekPreviewMs = _seekStartMs;
    });
    _showHud(
      Icons.swipe_rounded,
      '左右滑动调进度\n${_formatDuration(Duration(milliseconds: _seekStartMs.round()))} / ${_formatDuration(_duration)}',
      _duration.inMilliseconds > 0 ? _seekStartMs / _duration.inMilliseconds : 0,
      persist: true,
    );
  }

  void _onHorizontalDragUpdate(DragUpdateDetails details) {
    if (!_seeking || _twoFinger) return;
    final width = math.max(MediaQuery.of(context).size.width, 1.0);
    final total = _duration.inMilliseconds.toDouble();
    final deltaMs = (details.localPosition.dx - _seekStartX) / width * _seekSpan.inMilliseconds;
    final next = (_seekStartMs + deltaMs).clamp(0.0, total);
    if ((next - _seekPreviewMs).abs() < 1) return;
    setState(() => _seekPreviewMs = next);

    final diff = (next - _seekStartMs).round();
    final sign = diff < 0 ? '-' : '+';
    final arrow = diff < 0 ? Icons.fast_rewind_rounded : Icons.fast_forward_rounded;
    _showHud(
      arrow,
      '${_formatDuration(Duration(milliseconds: next.round()))} / ${_formatDuration(_duration)}'
          '\n$sign${_formatDuration(Duration(milliseconds: diff.abs()))}',
      total > 0 ? next / total : 0,
      persist: true,
    );
  }

  Future<void> _onHorizontalDragEnd(DragEndDetails details) async {
    if (!_seeking) return;
    final target = Duration(milliseconds: _seekPreviewMs.round());
    setState(() => _seeking = false);
    final moved = (target - Duration(milliseconds: _seekStartMs.round())).abs();
    if (moved >= const Duration(seconds: 1)) {
      await _seekTo(target);
      if (!mounted) return;
      _showHud(
        target < Duration(milliseconds: _seekStartMs.round())
            ? Icons.fast_rewind_rounded
            : Icons.fast_forward_rounded,
        '已跳转到 ${_formatDuration(target)}',
        null,
      );
    }
    if (mounted) _scheduleHide();
  }

  void _onHorizontalDragCancel() {
    if (!_seeking) return;
    setState(() => _seeking = false);
    _scheduleHide();
  }

  void _showHud(IconData icon, String text, double? level, {bool persist = false}) {
    setState(() {
      _hudIcon = icon;
      _hudText = text;
      _hudLevel = level;
    });
    _hudTimer?.cancel();
    if (persist) return; // 拖动过程中常显，不由定时器收回
    _hudTimer = Timer(const Duration(milliseconds: 900), () {
      if (!mounted) return;
      setState(() {
        _hudIcon = null;
        _hudText = null;
        _hudLevel = null;
      });
    });
  }

  // ------------------------------------------------------------------ 控件

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (!mounted) return;
      setState(() => _controlsVisible = false);
    });
  }

  void _showControls() {
    if (!mounted) return;
    setState(() => _controlsVisible = true);
    _scheduleHide();
  }

  void _toggleControls() {
    if (_controlsVisible) {
      _hideTimer?.cancel();
      setState(() => _controlsVisible = false);
    } else {
      _showControls();
    }
  }

  Future<void> _seekTo(Duration target) async {
    final controller = _controller;
    if (controller == null) return;
    var value = target;
    if (value < Duration.zero) value = Duration.zero;
    if (_duration > Duration.zero && value > _duration) value = _duration;
    await controller.seekTo(value);
  }

  Future<void> _togglePlay() async {
    final controller = _controller;
    if (controller == null) return;
    if (controller.value.isPlaying) {
      await controller.pause();
    } else {
      if (controller.value.isCompleted) {
        await controller.seekTo(Duration.zero);
      }
      await controller.play();
    }
    _showControls();
  }

  void _showEpisodes() {
    _hideTimer?.cancel();
    setState(() => _controlsVisible = true);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.55,
          minChildSize: 0.3,
          maxChildSize: 0.9,
          builder: (context, controller) {
            // 选集弹窗跟随应用主题：深色模式用深底浅字，浅色模式用白底深字。
            final palette = context.palette;
            final scheme = Theme.of(context).colorScheme;
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 8, 8),
                  child: Row(
                    children: [
                      Text(
                        '选集',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: palette.textPrimary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${widget.groupName} · 共 ${widget.episodes.length} 集',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: palette.textSecondary),
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.of(sheetContext).pop(),
                        icon: Icon(Icons.close, size: 20, color: palette.textSecondary),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: palette.border),
                Expanded(
                  child: ListView.builder(
                    controller: controller,
                    itemCount: widget.episodes.length,
                    itemBuilder: (context, i) {
                      final episode = widget.episodes[i];
                      final selected = i == _index;
                      return ListTile(
                        selected: selected,
                        selectedTileColor: scheme.primary.withValues(alpha: 0.14),
                        leading: selected
                            ? Icon(Icons.play_arrow_rounded, size: 20, color: scheme.primary)
                            : SizedBox(
                                width: 20,
                                child: Center(
                                  child: Text(
                                    '${i + 1}',
                                    style: TextStyle(fontSize: 12, color: palette.textFaint),
                                  ),
                                ),
                              ),
                        title: Text(
                          episode.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            color: selected ? scheme.primary : palette.textPrimary,
                            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                          ),
                        ),
                        onTap: () {
                          Navigator.of(sheetContext).pop();
                          _switchEpisode(i);
                        },
                      );
                    },
                  ),
                ),
              ],
            );
          },
        );
      },
    ).whenComplete(_showControls);
  }

  // ------------------------------------------------------------ 视频比例

  static const List<(String, double?)> _aspectOptions = [
    ('自适应（按片源原始比例）', null),
    ('16 : 9（宽屏）', 16 / 9),
    ('16 : 10', 16 / 10),
    ('4 : 3', 4 / 3),
    ('21 : 9（超宽）', 21 / 9),
    ('2.35 : 1（影院）', 2.35),
    ('1 : 1（方形）', 1.0),
    ('9 : 16（竖屏）', 9 / 16),
    ('3 : 4（竖屏）', 3 / 4),
    ('9 : 21（手机竖屏）', 9 / 21),
  ];

  void _applyAspect(String label, double? ratio) {
    // 换比例等于重新表态方向，撤掉「旋转画面」按钮的临时锁定
    _manualLandscape = null;
    setState(() {
      _aspectOverride = ratio;
      _aspectLabel = label;
    });
    // 选竖屏比例（9:16、3:4）时把屏幕也转到竖屏，不然画面只是缩小一条、
    // 两边还留着大黑边；选宽屏比例则转回横屏。任何方向下都能选，不受当前方向限制。
    final natural = _naturalAspect;
    final effective = ratio ?? natural;
    _applyOrientation(effective);
  }

  /// 弹窗里的胶囊按钮：底色/文字全部跟随主题，浅色模式白底深字、深色模式深底浅字，
  /// 选中态用主题主色的低透明度填充，避免像之前那样白字压在浅灰底上。
  Widget _aspectChip(
    BuildContext context,
    String label,
    bool selected,
    VoidCallback onTap, {
    IconData? icon,
  }) {
    final palette = context.palette;
    final primary = Theme.of(context).colorScheme.primary;
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.fromLTRB(icon == null ? 14 : 10, 9, 14, 9),
        decoration: BoxDecoration(
          color: selected ? primary.withValues(alpha: 0.20) : palette.surfaceHigh,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected ? primary : palette.border,
            width: selected ? 1.2 : 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: selected ? primary : palette.textSecondary),
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 13,
                height: 1.1,
                color: selected ? primary : palette.textPrimary,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 系统级画中画：整页缩成小窗，可以边看边干别的。
  Future<void> _enterPip() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      _toast('还没开始播放');
      return;
    }
    final natural = _naturalAspect;
    final ratio = _aspectOverride ?? natural;
    final ok = await Pip.enter(aspectRatio: ratio);
    if (!mounted) return;
    if (ok) {
      setState(() => _controlsVisible = false);
      _hideTimer?.cancel();
    } else {
      _toast('当前系统不支持画中画');
    }
  }

  void _showAspectSheet() {
    _hideTimer?.cancel();
    setState(() => _controlsVisible = true);
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) {
        final palette = sheetContext.palette;
        return Container(
          color: palette.surface,
          child: SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(sheetContext).size.height * 0.7,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.aspect_ratio_rounded,
                          size: 18,
                          color: palette.textSecondary,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '画面比例',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: palette.textPrimary,
                          ),
                        ),
                        const Spacer(),
                        Flexible(
                          child: Text(
                            _aspectLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: palette.textFaint),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final option in _aspectOptions)
                          _aspectChip(
                            sheetContext,
                            option.$1,
                            _aspectLabel == option.$1,
                            () {
                              Navigator.of(sheetContext).pop();
                              _applyAspect(option.$1, option.$2);
                            },
                          ),
                        _aspectChip(
                          sheetContext,
                          '自定义比例…',
                          _aspectLabel.startsWith('自定义'),
                          () {
                            Navigator.of(sheetContext).pop();
                            _showCustomAspectDialog();
                          },
                          icon: Icons.edit_rounded,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ).whenComplete(_showControls);
  }

  Future<void> _showCustomAspectDialog() async {
    // 不再预填 16 / 10：打开就是要用户自己填，空着更好输入
    final widthController = TextEditingController();
    final heightController = TextEditingController();
    final ratio = await showDialog<double>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('自定义画面比例'),
          content: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: widthController,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '宽',
                    hintText: '如 2.35',
                  ),
                ),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 12),
                child: Text('：'),
              ),
              Expanded(
                child: TextField(
                  controller: heightController,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  textInputAction: TextInputAction.done,
                  decoration: const InputDecoration(
                    labelText: '高',
                    hintText: '如 1',
                  ),
                  onSubmitted: (_) {
                    final w = double.tryParse(widthController.text.trim());
                    final h = double.tryParse(heightController.text.trim());
                    if (w == null || h == null || w <= 0 || h <= 0) {
                      Navigator.of(dialogContext).pop();
                      _toast('比例填写有误');
                      return;
                    }
                    Navigator.of(dialogContext).pop(w / h);
                  },
                ),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: const Text('取消')),
            FilledButton(
              onPressed: () {
                final w = double.tryParse(widthController.text.trim());
                final h = double.tryParse(heightController.text.trim());
                if (w == null || h == null || w <= 0 || h <= 0) {
                  Navigator.of(dialogContext).pop();
                  _toast('比例填写有误');
                  return;
                }
                Navigator.of(dialogContext).pop(w / h);
              },
              child: const Text('确定'),
            ),
          ],
        );
      },
    );
    if (ratio == null || !mounted) return;
    _applyAspect('自定义 ${ratio.toStringAsFixed(2)} : 1', ratio);
  }

  @override
  void dispose() {
    ScreenWake.release();
    Pip.clearListener();
    _saveProgress();
    _hideTimer?.cancel();
    _saveTimer?.cancel();
    _hudTimer?.cancel();
    _session++;
    _releaseController();
    _subtitleRev.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  // ------------------------------------------------------------------ 画面

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          _buildVideo(),
          Listener(
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: _onPointerUp,
            onPointerCancel: _onPointerUp,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleControls,
              onDoubleTap: _togglePlay,
              onVerticalDragStart: _onVerticalDragStart,
              onVerticalDragUpdate: _onVerticalDragUpdate,
              onVerticalDragEnd: _onVerticalDragEnd,
              onHorizontalDragStart: _onHorizontalDragStart,
              onHorizontalDragUpdate: _onHorizontalDragUpdate,
              onHorizontalDragEnd: _onHorizontalDragEnd,
              onHorizontalDragCancel: _onHorizontalDragCancel,
              onLongPressStart: _onLongPressStart,
              onLongPressEnd: _onLongPressEnd,
              onLongPressCancel: () {
                if (_boosting) _onLongPressEnd(const LongPressEndDetails());
              },
            ),
          ),
          if (_buffering && _error == null)
            Center(
              child: SizedBox(
                width: 32,
                height: 32,
                child: CircularProgressIndicator(strokeWidth: 2.4, color: _kTextFaint),
              ),
            ),
          if (_error != null) _buildErrorOverlay(),
          if (!_inPip) ...[
            _buildHud(),
            if (_state?.showSpeedMeter ?? false) _buildSpeedChip(),
            AnimatedOpacity(
              opacity: _controlsVisible ? 1 : 0,
              duration: const Duration(milliseconds: 220),
              child: IgnorePointer(
                ignoring: !_controlsVisible,
                child: _buildControls(),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildVideo() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return const ColoredBox(color: Colors.black);
    }
    final natural = _naturalAspect;
    return Center(
      child: AspectRatio(
        aspectRatio: _aspectOverride ?? natural,
        child: LayoutBuilder(
          builder: (context, constraints) {
            // 字幕按**画面区**而不是整屏排布：画面两侧有黑边时，
            // 字幕仍然压在画面上，不会飘到黑边里
            final area = Size(constraints.maxWidth, constraints.maxHeight);
            return Stack(
              fit: StackFit.expand,
              children: [
                VideoPlayer(controller),
                _buildSubtitleLayer(area),
              ],
            );
          },
        ),
      ),
    );
  }

  /// 打开在线字幕面板：搜索、下载、加载，以及已加载字幕的时间轴微调。
  Future<void> _openSubtitleSheet() async {
    _showControls();
    final pick = await showSubtitleSearchSheet(
      context: context,
      // 用片名而不是集名搜索：「庆余年」比「庆余年 第01集」命中率高得多
      title: widget.vodName,
      current: _subtitle,
      // 面板里改一次偏移就戳一下，暂停状态下画面也能立刻对齐
      onOffsetChanged: () => _subtitleRev.value++,
    );
    // null = 点了面板外面取消。偏移可能已经在面板里调过，那是实时生效的，
    // 这里不用再做什么。
    if (!mounted || pick == null) return;
    setState(() => _subtitle = pick.track);
    if (!mounted) return;
    _toast(pick.track == null ? '已关闭字幕' : '字幕已加载');
  }

  /// 画面上的字幕层。
  ///
  /// 同时监听控制器与 [_subtitleRev]：前者让字幕跟着进度走（约 100ms 一次），
  /// 后者负责暂停时调整偏移后的即时重画。只有这一小块重建，不会带着整个
  /// 播放页每帧刷新。
  Widget _buildSubtitleLayer(Size area) {
    final track = _subtitle;
    if (track == null || track.isEmpty) return const SizedBox.shrink();
    final fontSize = _subtitleFontSize(area);
    return AnimatedBuilder(
      animation: Listenable.merge([_controller, _subtitleRev]),
      builder: (context, _) {
        final cue = track.cueAt(_position.inMilliseconds);
        if (cue == null) return const SizedBox.shrink();
        return IgnorePointer(
          child: Align(
            // 略靠下但留余量：全屏时正好压在控制层上方，不挡进度条
            alignment: const Alignment(0, 0.82),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  // 描边层：纯白字压在浅色画面上会糊掉，加一圈黑边
                  _subtitleText(cue.text, fontSize, outlined: true),
                  _subtitleText(cue.text, fontSize, outlined: false),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _subtitleText(String text, double fontSize, {required bool outlined}) {
    return Text(
      text,
      textAlign: TextAlign.center,
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: fontSize,
        height: 1.28,
        fontWeight: FontWeight.w600,
        color: outlined ? null : Colors.white,
        foreground: outlined
            ? (Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = fontSize * 0.16
              ..strokeJoin = StrokeJoin.round
              ..color = Colors.black)
            : null,
      ),
    );
  }

  /// 字幕字号按**画面短边**换算：横屏全屏、竖屏小窗、半屏右栏都协调。
  /// 档位来自设置页（小 / 标准 / 大 / 特大）。
  double _subtitleFontSize(Size area) {
    const fractions = [0.032, 0.040, 0.048, 0.058];
    final level = (_state?.subtitleSize ?? 1).clamp(0, 3);
    final shortSide = area.isEmpty ? 360.0 : area.shortestSide;
    return (shortSide * fractions[level]).clamp(11.0, 42.0);
  }

  Widget _buildHud() {
    final text = _hudText;
    final icon = _hudIcon;
    if (text == null || icon == null) return const SizedBox.shrink();
    final level = _hudLevel;
    return IgnorePointer(
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          decoration: BoxDecoration(
            color: const Color(0xE6151A24),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0x33FFFFFF)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 26, color: _kText),
              const SizedBox(height: 6),
              Text(
                text,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13, color: _kText, fontWeight: FontWeight.w600),
              ),
              if (level != null) ...[
                const SizedBox(height: 8),
                SizedBox(
                  width: 120,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(
                      value: level,
                      minHeight: 4,
                      backgroundColor: const Color(0x33FFFFFF),
                      valueColor: const AlwaysStoppedAnimation<Color>(_kAccent),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 左上角的实时下载速度小胶囊：只在设置里打开时出现。
  Widget _buildSpeedChip() {
    final bps = _speedBps;
    final text = bps == null ? '↓ 测速中' : '↓ ${_formatSpeed(bps)}';
    return Positioned(
      left: 12,
      top: MediaQuery.paddingOf(context).top + 8,
      child: IgnorePointer(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0x99000000),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_buffering && bps == null) ...[
                const SizedBox(
                  width: 10,
                  height: 10,
                  child: CircularProgressIndicator(strokeWidth: 1.4, color: _kTextFaint),
                ),
                const SizedBox(width: 5),
              ],
              Text(
                text,
                style: const TextStyle(
                  fontSize: 11,
                  height: 1.1,
                  color: _kTextDim,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildErrorOverlay() {
    return Positioned.fill(
      child: ColoredBox(
        color: const Color(0xD9000000),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline_rounded, size: 44, color: _kTextFaint),
                const SizedBox(height: 12),
                const Text('播放失败', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: _kText)),
                const SizedBox(height: 8),
                Text(
                  _error!,
                  maxLines: 4,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, height: 1.5, color: _kTextDim),
                ),
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: _kText,
                        side: const BorderSide(color: Color(0x55FFFFFF)),
                      ),
                      child: const Text('返回'),
                    ),
                    const SizedBox(width: 12),
                    FilledButton(
                      onPressed: () => _openCurrent(),
                      style: FilledButton.styleFrom(
                        backgroundColor: _kAccent,
                        foregroundColor: Colors.black,
                      ),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildControls() {
    return Stack(
      children: [
        Positioned(
          left: 0,
          right: 0,
          top: 0,
          child: Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xE6000000), Colors.transparent],
              ),
            ),
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 4, 12, 16),
                child: Row(
                  children: [
                    IconButton(
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 22, color: _kText),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            widget.vodName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: _kText,
                              shadows: [Shadow(color: Colors.black54, blurRadius: 6)],
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${widget.episodes[_index].name} · ${widget.groupName}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11, color: _kTextDim),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: _subtitle == null ? '字幕' : '字幕（已挂载，点此更换）',
                      onPressed: _openSubtitleSheet,
                      icon: Icon(
                        _subtitle == null
                            ? Icons.subtitles_outlined
                            : Icons.subtitles_rounded,
                        size: 22,
                        color: _subtitle == null ? _kText : _kAccent,
                      ),
                    ),
                    IconButton(
                      tooltip: '选集',
                      onPressed: _showEpisodes,
                      icon: const Icon(Icons.playlist_play_rounded, size: 24, color: _kText),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.bottomCenter,
                end: Alignment.topCenter,
                colors: [Color(0xF2000000), Colors.transparent],
              ),
            ),
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 12, 8, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildProgress(),
                    Row(
                      children: [
                        const SizedBox(width: 4),
                        IconButton(
                          onPressed: _index > 0 ? () => _switchEpisode(_index - 1) : null,
                          icon: const Icon(Icons.skip_previous_rounded, size: 24),
                          color: _kText,
                          disabledColor: _kTextFaint,
                        ),
                        IconButton(
                          iconSize: 38,
                          color: _kText,
                          onPressed: _togglePlay,
                          icon: Icon(
                            _playing ? Icons.pause_circle_filled_rounded : Icons.play_circle_fill_rounded,
                          ),
                        ),
                        IconButton(
                          onPressed: _index < widget.episodes.length - 1
                              ? () => _switchEpisode(_index + 1)
                              : null,
                          icon: const Icon(Icons.skip_next_rounded, size: 24),
                          color: _kText,
                          disabledColor: _kTextFaint,
                        ),
                        const Spacer(),
                        PopupMenuButton<double>(
                          tooltip: '倍速',
                          initialValue: _rate,
                          onSelected: (value) async {
                            setState(() => _rate = value);
                            await _controller?.setPlaybackSpeed(value);
                            _showControls();
                          },
                          itemBuilder: (context) => const [
                            PopupMenuItem(value: 0.5, child: Text('0.5×')),
                            PopupMenuItem(value: 0.75, child: Text('0.75×')),
                            PopupMenuItem(value: 1.0, child: Text('1.0× 正常')),
                            PopupMenuItem(value: 1.25, child: Text('1.25×')),
                            PopupMenuItem(value: 1.5, child: Text('1.5×')),
                            PopupMenuItem(value: 2.0, child: Text('2.0×')),
                            PopupMenuItem(value: 3.0, child: Text('3.0×')),
                          ],
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            decoration: BoxDecoration(
                              color: const Color(0x26FFFFFF),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Text(
                              '${_rate.toStringAsFixed(_rate == 1.0 ? 1 : 2)}×',
                              style: const TextStyle(
                                fontSize: 12,
                                color: _kText,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '旋转画面（横屏 / 竖屏）',
                          onPressed: _toggleRotation,
                          icon: const Icon(Icons.screen_rotation_alt_rounded, size: 24, color: _kText),
                        ),
                        IconButton(
                          tooltip: '画面比例：$_aspectLabel',
                          onPressed: _showAspectSheet,
                          icon: const Icon(Icons.aspect_ratio_rounded, size: 24, color: _kText),
                        ),
                        if (_pipSupported)
                          IconButton(
                            tooltip: '画中画',
                            onPressed: _enterPip,
                            icon: const Icon(
                              Icons.picture_in_picture_alt_rounded,
                              size: 24,
                              color: _kText,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildProgress() {
    final duration = _duration;
    final maxMs = duration.inMilliseconds > 0 ? duration.inMilliseconds : 1;
    final currentMs = _seeking
        ? _seekPreviewMs
        : (_dragging ? _dragValue : _position.inMilliseconds.toDouble());
    final value = currentMs.clamp(0.0, maxMs.toDouble()).toDouble();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            activeTrackColor: _kAccent,
            inactiveTrackColor: const Color(0x4DFFFFFF),
            thumbColor: _kText,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
          ),
          child: Slider(
            min: 0,
            max: maxMs.toDouble(),
            value: value,
            onChangeStart: (v) {
              _hideTimer?.cancel();
              setState(() {
                _dragging = true;
                _dragValue = v;
              });
            },
            onChanged: (v) => setState(() => _dragValue = v),
            onChangeEnd: (v) async {
              setState(() => _dragging = false);
              await _seekTo(Duration(milliseconds: v.round()));
              _showControls();
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            children: [
              Text(
                _formatDuration(
                  _seeking
                      ? Duration(milliseconds: _seekPreviewMs.round())
                      : (_dragging ? Duration(milliseconds: _dragValue.round()) : _position),
                ),
                style: const TextStyle(fontSize: 12, color: _kTextDim),
              ),
              const Spacer(),
              Text(
                duration.inMilliseconds > 0 ? _formatDuration(duration) : '--:--',
                style: const TextStyle(fontSize: 12, color: _kTextDim),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

String _formatDuration(Duration value) {
  final hours = value.inHours;
  final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
}

/// 速度显示：小于 1 MB/s 用 KB/s，其余用 MB/s，都保留一位小数。
String _formatSpeed(double bytesPerSecond) {
  if (bytesPerSecond <= 0) return '0 KB/s';
  final kb = bytesPerSecond / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(kb < 100 ? 1 : 0)} KB/s';
  return '${(kb / 1024).toStringAsFixed(1)} MB/s';
}
