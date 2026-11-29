/// TVBox 配置不是标准 JSON：作者习惯在里面写 `//` 注释、留下尾逗号，
/// 直接 `jsonDecode` 会整份失败。这里做一次「宽容化」：去掉注释和尾逗号，
/// 字符串内部原样保留。
String relaxJson(String input) {
  final out = StringBuffer();
  var inString = false;
  var escaped = false;
  var i = 0;
  final length = input.length;

  while (i < length) {
    final code = input.codeUnitAt(i);

    if (inString) {
      out.writeCharCode(code);
      if (escaped) {
        escaped = false;
      } else if (code == 92) {
        escaped = true;
      } else if (code == 34) {
        inString = false;
      }
      i++;
      continue;
    }

    if (code == 34) {
      inString = true;
      out.writeCharCode(code);
      i++;
      continue;
    }

    // 行注释
    if (code == 47 && i + 1 < length && input.codeUnitAt(i + 1) == 47) {
      i += 2;
      while (i < length &&
          input.codeUnitAt(i) != 10 &&
          input.codeUnitAt(i) != 13) {
        i++;
      }
      continue;
    }

    // 块注释
    if (code == 47 && i + 1 < length && input.codeUnitAt(i + 1) == 42) {
      i += 2;
      while (i + 1 < length &&
          !(input.codeUnitAt(i) == 42 && input.codeUnitAt(i + 1) == 47)) {
        i++;
      }
      i += 2;
      continue;
    }

    // 尾逗号：`,` 后面（跳过空白）直接是 `}` 或 `]` 就去掉
    if (code == 44) {
      var next = i + 1;
      while (next < length) {
        final c = input.codeUnitAt(next);
        if (c == 32 || c == 9 || c == 10 || c == 13) {
          next++;
          continue;
        }
        break;
      }
      if (next < length) {
        final c = input.codeUnitAt(next);
        if (c == 125 || c == 93) {
          i++;
          continue;
        }
      }
    }

    out.writeCharCode(code);
    i++;
  }
  return out.toString();
}
