/// 在线字幕库：搜索 + 下载 + 解码。
///
/// 只用迅雷字幕库这一路公开接口（不需要 API Key、中文影视命中率最高）。
/// 移植自兄弟工程 ZY-Player 的 online_subtitle 服务，那边还有一路
/// OpenSubtitles 老版 REST 接口，但该接口已经 302 跳走到需要 Key 的新站，
/// 这里不再保留，避免点开就是「搜索失败」。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fast_gbk/fast_gbk.dart';

import '../core/constants.dart';

/// 字幕相关的错误：消息已经是给用户看的中文，直接显示即可。
class SubtitleException implements Exception {
  SubtitleException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 一条搜索结果
class OnlineSubtitle {
  /// 文件名（显示用）
  final String fileName;

  /// 语言显示名（快照里给的「简体 / 繁体」，取不到时按文件名猜）
  final String languageName;

  /// 格式：srt / ass / ssa / vtt
  final String format;

  /// 直链
  final String downloadUrl;

  const OnlineSubtitle({
    required this.fileName,
    required this.languageName,
    required this.format,
    required this.downloadUrl,
  });
}

class OnlineSubtitleService {
  /// 用自己的 UA，别冒用别的 App 标识
  static const _userAgent = 'CineHub/$kAppVersion';

  static const _xunleiUrl = 'https://api-shoulei-ssl.xunlei.com/oracle/subtitle';

  /// 播放页自己渲染字幕，只认这几种纯文本格式
  static const supportedFormats = {'srt', 'ass', 'ssa', 'vtt'};

  static const _timeout = Duration(seconds: 18);

  static final Dio _dio = Dio(
    BaseOptions(
      headers: {'User-Agent': _userAgent, 'Accept': '*/*'},
      connectTimeout: const Duration(seconds: 12),
      receiveTimeout: _timeout,
      // 字幕多是 gbk / utf-16，一律拿原始字节自己解码
      responseType: ResponseType.bytes,
    ),
  );

  // ---------------------------------------------------------------------------
  // 搜索
  // ---------------------------------------------------------------------------

