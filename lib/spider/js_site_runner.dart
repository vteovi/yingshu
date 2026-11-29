import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'js_spider.dart';

/// 常驻的 JS 站点执行器：一个后台 isolate 里养一个 QuickJS 运行时 +
/// drpy2.min.js，按需切换规则、跑 home / category / detail / play。
///
/// 页面里用 `JsSiteRunner.spawn()` 起一个实例，之后所有请求都是
/// 「发命令 → 等回包」，界面线程不会被 socket 阻塞。
class JsSiteRunner {
  JsSiteRunner._(this._isolate, this._send, this._receive);

  final Isolate _isolate;
  final Future<SendPort> _send;
  final ReceivePort _receive;

  int _seq = 0;
  final Map<int, Completer<Map<String, dynamic>>> _pending =
      <int, Completer<Map<String, dynamic>>>{};
  final List<String> _logs = <String>[];
  bool _disposed = false;

  /// 最近一次请求命中的规则是否已经 init 过（避免重复下载规则 js）。
  String? _ruleLoaded;

  List<String> get logs => _logs;

  static Future<JsSiteRunner> spawn({
    required int proxyPort,
    required String drpyUrl,
    required Map<String, String> modules,
  }) async {
    final receive = ReceivePort();
    final ready = Completer<SendPort>();
    final logs = <String>[];
    final isolate = await Isolate.spawn(
      _entry,
      <dynamic>[receive.sendPort, proxyPort, drpyUrl, modules],
      onError: receive.sendPort,
      onExit: receive.sendPort,
    );
    final runner = JsSiteRunner._(isolate, ready.future, receive);
    receive.listen((dynamic message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is Map) {
        final id = message['id'];
        if (id is int) {
          final completer = runner._pending.remove(id);
          if (completer != null) {
            completer.complete(Map<String, dynamic>.from(message));
          }
        } else if (message['log'] != null) {
          logs.add('${message['log']}');
        } else if (message['fatal'] != null) {
          logs.add('✗ ${message['fatal']}');
          for (final completer in runner._pending.values) {
            completer.complete(<String, dynamic>{'ok': false, 'error': '${message['fatal']}'});
          }
          runner._pending.clear();
        }
        return;
      }
      if (message is String) logs.add(message);
    });
    return runner;
  }

  Future<Map<String, dynamic>> _call(String method, [List<dynamic> args = const <dynamic>[]]) async {
    if (_disposed) return <String, dynamic>{'ok': false, 'error': '执行器已关闭'};
    final send = await _send;
    final id = ++_seq;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    send.send(<dynamic>[id, method, args]);
    final timeout = method == 'init'
        ? const Duration(seconds: 30)
        : const Duration(seconds: 25);
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        return <String, dynamic>{'ok': false, 'error': '超时（${timeout.inSeconds}s）'};
      },
    );
  }

  /// 加载并 init 某个规则 js（`ext` 字段里的地址）。同一个地址只下载一次。
  Future<Map<String, dynamic>> prepare(String ruleUrl) async {
    if (_ruleLoaded == ruleUrl) return <String, dynamic>{'ok': true, 'data': null};
    final result = await _call('init', <dynamic>[ruleUrl]);
    if (result['ok'] == true) _ruleLoaded = ruleUrl;
    return result;
  }

  Future<Map<String, dynamic>> home(String ruleUrl) async {
    final prep = await prepare(ruleUrl);
    if (prep['ok'] != true) return prep;
    return _call('home');
  }

  Future<Map<String, dynamic>> category(String ruleUrl, String tid, int page) async {
    final prep = await prepare(ruleUrl);
    if (prep['ok'] != true) return prep;
    return _call('category', <dynamic>[tid, page]);
  }

  Future<Map<String, dynamic>> detail(String ruleUrl, String vodId) async {
    final prep = await prepare(ruleUrl);
    if (prep['ok'] != true) return prep;
    return _call('detail', <dynamic>[vodId]);
  }

  Future<Map<String, dynamic>> search(String ruleUrl, String keyword) async {
    final prep = await prepare(ruleUrl);
    if (prep['ok'] != true) return prep;
    return _call('search', <dynamic>[keyword]);
  }

  Future<Map<String, dynamic>> play(
    String ruleUrl,
    String flag,
    String id,
  ) async {
    final prep = await prepare(ruleUrl);
    if (prep['ok'] != true) return prep;
    return _call('play', <dynamic>[flag, id]);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _receive.close();
    _isolate.kill(priority: Isolate.immediate);
  }
}

