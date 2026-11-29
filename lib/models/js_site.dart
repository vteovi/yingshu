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
