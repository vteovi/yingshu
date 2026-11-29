import 'dart:convert';

/// 识别「把 TVBox 配置伪装成图片」下发的接口。
///
/// 有些站点（例如 饭太硬）为了绕开内容平台审查，会以 `image/x-ms-bmp`
/// 的响应头返回一张真 JPEG，然后在 JPEG 结束标记 `FFD9` 之后追加：
///
/// ```
/// <8 位随机前缀>**<base64(整个 TVBox 配置 JSON)>
/// ```
///
/// 浏览器 / TVBox 客户端拿到的是图片，而配置本体藏在尾巴里。
/// 这里只负责把那段 base64 解出来，格式解析仍交给原有的解析器。
String? unpackDisguisedConfig(List<int> bytes) {
  if (bytes.isEmpty) return null;

  // JPEG / PNG 之后的追加内容都是 ASCII，用 latin1 读不会丢字节
  final text = latin1.decode(bytes);

  // 标记可能出现在图片数据里，所以要逐个校验：'**' 之后必须紧跟 base64
  var from = 0;
  while (true) {
    final mark = text.indexOf('**', from);
    if (mark < 0) break;
    from = mark + 2;
    final payload = _cleanBase64(text.substring(mark + 2));
    if (payload.length < 400) continue;
    final decoded = _tryDecode(payload);
    if (decoded != null) return decoded;
  }

  // 没有标记时，纯 base64 的响应也顺手支持一下
  final whole = _cleanBase64(text.trim());
  if (whole.length > 1000 && whole.length == text.trim().length) {
    return _tryDecode(whole);
  }
  return null;
}

/// 去掉 base64 里常见的换行与空白。
String _cleanBase64(String input) {
  final buffer = StringBuffer();
  for (var i = 0; i < input.length; i++) {
    final code = input.codeUnitAt(i);
    final isB64 = (code >= 48 && code <= 57) || // 0-9
        (code >= 65 && code <= 90) || // A-Z
        (code >= 97 && code <= 122) || // a-z
        code == 43 || // +
        code == 47 || // /
        code == 61; // =
    if (isB64) buffer.writeCharCode(code);
  }
  return buffer.toString();
}

String? _tryDecode(String base64Text) {
  final length = base64Text.length - base64Text.length % 4;
  if (length < 400) return null;
  try {
    final decoded = utf8.decode(
      base64.decode(base64Text.substring(0, length)),
      allowMalformed: true,
    );
    final trimmed = _stripLeadingNoise(decoded);
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) return trimmed;
  } catch (_) {
    // 不是合法 base64 / 不是 UTF-8，换下一个候选
  }
  return null;
}

/// 加密配置常在 JSON 前塞几行 `//` 注释，这里一并去掉。
String _stripLeadingNoise(String text) {
  var value = text.trimLeft();
  while (value.startsWith('//')) {
    final lineEnd = value.indexOf('\n');
    if (lineEnd < 0) return '';
    value = value.substring(lineEnd + 1).trimLeft();
  }
  return value;
}
