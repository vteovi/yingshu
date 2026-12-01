import 'package:flutter/services.dart';

/// Android 系统级「画中画」（Picture-in-Picture）通道。
///
/// 进入后整个播放页会被系统缩成小窗叠在桌面/其他 App 上，
/// 退出小窗（点小窗里的全屏按钮）会回到 App 的播放页。
class Pip {
  Pip._();

  static const MethodChannel _channel = MethodChannel('com.yingshu.player/pip');
  static bool? _supported;
  static void Function(bool inPip)? _listener;

  /// 当前设备是否支持画中画。
  static Future<bool> isSupported() async {
    if (_supported != null) return _supported!;
    try {
      final value = await _channel.invokeMethod<bool>('isSupported');
      _supported = value ?? false;
    } catch (_) {
      _supported = false;
    }
    return _supported!;
  }

  /// 进入画中画。[aspectRatio] 传视频本身的宽高比（小于 1 表示竖屏）。
  static Future<bool> enter({required double aspectRatio}) async {
    final ratio = (!aspectRatio.isFinite || aspectRatio <= 0) ? 16 / 9 : aspectRatio;
    try {
      final ok = await _channel.invokeMethod<bool>('enter', {
        'aspectRatio': ratio,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 已经在画中画里时，画面比例变了（16:9 广告 → 9:16 正片）就同步小窗比例，
  /// 让系统把窗口从横的重新排成竖的，别在 16:9 小窗里给竖屏画面留两条黑边。
  static Future<void> updateAspect({required double aspectRatio}) async {
    final ratio = (!aspectRatio.isFinite || aspectRatio <= 0) ? 16 / 9 : aspectRatio;
    try {
      await _channel.invokeMethod<bool>('updateAspect', {
        'aspectRatio': ratio,
      });
    } catch (_) {
      // 老系统或个别 ROM 不支持动态改比例时静默忽略，小窗保持进入时的比例
    }
  }

  /// 监听画中画状态变化（进入 / 退出）。
  static void listen(void Function(bool inPip) listener) {
    _listener = listener;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'pipChanged') {
        _listener?.call(call.arguments == true);
      }
      return null;
    });
  }

  static void clearListener() {
    _listener = null;
  }
}
