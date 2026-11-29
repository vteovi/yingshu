import 'dart:convert';

import 'package:xml/xml.dart';

import '../core/tvbox_crypto.dart';
import '../models/live_channel.dart';

/// TVBox 直播配置解析。
///
/// TVBox 生态里的直播源有四种常见形态，这里全部认：
/// 1. **JSON 直播配置**（lives 里每项带 group + name + urls）：
///    `{"lives":[{"group":"央视","name":"CCTV1","urls":[{"name":"","url":"a.m3u8"}]}]}`
/// 2. **TXT 分组文本**（TVBox 最常见的 live.txt）：
///    ```
///    央视,#genre#
///    CCTV1,http://a.m3u8
///    CCTV1,http://b.m3u8     ← 同名多行 = 多线路，自动合并
///    ```
/// 3. **M3U / M3U8 播放列表**（`#EXTINF:-1 group-title="央视",CCTV1`）
/// 4. **XML 直播**（`<group name="央视"><channel name="CCTV1"><url>…`）
///
/// 另外兼容 TVBox 的加密配置（`2423…` 十六进制 / `$#key#$` 原文）。
LiveBundle parseLiveContent(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return const LiveBundle();

  final decrypted = TvBoxCrypto.decode(text);
  if (decrypted != null) text = decrypted.trim();

  text = _stripLeadingComments(text);
  if (text.isEmpty) return const LiveBundle();

  if (text.startsWith('{') || text.startsWith('[')) {
    final slice = _jsonSlice(text);
    if (slice == null) return const LiveBundle();
    Object? decoded;
    try {
      decoded = jsonDecode(slice);
    } catch (_) {
      return const LiveBundle();
    }
    return LiveBundle.merge(<LiveBundle>[_fromJson(decoded)]);
  }

  if (text.startsWith('<')) {
    return LiveBundle.merge(<LiveBundle>[_fromXml(text)]);
  }
  if (_looksLikeM3u(text)) {
    return LiveBundle.merge(<LiveBundle>[_fromM3u(text)]);
  }
  return LiveBundle.merge(<LiveBundle>[_fromGenreText(text)]);
}

/// 解析不了时给一句能看懂的提示；能用时返回 null。
String? describeLiveUnsupported(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return '内容是空的';
  final lower = text.toLowerCase();
  if (lower.startsWith('<!doctype') || lower.startsWith('<html') ||
      lower.contains('<body')) {
    return '这个地址返回的是网页，不是直播配置。'
        '请在分享页里复制「直播源」的具体地址（一般是 .txt / .json / .m3u）';
  }
  if (text.startsWith('{') || text.startsWith('[')) {
    return '这段 JSON 里没有找到能播放的直播频道（没有 lives / channels 或地址）';
  }
  return '没有解析到直播频道，确认这是 TVBox 的直播源文本（含「,#genre#」分组或 m3u 列表）';
}

/// 从一个网页里挑出「可能是直播配置」的地址。
///
/// 不少分享站给的是一个导航页（页面上写着「直播源地址：…」），直接把导航页
/// 当直播源加进来时，这里从页面里捞候选地址，逐个试，第一个能解析出频道的就用。
List<String> liveUrlCandidates(String html) {
  final all = RegExp("https?://[^\\s\"'<>()\\\\]+", caseSensitive: false)
      .allMatches(html)
      .map((match) => match.group(0)!)
      .where((url) => !RegExp(r'\.(?:png|jpe?g|gif|webp|svg|ico|css|js|mjs|woff2?|ttf|mp4|html?)(?:\?|#|$)',
              caseSensitive: false)
          .hasMatch(url))
      .toList();

  final scored = <String, int>{};
  for (final url in all) {
    final lower = url.toLowerCase();
    var score = 0;
    if (lower.contains('live')) score += 3;
    if (lower.contains('tvbox') || lower.contains('config')) score += 2;
    if (RegExp(r'\.(?:txt|m3u8?|json)(?:\?|#|$)').hasMatch(lower)) score += 2;
    if (score > 0) scored[url] = score;
  }
  final sorted = scored.keys.toList()
    ..sort((a, b) => (scored[b] ?? 0).compareTo(scored[a] ?? 0));
  return sorted.take(5).toList(growable: false);
}

bool looksLikeHtmlPage(String text) {
  final head = text.trimLeft().toLowerCase();
  return head.startsWith('<!doctype') ||
      head.startsWith('<html') ||
      head.contains('<body');
}

// ----------------------------------------------------------------- JSON