  /// 按片名搜字幕。返回空列表表示没搜到，不代表出错。
  static Future<List<OnlineSubtitle>> search(String query) async {
    final keyword = query.trim();
    if (keyword.isEmpty) return const [];

    final uri = Uri.parse(
      '$_xunleiUrl?gcid=&cid=&name=${Uri.encodeComponent(keyword)}',
    );
    final Uint8List bytes = await _getBytes(uri, what: '字幕搜索');
    final dynamic root = jsonDecode(_decodeBytes(bytes));
    if (root is! Map) return const [];
    final data = root['data'];
    if (data is! List) return const [];

    final out = <OnlineSubtitle>[];
    final seen = <String>{};
    for (final item in data) {
      if (item is! Map) continue;
      final link = _str(item['url']);
      if (link.isEmpty || !seen.add(link)) continue;
      final format = _str(item['ext']).toLowerCase().ifBlank('srt');
      if (!supportedFormats.contains(format)) continue;
      final name = _str(item['name']).ifBlank('subtitle.$format');
      final extra = _str(item['extra_name']);
      final display = extra.isEmpty ? name : '$name $extra';
      // 有 languages 字段就用它，没有再从文件名里猜
      final langs = item['languages'];
      final declared = langs is List && langs.isNotEmpty ? _str(langs.first) : '';
      out.add(OnlineSubtitle(
        fileName: display,
        languageName: declared.isEmpty
            ? _guessLanguage(display)
            : _normalizeLanguageName(declared),
        format: format,
        downloadUrl: link,
      ));
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // 下载
  // ---------------------------------------------------------------------------

  /// 下载字幕并返回**已解码成 UTF-8 的文本**。
  ///
  /// 外挂字幕可能是 gzip 包、UTF-16、GBK，统一在这里收拾干净，
  /// 交给 [SubtitleParser] 的就只有纯文本。
  static Future<String> downloadText(OnlineSubtitle item) async {
    var data = await _getBytes(Uri.parse(item.downloadUrl), what: '字幕下载');

    // gzip 是按魔数判断的：有的地址直接给 .gz 本体（不带 Content-Encoding），
    // 这时候 http 层不会替你解压
    if (data.length >= 2 && data[0] == 0x1F && data[1] == 0x8B) {
      data = Uint8List.fromList(gzip.decode(data));
    }

    final text = _decodeBytes(data);
    if (text.trim().isEmpty) {
      throw SubtitleException('字幕内容为空，换一条试试');
    }
    if (!_looksLikeSubtitle(text)) {
      throw SubtitleException('下载到的不是有效字幕，换一条试试');
    }
    return text;
  }

  /// 粗查像不像字幕，避免把错误页当字幕加载后画面上一片空白
  static bool _looksLikeSubtitle(String text) {
    return text.contains('-->') ||
        text.contains('[Script Info]') ||
        text.contains('Dialogue:');
  }

  // ---------------------------------------------------------------------------
  // 工具
  // ---------------------------------------------------------------------------

  static Future<Uint8List> _getBytes(Uri uri, {required String what}) async {
    try {
      final resp = await _dio.get<List<int>>(uri.toString());
      final data = resp.data;
      if (data == null || data.isEmpty) {
        throw SubtitleException('$what失败：服务器返回了空内容');
      }
      return data is Uint8List ? data : Uint8List.fromList(data);
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      throw SubtitleException(
        code == null ? '$what失败：${_friendlyDio(e)}' : '$what失败（HTTP $code）',
      );
    }
  }

  static String _friendlyDio(DioException e) {
    if (e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.receiveTimeout) {
      return '连接超时，检查网络后重试';
    }
    if (e.type == DioExceptionType.connectionError) {
      return '连不上服务器，可能是网络或代理问题';
    }
    return '网络异常';
  }

  /// 从播放器标题猜搜索词：去掉扩展名、集数、分辨率、编码等发行信息。
  static String suggestQuery(String title) {
    var name = _afterLast(title, '/');
    name = _afterLast(name, r'\');
    name = name.replaceAll(RegExp(r'\.[A-Za-z0-9]{2,4}$'), '');
    // 集数：「第01集」「第3话」「第12期」「EP05」——字幕是按片名搜的，
    // 带集数会让命中率掉一大截（片名里的年份、数字不受影响）
    name = name.replaceAll(
      RegExp(r'第\s*\d+\s*[集话話期]|\bEP?\s*\d+\b', caseSensitive: false),
      ' ',
    );
    name = name.replaceAll(RegExp(r'[._]'), ' ');
    name = name.replaceAll(RegExp(r'\[[^\]]*\]|\([^)]*\)'), ' ');
    name = name.replaceAll(
      RegExp(
        r'\b(2160p|1080p|720p|480p|4k|uhd|web[- ]?dl|webrip|bluray|blu-ray|'
        r'bdrip|hdtv|x264|x265|h\.?264|h\.?265|hevc|avc|aac|ac3|dts|'
        r'ddp?\d?(\.\d)?|10bit|8bit|hdr|remux|proper|repack|extended)\b',
        caseSensitive: false,
      ),
      ' ',
    );
    return name.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Dart 没有 substringAfterLast，自己来
  static String _afterLast(String s, String sep) {
    final i = s.lastIndexOf(sep);
    return i < 0 ? s : s.substring(i + sep.length);
  }

  /// 迅雷接口缺字段时返回字符串 "null"，统一按空处理
  static String _str(Object? value) {
    if (value == null) return '';
    final s = value.toString();
    return s == 'null' ? '' : s;
  }

  static String _guessLanguage(String name) {
    bool hit(String pattern) =>
        RegExp(pattern, caseSensitive: false).hasMatch(name);

    if (hit(r'(cht|big5|繁|繁體)')) return '繁体中文';
    if (hit(r'(chs|chi|简|簡|中字|中文|gb)')) return '简体中文';
    if (hit(r'(\beng\b|english)')) return '英文';
    if (hit(r'(\bjpn\b|japanese|日语|日文)')) return '日文';
    return '';
  }

  /// 迅雷的 languages 字段是「简体」「繁体」这种短名，补成完整说法
  static String _normalizeLanguageName(String raw) {
    return switch (raw.trim()) {
      '简体' || '简中' || '简' => '简体中文',
      '繁体' || '繁中' || '繁' => '繁体中文',
      '英语' => '英文',
      '日语' => '日文',
      '韩语' => '韩文',
      '双语' => '中英双语',
      final other => other,
    };
  }

  /// 统一解码：BOM 优先，其次严格 UTF-8，最后按 GB18030 兜底。
  static String _decodeBytes(Uint8List data) {
    if (data.length >= 2 && data[0] == 0xFF && data[1] == 0xFE) {
      return _decodeUtf16(data, littleEndian: true);
    }
    if (data.length >= 2 && data[0] == 0xFE && data[1] == 0xFF) {
      return _decodeUtf16(data, littleEndian: false);
    }
    var body = data;
    if (data.length >= 3 &&
        data[0] == 0xEF &&
        data[1] == 0xBB &&
        data[2] == 0xBF) {
      body = Uint8List.sublistView(data, 3);
    }
    try {
      // allowMalformed 默认 false：非法 UTF-8 会抛异常，正好用来判断该走 GBK
      return utf8.decode(body);
    } on FormatException {
      // 国内字幕大量是 GBK / GB18030
      return gbk.decode(body);
    }
  }

  static String _decodeUtf16(Uint8List data, {required bool littleEndian}) {
    final start = (data[0] == 0xFF || data[0] == 0xFE) ? 2 : 0;
    final codes = <int>[];
    for (var i = start; i + 1 < data.length; i += 2) {
      codes.add(littleEndian
          ? data[i] | (data[i + 1] << 8)
          : (data[i] << 8) | data[i + 1]);
    }
    return String.fromCharCodes(codes);
  }
}

extension _StringX on String {
  String ifBlank(String fallback) => trim().isEmpty ? fallback : this;
}
