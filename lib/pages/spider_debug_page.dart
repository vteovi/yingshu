import 'package:flutter/material.dart';

import '../spider/js_bundle.dart';
import '../spider/js_worker.dart';
import '../spider/sync_proxy.dart';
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
  SyncProxyServer? _proxy;
  JsSelfTestRunner? _runner;
  Map<String, String>? _bundle;

  @override
  void dispose() {
    _runner?.dispose();
    _proxy?.dispose();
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
    try {
      final proxy = _proxy ??= await SyncProxyServer.start();
      _append('本地同步代理已启动：127.0.0.1:${proxy.port}');
      _bundle ??= await loadJsBundle();
      final bundle = _bundle!;
      final totalKb = bundle.values.fold<int>(0, (sum, s) => sum + s.length) ~/ 1024;
      _append('内置脚本 ${bundle.length}/${kJsBundleFiles.length} 个，约 $totalKb KB');
      _runner = JsSelfTestRunner(
        proxyPort: proxy.port,
        drpyUrl: _drpyUrl,
        modules: bundle,
      );
      await _runner!.run(onLog: _append);
      if (proxy.errors.isNotEmpty) {
        _append('⑧ 代理层失败记录：');
        for (final line in proxy.errors.take(6)) {
          _append('   · $line');
        }
      }
    } catch (error) {
      _append('✗ 自检启动失败：$error');
    } finally {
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
            icon:
                Icon(Icons.delete_sweep_outlined, color: palette.textSecondary),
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
            '引擎跑在后台 isolate，请求走本地代理（支持 https），自检期间界面不会卡。',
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