LiveBundle _fromJson(Object? decoded) {
  final channels = <LiveChannel>[];

  void addChannel(String group, String name, List<String> urls) {
    if (urls.isEmpty || name.isEmpty) return;
    channels.add(LiveChannel(
      group: group.isEmpty ? '未分组' : group,
      name: name,
      urls: urls,
    ));
  }

  /// 从一个条目里取出地址：urls[]（对象或字符串）、url（可含多个，'#' 分隔）。
  List<String> urlsOf(Map<dynamic, dynamic> item) {
    final out = <String>[];
    final rawUrls = item['urls'] ?? item['url'] ?? item['playUrl'] ?? item['link'];
    if (rawUrls is String) {
      for (final piece in rawUrls.split('#')) {
        final value = piece.trim();
        if (value.startsWith('http')) out.add(value);
      }
    } else if (rawUrls is List) {
      for (final entry in rawUrls) {
        if (entry is String) {
          final value = entry.trim();
          if (value.startsWith('http')) out.add(value);
        } else if (entry is Map) {
          final value =
              (entry['url'] ?? entry['playUrl'] ?? entry['link'] ?? '')
                  .toString()
                  .trim();
          if (value.startsWith('http')) {
            for (final piece in value.split('#')) {
              final one = piece.trim();
              if (one.startsWith('http')) out.add(one);
            }
          }
        }
      }
    }
    return out;
  }

  void eatList(List<dynamic> list, String inheritedGroup) {
    for (final item in list) {
      if (item is String) {
        final value = item.trim();
        if (value.startsWith('http')) {
          addChannel(inheritedGroup, _nameFromUrl(value), <String>[value]);
        }
        continue;
      }
      if (item is! Map) continue;
      final map = Map<dynamic, dynamic>.from(item);
      final group = (map['group'] ?? map['groupName'] ?? map['category'] ??
              inheritedGroup)
          .toString()
          .trim();
      final name =
          (map['name'] ?? map['title'] ?? map['channel'] ?? '').toString().trim();
      // 有的配置把频道列表套在条目里：{"group":"央视","lives":[…]}
      final nested = map['lives'] ?? map['channels'] ?? map['list'] ??
          map['channelsData'];
      if (nested is List) {
        eatList(nested, group);
        continue;
      }
      addChannel(group, name, urlsOf(map));
    }
  }

  void eatContainer(Map<dynamic, dynamic> map) {
    for (final key in const [
      'lives',
      'live',
      'livs',
      'channels',
      'channelList',
      'liveList',
      'list',
      'data',
      'groups',
    ]) {
      final value = map[key];
      if (value is List) {
        eatList(value, (map['group'] ?? '').toString());
      } else if (value is Map) {
        eatContainer(Map<dynamic, dynamic>.from(value));
      }
    }
    // 顶层直接挂了一个频道（少见，但也兼容）
    if (map.containsKey('url') || map.containsKey('urls')) {
      addChannel(
        (map['group'] ?? '').toString(),
        (map['name'] ?? map['title'] ?? '').toString(),
        urlsOf(map),
      );
    }
  }

  if (decoded is List) {
    eatList(decoded, '');
  } else if (decoded is Map) {
    eatContainer(Map<dynamic, dynamic>.from(decoded));
  }
  return LiveBundle(channels: channels);
}

String _nameFromUrl(String url) {
  final uri = Uri.tryParse(url);
  return uri?.host.isNotEmpty == true ? uri!.host : url;
}

// ----------------------------------------------------------------- TXT

/// TXT 分组文本（TVBox 的 live.txt 格式）。
///
/// - `组名,#genre#` 是分组标记行（兼容 `#genre#` 出现在行尾 / 单独一行）；
/// - `频道名,地址1#地址2` 是频道行；同名多行会合并成多线路。
LiveBundle _fromGenreText(String text) {
  final map = <String, LiveChannel>{};
  String group = '';

  for (final rawLine in text.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('//') || line.startsWith(';')) continue;

    final genreIndex = line.indexOf('#genre#');
    if (genreIndex >= 0) {
      final name = line.substring(0, genreIndex).replaceAll(RegExp(r'[,，]\s*$'), '').trim();
      if (name.isNotEmpty) group = name;
      continue;
    }
    if (line.startsWith('#')) continue;

    final sep = line.indexOf(RegExp(r'[,，]'));
    String name;
    String urlsPart;
    if (sep > 0) {
      name = line.substring(0, sep).trim();
      urlsPart = line.substring(sep + 1).trim();
    } else {
      // 没有逗号的多半是「名字 地址」或者纯地址
      final space = line.indexOf(RegExp(r'\s+'));
      if (space > 0 && !line.startsWith('http')) {
        name = line.substring(0, space).trim();
        urlsPart = line.substring(space + 1).trim();
      } else if (line.startsWith('http')) {
        name = _nameFromUrl(line);
        urlsPart = line;
      } else {
        continue;
      }
    }
    if (name.isEmpty) continue;

    final urls = <String>[];
    for (final piece in urlsPart.split(RegExp(r'[#|]'))) {
      final value = piece.trim();
      if (value.startsWith('http')) urls.add(value);
    }
    if (urls.isEmpty) continue;

    final key = '${group.isEmpty ? '未分组' : group}\u0000${name.toLowerCase()}';
    final existing = map[key];
    map[key] = existing == null
        ? LiveChannel(
            group: group.isEmpty ? '未分组' : group,
            name: name,
            urls: urls,
          )
        : existing.mergeWith(LiveChannel(
            group: existing.group,
            name: name,
            urls: urls,
          ));
  }
  return LiveBundle(channels: map.values.toList(growable: false));
}