Future<void> _entry(List<dynamic> args) async {
  final SendPort reply = args[0] as SendPort;
  final int proxyPort = args[1] as int;
  final String drpyUrl = args[2] as String;
  final Map<String, String> modules = Map<String, String>.from(args[3] as Map);

  void logLine(String message) {
    reply.send(<String, dynamic>{'log': message});
  }

  JsSpider? spider;
  try {
    spider = JsSpider(
      proxyPort: proxyPort,
      moduleBaseUrl: drpyUrl,
      localModules: modules,
    );
    spider.installHtmlParser();
    final source = modules['drpy2.min.js'] ?? '';
    if (source.isEmpty) {
      reply.send(<String, dynamic>{'fatal': '内置 drpy2.min.js 缺失'});
      return;
    }
    spider.loadModule(source, name: 'drpy2.min.js');
    spider.exposeModule('drpy2.min.js');
    spider.installShims();
    logLine('JS 站点执行器就绪');
  } catch (error) {
    reply.send(<String, dynamic>{'fatal': '执行器初始化失败：$error'});
    return;
  }

  final command = ReceivePort();
  reply.send(command.sendPort);

  String jsonResult(String js) {
    try {
      return spider!.eval(js);
    } catch (error) {
      return jsonEncode(<String, dynamic>{'__error': '$error'});
    }
  }

  Map<String, dynamic> ok(Object? data) => <String, dynamic>{'ok': true, 'data': data};
  Map<String, dynamic> fail(String message) => <String, dynamic>{'ok': false, 'error': message};

  await for (final dynamic message in command) {
    if (message is! List) continue;
    final int id = message[0] as int;
    final String method = message[1] as String;
    final List<dynamic> callArgs = (message[2] as List?) ?? const <dynamic>[];
    Map<String, dynamic> answer;
    try {
      switch (method) {
        case 'init':
          final ruleUrl = callArgs[0] as String;
          final rule = spider.loadRuleSource(ruleUrl);
          if (!rule.ok) {
            answer = fail(rule.error);
            break;
          }
          logLine('规则：${rule.info}');
          final initResult = spider.eval(
            "(function(){"
            "if(typeof globalThis.init!=='function')"
            "return 'ERR 这个脚本没有导出 init（不是 drpy 规则）';"
            "try{globalThis.init(globalThis.__rule);return 'ok';}"
            "catch(e){return 'ERR '+(e&&e.message?e.message:String(e));}})()",
          );
          answer = initResult.startsWith('ok')
              ? ok(rule.info)
              : fail('init 失败：$initResult');
          break;
        case 'home':
          final raw = jsonResult(
            "(function(){try{var r=globalThis.home({});"
            "if(typeof r==='string')r=JSON.parse(r);"
            "return JSON.stringify(r);}catch(e){return JSON.stringify({__error:e.message});}})()",
          );
          answer = _unwrap(raw);
          break;
        case 'category':
          final tid = jsonEncode(callArgs[0] as String);
          final page = callArgs.length > 1 ? callArgs[1] as int : 1;
          final raw = jsonResult(
            "(function(){try{var r=globalThis.category($tid,$page);"
            "if(typeof r==='string')r=JSON.parse(r);"
            "return JSON.stringify(r);}catch(e){return JSON.stringify({__error:e.message});}})()",
          );
          answer = _unwrap(raw);
          break;
        case 'detail':
          final vodId = jsonEncode(callArgs[0] as String);
          final raw = jsonResult(
            "(function(){try{var r=globalThis.detail($vodId);"
            "if(typeof r==='string')r=JSON.parse(r);"
            "return JSON.stringify(r);}catch(e){return JSON.stringify({__error:e.message});}})()",
          );
          answer = _unwrap(raw);
          break;
        case 'search':
          final keyword = jsonEncode(callArgs[0] as String);
          final raw = jsonResult(
            "(function(){try{"
            "if(typeof globalThis.search!=='function')return JSON.stringify({__error:'这个站点不支持搜索'});"
            "var r=globalThis.search($keyword,false,1);"
            "if(typeof r==='string')r=JSON.parse(r);"
            "return JSON.stringify(r||{});}catch(e){return JSON.stringify({__error:e.message});}})()",
          );
          answer = _unwrap(raw);
          break;
        case 'play':
          final flag = jsonEncode(callArgs[0] as String);
          final playId = jsonEncode(callArgs[1] as String);
          final raw = jsonResult(
            "(function(){try{var r=globalThis.play($flag,$playId);"
            "if(typeof r==='object'&&r!==null)return JSON.stringify(r);"
            "return JSON.stringify({url:String(r)});"
            "}catch(e){return JSON.stringify({__error:e.message});}})()",
          );
          answer = _unwrap(raw);
          break;
        case 'dispose':
          command.close();
          spider.dispose();
          reply.send(<String, dynamic>{'id': id, 'ok': true, 'data': null});
          Isolate.exit();
        default:
          answer = fail('未知命令：$method');
      }
    } catch (error) {
      answer = fail('$error');
    }
    reply.send(<String, dynamic>{'id': id, 'ok': answer['ok'], 'data': answer['data'], 'error': answer['error']});
  }
}

Map<String, dynamic> _unwrap(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map && decoded['__error'] != null) {
      return <String, dynamic>{'ok': false, 'error': '${decoded['__error']}'};
    }
    return <String, dynamic>{'ok': true, 'data': decoded};
  } catch (error) {
    return <String, dynamic>{'ok': false, 'error': '返回内容不是 JSON：${raw.length > 80 ? '${raw.substring(0, 80)}…' : raw}'};
  }
}
