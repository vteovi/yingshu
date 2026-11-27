import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 设备上能接住视频地址的一个应用（由原生侧查询已安装应用得到）。
class ExternalPlayerInfo {
  final String package;
  final String label;

  const ExternalPlayerInfo({required this.package, required this.label});
}

/// 「用第三方播放器打开」：把解析后的视频地址交给系统。
///
/// - 未指定 [package]：弹系统选择器，由用户在 VLC / MX Player 里挑一个。
/// - 指定了 [package]（设置里的「外部播放器」）：直接调起那一个，不再弹窗。
class ExternalPlayer {
  ExternalPlayer._();

  static const MethodChannel _channel =
      MethodChannel('com.yingshu.player/external_player');

  /// 返回值：`ok` 已打开 / `no_player` 指定的播放器接不住这个地址 /
  /// `no_app` 设备上没有能播视频的应用 / `error` 系统层失败。
  static Future<String> open(
    String url, {
    String title = '',
    String? package,
  }) async {
    try {
      final status = await _channel.invokeMethod<String>('open', {
        'url': url,
        'title': title,
        'package': package ?? '',
      });
      return status ?? 'error';
    } catch (error) {
      debugPrint('外部播放失败：$error');
      return 'error';
    }
  }

  /// 列出设备上能播视频的应用，供设置页「外部播放器」选择。
  /// 非 Android 或查询失败时返回空列表，不影响其它设置。
  static Future<List<ExternalPlayerInfo>> listPlayers() async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw = await _channel.invokeListMethod<dynamic>(
            'listExternalPlayers',
          ) ??
          const <dynamic>[];
      return raw
          .map((item) {
            final map = Map<dynamic, dynamic>.from(item as Map);
            return ExternalPlayerInfo(
              package: (map['package'] ?? '').toString(),
              label: (map['label'] ?? '').toString(),
            );
          })
          .where((item) => item.package.isNotEmpty && item.label.isNotEmpty)
          .toList();
    } catch (error) {
      debugPrint('查询外部播放器失败：$error');
      return const [];
    }
  }
}