// ----------------------------------------------------------------- M3U

bool _looksLikeM3u(String text) {
  final head = text.trimLeft().toUpperCase();
  return head.startsWith('#EXTM3U') || head.contains('#EXTINF');
}

LiveBundle _fromM3u(String text) {
  final channels = <LiveChannel>[];
  String group = '';
  String name = '';

  for (final rawLine in text.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;

    if (line.toUpperCase().startsWith('#EXTINF')) {
      final comma = line.lastIndexOf(',');
      name = comma >= 0 ? line.substring(comma + 1).trim() : '';
      final groupMatch =
          RegExp(r'group-title\s*=\s*"([^"]*)"', caseSensitive: false)
              .firstMatch(line);
      final nameMatch =
          RegExp(r'tvg-name\s*=\s*"([^"]*)"', caseSensitive: false)
              .firstMatch(line);
      if (groupMatch != null) group = groupMatch.group(1)!.trim();
      if (name.isEmpty && nameMatch != null) name = nameMatch.group(1)!.trim();
      continue;
    }
    if (line.startsWith('#')) continue;
    if (!line.startsWith('http')) continue;

    final displayName = name.isEmpty ? _nameFromUrl(line) : name;
    channels.add(LiveChannel(
      group: group.isEmpty ? '未分组' : group,
      name: displayName,
      urls: <String>[line],
    ));
    name = '';
  }
  return LiveBundle(channels: channels);
}

// ----------------------------------------------------------------- XML

/// TVBox XML 直播：`<group name="央视"><channel name="CCTV1"><url>…</url>…`
/// 也兼容没有 group 的写法（频道挂在 `<live>` 根下，归「未分组」）。
LiveBundle _fromXml(String text) {
  XmlDocument document;
  try {
    document = XmlDocument.parse(text);
  } catch (_) {
    return const LiveBundle();
  }

  final channels = <LiveChannel>[];

  void addChannel(String group, String name, List<String> urls) {
    if (name.isEmpty || urls.isEmpty) return;
    channels.add(LiveChannel(
      group: group.isEmpty ? '未分组' : group,
      name: name,
      urls: urls,
    ));
  }

  void walk(XmlElement element, String inheritedGroup) {
    final tag = element.name.local.toLowerCase();
    final attrGroup = (element.getAttribute('group') ?? '').trim();
    final group = attrGroup.isNotEmpty ? attrGroup : inheritedGroup;

    if (tag == 'group') {
      final groupName =
          (element.getAttribute('name') ?? element.getAttribute('title') ?? '')
              .trim();
      for (final child in element.childElements) {
        walk(child, groupName.isEmpty ? group : groupName);
      }
      return;
    }

    if (tag == 'channel' || tag == 'program' || tag == 'item') {
      final name = (element.getAttribute('name') ??
              element.getAttribute('title') ??
              _childText(element, const ['name', 'title']))
          .trim();
      final urls = <String>[];
      for (final child in element.childElements) {
        final childTag = child.name.local.toLowerCase();
        if (childTag == 'url' || childTag == 'link') {
          final value = child.innerText.trim();
          if (value.startsWith('http')) urls.add(value);
        }
      }
      final attrUrl = (element.getAttribute('url') ?? '').trim();
      if (attrUrl.startsWith('http')) urls.add(attrUrl);
      addChannel(group, name, urls);
      return;
    }

    for (final child in element.childElements) {
      walk(child, group);
    }
  }

  walk(document.rootElement, '');
  return LiveBundle(channels: channels);
}

String _childText(XmlElement element, List<String> tags) {
  for (final child in element.childElements) {
    if (tags.contains(child.name.local.toLowerCase())) return child.innerText;
  }
  return '';
}

// ----------------------------------------------------------------- 杂项

/// 去掉开头的 `//` 注释行 / UTF-8 BOM：不少 TVBox 配置前面挂一段作者留言。
String _stripLeadingComments(String text) {
  var value = text;
  if (value.startsWith('\uFEFF')) value = value.substring(1);
  while (true) {
    final trimmed = value.trimLeft();
    if (!trimmed.startsWith('//')) return trimmed;
    final newline = trimmed.indexOf('\n');
    if (newline < 0) return '';
    value = trimmed.substring(newline + 1);
  }
}

/// 从文本里截出 JSON 部分（允许前面有正文说明、后面有尾巴）。
String? _jsonSlice(String text) {
  final start = text.indexOf(RegExp(r'[\[{]'));
  if (start < 0) return null;
  final open = text[start];
  final close = open == '{' ? '}' : ']';
  final end = text.lastIndexOf(close);
  if (end <= start) return null;
  final slice = text.substring(start, end + 1);
  return slice;
}
