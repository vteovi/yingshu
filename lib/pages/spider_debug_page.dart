import 'package:flutter/material.dart';

import '../spider/js_spider.dart';
import '../theme/app_palette.dart';

/// 实验页：验证 QuickJS 能不能跑起 drpy 蜘蛛脚本、同步 `req` 通不通。
///
/// 这一页只做自检，不参与正常播放流程；跑通之后再决定是否把它接进
/// `type:3` 站点的解析。
class SpiderDebugPage extends StatefulWidget {
  const SpiderDebugPage({super.key});

  @override
  State<SpiderDebugPage> createState() => _SpiderDebugPageState();
}

class _SpiderDebugPageState extends State<SpiderDebugPage> {
  static const String _drpyUrl =
      'https://ghproxy.net/https://raw.githubusercontent.com/'
      'fantaiying7/EXT/refs/heads/main/drpy2.min.js';

  final List<String> _log = <String>[];
  bool _running = false;
  JsSpider? _spider;

  @override
  void dispose() {
    _spider?.dispose();
    super.dispose();
  }

  void _append(String line) {
    if (!mounted) return;
    setState(() => _log.add(line));
  }

  Future<void> _runSelfTest() async {
    if (_running) return;
    setState(() {
      _running = true;
      _log.clear();
    });

    final stopwatch = Stopwatch()..start();
    _append('① 创建 QuickJS 运行时…');
    JsSpider spider;
    try {
      spider = JsSpider();
      _spider = spider;
    } catch (error) {
      _append('✗ 运行时创建失败：$error');
      setState(() => _running = false);
      return;
    }

    await Future<void>.delayed(const Duration(milliseconds: 50));
    try {
      _append('② 基础求值：1+1 = ${spider.eval('1+1')}');
      _append('   JSON：${spider.eval('JSON.stringify({ok:true})')}');

      _append('③ 同步 req 测试（饭太硬 /tv，预期 18000 字节左右的图片）…');
      final length = spider.eval(
        "String(req('http://www.xn--sss604efuw.cc/tv').length)",
      );
      _append('   req 返回长度：$length');

      _append('④ 下载 drpy2.min.js…');
      final script = spider.eval("req('$_drpyUrl')");
      _append('   脚本长度：${script.length}');

      if (script.length < 1000 || script.startsWith('ERROR:')) {
        _append('✗ 脚本没拿到，后面的检查跳过');
      } else {
        _append('⑤ 加载脚本…');
        spider.loadScript(script);
        _append('   typeof init = ${spider.eval('typeof init')}');
        _append('   typeof home = ${spider.eval('typeof home')}');
        _append('   typeof category = ${spider.eval('typeof category')}');
        _append('   typeof detail = ${spider.eval('typeof detail')}');
        _append('   typeof play = ${spider.eval('typeof play')}');
        _append('   typeof search = ${spider.eval('typeof search')}');
      }

      if (spider.requestedUrls.isNotEmpty) {
        _append('⑥ 脚本请求过的地址：');
        for (final url in spider.requestedUrls.take(10)) {
          _append('   · $url');
        }
      }
      if (spider.logs.isNotEmpty) {
        _append('⑦ 脚本日志：');
        for (final line in spider.logs.take(10)) {
          _append('   · $line');
        }
      }
    } catch (error) {
      _append('✗ 自检中断：$error');
    } finally {
      stopwatch.stop();
      _append('完成，用时 ${stopwatch.elapsedMilliseconds}ms');
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        backgroundColor: palette.surface,
        title: Text(
          'JS 爬虫自检（实验）',
          style: TextStyle(
            color: palette.textPrimary,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        actions: [
          IconButton(
            tooltip: '清空日志',
            onPressed: _running ? null : () => setState(_log.clear),
            icon: Icon(Icons.delete_sweep_outlined,
                color: palette.textSecondary),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
        children: [
          Text(
            '用 flutter_js（安卓 QuickJS）加载 drpy2.min.js，并验证宿主注入的同步 '
            'req() 能否真正拿到网页。这一步通了，type:3 站点才有做的价值。',
            style: TextStyle(
              fontSize: 12.5,
              height: 1.6,
              color: palette.textSecondary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '注意：req 是阻塞式 HTTP，自检期间界面会卡住几秒，属正常现象。',
            style: TextStyle(fontSize: 11.5, color: palette.textFaint),
          ),
          const SizedBox(height: 16),
          SizedBox(
            height: 46,
            child: FilledButton.icon(
              onPressed: _running ? null : _runSelfTest,
              icon: _running
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.play_arrow_rounded),
              label: Text(_running ? '正在自检…' : '开始自检'),
            ),
          ),
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: palette.surfaceHigh,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: palette.border),
            ),
            child: SelectableText(
              _log.isEmpty ? '还没有日志，点上面按钮开始。' : _log.join('\n'),
              style: TextStyle(
                fontSize: 12,
                height: 1.55,
                color: palette.textPrimary,
                fontFamily: 'monospace',
              ),
            ),
          ),
        ],
      ),
    );
  }
}
