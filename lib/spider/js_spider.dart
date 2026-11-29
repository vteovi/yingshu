import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_js/flutter_js.dart';
import 'package:flutter_js/quickjs/quickjs_runtime2.dart';

/// 实验性的 TVBox `type:3` / drpy JS 爬虫运行时。
///
/// 设计要点：
/// - QuickJS 跑在**后台 isolate** 里（见 `js_worker.dart`），不会卡 UI；
/// - 宿主函数 `req` / `log` / `joinUrl` 同步注入到 JS 全局；
/// - `req` 走本地同步代理 `SyncProxyServer`：JS 侧用阻塞 socket，
///   代理侧用 `HttpClient` 真正发请求，于是 https 也能用。
class JsSpider {
  JsSpider({
    required this.proxyPort,
    this.userAgent = 'okhttp/3.15',
    this.moduleBaseUrl,
    this.assetBaseUrl,
  }) {
    _runtime = QuickJsRuntime2(
      moduleHandler: _moduleSource,
      timeout: 40000,
    );
    _installHostFunctions();
  }

  /// 本地同步代理的端口（由 UI isolate 启动后传进来）。
  final int proxyPort;

  final String userAgent;

  /// drpy 脚本自身所在目录，用来解析 `./xxx.js`、`../js/xxx.js`。
  final String? moduleBaseUrl;

  /// 解析 `assets://js/lib/xxx.js` 时替换成的真实地址前缀。
  final String? assetBaseUrl;

  final Map<String, String> _moduleCache = <String, String>{};

  late final QuickJsRuntime2 _runtime;

  /// JS 里调用过 `req` 的地址，自检时用来判断脚本到底想抓什么。
  final List<String> requestedUrls = <String>[];

  /// 脚本里 `log()` 输出的内容。
  final List<String> logs = <String>[];

  bool _disposed = false;

  /// 解析 drpy 的 `import`：模块名 → 真实 URL → 脚本源码。
  String _moduleSource(String name) {
    final cached = _moduleCache[name];
    if (cached != null) return cached;
    final url = resolveModule(name);
    if (url == null) {
      logs.add('模块找不到：$name');
      return '';
    }
    var source = _syncRequest(url, null);
    var usedUrl = url;
    final alternate = _alternateUrl(url);
    if (source.isEmpty && alternate != null) {
      logs.add('主地址失败，改直连：$alternate');
      source = _syncRequest(alternate, null);
      usedUrl = alternate;
    }
    if (source.isEmpty) {
      logs.add('模块下载为空：$name → $url');
      return '';
    }
    if (source.length < 300) {
      logs.add('模块内容过短（${source.length} 字符）：${source.replaceAll('\n', ' ')}');
    }
    logs.add('模块已加载：$name → $usedUrl（${source.length} 字符）');
    _moduleCache[name] = source;
    return source;
  }

  /// 代理前缀下载失败时，退回直连 GitHub 的地址。
  static String? _alternateUrl(String url) {
    const proxies = <String>[
      'https://ghproxy.net/',
      'https://gh-proxy.com/',
      'https://gh-proxy.net/',
      'https://ghfast.top/',
    ];
    for (final proxy in proxies) {
      if (url.startsWith(proxy)) {
        final inner = url.substring(proxy.length);
        if (inner.startsWith('http')) return inner;
      }
    }
    return null;
  }

  /// 把 `assets://`、`./`、`../` 这类模块名换成真实地址。
  String? resolveModule(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    if (trimmed.startsWith('assets://')) {
      final assetBase = assetBaseUrl;
      if (assetBase == null) return null;
      var path = trimmed.substring('assets://'.length);
      // 配置里常见 assets://js/lib/x.js，资产目录只需补齐文件名
      if (path.contains('/')) path = path.substring(path.lastIndexOf('/') + 1);
      if (!assetBase.endsWith('/')) return '$assetBase/$path';
      return '$assetBase$path';
    }
    final base = moduleBaseUrl;
    if (base == null) return null;
    final normalized = base.endsWith('/') ? base : '$base/';
    if (trimmed.startsWith('/')) return '$normalized${trimmed.substring(1)}';
    try {
      return Uri.parse(normalized).resolve(trimmed).toString();
    } catch (_) {
      return null;
    }
  }

  /// 把模块的导出挂到 globalThis（drpy 的 init/home 都在模块作用域里，
  /// 普通 eval 看不到）。
  String exposeModule(String name, {String globalName = '__drpy'}) {
    final code = "import * as m from '$name'; globalThis.$globalName = m; 'ok';";
    final result =
        _runtime.evaluate(code, name: '<import>', evalFlags: JSEvalFlag.MODULE);
    if (result.isError) {
      final message = '模块导出挂载失败：$name → ${result.stringResult}';
      logs.add(message);
      return message;
    }
    return '模块导出已挂到 globalThis.$globalName';
  }

