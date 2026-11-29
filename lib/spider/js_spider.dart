import 'package:flutter/foundation.dart';
import 'package:flutter_js/flutter_js.dart';
import 'package:flutter_js/quickjs/quickjs_runtime2.dart';
import 'package:sync_http/sync_http.dart';

/// 实验性的 TVBox `type:3` / drpy JS 爬虫运行时。
///
/// 目前只做「探底验证」：
/// - 用 flutter_js（安卓走 QuickJS FFI）加载 drpy 脚本；
/// - 把宿主函数 `req` / `log` 同步注入到 JS 全局，其中 `req` 用
///   `sync_http` 做真正的阻塞 HTTP（drpy 内部的 `req()` 是同步调用）；
/// - 只暴露 `eval` / `loadScript` / `call` 三个口子，真正的站点解析
///   等验证通过后再接进 `CmsSource`。
///
/// 注意：`req` 是同步阻塞的，长请求会卡住 UI 线程，所以只适合在
/// 自检页里跑，别在列表页直接用。
class JsSpider {
  JsSpider({this.userAgent = 'okhttp/3.15'}) {
    _runtime = getJavascriptRuntime(xhr: false);
    _installHostFunctions();
  }

  final String userAgent;

  late final JavascriptRuntime _runtime;

  /// JS 里调用过 `req` 的地址，自检时用来判断脚本到底想抓什么。
  final List<String> requestedUrls = <String>[];

  /// 脚本里 `log()` 输出的内容。
  final List<String> logs = <String>[];

  bool _disposed = false;

  void _installHostFunctions() {
    // 和包内部装 sendMessage 一样的做法：拿一个 setter 函数，再用它把
    // Dart 闭包装到 globalThis 上（JSInvokable 是同步调用）。
    final setter = _runtime.evaluate('(k, v) => { this[k] = v; }').rawResult;
    if (setter is JSInvokable) {
      setter.invoke(<dynamic>[
        'req',
        (dynamic url, [dynamic options, dynamic extra]) =>
            _syncRequest('$url', options),
      ]);
      setter.invoke(<dynamic>[
        'log',
        (dynamic message, [dynamic extra]) {
          logs.add('$message');
          return null;
        },
      ]);
      setter.invoke(<dynamic>[
        'joinUrl',
        (dynamic base, [dynamic path, dynamic extra]) =>
            _joinUrl('$base', '$path'),
      ]);
    }
  }

  /// 同步 GET（可选 POST / 自定义头），返回响应体文本，出错返回空串。
  String _syncRequest(String url, dynamic options) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return '';
    requestedUrls.add(trimmed);
    try {
      final uri = Uri.parse(trimmed);
      final method = _optionText(options, 'method')?.toUpperCase() ?? 'GET';
      final request = method == 'POST'
          ? SyncHttpClient.postUrl(uri)
          : SyncHttpClient.getUrl(uri);
      request.headers.set('User-Agent', userAgent);
      final headerMap = _optionMap(options, 'headers');
      if (headerMap != null) {
        for (final entry in headerMap.entries) {
          request.headers.set('${entry.key}', '${entry.value}');
        }
      }
      if (method == 'POST') {
        final data = _optionText(options, 'data') ??
            _optionText(options, 'body') ??
            '';
        request.write(data);
      }
      final response = request.close();
      return response.body ?? '';
    } catch (error) {
      logs.add('req 失败：$trimmed → $error');
      return '';
    }
  }

  String _joinUrl(String base, String path) {
    if (base.isEmpty) return path;
    if (path.isEmpty) return base;
    try {
      return Uri.parse(base).resolve(path).toString();
    } catch (_) {
      return path.startsWith('http') ? path : '$base$path';
    }
  }

  static Map<dynamic, dynamic>? _optionMap(dynamic options, String key) {
    if (options is Map) {
      final value = options[key];
      if (value is Map) return value;
    }
    return null;
  }

  static String? _optionText(dynamic options, String key) {
    if (options is Map) {
      final value = options[key];
      if (value != null) return '$value';
    }
    return null;
  }

  /// 执行一段 JS，返回字符串结果（出错时返回错误文本）。
  String eval(String js) {
    if (_disposed) return 'engine disposed';
    final result = _runtime.evaluate(js);
    if (result.isError) return 'ERROR: ${result.stringResult}';
    return result.stringResult;
  }

  /// 加载脚本文件内容（drpy2.min.js 之类）。
  void loadScript(String script) {
    if (_disposed) return;
    _runtime.evaluate(script, sourceUrl: 'spider.js');
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    try {
      _runtime.dispose();
    } catch (error) {
      debugPrint('JS runtime dispose failed: $error');
    }
  }
}
