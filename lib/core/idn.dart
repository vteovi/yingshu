/// 中文域名的 Punycode（IDNA）转换。
///
/// 很多 TVBox 配置站用中文域名（如 `www.饭太硬.cc`），Dart 的 HTTP 客户端只会
/// 拿 ASCII 域名去解析，直接传中文域名会报「主机名无效」。这里按 RFC 3492
/// 把中文标签编成 `xn--…` 形式，就能正常请求了（这一点很多播放器没处理，
/// 但浏览器会自动做，所以用户在浏览器里打得开、在应用里打不开）。
class Idn {
  Idn._();

  /// 把 URL 里的非 ASCII 域名标签转成 Punycode；本来就是 ASCII 的原样返回。
  static String toAsciiUrl(String url) {
    final raw = url.trim();
    if (raw.isEmpty) return raw;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) return raw;
    // Dart 的 Uri 会把中文主机名 percent-encode 掉，先还原再判 ASCII。
    String host = uri.host;
    if (host.contains('%')) {
      try {
        host = Uri.decodeComponent(host);
      } catch (_) {}
    }
    if (_isAscii(host)) return raw;

    final asciiHost = host
        .split('.')
        .map((label) => _isAscii(label) ? label : 'xn--${_punycode(label)}')
        .join('.');

    final buffer = StringBuffer('${uri.scheme}://');
    if (uri.userInfo.isNotEmpty) buffer.write('${uri.userInfo}@');
    buffer.write(asciiHost);
    if (uri.hasPort) buffer.write(':${uri.port}');
    buffer.write(uri.path.isEmpty ? '' : uri.path);
    if (uri.hasQuery) buffer.write('?${uri.query}');
    if (uri.hasFragment) buffer.write('#${uri.fragment}');
    return buffer.toString();
  }

  static bool _isAscii(String value) {
    for (final unit in value.codeUnits) {
      if (unit > 0x7f) return false;
    }
    return true;
  }

  // -------------------------------------------------------------- RFC 3492

  static const int _base = 36;
  static const int _tMin = 1;
  static const int _tMax = 26;
  static const int _skew = 38;
  static const int _damp = 700;
  static const int _initialBias = 72;
  static const int _initialN = 128;

  static String _punycode(String input) {
    final codePoints = _toCodePoints(input);
    final output = StringBuffer();

    for (final cp in codePoints) {
      if (cp < 0x80) output.writeCharCode(cp);
    }
    final basicLength = output.length;
    var handled = basicLength;
    if (basicLength > 0) output.write('-');

    var n = _initialN;
    var delta = 0;
    var bias = _initialBias;

    while (handled < codePoints.length) {
      var m = 0x7fffffff;
      for (final cp in codePoints) {
        if (cp >= n && cp < m) m = cp;
      }
      delta += (m - n) * (handled + 1);
      n = m;
      for (final cp in codePoints) {
        if (cp < n) delta++;
        if (cp == n) {
          var q = delta;
          for (var k = _base;; k += _base) {
            final t = k <= bias
                ? _tMin
                : (k >= bias + _tMax ? _tMax : k - bias);
            if (q < t) break;
            output.writeCharCode(_digit(t + (q - t) % (_base - t)));
            q = (q - t) ~/ (_base - t);
          }
          output.writeCharCode(_digit(q));
          bias = _adapt(delta, handled + 1, handled == basicLength);
          delta = 0;
          handled++;
        }
      }
      delta++;
      n++;
    }
    return output.toString();
  }

  /// 0..25 → 'a'..'z'，26..35 → '0'..'9'。
  static int _digit(int value) =>
      value < 26 ? 0x61 + value : 0x30 + (value - 26);

  static int _adapt(int delta, int numPoints, bool firstTime) {
    delta = firstTime ? delta ~/ _damp : delta ~/ 2;
    delta += delta ~/ numPoints;
    var k = 0;
    while (delta > ((_base - _tMin) * _tMax) ~/ 2) {
      delta ~/= _base - _tMin;
      k += _base;
    }
    return k + (((_base - _tMin + 1) * delta) ~/ (delta + _skew));
  }

  /// UTF-16 码元 → Unicode 码点（处理代理对）。
  static List<int> _toCodePoints(String input) {
    final units = input.codeUnits;
    final out = <int>[];
    for (var i = 0; i < units.length; i++) {
      final unit = units[i];
      if (unit >= 0xD800 && unit <= 0xDBFF && i + 1 < units.length) {
        final next = units[i + 1];
        if (next >= 0xDC00 && next <= 0xDFFF) {
          out.add(0x10000 + ((unit - 0xD800) << 10) + (next - 0xDC00));
          i++;
          continue;
        }
      }
      out.add(unit);
    }
    return out;
  }
}
