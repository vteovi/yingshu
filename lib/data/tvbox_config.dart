import 'dart:convert';

import '../core/json_relaxed.dart';
import '../core/tvbox_crypto.dart';
import '../models/cms_source.dart';
import '../models/js_site.dart';
import '../models/live_channel.dart';
import 'live_parser.dart';

/// 一次解析的结果：可直接入库的接口源 + 需要再拉一层的 TVBox 订阅地址 + 直播源。
class SourceBundle {
  const SourceBundle({
    this.sources = const <CmsSource>[],
    this.subscriptionUrls = const <String>[],
    this.liveSources = const <LiveSource>[],
    this.spiderSites = 0,
    this.drpySites = const <DrpySite>[],
  });

  final List<CmsSource> sources;

  /// TVBox 配置里 `urls` 字段里指向其它配置文件（或 txt 订阅）的地址。
  final List<String> subscriptionUrls;

  /// TVBox 配置里 `lives` / `live` 声明的直播源（指向 live.txt / 直播 json）。
  final List<LiveSource> liveSources;

  /// 被识别到但跑不了的 spider 站点数量（`type:3`、`csp_*`、drpy js）。
  final int spiderSites;

  /// 能交给 drpy 引擎跑的站点（`ext` 是规则 js 地址的那部分）。
  final List<DrpySite> drpySites;

  bool get isEmpty =>
      sources.isEmpty && subscriptionUrls.isEmpty && liveSources.isEmpty;
}

/// TVBox 配置解析。
///
/// 兼容的写法：
/// - `{"sites":[{"key":"x","name":"A站","type":1,"api":"csp_AppYsV2","ext":"https://a.com/api.php/provide/vod/"}]}`
/// - `{"sites":[{"name":"B站","api":"https://b.com/api.php/provide/vod/"}]}`
/// - `{"urls":[{"url":"https://x.com/config.json","name":"合集"}]}`（需要再拉一层）
/// - `{"api":"https://c.com/api.php/provide/vod/"}`
/// - TVBox 加密配置：`$#key#$` + AES-128-CBC 密文 + 13 字节 IV（十六进制文本）
///
/// 大部分站点标着 `type:3`（spider，需要 jar / drpy），但真实采集接口常常藏在
/// `ext`（对象 / JSON 字符串 / 数组）里，这种情况按 `ext` 里的接口导入。
SourceBundle parseSourceBundle(String text) {
  var trimmed = text.trim();
  if (trimmed.isEmpty) return const SourceBundle();

  // TVBox 加密配置（`$#key#$` + AES-128-CBC 密文 + 13 字节 IV）：先解出明文 JSON
  final decrypted = TvBoxCrypto.decode(trimmed);
  if (decrypted != null) trimmed = decrypted.trim();

  dynamic decoded;
  try {
    decoded = jsonDecode(trimmed);
  } catch (_) {
    // 真实配置里常见 `//` 注释与尾逗号，宽容化一次再试
    try {
      decoded = jsonDecode(relaxJson(trimmed));
    } catch (_) {
      return SourceBundle(sources: _parsePlainText(trimmed));
    }
  }

  if (decoded is List) {
    return SourceBundle(sources: _parseJsonList(decoded));
  }
  if (decoded is! Map) return const SourceBundle();

  final sources = <CmsSource>[];
  final urls = <String>[];
  var spiders = 0;

  void collectUrls(String key) {
    final value = decoded[key];
    if (value is! List) return;
    for (final item in value) {
      if (item is String) {
        if (item.startsWith('http')) urls.add(item);
      } else if (item is Map) {
        final raw = (item['url'] ?? item['api'] ?? item['ext'] ?? '').toString().trim();
        if (raw.startsWith('http')) urls.add(raw);
      }
    }
  }

  for (final key in const ['urls', 'subs', 'subscriptions']) {
    collectUrls(key);
  }

  final drpy = <DrpySite>[];
  for (final key in const ['sites', 'list', 'data', 'sources']) {
    final value = decoded[key];
    if (value is! List) continue;
    spiders += _countSpiderSites(value);
    drpy.addAll(_collectDrpySites(value));
    sources.addAll(_parseJsonList(value));
  }

  // 单条配置：顶层直接给了接口地址
  if (sources.isEmpty) {
    final direct = _sourceFromMap(Map<String, dynamic>.from(decoded));
    if (direct != null) sources.add(direct);
  }

  return SourceBundle(
    sources: _dedupe(sources),
    subscriptionUrls: urls.toSet().toList(growable: false),
    liveSources: _collectLiveSources(decoded),
    spiderSites: spiders,
    drpySites: drpy,
  );
}

