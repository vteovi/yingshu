import 'dart:async';
import 'dart:isolate';

import 'js_spider.dart';

/// 在后台 isolate 里跑 JS 自检，日志通过 SendPort 回到 UI。
///
/// 为什么要单独一个 isolate：`req` 是阻塞 socket，QuickJS 的 evaluate 也是
/// 同步的，跑在 UI isolate 里就会直接 ANR（上一版就是这样被系统弹「影枢
/// 没有响应」）。
class JsSelfTestRunner {
  JsSelfTestRunner({
    required this.proxyPort,
    required this.drpyUrl,
    this.modules = const <String, String>{},
  });

  final int proxyPort;
  final String drpyUrl;

  /// `assets/js/` 里的内置脚本（文件名 → 源码），有就完全不联网。
  final Map<String, String> modules;

  ReceivePort? _receive;

  bool _running = false;

  /// 开始自检；`onLog` 每来一行调用一次，返回的 Future 在结束时完成。
  Future<void> run({required void Function(String line) onLog}) async {
    if (_running) return;
    _running = true;
    final receive = ReceivePort();
    _receive = receive;
    final done = Completer<void>();
    receive.listen((message) {
      if (message is Map && message['done'] == true) {
        if (!done.isCompleted) done.complete();
      } else if (message is String) {
        onLog(message);
      }
    });
    try {
      await Isolate.spawn(
        _entry,
        <dynamic>[receive.sendPort, proxyPort, drpyUrl, modules],
        debugName: 'js-spider',
      );
      await done.future;
    } finally {
      _running = false;
      // 不 kill isolate：由 isolate 内部 Isolate.exit() 自行退出，
      // 强杀会打断原生回调，直接导致 SIGSEGV。
      receive.close();
      _receive = null;
    }
  }

  void dispose() {
    // 同上，避免从外部强杀正在跑 QuickJS 的 isolate。
    _receive?.close();
    _receive = null;
  }
}