  /// 以 ES 模块方式加载脚本（drpy2.min.js 全是 import，普通 eval 会语法错误）。
  String loadModule(String source, {required String name}) {
    final result =
        _runtime.evaluate(source, name: name, evalFlags: JSEvalFlag.MODULE);
    if (result.isError) {
      final message = '模块加载失败：$name → ${result.stringResult}';
      logs.add(message);
      return message;
    }
    return '模块加载完成：$name';
  }

  /// drpy 假定宿主已提供 `pdfh / pdfa / pd`（TVBox 里是 Java 实现的 jsoup 选择器）。
  /// 这里用 cheerio 顶上，否则加载 drpy 会直接 `ReferenceError: 'pdfh' is not defined`。
  static const String _parserBootstrap = r'''
(function () {
  var c = globalThis.__cheerio;
  if (!c || typeof c.load !== 'function') return 'no-cheerio';
  var ATTR = /^(href|src|style|title|alt|value|url|poster|data-[a-z0-9_-]+|onclick|target|type|name|content)$/i;
  var TAG = /^(a|b|i|p|li|ul|div|span|img|em|td|tr|table|body|html|h[1-6]|br|input|form|strong|small|font|video|source|iframe|hr|dd|dt|dl|nav|header|footer)$/i;
  function splitRule(rule) {
    var steps = String(rule == null ? '' : rule).split('&&')
      .map(function (s) { return s.trim(); })
      .filter(function (s) { return s.length > 0; });
    var tail = '';
    if (steps.length > 1) {
      var last = steps[steps.length - 1];
      if (last === 'Text' || last === 'Html' || last === 'text' || last === 'html') {
        tail = last; steps.pop();
      } else if (ATTR.test(last) && !TAG.test(last) && !/[.#\[\] >+~*:]/.test(last)) {
        tail = '@' + last.replace(/^@/, ''); steps.pop();
      }
    } else if (steps.length === 1) {
      var only = steps[0];
      if (only === 'Text' || only === 'Html') { tail = only; steps.pop(); }
    }
    return { sel: steps.join(' '), tail: tail };
  }
  function pick(html, rule) {
    var p = splitRule(rule);
    if (!p.sel) return { nodes: null, tail: p.tail };
    var doc = c.load(String(html == null ? '' : html));
    return { doc: doc, nodes: doc(p.sel), tail: p.tail };
  }
  function valueOf(node, tail) {
    if (!node || !node.length) return '';
    var el = node.first();
    if (tail === 'Html' || tail === 'html') return el.html() || '';
    if (tail.indexOf('@') === 0) return el.attr(tail.slice(1)) || '';
    return el.text().trim();
  }
  globalThis.pdfh = function (html, rule) {
    try { var r = pick(html, rule); return valueOf(r.nodes, r.tail); }
    catch (e) {
      if (globalThis.log) globalThis.log('pdfh 失败：' + rule + ' → ' + (e && e.message));
      return '';
    }
  };
  globalThis.pdfa = function (html, rule) {
    try {
      var r = pick(html, rule);
      var arr = [];
      if (!r.nodes || !r.nodes.length) return arr;
      r.nodes.each(function (i, el) {
        if (r.tail.indexOf('@') === 0) arr.push(c(el).attr(r.tail.slice(1)) || '');
        else if (r.tail === 'Text' || r.tail === 'text') arr.push(c(el).text().trim());
        else arr.push(c.html(el));
      });
      return arr;
    } catch (e) {
      if (globalThis.log) globalThis.log('pdfa 失败：' + rule + ' → ' + (e && e.message));
      return [];
    }
  };
  globalThis.pd = function (html, rule, base) {
    try {
      var v = globalThis.pdfh(html, rule);
      if (!v) return '';
      if (/^http/i.test(v)) return v;
      return globalThis.joinUrl ? globalThis.joinUrl(String(base || ''), v) : v;
    } catch (e) { return ''; }
  };
  return 'parser-ready';
})();
''';

