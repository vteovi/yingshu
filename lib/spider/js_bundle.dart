import 'package:flutter/services.dart' show rootBundle;

/// 打包在 `assets/js/` 里的 drpy 运行时依赖清单。
/// 这些文件来自 fantaiying7/EXT 仓库，用来离线跑 `api=drpy2.min.js` 的 TVBox 站点。
const List<String> kJsBundleFiles = <String>[
  'drpy2.min.js',
  'cheerio.min.js',
  'crypto-js.js',
  'node-rsa.js',
  'pako.min.js',
  '模板.js',
  'gbk.js',
  'json5.js',
  'jinja.js',
  'uri.min.js',
  'sortName.js',
  'lf_live_min.js',
];

/// 读出全部内置脚本（文件名 → 源码）。失败的文件直接跳过，交给网络兜底。
Future<Map<String, String>> loadJsBundle() async {
  final out = <String, String>{};
  for (final name in kJsBundleFiles) {
    try {
      out[name] = await rootBundle.loadString('assets/js/$name', cache: false);
    } catch (_) {
      // 忽略：缺哪个就走原来的网络下载
    }
  }
  return out;
}
