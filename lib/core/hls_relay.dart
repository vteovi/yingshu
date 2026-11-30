import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// HLS 清单中转：在 127.0.0.1 起一个小服务，把上游 m3u8 的「相对分片地址」
/// 改写成「分片真正所在主机的绝对地址」再交给播放器。
///
/// 存在的原因：ffmpeg 的 hls 解复用器（libmpv 用的就是它）在解析相对分片时，
/// 基准取的是**传进去的原始 URL**，而不是 HTTP 302 之后的有效地址。很多
/// 电视直播中转站是「入口网关 → 多台 CDN，每跳带秒级临时签名」的形态，真实
/// 分片落在最终主机上；于是播放器每取一个分片都打回入口网关，网关把 .ts
/// 请求改写成播放列表或直接 404，解复用器拿到一堆文本就判流中断——表现出来
/// 就是「播几秒、停一下、又重连重播」。VLC 用最终地址做基准，所以它没事。
///
/// 这里的做法：播放器每次来取清单，我们现场去上游走完整重定向链，拿到最终
/// 地址后把分片、密钥、初始化段等 URI 全部改成绝对地址再返回；清单每次都是
/// 新拉的，所以顺带也把每跳的临时签名刷新了。分片仍由播放器直连 CDN，
/// 不经过这一层转发。
class HlsRelay {
  HlsRelay._(this._entryUrl, this._userAgent);

  final String _entryUrl;
  final String _userAgent;

  HttpServer? _server;
  bool _closed = false;

  /// 只对播放列表做中转；mp4/flv/ts 直链不需要。
  static bool looksLikeHls(String url) {
    final lower = url.toLowerCase();
    return lower.contains('.m3u8') || lower.contains('.m3u');
  }

  /// 起服务。失败就返回 null，调用方继续用原始地址，行为与改动前一致。
  static Future<HlsRelay?> start(String url, {String userAgent = ''}) async {
    if (!looksLikeHls(url)) return null;
    final relay = HlsRelay._(url, userAgent);
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      relay._server = server;
      server.listen(relay._handle);
      return relay;
    } catch (_) {
      return null;
    }
  }

  /// 交给播放器的地址。
  String get playlistUrl {
    final port = _server?.port;
    if (port == null) return _entryUrl;
    return 'http://127.0.0.1:$port/live.m3u8';
  }

  Future<void> dispose() async {
    _closed = true;
    final server = _server;
    _server = null;
    try {
      await server?.close(force: true);
    } catch (_) {
      // 关不掉就算了，进程退出时会收走。
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final body = await _fetchPlaylist();
      if (_closed) {
        await response.close();
        return;
      }
      if (body == null) {
        response.statusCode = HttpStatus.badGateway;
        response.write('playlist unavailable');
      } else {
        response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
          charset: 'utf-8',
        );
        response.statusCode = HttpStatus.ok;
        response.write(body);
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.badGateway;
      } catch (_) {
        // 响应可能已经关了。
      }
    } finally {
      try {
        await response.close();
      } catch (_) {
        // 同上。
      }
    }
  }

  /// 拉一次清单：跟随重定向 → 若是 master 清单再取一路子清单 → 改写地址。
  Future<String?> _fetchPlaylist() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final first = await _follow(client, Uri.parse(_entryUrl));
      if (first == null) return null;
      if (first.text.contains('#EXT-X-STREAM-INF')) {
        final variant = _firstMediaUri(first.text);
        if (variant != null && variant.trim().isNotEmpty) {
          final variantUri = first.base.resolve(variant.trim());
          final sub = await _follow(client, variantUri);
          if (sub != null) return _rewrite(sub.text, sub.base);
        }
      }
      return _rewrite(first.text, first.base);
    } finally {
      client.close(force: true);
    }
  }

  /// 手动跟一遍重定向链（最多 6 跳），返回正文和最后一次的有效地址。
  Future<_FetchResult?> _follow(HttpClient client, Uri uri) async {
    var current = uri;
    for (var hop = 0; hop < 6; hop++) {
      final request = await client.getUrl(current);
      request.followRedirects = false;
      if (_userAgent.isNotEmpty) {
        request.headers.set('User-Agent', _userAgent);
      }
      request.headers.set('Accept', '*/*');
      final response = await request.close().timeout(const Duration(seconds: 12));
      final status = response.statusCode;
      if (status == HttpStatus.movedPermanently ||
          status == HttpStatus.found ||
          status == HttpStatus.seeOther ||
          status == HttpStatus.temporaryRedirect ||
          status == 307 ||
          status == 308) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        await response.drain<void>();
        if (location == null || location.isEmpty) return null;
        final next = Uri.parse(location);
        current = next.isAbsolute ? next : current.resolveUri(next);
        continue;
      }
      if (status < 200 || status >= 300) {
        await response.drain<void>();
        return null;
      }
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 12));
      return _FetchResult(text, current);
    }
    return null;
  }

  /// master 清单里第一路媒体的地址。
  String? _firstMediaUri(String text) {
    for (final line in text.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      return trimmed;
    }
    return null;
  }

  /// 把清单里的相对地址全部改写成最终主机上的绝对地址。
  String _rewrite(String text, Uri base) {
    final keepQuery = base.hasQuery;
    final query = base.query;

    Uri absolute(String raw) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return base;
      final resolved = base.resolve(trimmed);
      if (keepQuery && !resolved.hasQuery) {
        return resolved.replace(query: query);
      }
      return resolved;
    }

    final out = StringBuffer();
    final lines = text.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        continue;
      }
      if (trimmed.startsWith('#')) {
        out.writeln(_rewriteTag(trimmed, absolute));
        continue;
      }
      out.writeln(absolute(trimmed).toString());
    }
    return out.toString();
  }

  /// 标签里的 URI 属性（密钥、初始化段、备用音视频、分块预载）。
  String _rewriteTag(String line, Uri Function(String) absolute) {
    return line.replaceAllMapped(RegExp('URI="([^"]*)"'), (match) {
      final raw = match.group(1) ?? '';
      if (raw.isEmpty) return match.group(0) ?? '';
      return 'URI="${absolute(raw)}"';
    });
  }
}

class _FetchResult {
  const _FetchResult(this.text, this.base);

  final String text;
  final Uri base;
}
