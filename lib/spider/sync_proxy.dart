import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 给「同步 req」用的本地小代理。
///
/// 背景：drpy 脚本里的 `req()` 必须是同步返回的，而 Dart 没有同步 HTTPS
/// 客户端（`sync_http` 只能走明文 http，https 直接报
/// “unsupported http response format”）。所以这里在 UI 侧起一个只监听
/// 127.0.0.1 的 HTTP 代理，真正的请求由 `HttpClient`（支持 TLS）异步完成；
/// 后台 isolate 里的 JS 引擎用 `RawSynchronousSocket` 同步打这个代理，
/// 于是对 JS 来说 `req()` 依旧是同步的。
///
/// 代理只接受本进程自己的请求，不对外暴露。
class SyncProxyServer {
  SyncProxyServer._(this._server, this.userAgent);

  final ServerSocket _server;
  final String userAgent;
  /// 代理层最近失败过的请求（自检时打印，便于定位网络问题）。
  final List<String> errors = <String>[];

  int get port => _server.port;

  /// 监听 127.0.0.1 的随机端口（port 传 0）。
  static Future<SyncProxyServer> start({String userAgent = 'okhttp/3.15'}) async {
    final server = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      shared: false,
    );
    final proxy = SyncProxyServer._(server, userAgent);
    server.listen(proxy._handle);
    return proxy;
  }

  Future<void> _handle(Socket socket) async {
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
      final request = StringBuffer();
      // 逐块读到空行（请求头结束）
      await for (final chunk in socket) {
        request.write(latin1.decode(chunk, allowInvalid: true));
        if (request.toString().contains('\r\n\r\n') || chunk.isEmpty) break;
        if (request.length > 8192) break;
      }
      final firstLine = request.toString().split('\r\n').first;
      final parts = firstLine.split(' ');
      final path = parts.length > 1 ? parts[1] : '';
      final uri = Uri.parse(path);
      final target = uri.queryParameters['u'];
      if (target == null || target.isEmpty) {
        await _reply(socket, 400, 'text/plain; charset=utf-8',
            'missing u parameter', binary: false);
        return;
      }
      final method = (uri.queryParameters['m'] ?? 'GET').toUpperCase();
      final bodyParam = uri.queryParameters['b'];
      final headerParam = uri.queryParameters['h'];
      await _proxy(socket, Uri.parse(target), method, bodyParam, headerParam);
    } catch (error) {
      try {
        await _reply(socket, 599, 'text/plain; charset=utf-8',
            'proxy error: $error', binary: false);
      } catch (_) {}
    } finally {
      try {
        await socket.flush();
      } catch (_) {}
      socket.destroy();
    }
  }

  Future<void> _proxy(
    Socket socket,
    Uri target,
    String method,
    String? bodyParam,
    String? headerParam,
  ) async {
    final headers = <String, String>{
      'User-Agent': userAgent,
      'Accept': '*/*',
      'Accept-Encoding': 'identity',
    };
    if (headerParam != null && headerParam.isNotEmpty) {
      try {
        final decoded = jsonDecode(
            utf8.decode(base64Url.decode(base64Url.normalize(headerParam))));
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            headers['${entry.key}'] = '${entry.value}';
          }
        }
      } catch (_) {}
    }

    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 12)
        ..autoUncompress = true;
      try {
        final request = await client.openUrl(method, target);
        request.followRedirects = true;
        headers.forEach(
            (key, value) => request.headers.set(key, value, preserveHeaderCase: true));
        if (bodyParam != null && bodyParam.isNotEmpty) {
          request.add(base64Url.decode(base64Url.normalize(bodyParam)));
        }
        final response =
            await request.close().timeout(const Duration(seconds: 30));
        final bytes = await response
            .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk))
            .timeout(const Duration(seconds: 30));
        final contentType = response.headers.contentType?.toString() ??
            response.headers.value('content-type') ??
            'application/octet-stream';
        final isText = _looksTextual(contentType);
        await _reply(socket, response.statusCode, contentType, bytes,
            binary: !isText);
        return;
      } catch (error) {
        lastError = error;
        errors.add('$target → $error');
        // 连不上 / 握手失败 / 域名解析不出来，重试也没用，直接放弃省时间
        if (!_worthRetry(error)) break;
      } finally {
        client.close(force: true);
      }
    }
    await _reply(socket, 599, 'text/plain; charset=utf-8',
        'proxy error: ${lastError ?? 'unknown'}', binary: false);
  }

  static bool _worthRetry(Object error) {
    final text = '$error';
    if (text.contains('timed out')) return false;
    if (text.contains('Handshake')) return false;
    if (text.contains('Failed host lookup')) return false;
    if (text.contains('Connection refused')) return false;
    if (text.contains('Connection reset')) return true;
    return true;
  }

  static bool _looksTextual(String contentType) {
    final type = contentType.toLowerCase();
    return type.contains('text/') ||
        type.contains('json') ||
        type.contains('xml') ||
        type.contains('javascript') ||
        type.contains('mpegurl') ||
        type.contains('html');
  }

  Future<void> _reply(
    Socket socket,
    int status,
    String contentType,
    Object body, {
    required bool binary,
  }) async {
    final List<int> bytes;
    if (body is String) {
      bytes = binary ? <int>[] : utf8.encode(body);
    } else {
      bytes = body as List<int>;
    }
    final head = 'HTTP/1.1 $status OK\r\n'
        'Content-Type: $contentType\r\n'
        'X-Body-Binary: ${binary ? 1 : 0}\r\n'
        'Content-Length: ${bytes.length}\r\n'
        'Connection: close\r\n'
        '\r\n';
    socket.add(latin1.encode(head));
    if (bytes.isNotEmpty) socket.add(bytes);
    await socket.flush();
  }

  Future<void> dispose() async {
    await _server.close();
  }
}