/// 收「drpy 能跑」的站点：`ext` 是规则 js 地址（http 开头）的那些。
/// 其它 spider 站点（csp_ 需要 Java 的 jar）跑不了，只计入数量。
List<DrpySite> _collectDrpySites(List<dynamic> sites) {
  final out = <DrpySite>[];
  for (final item in sites) {
    if (item is! Map) continue;
    final type = item['type'];
    final api = (item['api'] ?? '').toString().toLowerCase();
    final ext = (item['ext'] ?? '').toString().trim();
    final looksDrpy = (type is int && type == 3) ||
        api.contains('drpy') ||
        api.endsWith('.js');
    if (!looksDrpy) continue;
    // `csp_*`（含 csp_WebRule / csp_MacCmsApi / csp_Douban…）是 Java 插件，
    // ext 往往是 json 规则或采集接口，不是能跑的 drpy 规则。
    if (api.startsWith('csp_')) continue;
    if (!ext.startsWith('http')) continue;
    // ext 必须是 .js 规则脚本：iqinu 那种配置里 77 个 csp 站点的 ext 全是
    // `/json/xxx.json`、`/api.php/provide/vod/`、密文，喂给 JS 引擎只会报
    // `init 失败：ERR not a function`。
    if (!looksLikeDrpyRuleUrl(ext)) continue;
    final name = (item['name'] ?? '').toString().trim();
    out.add(DrpySite(
      name: name.isEmpty ? '未命名 JS 站点' : name,
      ruleUrl: ext,
    ));
  }
  // 同一个规则地址只留一条（多分类配置里常重复）
  final unique = <String, DrpySite>{};
  for (final site in out) {
    unique.putIfAbsent('${site.name}|${site.ruleUrl}', () => site);
  }
  return unique.values.toList(growable: false);
}

/// 统计「必须靠 JS/spider 引擎解析」的站点：`type:3`、`csp_*`、`*.js`。
int _countSpiderSites(List<dynamic> sites) {
  var count = 0;
  for (final item in sites) {
    if (item is! Map) continue;
    final type = item['type'];
    final api = (item['api'] ?? '').toString().toLowerCase();
    if ((type is int && type == 3) ||
        api.contains('csp_') ||
        api.endsWith('.js') ||
        api.contains('drpy')) {
      count++;
    }
  }
  return count;
}

/// 从 TVBox 配置顶层的 `lives` / `live` / `liveUrl` 里挑出直播源。
///
/// 真实配置里这几种写法都出现过：
/// - `"lives": [{"name":"x","url":"http://…/live.txt"}]`
/// - `"lives": {"name":"x","url":"…"}`（只有一条）
/// - `"live": "http://…/live.m3u"`
/// - `"lives": [{"group":"央视","name":"CCTV1","urls":[…]}]`（直接内嵌频道表）
///
/// 最后一种不是「源地址」而是频道本身，直接打包成一条内联直播源，省一次网络。
List<LiveSource> _collectLiveSources(Map<dynamic, dynamic> config) {
  final refs = <LiveSource>[];
  final inlineChannels = <Map<String, dynamic>>[];

  void takeSource(dynamic entry, {String fallbackName = ''}) {
    if (entry == null) return;
    if (entry is String) {
      final url = entry.trim();
      if (url.startsWith('http')) {
        refs.add(LiveSource(
          id: LiveSource.newId() + '_${refs.length}',
          name: fallbackName.isEmpty ? '直播源${refs.length + 1}' : fallbackName,
          url: url,
        ));
      }
      return;
    }
    if (entry is! Map) return;
    final map = Map<String, dynamic>.from(entry);
    // 内嵌频道（带 group / urls）不是源地址
    final hasChannelShape = map.containsKey('urls') ||
        map.containsKey('group') ||
        map.containsKey('channel');
    final url = (map['url'] ?? map['api'] ?? map['liveUrl'] ?? '').toString().trim();
    if (hasChannelShape && !url.contains('://')) {
      inlineChannels.add(map);
      return;
    }
    if (url.startsWith('http')) {
      final name = (map['name'] ?? map['title'] ?? fallbackName).toString().trim();
      refs.add(LiveSource(
        id: LiveSource.newId() + '_${refs.length}',
        name: name.isEmpty ? '直播源${refs.length + 1}' : name,
        url: url,
      ));
    }
  }

  for (final key in const ['lives', 'live', 'liveUrl', 'live_url', 'liveConfig']) {
    final value = config[key];
    if (value == null) continue;
    if (value is List) {
      for (final item in value) {
        takeSource(item, fallbackName: '${config['name'] ?? ''}直播');
      }
    } else {
      takeSource(value, fallbackName: '${config['name'] ?? ''}直播');
    }
  }

  if (inlineChannels.isNotEmpty) {
    final text = jsonEncode(<String, dynamic>{'lives': inlineChannels});
    // 先在本地解析一遍：一条频道都解不出来就别建这个源了。
    // 这种「配置内直播」多半是 csp 站点的接口或相对地址，留着只会在直播页
    // 多出一个永远空的标签，用户还以为导入坏了。
    if (parseLiveContent(text).channels.isNotEmpty) {
      refs.add(LiveSource(
        id: LiveSource.newId() + '_inline',
        name: '配置内直播',
        inlineText: text,
      ));
    }
  }

  // 同名同地址去重
  final seen = <String>{};
  final result = <LiveSource>[];
  for (final source in refs) {
    if (seen.add(source.dedupeKey)) result.add(source);
  }
  return result;
}