  /// 把 cheerio 和 drpy 需要的选择器函数装进全局。
  String installHtmlParser() {
    final probe = _runtime.evaluate(
      "import * as c from 'assets://js/lib/cheerio.min.js';\n"
          "globalThis.__cheerio = (c && typeof c.load === 'function') ? c : "
          "((c && c.default && typeof c.default.load === 'function') ? c.default : null);\n"
          "'ok';",
      name: '<cheerio>',
      evalFlags: JSEvalFlag.MODULE,
    );
    if (probe.isError) {
      final message = 'cheerio 载入失败：${probe.stringResult}';
      logs.add(message);
      return message;
    }
    logs.add('cheerio 已挂载：typeof load = '
        '${eval('typeof (globalThis.__cheerio && globalThis.__cheerio.load)')}');
    final result = _runtime.evaluate(_parserBootstrap, name: '<parser>');
    if (result.isError) {
      final message = '选择器注入失败：${result.stringResult}';
      logs.add(message);
      return message;
    }
    final message = '选择器注入：${result.stringResult}';
    logs.add(message);
    return message;
  }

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

  /// 阻塞式请求：把目标 URL 交给本地代理，代理用 HttpClient 去拉。
  String _syncRequest(String url, dynamic options) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return '';
    requestedUrls.add(trimmed);
    try {
      final method = (_optionText(options, 'method') ?? 'GET').toUpperCase();
      final body = _optionText(options, 'data') ??
          _optionText(options, 'body') ??
          '';
      final headerMap = _optionMap(options, 'headers');
      final query = <String, String>{'u': trimmed, 'm': method};
      if (body.isNotEmpty) {
        query['b'] = base64Url.encode(utf8.encode(body));
      }
      if (headerMap != null && headerMap.isNotEmpty) {
        final map = <String, String>{
          for (final entry in headerMap.entries) '${entry.key}': '${entry.value}',
        };
        query['h'] = base64Url.encode(utf8.encode(jsonEncode(map)));
      }
      final path = '/fetch?${Uri(queryParameters: query).query}';
      final response = _socketRequest(path);
      if (response == null) return '';
      return response;
    } catch (error) {
      logs.add('req 失败：$trimmed → $error');
      return '';
    }
  }

  /// 用阻塞 socket 打本地代理，拿到「头部 + 正文」后按类型解码。
  String? _socketRequest(String path) {
    RawSynchronousSocket socket;
    try {
      socket = RawSynchronousSocket.connectSync('127.0.0.1', proxyPort);
    } catch (error) {
      logs.add('连本地代理失败：$error');
      return null;
    }
    try {
      socket.writeFromSync(latin1.encode('GET $path HTTP/1.1\r\n'
          'Host: 127.0.0.1\r\n'
          'Connection: close\r\n'
          '\r\n'));
      final buffer = <int>[];
      var headerEnd = -1;
      var expected = -1;
      var isBinary = false;
      for (var i = 0; i < 4000; i++) {
        final chunk = socket.readSync(1024);
        if (chunk == null || chunk.isEmpty) break;
        buffer.addAll(chunk);
        if (headerEnd < 0) {
          headerEnd = _indexOfHeaderEnd(buffer);
          if (headerEnd >= 0) {
            final head = latin1.decode(buffer.sublist(0, headerEnd + 4));
            expected = _headerInt(head, 'content-length') ?? 0;
            isBinary = _headerValue(head, 'x-body-binary') == '1';
            logs.add('代理回应 ${head.split('\r\n').first} · Content-Length=$expected');
          }
        }
        if (headerEnd >= 0 && buffer.length - headerEnd - 4 >= expected) break;
      }
      if (headerEnd < 0) {
        logs.add('代理响应缺少头部：$path');
        return null;
      }
      final bodyBytes = buffer.sublist(headerEnd + 4);
      if (bodyBytes.length != expected) {
        logs.add('代理返回字节数不符：声明 $expected，实际 ${bodyBytes.length}');
      }
      final text = isBinary
          ? latin1.decode(bodyBytes, allowInvalid: true)
          : utf8.decode(bodyBytes, allowMalformed: true);
      // QuickJS 侧把 Dart 字符串转 JS 字符串时遇到 \u0000 会直接截断（图片这类
      // 二进制内容第 5 个字节就是 NUL），所以这里先剔除，避免“只有 4 个字符”。
      if (text.contains('\u0000')) {
        logs.add('正文含 NUL，已剔除（原始 ${text.length} 字符）');
        return text.replaceAll('\u0000', '');
      }
      return text;
    } finally {
      try {
        socket.closeSync();
      } catch (_) {}
    }
  }

  static int _indexOfHeaderEnd(List<int> bytes) {
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  static String? _headerValue(String head, String name) {
    for (final line in head.split('\r\n')) {
      final lower = line.toLowerCase();
      if (lower.startsWith('$name:')) {
        return line.substring(name.length + 1).trim();
      }
    }
    return null;
  }

  static int? _headerInt(String head, String name) =>
      int.tryParse(_headerValue(head, name) ?? '');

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
