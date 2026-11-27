/// 一条采集接口订阅源（苹果CMS v10 JSON / XML 均可）。
class CmsSource {
  const CmsSource({
    required this.id,
    required this.name,
    required this.api,
    this.enabled = true,
    this.note = '',
    this.format = sourceFormatAuto,
  });

  /// 接口返回格式：
  /// - `auto`：按返回内容自动判断（默认，JSON 优先，其次 XML）
  /// - `json`：强制按 JSON 解析
  /// - `xml`：强制按 XML 解析（`api.php/provide/vod/at/xml/` 这类老接口）
  static const String sourceFormatAuto = 'auto';
  static const String sourceFormatJson = 'json';
  static const String sourceFormatXml = 'xml';

  final String id;
  final String name;

  /// 采集接口完整地址，如 https://host/api.php/provide/vod/
  final String api;
  final bool enabled;
  final String note;
  final String format;

  bool get isXml => format == sourceFormatXml;
  bool get isJson => format == sourceFormatJson;

  String get formatLabel {
    switch (format) {
      case sourceFormatXml:
        return 'XML';
      case sourceFormatJson:
        return 'JSON';
      default:
        return '自动';
    }
  }

  String get host {
    final uri = Uri.tryParse(api);
    if (uri == null || uri.host.isEmpty) return api;
    return uri.host;
  }

  CmsSource copyWith({
    String? name,
    String? api,
    bool? enabled,
    String? note,
    String? format,
  }) {
    return CmsSource(
      id: id,
      name: name ?? this.name,
      api: api ?? this.api,
      enabled: enabled ?? this.enabled,
      note: note ?? this.note,
      format: format ?? this.format,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'api': api,
        'enabled': enabled,
        'note': note,
        'format': format,
      };

  factory CmsSource.fromJson(Map<String, dynamic> json, {String? fallbackId}) {
    final rawApi = (json['api'] ?? json['url'] ?? json['apiUrl'] ?? json['api_url'] ?? '')
        .toString()
        .trim();
    final fallbackName = Uri.tryParse(rawApi)?.host ?? '未命名源';
    return CmsSource(
      id: (json['id'] ?? fallbackId ?? newSourceId()).toString(),
      name: (json['name'] ?? json['title'] ?? fallbackName).toString().trim(),
      api: rawApi,
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      note: (json['note'] ?? json['desc'] ?? '').toString(),
      format: normalizeFormat(
        (json['format'] ?? json['apiType'] ?? json['api_type'] ?? '').toString(),
      ),
    );
  }

  /// 宽容处理导入来的格式字段（TVBox 配置里可能写成 xml/json/1/0 等）。
  static String normalizeFormat(String raw) {
    final lower = raw.trim().toLowerCase();
    if (lower == sourceFormatXml || lower == 'at_xml' || lower == '1') {
      return sourceFormatXml;
    }
    if (lower == sourceFormatJson || lower == 'json_api' || lower == '0') {
      return sourceFormatJson;
    }
    return sourceFormatAuto;
  }

  static String newSourceId() => 'src_${DateTime.now().microsecondsSinceEpoch}';
}
