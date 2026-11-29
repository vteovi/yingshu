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
    this.localModules,
  }) {
    _runtime = QuickJsRuntime2(
      moduleHandler: _moduleSource,
      // 不设 timeout：flutter_js 的 timeout 靠从 Dart 侧中断 QuickJS，
      // 加载大模块（cheerio 345KB）时被打断会把原生运行时留在半死状态，
      // 之后一旦再回调到 Dart 就是 SIGSEGV。
    );
    _installHostFunctions();
  }

  /// 本地同步代理的端口（由 UI isolate 启动后传进来）。
  final int proxyPort;

  final String userAgent;

  /// drpy 脚本自身所在目录，用来解析 `./xxx.js`、`../js/xxx.js`。
  final String? moduleBaseUrl;

  /// 打包进 `assets/js/` 的依赖（文件名 → 内容），有就优先本地，不再联网。
  final Map<String, String>? localModules;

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
    // 内置在 assets/js 里的依赖优先用本地副本（不走网络、不受 GitHub 可达性影响）
    final baseName = name.contains('/') ? name.substring(name.lastIndexOf('/') + 1) : name;
    final builtin = localModules?[baseName] ?? localModules?[name];
    if (builtin != null && builtin.length > 100) {
      logs.add('本地模块：$baseName（${builtin.length} 字符）');
      _moduleCache[name] = builtin;
      return builtin;
    }
    var source = _syncRequest(url, null);
    var usedUrl = url;
    final alternate = _alternateUrl(url);
    if (_badModuleBody(source) && alternate != null) {
      logs.add('主地址返回的不是脚本（${source.length} 字符），改直连：$alternate');
      source = _syncRequest(alternate, null);
      usedUrl = alternate;
    }
    if (source.isEmpty || _badModuleBody(source)) {
      logs.add('模块下载失败：$name → $usedUrl（${source.length} 字符）'
          '${source.length < 300 ? '：${source.replaceAll('\n', ' ')}' : ''}');
      return '';
    }
    logs.add('模块已加载：$name → $usedUrl（${source.length} 字符）');
    _moduleCache[name] = source;
    return source;
  }

  /// 代理返回的 HTML 错误页 / 502 之类，不能当成脚本缓存，否则后面每次都语法错。
  static bool _badModuleBody(String source) {
    final head = source.trimLeft();
    if (head.isEmpty) return true;
    if (head.startsWith('<')) return true;
    if (head.length < 240 &&
        (head.contains('Bad Gateway') ||
            head.contains('404: Not Found') ||
            head.contains('Not Found') ||
            head.contains('Server Error'))) {
      return true;
    }
    return false;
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
    final code = "import * as m from '$name';\n"
        "var d = (m && m.default) ? m.default : m;\n"
        "globalThis.$globalName = d;\n"
        "['init','home','homeVod','category','detail','play','search','proxy','sniffer','isVideo']"
        ".forEach(function (k) { if (d && typeof d[k] === 'function') globalThis[k] = d[k]; });\n"
        "typeof (d && d.init);";
    final result =
        _runtime.evaluate(code, name: '<import>', evalFlags: JSEvalFlag.MODULE);
    if (result.isError) {
      final message = '模块导出挂载失败：$name → ${result.stringResult}';
      logs.add(message);
      return message;
    }
    return '模块导出已挂到 globalThis.$globalName（init=${result.stringResult}）';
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
          // cheerio.min.js 是「默认导出」才是真正的 cheerio 函数：
          // 命名空间里的 c.html / c(el) 是残缺的转发（调起来报 e is not a function），
          // 必须取 c.default。
          "var real = null;\n"
          "if (c && typeof c.default === 'function' && typeof c.default.load === 'function') real = c.default;\n"
          "else if (typeof c === 'function' && typeof c.load === 'function') real = c;\n"
          "else if (c && typeof c.load === 'function' && typeof c.html === 'function') real = c;\n"
          "globalThis.__cheerio = real;\n"
          "typeof (globalThis.__cheerio && globalThis.__cheerio.load);",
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

  /// drpy 还按 TVBox 的习惯依赖 `console`、`print`、`request`、`base64*`、`md5`。
  static const String _shimBootstrap = r'''
(function () {
  var logger = globalThis.log || function () {};
  if (!globalThis.console) {
    globalThis.console = { log: logger, info: logger, warn: logger, error: logger, debug: logger };
  }
  if (!globalThis.print) globalThis.print = globalThis.log;
  // drpy 的 request() 约定是「直接返回正文」，和带 content 的 req 分开
  if (!globalThis.request) {
    globalThis.request = function (url, options) {
      var r = globalThis.req ? globalThis.req(url, options) : '';
      if (r && typeof r === 'object') return r.content == null ? '' : String(r.content);
      return r == null ? '' : String(r);
    };
  }

  if (!globalThis.local) {
    globalThis.local = {
      get: function (k, d) {
        var v = globalThis.__localGet ? globalThis.__localGet(String(k)) : null;
        if (v === null || v === undefined || v === '') return d === undefined ? '' : d;
        return v;
      },
      set: function (k, v) {
        if (globalThis.__localSet) globalThis.__localSet(String(k), String(v));
      },
      delete: function (k) {
        if (globalThis.__localDel) globalThis.__localDel(String(k));
      },
      clear: function () {
        if (globalThis.__localClear) globalThis.__localClear();
      }
    };
  }
  if (!globalThis.toast) globalThis.toast = globalThis.log;

  var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function utf8Bytes(str) {
    var out = [], i = 0, c, c2;
    str = String(str == null ? '' : str);
    while (i < str.length) {
      c = str.charCodeAt(i++);
      if (c < 128) out.push(c);
      else if (c < 2048) { out.push(192 | (c >> 6), 128 | (c & 63)); }
      else if (c >= 0xD800 && c <= 0xDBFF && i < str.length) {
        c2 = str.charCodeAt(i++);
        c = 0x10000 + ((c & 0x3FF) << 10) + (c2 & 0x3FF);
        out.push(240 | (c >> 18), 128 | ((c >> 12) & 63), 128 | ((c >> 6) & 63), 128 | (c & 63));
      } else { out.push(224 | (c >> 12), 128 | ((c >> 6) & 63), 128 | (c & 63)); }
    }
    return out;
  }
  if (!globalThis.base64Encode) {
    globalThis.base64Encode = function (s) {
      var b = utf8Bytes(s), out = '', i;
      for (i = 0; i + 2 < b.length; i += 3) {
        var t = (b[i] << 16) | (b[i + 1] << 8) | b[i + 2];
        out += B64[(t >> 18) & 63] + B64[(t >> 12) & 63] + B64[(t >> 6) & 63] + B64[t & 63];
      }
      var rest = b.length - i;
      if (rest === 1) {
        var t1 = b[i] << 16;
        out += B64[(t1 >> 18) & 63] + B64[(t1 >> 12) & 63] + '==';
      } else if (rest === 2) {
        var t2 = (b[i] << 16) | (b[i + 1] << 8);
        out += B64[(t2 >> 18) & 63] + B64[(t2 >> 12) & 63] + B64[(t2 >> 6) & 63] + '=';
      }
      return out;
    };
  }
  if (!globalThis.base64Decode) {
    globalThis.base64Decode = function (s) {
      var str = String(s == null ? '' : s).replace(/[^A-Za-z0-9+/=]/g, ''), out = '', i, buf = [], b;
      for (i = 0; i < str.length; i += 4) {
        var a = B64.indexOf(str[i]), bb = B64.indexOf(str[i + 1]);
        var c = B64.indexOf(str[i + 2]), d = B64.indexOf(str[i + 3]);
        buf.push(((a << 2) | (bb >> 4)) & 255);
        if (c >= 0) buf.push((((bb & 15) << 4) | (c >> 2)) & 255);
        if (d >= 0) buf.push((((c & 3) << 6) | d) & 255);
      }
      for (b = 0; b < buf.length; b++) out += String.fromCharCode(buf[b]);
      return out;
    };
  }

  if (!globalThis.md5) {
    var S = [7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
             5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
             4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
             6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21];
    var K = [];
    for (var k = 0; k < 64; k++) K[k] = (Math.abs(Math.sin(k + 1)) * 4294967296) | 0;
    globalThis.md5 = function (input) {
      var bytes = utf8Bytes(input), n = bytes.length, i, words = [];
      for (i = 0; i < n; i++) words[i >> 2] = (words[i >> 2] || 0) | (bytes[i] << ((i % 4) * 8));
      words[n >> 2] = (words[n >> 2] || 0) | (0x80 << ((n % 4) * 8));
      var total = (((n + 8) >> 6) + 1) * 16;
      while (words.length < total) words.push(0);
      words[total - 2] = (n * 8) & 0xFFFFFFFF;
      words[total - 1] = Math.floor(n / 536870912);
      var a0 = 0x67452301, b0 = 0xEFCDAB89, c0 = 0x98BADCFE, d0 = 0x10325476;
      for (var off = 0; off < total; off += 16) {
        var A = a0, B = b0, C = c0, D = d0;
        for (i = 0; i < 64; i++) {
          var F, g;
          if (i < 16) { F = (B & C) | (~B & D); g = i; }
          else if (i < 32) { F = (D & B) | (~D & C); g = (5 * i + 1) % 16; }
          else if (i < 48) { F = B ^ C ^ D; g = (3 * i + 5) % 16; }
          else { F = C ^ (B | ~D); g = (7 * i) % 16; }
          F = (F + A + K[i] + (words[off + g] || 0)) | 0;
          A = D; D = C; C = B;
          B = (B + ((F << S[i]) | (F >>> (32 - S[i]))) | 0) | 0;
        }
        a0 = (a0 + A) | 0; b0 = (b0 + B) | 0; c0 = (c0 + C) | 0; d0 = (d0 + D) | 0;
      }
      var hex = function (v) {
        var s = '', j;
        for (j = 0; j < 4; j++) {
          var byte = (v >> (j * 8)) & 255;
          s += (byte < 16 ? '0' : '') + byte.toString(16);
        }
        return s;
      };
      return hex(a0) + hex(b0) + hex(c0) + hex(d0);
    };
  }
  return 'shims-ready';
})();
''';

  String installShims() {
    final result = _runtime.evaluate(_shimBootstrap, name: '<shim>');
    if (result.isError) {
      final message = '宿主垫片注入失败：${result.stringResult}';
      logs.add(message);
      return message;
    }
    final message = '宿主垫片：${result.stringResult}';
    logs.add(message);
    return message;
  }

  void _installHostFunctions() {
    // 和包内部装 sendMessage 一样的做法：拿一个 setter 函数，再用它把
    // Dart 闭包装到 globalThis 上（JSInvokable 是同步调用）。
    final setter = _runtime.evaluate('(k, v) => { this[k] = v; }').rawResult;
    if (setter is JSInvokable) {
      setter.invoke(<dynamic>[
        '__reqRaw',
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
      setter.invoke(<dynamic>[
        '__localGet',
        (dynamic key, [dynamic extra]) => _storage['$key'],
      ]);
      setter.invoke(<dynamic>[
        '__localSet',
        (dynamic key, [dynamic value, dynamic extra]) {
          _storage['$key'] = '$value';
          return null;
        },
      ]);
      setter.invoke(<dynamic>[
        '__localDel',
        (dynamic key, [dynamic extra]) {
          _storage.remove('$key');
          return null;
        },
      ]);
      setter.invoke(<dynamic>[
        '__localClear',
        ([dynamic extra]) {
          _storage.clear();
          return null;
        },
      ]);
    }
    // drpy 里 `let l = req(url, t); let o = l.content || "";`
    // 它要的是「带 content/headers/code 的对象」，不是裸字符串。
    _runtime.evaluate(
      "(function(){\n"
      "var raw = globalThis.__reqRaw;\n"
      "if (typeof raw !== 'function') return 'no-req';\n"
      "globalThis.req = function(url, options){\n"
      "  var body = raw(url, options);\n"
      "  body = (body === null || body === undefined) ? '' : String(body);\n"
      "  return { code: 200, status: 200, statusCode: 200,\n"
      "           headers: { 'content-type': 'text/html; charset=utf-8' },\n"
      "           content: body, body: body };\n"
      "};\n"
      "return 'req-wrapped';\n"
      "})()",
      name: '<req>',
    );
  }

  /// `local.set/get` 的落地存储（drpy 用来缓存 cookie、分类等）。
  final Map<String, String> _storage = <String, String>{};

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
      final response = _socketRequest(path, url);
      if (response == null) return '';
      return response;
    } catch (error) {
      logs.add('req 失败：$trimmed → $error');
      return '';
    }
  }

  /// 用阻塞 socket 打本地代理，拿到「头部 + 正文」后按类型解码。
  String? _socketRequest(String path, String target) {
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
            logs.add(
                '代理回应 ${head.split('\r\n').first} · Content-Length=$expected · $target');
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

  /// 直接把站点规则 js（`var rule = {...}`）当全局脚本求值，
  /// 这样即使 drpy 的 init 内部 eval 失败，也能看到规则本身是否正常。
  RuleLoadResult loadRuleSource(String url) {
    if (_disposed) return const RuleLoadResult(false, '', 'engine disposed');
    final source = _syncRequest(url, null).trim();
    if (source.isEmpty) {
      return const RuleLoadResult(false, '', '规则下载为空（地址 404 / 被墙 / 需要更多请求头）');
    }
    // 先粗判一下：drpy 规则一定有 `rule` 对象；只剩 JSON / HTML / 空壳的
    // 那种是 csp 站点的 json 规则或采集接口，喂给 JS 引擎只会报 not a function。
    final lower = source.toLowerCase();
    final looksRule = lower.contains('rule') &&
        (RegExp(r'(var|let|const)\s+rule\s*=').hasMatch(source) ||
            RegExp(r'rule\s*=\s*\{').hasMatch(source));
    if (!looksRule) {
      final head = source.length > 60 ? '${source.substring(0, 60)}…' : source;
      return RuleLoadResult(false, '', '这不是 drpy 规则脚本（开头是「$head」）');
    }
    final result = _runtime.evaluate(
      '$source\n;globalThis.__rule = rule;'
      '(rule && typeof rule === "object")'
      ' ? ("title=" + (rule.title || "") + " host=" + (rule.host || "")) : "ERR 规则里没有 rule 对象";',
      name: '<rule>',
    );
    if (result.isError) {
      return RuleLoadResult(false, '', '规则求值失败：${result.stringResult}');
    }
    final text = result.stringResult;
    if (text.startsWith('ERR')) {
      return RuleLoadResult(false, '', text.replaceFirst('ERR ', ''));
    }
    return RuleLoadResult(true, text, '');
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

/// `loadRuleSource` 的结果：成功时 `info` 是 `title=… host=…`，
/// 失败时 `error` 是给用户看的原因（比原先只回一个字符串更清楚）。
class RuleLoadResult {
  const RuleLoadResult(this.ok, this.info, this.error);

  final bool ok;
  final String info;
  final String error;
}