/// 只想要接口源时的便捷入口。
List<CmsSource> parseTvBoxConfig(String text) => parseSourceBundle(text).sources;

List<CmsSource> _parseJsonList(List<dynamic> raw) {
  final result = <CmsSource>[];
  for (final item in raw) {
    if (item is! Map) {
      if (item is String && item.trim().startsWith('http')) {
        final api = item.trim();
        result.add(CmsSource(
          id: CmsSource.newSourceId() + '_${result.length}',
          name: Uri.tryParse(api)?.host ?? '未命名源',
          api: api,
        ));
      }
      continue;
    }
    final source = _sourceFromMap(Map<String, dynamic>.from(item));
    if (source != null) result.add(source);
  }
  return result;
}

/// 把一条 TVBox site / 订阅条目换算成苹果CMS接口地址；无法直接播放的返回 null。
///
/// TVBox 的 `type` 3/4 是 spider（需要 jar / drpy 插件，影枢跑不了），但大量配置
/// 把**真实的 maccms 采集接口**放在 `ext` 里，这种照样能导入。
CmsSource? _sourceFromMap(Map<String, dynamic> json) {
  // TVBox 的站点类型：0 = XML 通用接口，1 = JSON（苹果CMS），2/3/4 = 爬虫。
  // XML 站点以前整条被丢掉，现在按 XML 解析收下来（地址是 JSON 接口时，
  // 请求阶段会自动补 `/at/xml/` 或 `&at=xml` 试一次）。
  final isXmlSite = _isXmlSite(json['type']);

  final apiRaw = (json['api'] ?? json['apiUrl'] ?? json['api_url'] ?? '').toString().trim();
  final urlRaw = (json['url'] ?? '').toString().trim();

  String? api;
  for (final candidate in [apiRaw, urlRaw]) {
    if (_isUsableApi(candidate)) {
      api = candidate.trim();
      break;
    }
  }
  if (api == null) {
    final extUrl = _extUrl(json['ext']);
    if (extUrl != null && _looksLikeMaccmsApi(extUrl)) api = extUrl;
  }
  if (api == null) return null;
  if (_looksLikeConfig(api)) return null;

  final rawName = (json['name'] ?? json['title'] ?? json['key'] ?? '').toString().trim();
  final name = rawName.isEmpty ? (Uri.tryParse(api)?.host ?? '未命名源') : rawName;
  return CmsSource(
    id: CmsSource.newSourceId(),
    name: name,
    api: api,
    format: isXmlSite ? CmsSource.sourceFormatXml : CmsSource.sourceFormatAuto,
  );
}

/// 配置里的站点类型是否为 XML 通用接口：`type: 0` / `"0"` / `"xml"`。
bool _isXmlSite(dynamic type) {
  if (type is int) return type == 0;
  if (type is num) return type.toInt() == 0;
  if (type is String) {
    final value = type.trim().toLowerCase();
    return value == '0' || value == 'xml';
  }
  return false;
}

/// 看起来就是一个能直接用的采集接口：http 地址，且不是脚本 / 配置 / 多域名列表。
bool _isUsableApi(String value) {
  final url = value.trim();
  if (!url.startsWith('http://') && !url.startsWith('https://')) return false;
  if (url.contains(',') || url.contains(' ')) return false;
  return !_looksLikeAsset(url);
}

