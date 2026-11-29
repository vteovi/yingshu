/// 一个 drpy（type:3）站点：名字 + 规则脚本地址。
///
/// TVBox 配置里长这样：
/// `{"name":"88看球","type":3,"api":"drpy2.min.js","ext":"http://…/88看球.js"}`
/// —— 真正决定怎么抓的是 `ext` 指向的那份规则 js。
class DrpySite {
  const DrpySite({required this.name, required this.ruleUrl});

  final String name;
  final String ruleUrl;

  String get id => ruleUrl;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'ext': ruleUrl,
      };

  factory DrpySite.fromJson(Map<String, dynamic> json) => DrpySite(
        name: (json['name'] ?? '未命名').toString(),
        ruleUrl: (json['ext'] ?? '').toString(),
      );
}

/// 规则地址是不是「drpy 规则脚本」。
///
/// drpy 的 `ext` 一定指向一份 `.js` 规则文件；TVBox 配置里大量 `csp_*` 站点的
/// `ext` 也是 http 地址，但那是 JSON 规则（`/json/rule/xxx.json`）、采集接口
/// （`/api.php/provide/vod/`）或一段密文，喂给 JS 引擎只会得到
/// `not a function` 之类的报错。所以这里按后缀先筛一遍。
bool looksLikeDrpyRuleUrl(String url) {
  final text = url.trim();
  if (text.isEmpty) return false;
  final uri = Uri.tryParse(text);
  final path = (uri?.path ?? text).toLowerCase();
  if (path.endsWith('.js')) return true;
  // 少数规则地址不带 .js（比如 GitHub raw 的短链），仍然拦掉明显的非脚本后缀
  return false;
}
