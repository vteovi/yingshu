import 'package:xml/xml.dart';

/// 把苹果CMS 的 XML 采集接口（`api.php/provide/vod/at/xml/`）以及类似的通用 XML
/// 数据源，转成 [CmsApi] 内部使用的 JSON Map 结构，后续解析逻辑完全复用。
///
/// 兼容点：
/// - 根节点可以是 `rss`、`root`、`xml` 或任意包裹节点；
/// - 分类节点支持 `class/ty`、`class/type`、`classes/category` 等写法；
/// - 条目节点支持 `video`、`vod`、`item`、`entry`、`row`；
/// - 播放地址支持 `dl/dd(flag=…)`、`play/…`、`url` 以及多行 `$$$` 拼接；
/// - 文本里带 CDATA、HTML 实体、BOM、前后杂质都能处理。
Map<String, dynamic>? cmsMapFromXml(String text) {
  var body = text.trim();
  if (body.isEmpty) return null;
  if (body.codeUnitAt(0) == 0xFEFF) body = body.substring(1);
  final start = body.indexOf('<');
  if (start < 0) return null;
  body = body.substring(start);

  XmlDocument doc;
  try {
    doc = XmlDocument.parse(body);
  } catch (_) {
    return null;
  }
  final root = doc.rootElement;

  final categories = _parseCategories(root);
  final lookup = resolve(root);
  final listElement = lookup('list').firstOrNull;
  final items = _parseItems(listElement ?? root);
  if (items.isEmpty && categories.isEmpty) return null;

  final page = _intOf(listElement?.getAttribute('page')) ?? 1;
  final pageCount = _intOf(listElement?.getAttribute('pagecount')) ??
      _intOf(listElement?.getAttribute('pages')) ??
      1;
  final total = _intOf(listElement?.getAttribute('recordcount')) ??
      _intOf(listElement?.getAttribute('total')) ??
      items.length;

  return {
    'code': 1,
    'msg': 'xml',
    'page': '$page',
    'pagecount': '$pageCount',
    'total': '$total',
    'class': categories,
    'list': items,
  };
}

/// 把 XML 节点展开成「拿出所有后代元素」的辅助函数，避免手写多份遍历。
Iterable<XmlElement> Function(String) resolve(XmlElement root) {
  return (String name) sync* {
    final lower = name.toLowerCase();
    for (final node in root.descendants.whereType<XmlElement>()) {
      if (node.name.local.toLowerCase() == lower) yield node;
    }
    if (root.name.local.toLowerCase() == lower) yield root;
  };
}

extension _FirstOrNull<E> on Iterable<E> {
  E? get firstOrNull {
    final Iterator<E> it = iterator;
    return it.moveNext() ? it.current : null;
  }
}

List<Map<String, dynamic>> _parseCategories(XmlElement root) {
  final classes = <Map<String, dynamic>>[];
  XmlElement? holder;
  for (final node in root.descendants.whereType<XmlElement>()) {
    final name = node.name.local.toLowerCase();
    if (name == 'class' || name == 'classes') {
      holder = node;
      break;
    }
  }
  final source = holder ?? root;
  for (final node in source.children.whereType<XmlElement>()) {
    final name = node.name.local.toLowerCase();
    if (name != 'ty' && name != 'type' && name != 'category' && name != 'item') {
      continue;
    }
    final id = node.getAttribute('id') ?? node.getAttribute('tid') ?? '';
    final label = node.innerText.trim();
    if (id.isEmpty && label.isEmpty) continue;
    classes.add({'type_id': id, 'type_name': label});
  }
  return classes;
}

List<Map<String, dynamic>> _parseItems(XmlElement holder) {
  final result = <Map<String, dynamic>>[];
  const itemNames = {'video', 'vod', 'item', 'entry', 'row', 'movie'};

  void collect(XmlElement parent) {
    for (final node in parent.children.whereType<XmlElement>()) {
      if (itemNames.contains(node.name.local.toLowerCase())) {
        final map = _itemToMap(node);
        if (map['vod_name'].toString().isNotEmpty) result.add(map);
      } else {
        // list 外面可能还包一层 channel / data，继续往里找
        collect(node);
      }
    }
  }

  // 优先从 list 里取，取不到就把整份文档当成条目列表
  if (holder.name.local.toLowerCase() != 'list') {
    collect(holder);
    if (result.isEmpty) {
      for (final node in holder.descendants.whereType<XmlElement>()) {
        if (itemNames.contains(node.name.local.toLowerCase())) {
          final map = _itemToMap(node);
          if (map['vod_name'].toString().isNotEmpty) result.add(map);
        }
      }
    }
    return result;
  }
  collect(holder);
  return result;
}

Map<String, dynamic> _itemToMap(XmlElement item) {
  String pick(List<String> names) {
    for (final name in names) {
      for (final node in item.children.whereType<XmlElement>()) {
        if (node.name.local.toLowerCase() == name) {
          final text = node.innerText.trim();
          if (text.isNotEmpty) return text;
        }
      }
    }
    // 大小写/前缀不统一时，退化为全表扫描
    final lowerNames = names.map((e) => e.toLowerCase()).toSet();
    for (final node in item.descendants.whereType<XmlElement>()) {
      if (lowerNames.contains(node.name.local.toLowerCase())) {
        final text = node.innerText.trim();
        if (text.isNotEmpty) return text;
      }
    }
    return '';
  }

  final playFrom = <String>[];
  final playUrls = <String>[];
  final dl = item.children.whereType<XmlElement>().where((e) {
    final n = e.name.local.toLowerCase();
    return n == 'dl' || n == 'play' || n == 'plays';
  }).firstOrNull;
  if (dl != null) {
    for (final node in dl.children.whereType<XmlElement>()) {
      final n = node.name.local.toLowerCase();
      if (n != 'dd' && n != 'play' && n != 'url' && n != 'episode') continue;
      final flag = node.getAttribute('flag') ??
          node.getAttribute('name') ??
          node.getAttribute('from') ??
          'xml';
      final text = node.innerText.trim();
      if (text.isEmpty) continue;
      playFrom.add(flag);
      playUrls.add(text);
    }
  }

  return {
    'vod_id': pick(['id', 'vod_id', 'vid']),
    'vod_name': pick(['name', 'vod_name', 'title']),
    'vod_pic': pick(['pic', 'vod_pic', 'picurl', 'image', 'cover']),
    'vod_remarks': pick(['note', 'vod_remarks', 'remarks', 'state']),
    'type_id': pick(['tid', 'type_id', 'typeid']),
    'type_name': pick(['type', 'type_name', 'typename']),
    'vod_year': pick(['year', 'vod_year']),
    'vod_area': pick(['area', 'vod_area']),
    'vod_lang': pick(['lang', 'vod_lang', 'language']),
    'vod_actor': pick(['actor', 'vod_actor']),
    'vod_director': pick(['director', 'vod_director']),
    'vod_content': pick(['des', 'vod_content', 'content', 'description']),
    'vod_play_from': playFrom.join(r'$$$'),
    'vod_play_url': playUrls.join(r'$$$'),
    'vod_score': pick(['score', 'vod_score']),
    'vod_time': pick(['last', 'vod_time', 'time', 'pubdate']),
  };
}

int? _intOf(String? raw) {
  if (raw == null) return null;
  return int.tryParse(raw.trim());
}