/// 从 TVBox 的 `ext` 里挖接口地址（对象 / JSON 字符串 / 数组 / 纯地址都认）。
String? _extUrl(dynamic ext) {
  if (ext == null) return null;
  if (ext is Map) {
    for (final key in const ['url', 'api', 'extend', 'siteUrl', 'site', 'baseUrl', 'base_url']) {
      final value = ext[key];
      if (value is String && value.trim().startsWith('http')) return value.trim();
    }
    for (final value in ext.values) {
      final nested = _extUrl(value);
      if (nested != null) return nested;
    }
    return null;
  }
  if (ext is List) {
    for (final item in ext) {
      final nested = _extUrl(item);
      if (nested != null) return nested;
    }
    return null;
  }
  final text = ext.toString().trim();
  if (text.isEmpty) return null;
  if (text.startsWith('http')) return text;
  if (!text.startsWith('{') && !text.startsWith('[')) {
    // 配置作者偶尔把 JSON 写坏，这里宽松匹配一下里面的地址
    final match = RegExp(
      r'''["']?(?:url|api|extend|siteUrl)["']?\s*[:=]\s*["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(text);
    final found = match?.group(1);
    return (found != null && found.startsWith('http')) ? found : null;
  }
  try {
    return _extUrl(jsonDecode(text));
  } catch (_) {
    return null;
  }
}

/// 是否像 maccms 采集接口（`api.php/provide/vod`、`api.php/v1.vod`、`inc/api_mac10_all.php`…）。
///
/// 用来过滤 spider 源 `ext` 里的干扰项：drpy 脚本、配置文件、多域名列表都不是接口。
bool _looksLikeMaccmsApi(String url) {
  if (!_isUsableApi(url)) return false;
  final lower = url.toLowerCase();
  return lower.contains('api') || lower.contains('.php') || lower.contains('provide/vod');
}

/// 明显是资源文件而不是接口：`.json / .txt / .js / .mjs / .yml`。
bool _looksLikeAsset(String url) {
  final lower = url.toLowerCase();
  return RegExp(r'\.(?:json|txt|js|mjs|ya?ml)(?:[?#]|$)').hasMatch(lower);
}

bool _looksLikeConfig(String url) {
  final lower = url.toLowerCase();
  return lower.endsWith('.json') || lower.endsWith('.txt') || lower.endsWith('.yml');
}

/// 纯文本订阅：每行 `名称,接口` / `名称 接口` / 仅接口。
List<CmsSource> _parsePlainText(String text) {
  final sources = <CmsSource>[];
  for (final rawLine in text.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;

    var name = '';
    var api = '';
    final sepIndex = line.indexOf(RegExp(r'[,，\s]'));
    if (sepIndex > 0 && !line.startsWith('http')) {
      name = line.substring(0, sepIndex).trim();
      api = line.substring(sepIndex + 1).trim();
    } else {
      api = line;
    }
    api = api.replaceAll(RegExp(r'^\s*[-|]+\s*'), '').trim();
    if (!api.startsWith('http')) continue;
    if (name.isEmpty) name = Uri.tryParse(api)?.host ?? '未命名源';
    sources.add(CmsSource(
      id: CmsSource.newSourceId() + '_${sources.length}',
      name: name,
      api: api,
    ));
  }
  return sources;
}

List<CmsSource> _dedupe(List<CmsSource> input) {
  final seen = <String>{};
  final result = <CmsSource>[];
  for (final source in input) {
    if (!source.api.startsWith('http')) continue;
    final key = source.api.replaceAll(RegExp(r'/+$'), '');
    if (seen.add(key)) result.add(source);
  }
  return result;
}

/// 判断订阅内容为什么解析不了，给出能看懂的提示；能正常解析时返回 null。
String? describeUnsupportedBody(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return '订阅内容为空';

  // 加密配置写过但一条源都没剩下：说明解密没问题，是内容里没有能直接播的接口
  if (TvBoxCrypto.decode(trimmed) != null) {
    return '这是 TVBox 加密配置，影枢已经解开了，但里面都是需要插件引擎的 spider 源，'
        '没有可直接播放的苹果CMS接口';
  }

  final lower = trimmed.toLowerCase();
  if (lower.startsWith('<!doctype') ||
      lower.startsWith('<html') ||
      lower.contains('<body') ||
      lower.contains('<head')) {
    return '这个地址返回的是网页（HTML），不是配置文件。'
        'TVBox 的订阅链接一般要具体到配置路径（如 /xxx.json），根目录多半只是站点首页';
  }

  if (RegExp(r'^\$#[^#]*#\$').hasMatch(trimmed)) {
    return '这段内容是 TVBox 加密配置，但用通用算法解不开（可能换了密钥或换了加密方式）';
  }

  final compact = trimmed.replaceAll(RegExp(r'\s'), '');
  if (compact.length >= 256 &&
      compact.length.isEven &&
      RegExp(r'^[0-9a-fA-F]+$').hasMatch(compact)) {
    return '这段内容全是十六进制字符，但没有 TVBox 加密头部标记（\$#key#\$），'
        '不是常见的加密配置';
  }

  if (lower.startsWith('%pdf')) return '这是 PDF 文件，不是订阅配置';
  return null;
}