void _entry(List<dynamic> args) {
  final SendPort port = args[0] as SendPort;
  final int proxyPort = args[1] as int;
  final String drpyUrl = args[2] as String;
  final modules = (args[3] as Map).cast<String, String>();

  final stopwatch = Stopwatch()..start();
  void log(String line) => port.send(line);

  JsSpider? spider;
  try {
    log('① 创建 QuickJS 运行时（后台 isolate，不卡界面）…');
    final moduleBase = drpyUrl.substring(0, drpyUrl.lastIndexOf('/') + 1);
    spider = JsSpider(
      proxyPort: proxyPort,
      moduleBaseUrl: moduleBase,
      assetBaseUrl: moduleBase,
      localModules: modules,
    );
    log('② 基础求值：1+1 = ${spider.eval('1+1')}');
    log('   JSON：${spider.eval('JSON.stringify({ok:true})')}');

    log('③ 同步 req 测试（饭太硬 /tv，预期 18000 字节左右的图片）…');
    final length =
        spider.eval("String((req('http://www.xn--sss604efuw.cc/tv')||{}).content.length)");
    log('   req 返回长度：$length');
    log('   前 40 字符：${spider.eval(r"JSON.stringify((req('http://www.xn--sss604efuw.cc/tv')||{}).content.slice(0,40))")}');

    log('④ 准备 drpy2.min.js…');
    final builtin = modules['drpy2.min.js'] ?? '';
    final script = builtin.isNotEmpty
        ? builtin
        : spider.eval("String((req('$drpyUrl')||{}).content||'')");
    log('   ${builtin.isNotEmpty ? '用内置脚本' : '从网络下载'}，长度：${script.length}');
    if (script.isEmpty || script.startsWith('ERROR:') || script.length < 1000) {
      log('✗ 脚本没拿到，后面的检查跳过');
    } else {
      log('⑤ 以 ES 模块方式加载 drpy2.min.js（它全是 import，普通 eval 跑不了）…');
      log('   ${spider.installHtmlParser()}');
      log('   ${spider.loadModule(script, name: 'drpy2.min.js')}');
      log('   ${spider.exposeModule('drpy2.min.js')}');
      log('   typeof __drpy = ${spider.eval('typeof __drpy')}');
      log('   typeof __drpy.init = ${spider.eval('typeof __drpy !== "undefined" && typeof __drpy.init')}');
      for (final name in <String>['init', 'home', 'category', 'detail', 'play', 'search']) {
        log('   typeof $name = ${spider.eval('typeof $name')}');
      }
      log('   ${spider.installShims()}');
      log('⑧ 真实站点端到端（逐个试，能不能抓取决于你手机的网络）…');
      // 依次试几个 EXT 仓库里的站点规则，只要有一个能抓到数据就说明整条链路可用。
      const candidates = <List<String>>[
        ['酷奇MV.js', '1'],
        ['88看球.js', '1'],
        ['4khdr.js', '1'],
      ];
      for (final candidate in candidates) {
        final fileName = candidate[0];
        final tid = candidate[1];
        final ruleUrl = 'https://ghproxy.net/https://raw.githubusercontent.com/'
            'fantaiying7/EXT/refs/heads/main/${Uri.encodeComponent(fileName)}';
        log('   ── $fileName');
        final rule = spider.loadRuleSource(ruleUrl);
        log('     规则：${rule.ok ? rule.info : '✗ ${rule.error}'}');
        if (!rule.ok) continue;
        log('     init → ${spider.eval("(function(){try{"
            "if(typeof globalThis.init!=='function') return 'ERR 没有 init';"
            "globalThis.init(globalThis.__rule);return 'ok';"
            "}catch(e){return 'ERR '+e.message;}})()")}');
        log('     home → ${spider.eval("(function(){try{"
            "var r=globalThis.home({});"
            "if(typeof r==='string') r=JSON.parse(r);"
            "if(!r) return 'returned '+String(r);"
            "var c=r.class||[];"
            "return '分类数='+c.length+' 首个='+(c[0]?c[0].type_name:'-');"
            "}catch(e){return 'ERR '+e.message;}})()")}');
        log('     category → ${spider.eval("(function(){try{"
            "var r=globalThis.category('$tid',1);"
            "if(typeof r==='string') r=JSON.parse(r);"
            "if(!r) return 'returned '+String(r);"
            "var list=r.list||[];"
            "var first=list[0]||{};"
            "globalThis.__dbgFirst=first;"
            "return '条数='+list.length+' 首条='+(first.vod_name||'-')"
            "+' id='+(first.vod_id||'-')"
            "+' 备注='+(first.vod_remarks||'-');"
            "}catch(e){return 'ERR '+e.message;}})()")}');
        log('     detail → ${spider.eval("(function(){try{"
            "var f=globalThis.__dbgFirst;"
            "if(!f||f.vod_id===undefined) return '无首条可查';"
            "var d=globalThis.detail(f.vod_id);"
            "if(typeof d==='string') d=JSON.parse(d);"
            "var one=(d.list||[])[0]||{};"
            "return '片名='+(one.vod_name||'-')"
            "+' 线路='+(one.vod_play_from||'-')"
            "+' 剧集串长度='+((one.vod_play_url||'').length);"
            "}catch(e){return 'ERR '+e.message;}})()")}');
      }

      // ⑨ 手工复刻 drpy 的列表解析：同一条页面，用我们注入的 pdfa/pdfh 自己抓一遍，
      //    用来区分"站点结构变了"和"我们的选择器实现有问题"。
      log('⑨ 手工复刻列表解析（88看球列表页）…');
      log('   页面长度=${spider.eval("(function(){try{"
          "var r=globalThis.req('http://www.88kanqiu.bar/match/1/live');"
          "var h=(r&&typeof r==='object')?r.content:String(r||'');"
          "globalThis.__dbgHtml=h;"
          "return String(h==null?'null':h.length);"
          "}catch(e){return 'ERR '+e.message;}})()")}');
      log('   pdfa 命中=${spider.eval("(function(){try{"
          "var h=globalThis.__dbgHtml;"
          "if(!h) return '无页面';"
          "var arr=globalThis.pdfa(h, '.list-group .group-game-item');"
          "globalThis.__dbgArr=arr;"
          "return arr.length;"
          "}catch(e){return 'ERR '+e.message;}})()")}');
      log('   首节点文本=${spider.eval("(function(){try{"
          "var a=globalThis.__dbgArr||[];"
          "if(!a.length) return '无节点';"
          "var n=a[0];"
          "return '节点长度='+String(n.length)+' ['"
          "+globalThis.pdfh(n, '.d-none&&Text')+']';"
          "}catch(e){return 'ERR '+e.message;}})()")}');
    }

    if (spider.requestedUrls.isNotEmpty) {
      log('⑥ 脚本请求过的地址：');
      for (final url in spider.requestedUrls.take(12)) {
        log('   · $url');
      }
    }
    if (spider.logs.isNotEmpty) {
      final start = spider.logs.length > 30 ? spider.logs.length - 30 : 0;
      log('⑦ 脚本日志（尾部 ${spider.logs.length - start}/${spider.logs.length} 条）：');
      for (final line in spider.logs.skip(start)) {
        log('   · $line');
      }
    }
  } catch (error) {
    log('✗ 自检中断：$error');
  } finally {
    // 不要在这里 dispose QuickJS 运行时：flutter_js 的 JS→Dart 回调是原生
    // 函数指针（FfiCallbackMetadata::TrampolinePage），一旦在运行时销毁/isolate
    // 被杀的过程中触发就会 SIGSEGV。直接让 isolate 自己平静退出最安全。
    stopwatch.stop();
    log('完成，用时 ${stopwatch.elapsedMilliseconds}ms');
    port.send(<String, bool>{'done': true});
    Isolate.exit();
  }
}
