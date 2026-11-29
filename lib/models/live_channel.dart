/// 一个直播频道：名称 + 一组播放地址（同一频道的多个镜像）。
///
/// TVBox 的直播源里同一个频道名会重复出现很多次（不同线路），解析时按
/// 「名称」聚合，把地址都挂在同一个频道上，播放失败时可以在几路之间切换。
class LiveChannel {
  LiveChannel({
    required this.group,
    required this.name,
    required List<String> urls,
  }) : urls = List<String>.unmodifiable(_dedupeUrls(urls));

  /// 所属分组（央视 / 卫视 / 地方 …），解析不出来的归「未分组」。
  final String group;

  /// 频道名（CCTV1、湖南卫视 …）。
  final String name;

  /// 该频道的全部播放地址，至少一条。
  final List<String> urls;

  String get primaryUrl => urls.isEmpty ? '' : urls.first;

  bool get hasBackup => urls.length > 1;

  /// 合并同频道的另一条记录（保留原分组，地址并集）。
  LiveChannel mergeWith(LiveChannel other) {
    if (other.urls.isEmpty) return this;
    return LiveChannel(
      group: group,
      name: name,
      urls: <String>[...urls, ...other.urls],
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'group': group,
        'name': name,
        'urls': urls,
      };

  factory LiveChannel.fromJson(Map<String, dynamic> json) {
    final urls = <String>[];
    final raw = json['urls'];
    if (raw is List) {
      for (final item in raw) {
        final value = item.toString().trim();
        if (value.isNotEmpty) urls.add(value);
      }
    }
    return LiveChannel(
      group: (json['group'] ?? '未分组').toString(),
      name: (json['name'] ?? '').toString(),
      urls: urls,
    );
  }

  static List<String> _dedupeUrls(List<String> input) {
    final seen = <String>{};
    final out = <String>[];
    for (final raw in input) {
      final url = raw.trim();
      if (url.isEmpty) continue;
      if (seen.add(url)) out.add(url);
    }
    return out;
  }
}

/// 一份直播配置解析出来的结果。
class LiveBundle {
  const LiveBundle({this.channels = const <LiveChannel>[]});

  final List<LiveChannel> channels;

  bool get isEmpty => channels.isEmpty;

  /// 按分组聚合后的分组名（保持原始顺序，便于界面按源里的顺序排）。
  List<String> get groupNames {
    final order = <String>[];
    for (final channel in channels) {
      if (channel.name.isEmpty) continue;
      if (!order.contains(channel.group)) order.add(channel.group);
    }
    return order;
  }

  List<LiveChannel> channelsIn(String group) {
    if (group.isEmpty) return channels.where((c) => c.name.isNotEmpty).toList();
    return channels
        .where((c) => c.name.isNotEmpty && c.group == group)
        .toList(growable: false);
  }

  /// 按 [group + name] 合并同名频道（多条线路合成一个频道）。
  static LiveBundle merge(List<LiveBundle> bundles) {
    final map = <String, LiveChannel>{};
    for (final bundle in bundles) {
      for (final channel in bundle.channels) {
        if (channel.name.isEmpty || channel.urls.isEmpty) continue;
        final key = '${channel.group}\u0000${channel.name.toLowerCase()}';
        final existing = map[key];
        map[key] = existing == null ? channel : existing.mergeWith(channel);
      }
    }
    return LiveBundle(channels: map.values.toList(growable: false));
  }
}

/// 一条「直播源」：一个 URL（TVBox 的 lives 条目）或一段粘贴进来的配置文本。
class LiveSource {
  const LiveSource({
    required this.id,
    required this.name,
    this.url = '',
    this.inlineText = '',
    this.enabled = true,
    this.lastCount = 0,
  });

  final String id;
  final String name;

  /// 远端配置地址（.json / .txt / .m3u）。
  final String url;

  /// 用户在「粘贴文本」里手动贴进来的配置原文；有它就不用再拉网络。
  final String inlineText;

  final bool enabled;

  /// 上次解析成功时拿到的频道数，用于在源管理页显示「N 个频道」。
  final int lastCount;

  bool get isInline => inlineText.trim().isNotEmpty;

  /// 地址 / 文本的稳定标识，用于去重。
  String get dedupeKey {
    if (isInline) return 'inline:${inlineText.trim().hashCode}';
    return 'url:${url.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase()}';
  }

  LiveSource copyWith({
    String? name,
    String? url,
    String? inlineText,
    bool? enabled,
    int? lastCount,
  }) {
    return LiveSource(
      id: id,
      name: name ?? this.name,
      url: url ?? this.url,
      inlineText: inlineText ?? this.inlineText,
      enabled: enabled ?? this.enabled,
      lastCount: lastCount ?? this.lastCount,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'url': url,
        'inlineText': inlineText,
        'enabled': enabled,
        'lastCount': lastCount,
      };

  factory LiveSource.fromJson(Map<String, dynamic> json) {
    return LiveSource(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      inlineText: (json['inlineText'] ?? '').toString(),
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      lastCount: json['lastCount'] is int ? json['lastCount'] as int : 0,
    );
  }

  static String newId() {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    return 'live_$stamp';
  }
}
