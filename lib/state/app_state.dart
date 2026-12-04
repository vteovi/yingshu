import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/lan_sync.dart';
import '../data/cms_api.dart';
import '../data/live_parser.dart';
import '../data/local_store.dart';
import '../data/subscription.dart';
import '../data/tvbox_config.dart';
import '../models/cms_source.dart';
import '../models/js_site.dart';
import '../models/live_channel.dart';
import '../models/media_record.dart';
import '../models/source_health.dart';
import '../models/vod.dart';

/// 一次订阅源检测的汇总结果。
class SourceCheckSummary {
  const SourceCheckSummary({
    required this.available,
    required this.unavailable,
    required this.total,
  });

  final int available;
  final int unavailable;
  final int total;
}

/// 一次直播源刷新的结果。
class LiveRefreshResult {
  const LiveRefreshResult({
    required this.sources,
    required this.channels,
    required this.errors,
  });

  /// 成功解析的源数量。
  final int sources;

  /// 当前视图（合并 / 单源）下的频道总数。
  final int channels;

  /// 失败原因，一行一个。
  final List<String> errors;

  bool get allFailed => sources == 0 && errors.isNotEmpty;
}

/// 一次备份恢复的结果。
class BackupRestoreResult {
  const BackupRestoreResult({
    required this.sources,
    required this.favorites,
    required this.history,
    required this.historyUpdated,
    required this.searchKeywords,
    required this.settings,
  });

  final int sources;
  final int favorites;
  final int history;
  final int historyUpdated;
  final int searchKeywords;
  final int settings;

  int get total => sources + favorites + history + searchKeywords + settings;
}

/// 海报大小：决定网格里一行放几张。
///
/// 列数不是写死的，而是按「可用宽度 ÷ 每张的目标宽度」算，
/// 所以手机竖屏是 3/2/1 列，平板大屏会自动变成更多列。
enum PosterSize {
  small('small', '小'),
  medium('medium', '中'),
  large('large', '大');

  const PosterSize(this.key, this.label);

  final String key;
  final String label;

  static PosterSize parse(Object? raw) {
    final value = raw?.toString();
    for (final item in values) {
      if (item.key == value) return item;
    }
    return PosterSize.medium;
  }
}

/// 海报排布方式：
/// - [grid]：规整网格，海报统一按 2:3 裁切，行列对齐；
/// - [actual]：按海报图实际宽高比排（瀑布流），不再统一裁切，长短不一。
enum PosterLayout {
  grid('grid', '规整'),
  actual('actual', '原始比例');

  const PosterLayout(this.key, this.label);

  final String key;
  final String label;

  static PosterLayout parse(Object? raw) {
    final value = raw?.toString();
    for (final item in values) {
      if (item.key == value) return item;
    }
    return PosterLayout.grid;
  }
}

/// 海报样式：竖向 / 横向 / 原始比例（设置页里是三选一的分段按钮）。
///
/// 此前是「海报排布（规整/原始比例）」+「横向卡片开关」两个独立设置，
/// 组合起来有互相冲突的情况（原始比例 + 横向卡片），所以合成一个三档选项。
enum PosterMode {
  portrait('portrait', '竖向'),
  landscape('landscape', '横向'),
  actual('actual', '原始比例');

  const PosterMode(this.key, this.label);

  final String key;
  final String label;

  static PosterMode parse(Object? raw) {
    final value = raw?.toString();
    for (final item in values) {
      if (item.key == value) return item;
    }
    return PosterMode.portrait;
  }
}

/// 播放页屏幕方向：决定进入播放页后要不要、以及按什么规则转屏。
enum PlayerOrientation {
  auto('auto', '自动旋转', '忽略系统旋转锁，横着拿就横屏、竖着拿就竖屏'),
  system('system', '跟随系统', '播放页不干预方向，由系统当前的方向设置决定'),
  video('video', '跟随视频', '按片源宽高比定死方向：宽屏转横屏，竖屏视频保持竖屏');

  const PlayerOrientation(this.key, this.label, this.description);

  final String key;
  final String label;
  final String description;

  static PlayerOrientation parse(Object? raw) {
    final value = raw?.toString();
    for (final item in values) {
      if (item.key == value) return item;
    }
    return PlayerOrientation.video;
  }
}

/// 全局状态：订阅源、收藏、历史、设置。
class AppState extends ChangeNotifier {
  AppState(this._store);

  final LocalStore _store;
  final CmsApi _api = CmsApi();
  final SubscriptionFetcher _fetcher = SubscriptionFetcher();

  final List<CmsSource> _sources = [];
  final Map<String, SourceHealth> _health = {};
  final List<FavoriteItem> _favorites = [];
  final List<HistoryItem> _history = [];

  /// 搜索记录：最近搜过的关键词，新的在前，最多 20 条。
  final List<String> _searchHistory = [];

  bool _checking = false;
  int _checkDone = 0;
  int _checkTotal = 0;

  /// 正在被探测的源 id：列表里这些行实时显示「检测中」。
  final Set<String> _checkingIds = <String>{};

  String? _currentSourceId;
  String _userAgent = kDefaultUserAgent;
  bool _autoPlayNext = true;
  bool _rememberProgress = true;
  bool _skipIntroAd = false;
  ThemeMode _themeMode = ThemeMode.system;
  PosterSize _posterSize = PosterSize.medium;
  PosterMode _posterMode = PosterMode.portrait;
  PlayerOrientation _playerOrientation = PlayerOrientation.video;

  /// 长按加速倍率：播放页长按画面时临时提到这个速度，默认 2 倍，最大 8 倍。
  double _boostRate = kDefaultBoostRate;

  /// 首页右上角「海报样式 / 海报大小」按钮是否显示。默认关闭。
  bool _showViewSwitch = false;

  /// 播放页是否显示实时下载（缓冲）速度。
  bool _showSpeedMeter = false;

  /// 外挂字幕字号档位：0 小 / 1 标准 / 2 大 / 3 特大。
  /// 播放页按画面短边换算实际磅值，横屏全屏、竖屏半屏都协调。
  int _subtitleSize = 1;

  /// 搜索结果是否自动加载下一页（滚到底自动加载）。
  /// 默认关闭 = 底部显示「加载更多」，由用户点；打开 = 滑到底自动续页。
  bool _autoLoadMore = false;

  /// 设置里预先指定的外部播放器（Android 包名）。空 = 每次弹系统选择器。
  /// label 只用于设置页显示，应用卸载后仍能看出之前选的是哪个。
  String _externalPlayerPackage = '';
  String _externalPlayerLabel = '';

  /// 直播源列表：TVBox 配置里识别的 lives 条目、用户手动添加的地址 / 文本。
  final List<LiveSource> _liveSources = [];

  /// 每个直播源解析出来的频道（按源 id 缓存，刷新一源不影响其它源）。
  final Map<String, LiveBundle> _liveChannelCache = {};

  /// 当前只看某一个源：空 = 所有启用中的源合并。
  String _liveSelectedSourceId = '';
  bool _liveLoading = false;
  int _liveDone = 0;
  int _liveTotal = 0;
  String? _liveError;

  /// 直播收藏（独立存储，和当前选中的源无关）。
  final List<LiveChannel> _liveFavorites = [];
  final Set<String> _liveFavoriteKeys = <String>{};

  /// true = 直播交给第三方应用播放；false = 应用内播放（默认）。
  bool _livePlayExternal = false;

  /// true = 点播交给第三方应用播放；false = 应用内播放（默认）。
  bool _vodPlayExternal = false;

  CmsApi get api => _api;
  String get userAgent => _userAgent;
  bool get autoPlayNext => _autoPlayNext;
  bool get rememberProgress => _rememberProgress;
  bool get skipIntroAd => _skipIntroAd;
  ThemeMode get themeMode => _themeMode;
  PosterSize get posterSize => _posterSize;
  PosterMode get posterMode => _posterMode;
  PlayerOrientation get playerOrientation => _playerOrientation;
  double get boostRate => _boostRate;
  bool get showViewSwitch => _showViewSwitch;
  bool get showSpeedMeter => _showSpeedMeter;

  /// 外挂字幕字号档位（0–3），播放页据此换算磅值。
  int get subtitleSize => _subtitleSize;
  bool get autoLoadMore => _autoLoadMore;
  String get externalPlayerPackage => _externalPlayerPackage;
  String get externalPlayerLabel => _externalPlayerLabel;

  // -------------------------------------------------------------- 直播状态
  List<LiveSource> get liveSources => List.unmodifiable(_liveSources);

  /// 当前选中的直播源 id；空串表示「全部源合并」。
  String get liveSelectedSourceId => _liveSelectedSourceId;

  bool get liveLoading => _liveLoading;
  int get liveDone => _liveDone;
  int get liveTotal => _liveTotal;
  double get liveProgress => _liveTotal == 0 ? 0 : _liveDone / _liveTotal;

  /// 最近的直播刷新错误（多行文本，界面直接展示）。
  String? get liveError => _liveError;

  bool get hasEnabledLiveSource =>
      _liveSources.any((source) => source.enabled);

  /// 某个源缓存了多少频道（源管理页显示用）。
  int liveChannelCountOf(String sourceId) =>
      _liveChannelCache[sourceId]?.channels.length ?? 0;

  // ---- 直播数据派生缓存 -------------------------------------------------
  // 合并（全部源）/ 过滤 / 分组这些都要遍历几千条频道，放在 build 里跑会
  // 直接拖垮上下滑动的帧率，所以按「源 + 内容版本」缓存一份，只在真变了才重算。
  int _liveRev = 0;
  String _liveCacheSig = '';
  LiveBundle? _liveAllBundle;
  final Map<String, List<LiveChannel>> _liveListCache = <String, List<LiveChannel>>{};
  final Map<String, List<String>> _liveGroupCache = <String, List<String>>{};

  /// 任何会改变直播数据的操作都调它，让派生缓存失效。
  void _bumpLiveRev() {
    _liveRev++;
    _liveCacheSig = '';
  }

  /// 刷新进度通知的节流时间戳。
  DateTime _lastLiveProgressNotify = DateTime.fromMillisecondsSinceEpoch(0);

  String _liveSignature() {
    final parts = <String>['v$_liveRev'];
    for (final source in _liveSources) {
      if (!source.enabled) continue;
      parts
        ..add(source.id)
        ..add((_liveChannelCache[source.id]?.channels.length ?? 0).toString());
    }
    return parts.join('|');
  }

  /// 缓存签名变了就整体清掉，返回是否做过清理。
  void _ensureLiveCache() {
    final sig = _liveSignature();
    if (sig == _liveCacheSig) return;
    _liveCacheSig = sig;
    _liveAllBundle = null;
    _liveListCache.clear();
    _liveGroupCache.clear();
  }

  /// 所有启用源合并后的 bundle（同一签名下只算一次）。
  LiveBundle _mergedLiveBundle() {
    _ensureLiveCache();
    return _liveAllBundle ??= LiveBundle.merge(<LiveBundle>[
      for (final source in _liveSources)
        if (source.enabled) _liveChannelCache[source.id] ?? const LiveBundle(),
    ]);
  }

  /// 当前视图对应的频道集合：选中单源就只用那一源，否则合并所有启用的源。
  LiveBundle get activeLiveBundle {
    if (_liveSelectedSourceId.isNotEmpty) {
      return _liveChannelCache[_liveSelectedSourceId] ?? const LiveBundle();
    }
    return _mergedLiveBundle();
  }

  List<LiveChannel> get liveChannels => liveChannelsFor(_liveSelectedSourceId);

  /// 指定源（'' = 全部启用源合并）的频道列表，给直播页左右滑动分页用，
  /// 不会改动当前选中源。结果带缓存，界面里可以放心反复取。
  List<LiveChannel> liveChannelsFor(String sourceId) {
    _ensureLiveCache();
    final cached = _liveListCache[sourceId];
    if (cached != null) return cached;
    final bundle =
        sourceId.isEmpty ? _mergedLiveBundle() : (_liveChannelCache[sourceId] ?? const LiveBundle());
    final list = bundle.channels
        .where((channel) => channel.name.isNotEmpty)
        .toList(growable: false);
    _liveListCache[sourceId] = list;
    return list;
  }

  /// 指定源（'' = 全部）的分组名（保持源里的原始顺序），同样带缓存。
  List<String> liveGroupsFor(String sourceId) {
    _ensureLiveCache();
    final cached = _liveGroupCache[sourceId];
    if (cached != null) return cached;
    final seen = <String>{};
    final groups = <String>[];
    for (final channel in liveChannelsFor(sourceId)) {
      if (channel.group.isEmpty) continue;
      if (seen.add(channel.group)) groups.add(channel.group);
    }
    final frozen = List<String>.unmodifiable(groups);
    _liveGroupCache[sourceId] = frozen;
    return frozen;
  }

  List<String> get liveGroups => liveGroupsFor(_liveSelectedSourceId);

  /// 收藏的直播频道（独立于当前源：换了源也还留着，方便固定看几个台）。
  List<LiveChannel> get liveFavorites =>
      List<LiveChannel>.unmodifiable(_liveFavorites);

  bool isLiveFavorite(LiveChannel channel) =>
      _liveFavoriteKeys.contains(_liveFavoriteKey(channel));

  static String _liveFavoriteKey(LiveChannel channel) =>
      '${channel.group}\u0000${channel.name.toLowerCase()}';

  Future<void> toggleLiveFavorite(LiveChannel channel) async {
    final key = _liveFavoriteKey(channel);
    if (_liveFavoriteKeys.remove(key)) {
      _liveFavorites.removeWhere(
          (item) => _liveFavoriteKey(item) == key);
    } else {
      _liveFavoriteKeys.add(key);
      _liveFavorites.add(channel);
    }
    await _persistLiveFavorites();
    notifyListeners();
  }

  Future<void> clearLiveFavorites() async {
    if (_liveFavorites.isEmpty) return;
    _liveFavorites.clear();
    _liveFavoriteKeys.clear();
    await _persistLiveFavorites();
    notifyListeners();
  }

  Future<void> _persistLiveFavorites() {
    return _store.writeList(
      LocalStore.keyLiveFavorites,
      _liveFavorites.map((item) => item.toJson()).toList(growable: false),
    );
  }

  /// 直播是否交给第三方应用播放（默认在应用内播）。
  bool get livePlayExternal => _livePlayExternal;

  /// 点播是否交给第三方应用播放（详情页那个切换开关）。
  bool get vodPlayExternal => _vodPlayExternal;

  Future<void> setVodPlayExternal(bool value) async {
    if (_vodPlayExternal == value) return;
    _vodPlayExternal = value;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setLivePlayExternal(bool value) async {
    if (_livePlayExternal == value) return;
    _livePlayExternal = value;
    await _persistSettings();
    notifyListeners();
  }

  /// 兼容旧调用：横向卡片 = 海报样式选了「横向」
  bool get landscapeCard => _posterMode == PosterMode.landscape;

  /// 兼容旧调用：排布方式由海报样式推导，「原始比例」才走瀑布流
  PosterLayout get posterLayout => _posterMode == PosterMode.actual
      ? PosterLayout.actual
      : PosterLayout.grid;

  /// 真正生效的横版卡片：只有竖向/横向两档是网格，原始比例走瀑布流
  bool get useLandscapeCard => _posterMode == PosterMode.landscape;

  List<CmsSource> get sources => List.unmodifiable(_sources);
  List<CmsSource> get enabledSources =>
      _sources.where((source) => source.enabled).toList(growable: false);
  List<FavoriteItem> get favorites => List.unmodifiable(_favorites);
  List<HistoryItem> get history => List.unmodifiable(_history);
  List<String> get searchHistory => List.unmodifiable(_searchHistory);

  /// 读上一次启动缓存下来的首页数据（同步、纯本地，几十毫秒内就能拿到）。
  CmsIndex? cachedIndex(String sourceId) {
    final raw = _store.readString(LocalStore.indexCacheKey(sourceId));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final index = CmsIndex.fromJson(Map<String, dynamic>.from(decoded));
        if (index.categories.isEmpty && index.videos.isEmpty) return null;
        return index;
      }
    } catch (_) {}
    return null;
  }

  /// 网络刷新成功后回写首页缓存，下次冷启动直接用它出图。
  Future<void> saveIndex(String sourceId, CmsIndex index) {
    return _store.writeString(
      LocalStore.indexCacheKey(sourceId),
      jsonEncode(index.toJson()),
    );
  }

  // ---------------------------------------------------------------- 检测状态
  bool get checking => _checking;
  int get checkDone => _checkDone;
  int get checkTotal => _checkTotal;
  double get checkProgress => _checkTotal == 0 ? 0 : _checkDone / _checkTotal;

  /// 这个源此刻正在探测中（列表行显示 spinner）。
  bool isCheckingSource(String sourceId) => _checkingIds.contains(sourceId);

  SourceHealth healthOf(String sourceId) =>
      _health[sourceId] ?? const SourceHealth();

  int get availableCount =>
      _sources.where((s) => healthOf(s.id).isAvailable).length;
  int get unavailableCount =>
      _sources.where((s) => healthOf(s.id).isUnavailable).length;

  CmsSource? get currentSource {
    final byId = _sources.where((s) => s.id == _currentSourceId && s.enabled);
    if (byId.isNotEmpty) return byId.first;
    final firstEnabled = _sources.where((s) => s.enabled);
    return firstEnabled.isEmpty ? null : firstEnabled.first;
  }

  CmsSource? findSource(String? id) {
    if (id == null) return null;
    for (final source in _sources) {
      if (source.id == id) return source;
    }
    return null;
  }

  Future<void> init() async {
    for (final map in _store.readList(LocalStore.keySources)) {
      final source = CmsSource.fromJson(map);
      if (source.api.startsWith('http') && source.api.isNotEmpty) {
        _sources.add(source);
      }
    }

    _currentSourceId = _store.readString(LocalStore.keyCurrentSource);

    for (final map in _store.readList(LocalStore.keyFavorites)) {
      _favorites.add(FavoriteItem.fromJson(map));
    }

    for (final map in _store.readList(LocalStore.keyHistory)) {
      _history.add(HistoryItem.fromJson(map));
    }
    _history.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    for (final map in _store.readList(LocalStore.keySearchHistory)) {
      final keyword = (map['keyword'] ?? '').toString().trim();
      if (keyword.isNotEmpty && !_searchHistory.contains(keyword)) {
        _searchHistory.add(keyword);
      }
    }

    // 直播源 + 频道缓存：缓存直接读回来，冷启动进直播页就有频道可点
    for (final map in _store.readList(LocalStore.keyLiveSources)) {
      final source = LiveSource.fromJson(map);
      if (source.id.isNotEmpty &&
          (source.url.trim().isNotEmpty || source.isInline)) {
        _liveSources.add(source);
      }
    }
    final liveChannelsRaw = _store.readMap(LocalStore.keyLiveChannels);
    var droppedDrpy = false;
    for (final map in _store.readList(LocalStore.keyDrpySites)) {
      final site = DrpySite.fromJson(map);
      // 0.42.2：早先的收集条件太宽，把一堆 csp 站点的 json/采集地址也收进来了，
      // 这些地址跑不了，读到就顺手剔掉。
      if (site.ruleUrl.isEmpty || !looksLikeDrpyRuleUrl(site.ruleUrl)) {
        droppedDrpy = true;
        continue;
      }
      _drpySites.add(site);
    }
    if (droppedDrpy) {
      _persistDrpySites();
    }
    for (final entry in liveChannelsRaw.entries) {
      final list = entry.value;
      if (list is! List) continue;
      final channels = <LiveChannel>[];
      for (final item in list) {
        if (item is Map) {
          final channel = LiveChannel.fromJson(Map<String, dynamic>.from(item));
          if (channel.name.isNotEmpty && channel.urls.isNotEmpty) {
            channels.add(channel);
          }
        }
      }
      if (channels.isNotEmpty) {
        _liveChannelCache[entry.key] = LiveBundle(channels: channels);
      }
    }
    for (final map in _store.readList(LocalStore.keyLiveFavorites)) {
      final channel = LiveChannel.fromJson(map);
      if (channel.name.isEmpty) continue;
      final key = _liveFavoriteKey(channel);
      if (_liveFavoriteKeys.add(key)) _liveFavorites.add(channel);
    }

    final settings = _store.readMap(LocalStore.keySettings);
    _userAgent = (settings['userAgent'] ?? '').toString().trim();
    if (_userAgent.isEmpty) _userAgent = kDefaultUserAgent;
    _autoPlayNext = settings['autoPlayNext'] is bool
        ? settings['autoPlayNext'] as bool
        : true;
    _rememberProgress = settings['rememberProgress'] is bool
        ? settings['rememberProgress'] as bool
        : true;
    // 跳过片头广告默认关闭：识错广告段会误跳正片，要用户自己开
    _skipIntroAd = settings['skipIntroAd'] is bool
        ? settings['skipIntroAd'] as bool
        : false;
    _themeMode = _parseThemeMode(settings['themeMode']);
    _posterSize = PosterSize.parse(settings['posterSize']);
    _playerOrientation = PlayerOrientation.parse(settings['playerOrientation']);
    _boostRate = _parseBoostRate(settings['boostRate']);
    // 「显示视图切换按钮」上一版默认是开的，老存档里那个 true 其实只是默认值，
    // 不是用户的选择。用一次性标记把它归位到关闭，之后用户自己开的才算数。
    final needsViewSwitchReset = settings['viewSwitchDefaultFixed'] != true;
    _showViewSwitch = needsViewSwitchReset
        ? false
        : (settings['showViewSwitch'] is bool
            ? settings['showViewSwitch'] as bool
            : false);
    _showSpeedMeter = settings['showSpeedMeter'] is bool
        ? settings['showSpeedMeter'] as bool
        : false;
    _subtitleSize = _parseSubtitleSize(settings['subtitleSize']);
    _autoLoadMore = settings['autoLoadMore'] is bool
        ? settings['autoLoadMore'] as bool
        : false;
    _externalPlayerPackage =
        (settings['externalPlayerPackage'] ?? '').toString().trim();
    _externalPlayerLabel =
        (settings['externalPlayerLabel'] ?? '').toString().trim();
    _livePlayExternal = settings['livePlayExternal'] == true;
    _vodPlayExternal = settings['vodPlayExternal'] == true;
    // 新设置只有 posterMode 一个键；老版本存档里是
    // posterLayout(规整/原始比例) + landscapeCard(开关)，这里做一次迁移
    if (settings.containsKey('posterMode')) {
      _posterMode = PosterMode.parse(settings['posterMode']);
    } else if (PosterLayout.parse(settings['posterLayout']) ==
        PosterLayout.actual) {
      _posterMode = PosterMode.actual;
    } else if (settings['landscapeCard'] is bool &&
        settings['landscapeCard'] as bool) {
      _posterMode = PosterMode.landscape;
    } else {
      _posterMode = PosterMode.portrait;
    }
    _api.userAgent = _userAgent;
    _fetcher.userAgent = _userAgent;

    final rawHealth = settings['sourceHealth'];
    if (rawHealth is List) {
      for (final item in rawHealth.whereType<Map>()) {
        final map = Map<String, dynamic>.from(item);
        final id = (map['id'] ?? '').toString();
        if (id.isEmpty) continue;
        _health[id] = SourceHealth.fromJson(map);
      }
    }
    for (final map in _store.readList(LocalStore.keySourceHealth)) {
      final id = (map['id'] ?? '').toString();
      if (id.isEmpty) continue;
      _health[id] = SourceHealth.fromJson(map);
    }

    // 把上面那次归位落到存档里，否则下次启动又被旧值拉回「显示」
    if (needsViewSwitchReset) await _persistSettings();

    notifyListeners();
  }

  /// 长按加速倍率：夹在 1.25~8 之间，非法值回落到默认 2 倍。
  static double _parseBoostRate(Object? raw) {
    final value =
        raw is num ? raw.toDouble() : double.tryParse(raw?.toString() ?? '');
    if (value == null || value.isNaN) return kDefaultBoostRate;
    return value.clamp(kMinBoostRate, kMaxBoostRate).toDouble();
  }

  static ThemeMode _parseThemeMode(Object? raw) {
    switch (raw?.toString()) {
      case 'light':
        return ThemeMode.light;
      case 'dark':
        return ThemeMode.dark;
      case 'system':
        return ThemeMode.system;
      default:
        return ThemeMode.system;
    }
  }

  /// 外挂字幕字号档位：只有 0~3 四档，非法值回落到「标准」。
  static int _parseSubtitleSize(Object? raw) {
    final value = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
    if (value == null) return 1;
    return value.clamp(0, 3);
  }

  // ------------------------------------------------------------------ 订阅源

  Future<void> setCurrentSource(String id) async {
    if (_currentSourceId == id) return;
    _currentSourceId = id;
    await _store.writeString(LocalStore.keyCurrentSource, id);
    notifyListeners();
  }

  Future<void> addSource(CmsSource source) async {
    if (_sources.any((s) => s.api == source.api)) {
      throw CmsException('该接口已存在');
    }
    _sources.add(source);
    _currentSourceId ??= source.id;
    await _persistSources();
    notifyListeners();
  }

  Future<void> updateSource(CmsSource source) async {
    final index = _sources.indexWhere((s) => s.id == source.id);
    if (index < 0) return;
    _sources[index] = source;
    await _persistSources();
    notifyListeners();
  }

  Future<void> toggleSource(String id, bool enabled) async {
    final index = _sources.indexWhere((s) => s.id == id);
    if (index < 0) return;
    _sources[index] = _sources[index].copyWith(enabled: enabled);
    await _persistSources();
    notifyListeners();
  }

  Future<void> removeSource(String id) async {
    _sources.removeWhere((s) => s.id == id);
    if (_currentSourceId == id) _currentSourceId = null;
    final favoriteCount = _favorites.where((f) => f.sourceId == id).length;
    final historyCount = _history.where((h) => h.sourceId == id).length;
    _favorites.removeWhere((f) => f.sourceId == id);
    _history.removeWhere((h) => h.sourceId == id);
    _health.remove(id);
    await Future.wait([
      _persistSources(),
      _persistFavorites(),
      _persistHistory(),
      _persistHealth(),
    ]);
    _lastRemovedSourceCleanup = favoriteCount + historyCount;
    notifyListeners();
  }

  int _lastRemovedSourceCleanup = 0;
  int get lastRemovedSourceCleanup => _lastRemovedSourceCleanup;

  /// 批量导入订阅，按接口地址去重，返回新增数量。
  Future<int> importSources(List<CmsSource> incoming) async {
    var added = 0;
    for (final source in incoming) {
      final api = source.api.trim();
      if (api.isEmpty || !api.startsWith('http')) continue;
      if (_sources.any((s) => s.api == api)) continue;
      _sources.add(CmsSource(
        id: CmsSource.newSourceId() + '_$added',
        name: source.name.isEmpty
            ? (Uri.tryParse(api)?.host ?? '未命名源')
            : source.name,
        api: api,
        enabled: source.enabled,
        note: source.note,
      ));
      added++;
    }
    if (added > 0) {
      _currentSourceId ??= _sources.first.id;
      await _persistSources();
      notifyListeners();
    }
    return added;
  }

  /// 上一次导入顺带识别到的直播源数量（导入完成的提示里会带上）。
  int _lastLiveImportCount = 0;
  int get lastLiveImportCount => _lastLiveImportCount;

  /// 上一次导入里「需要 spider/JS 引擎」的站点数量，提示里要如实说清楚。
  int _lastSpiderCount = 0;
  int get lastSpiderCount => _lastSpiderCount;

  Future<int> importFromUrl(String url) async {
    final bundle = await _fetcher.fetchBundle(url);
    _lastSpiderCount = bundle.spiderSites;
    _lastDrpyFound = bundle.drpySites.length;
    _lastDrpyImportCount = await importDrpySites(bundle.drpySites);
    final added = await importSources(bundle.sources);
    _lastLiveImportCount = await importLiveSources(bundle.liveSources);
    return added;
  }

  /// 导入粘贴内容 / 本地配置文件内容（支持 TVBox 配置与自有格式）。
  Future<int> importFromText(String text) async {
    final bundle = parseSourceBundle(text);
    _lastSpiderCount = bundle.spiderSites;
    _lastDrpyFound = bundle.drpySites.length;
    _lastDrpyImportCount = await importDrpySites(bundle.drpySites);
    final added = await importSources(bundle.sources);
    _lastLiveImportCount = await importLiveSources(bundle.liveSources);
    return added;
  }

  /// drpy（type:3）站点：导入时按规则地址去重，已有就不再加。
  final List<DrpySite> _drpySites = <DrpySite>[];
  List<DrpySite> get drpySites => List<DrpySite>.unmodifiable(_drpySites);

  int _lastDrpyImportCount = 0;
  int get lastDrpyImportCount => _lastDrpyImportCount;

  /// 上一次导入里配置**总共**声明了多少个带规则脚本的 JS 站点（不只是新增）。
  int _lastDrpyFound = 0;
  int get lastDrpyFound => _lastDrpyFound;
  int get drpySiteCount => _drpySites.length;

  Future<int> importDrpySites(List<DrpySite> sites) async {
    var added = 0;
    for (final site in sites) {
      if (site.ruleUrl.isEmpty) continue;
      final exists = _drpySites.any((item) => item.ruleUrl == site.ruleUrl);
      if (exists) continue;
      _drpySites.add(site);
      added++;
    }
    if (added > 0) {
      await _persistDrpySites();
      notifyListeners();
    }
    return added;
  }

  Future<void> removeDrpySite(DrpySite site) async {
    final before = _drpySites.length;
    _drpySites.removeWhere((item) => item.ruleUrl == site.ruleUrl);
    if (_drpySites.length != before) {
      await _persistDrpySites();
      notifyListeners();
    }
  }

  Future<void> clearDrpySites() async {
    if (_drpySites.isEmpty) return;
    _drpySites.clear();
    await _persistDrpySites();
    notifyListeners();
  }

  Future<void> _persistDrpySites() {
    return _store.writeList(
      LocalStore.keyDrpySites,
      _drpySites.map((site) => site.toJson()).toList(growable: false),
    );
  }

  Future<void> _persistSources() {
    return _store.writeList(
      LocalStore.keySources,
      _sources.map((s) => s.toJson()).toList(growable: false),
    );
  }

  Future<void> _persistHealth() {
    return _store.writeList(
      LocalStore.keySourceHealth,
      _health.entries
          .map((entry) =>
              <String, dynamic>{'id': entry.key, ...entry.value.toJson()})
          .toList(growable: false),
    );
  }

  /// 探测单个源，返回检测结果（不落库，由调用方决定怎么用）。
  Future<SourceHealth> _probeSource(CmsSource source) async {
    final stopwatch = Stopwatch()..start();
    try {
      final index = await _api.probe(source.api, format: source.format);
      stopwatch.stop();
      final usable = index.categories.isNotEmpty || index.videos.isNotEmpty;
      return SourceHealth(
        status: usable
            ? SourceHealthStatus.available
            : SourceHealthStatus.unavailable,
        message: usable
            ? '接口正常，${index.categories.length} 个分类 / ${index.videos.length} 条数据'
            : '接口有响应但没有返回分类或影片数据',
        latencyMs: stopwatch.elapsedMilliseconds,
        checkedAt: DateTime.now(),
      );
    } catch (error) {
      stopwatch.stop();
      return SourceHealth(
        status: SourceHealthStatus.unavailable,
        message: error.toString().replaceFirst('CmsException: ', ''),
        latencyMs: stopwatch.elapsedMilliseconds,
        checkedAt: DateTime.now(),
      );
    }
  }

  /// 单个检测：只刷新这一个源的状态，不改排序、也不动它的启用开关。
  ///
  /// 批量检测会顺带把可用源启用、不可用源关闭并重排；单个检测只想知道
  /// 「这一个现在还能不能用」，所以这里刻意保持克制。
  Future<SourceHealth?> checkSource(String sourceId) async {
    final source = findSource(sourceId);
    if (source == null) return null;
    if (_checkingIds.contains(sourceId)) return healthOf(sourceId);
    _checkingIds.add(sourceId);
    notifyListeners();
    final health = await _probeSource(source);
    _health[sourceId] = health;
    _checkingIds.remove(sourceId);
    await _persistHealth();
    notifyListeners();
    return health;
  }

  /// 逐个探测订阅源是否可用，测完把可用的打开并排到前面、不可用的关掉排到后面。
  Future<SourceCheckSummary> checkSources() async {
    if (_checking || _sources.isEmpty) {
      return SourceCheckSummary(
        available: availableCount,
        unavailable: unavailableCount,
        total: _sources.length,
      );
    }

    final targets = List<CmsSource>.from(_sources);
    final results = <String, SourceHealth>{};

    _checking = true;
    _checkDone = 0;
    _checkTotal = targets.length;
    _checkingIds.clear();
    notifyListeners();

    // 限制并发，避免一次打几十个站点把网络和设备都拖住
    final queue = List<CmsSource>.from(targets);
    Future<void> worker() async {
      while (queue.isNotEmpty) {
        final source = queue.removeAt(0);
        _checkingIds.add(source.id);
        notifyListeners();
        final health = await _probeSource(source);
        results[source.id] = health;
        // 每条结果一出来就落到界面上：卡片上的状态、进度条、计数都立刻更新
        _health[source.id] = health;
        _checkingIds.remove(source.id);
        _checkDone++;
        notifyListeners();
      }
    }

    final workerCount = targets.length < 4 ? targets.length : 4;
    await Future.wait(
        List<Future<void>>.generate(workerCount, (_) => worker()));
    _checkingIds.clear();

    // 可用的在前并打开，不可用的在后并关闭；同组内保持原有顺序
    final okList = targets
        .where((s) => results[s.id]?.isAvailable ?? false)
        .map((s) => s.copyWith(enabled: true))
        .toList();
    final badList = targets
        .where((s) => !(results[s.id]?.isAvailable ?? false))
        .map((s) => s.copyWith(enabled: false))
        .toList();
    _sources
      ..clear()
      ..addAll([...okList, ...badList]);

    _health
      ..removeWhere((id, _) => !targets.any((s) => s.id == id))
      ..addAll(results);

    if (_currentSourceId != null &&
        badList.any((s) => s.id == _currentSourceId)) {
      _currentSourceId = okList.isEmpty ? null : okList.first.id;
      await _store.writeString(
          LocalStore.keyCurrentSource, _currentSourceId ?? '');
    }

    _checking = false;
    await Future.wait([_persistSources(), _persistHealth()]);
    notifyListeners();

    return SourceCheckSummary(
      available: okList.length,
      unavailable: badList.length,
      total: targets.length,
    );
  }

  // ------------------------------------------------------------------ 收藏

  bool isFavorite(String sourceId, String vodId) {
    return _favorites.any((f) => f.sourceId == sourceId && f.vodId == vodId);
  }

  Future<bool> toggleFavorite(
      {required CmsSource source, required VodItem vod}) async {
    final existing = _favorites.indexWhere(
      (f) => f.sourceId == source.id && f.vodId == vod.vodId,
    );
    var nowFavorite = false;
    if (existing >= 0) {
      _favorites.removeAt(existing);
    } else {
      _favorites.insert(
        0,
        FavoriteItem(
          sourceId: source.id,
          sourceName: source.name,
          vodId: vod.vodId,
          name: vod.name,
          pic: vod.pic,
          remarks: vod.remarks,
          savedAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      nowFavorite = true;
    }
    await _persistFavorites();
    notifyListeners();
    return nowFavorite;
  }

  Future<void> removeFavorite(FavoriteItem item) async {
    _favorites.removeWhere(
        (f) => f.sourceId == item.sourceId && f.vodId == item.vodId);
    await _persistFavorites();
    notifyListeners();
  }

  Future<void> clearFavorites() async {
    _favorites.clear();
    await _persistFavorites();
    notifyListeners();
  }

  Future<void> _persistFavorites() {
    return _store.writeList(
      LocalStore.keyFavorites,
      _favorites.map((f) => f.toJson()).toList(growable: false),
    );
  }

  // ------------------------------------------------------------------ 历史

  HistoryItem? historyFor(String sourceId, String vodId) {
    for (final item in _history) {
      if (item.sourceId == sourceId && item.vodId == vodId) return item;
    }
    return null;
  }

  Future<void> saveProgress({
    required String sourceId,
    required String sourceName,
    required String vodId,
    required String vodName,
    required String vodPic,
    required String groupName,
    required String episodeName,
    required String episodeUrl,
    required int episodeIndex,
    required Duration position,
    required Duration duration,
  }) async {
    if (!_rememberProgress) return;
    if (position.inSeconds <= 0 && duration.inSeconds <= 0) return;

    final item = HistoryItem(
      sourceId: sourceId,
      sourceName: sourceName,
      vodId: vodId,
      name: vodName,
      pic: vodPic,
      groupName: groupName,
      episodeName: episodeName,
      episodeUrl: episodeUrl,
      episodeIndex: episodeIndex,
      positionMs: position.inMilliseconds,
      durationMs: duration.inMilliseconds,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _history.removeWhere((h) => h.sourceId == sourceId && h.vodId == vodId);
    _history.insert(0, item);
    if (_history.length > 200) {
      _history.removeRange(200, _history.length);
    }
    await _persistHistory();
    notifyListeners();
  }

  Future<void> removeHistory(String sourceId, String vodId) async {
    _history.removeWhere((h) => h.sourceId == sourceId && h.vodId == vodId);
    await _persistHistory();
    notifyListeners();
  }

  Future<void> clearHistory() async {
    _history.clear();
    await _persistHistory();
    notifyListeners();
  }

  Future<void> _persistHistory() {
    return _store.writeList(
      LocalStore.keyHistory,
      _history.map((h) => h.toJson()).toList(growable: false),
    );
  }

  // ------------------------------------------------------------ 局域网同步

  /// 打包本机数据，给另一台设备取用；[scopes] 为 null 时全给。
  LanSyncData exportSyncData({Set<String>? scopes}) {
    final data = LanSyncData(
      sources:
          _sources.map((source) => source.toJson()).toList(growable: false),
      favorites:
          _favorites.map((item) => item.toJson()).toList(growable: false),
      history: _history.map((item) => item.toJson()).toList(growable: false),
      settings: {
        'themeMode': _themeMode.name,
        'posterSize': _posterSize.key,
        'posterMode': _posterMode.key,
        'playerOrientation': _playerOrientation.key,
        'autoPlayNext': _autoPlayNext,
        'rememberProgress': _rememberProgress,
        'skipIntroAd': _skipIntroAd,
        'boostRate': _boostRate,
        'showViewSwitch': _showViewSwitch,
        'showSpeedMeter': _showSpeedMeter,
        'subtitleSize': _subtitleSize,
      },
    );
    return scopes == null ? data : data.filtered(scopes);
  }

  /// 源的身份标识：优先用接口地址，地址为空时退回名字。
  static String _syncSourceKey(String api, String name) {
    final normalized = api.trim().toLowerCase().replaceAll(RegExp(r'/+$'), '');
    return normalized.isEmpty
        ? 'name:${name.trim().toLowerCase()}'
        : normalized;
  }

  CmsSource? _findSourceBySyncKey(String key) {
    for (final source in _sources) {
      if (_syncSourceKey(source.api, source.name) == key) return source;
    }
    return null;
  }

  /// 合并另一台设备的数据：**只增不覆盖**。
  ///
  /// - 源：按接口地址去重，本机没有的才追加到末尾，同 id 冲突时换新 id；
  /// - 收藏 / 历史：先把对端的 sourceId 映射到本机对应源的 id，再按
  ///   （源, 影片）去重，重复的跳过；历史若对端进度更新则更新断点，
  ///   否则保留本机那条。
  Future<SyncMergeResult> mergeSyncData(
    LanSyncData data, {
    void Function(String scope, int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final idMap = <String, String>{};
    var addedSources = 0;

    // ---- 1. 源
    final sourceTotal = data.sources.length;
    var sourceDone = 0;
    onProgress?.call(SyncScope.sources, 0, sourceTotal);
    for (final raw in data.sources) {
      if (isCancelled?.call() ?? false) break;
      final incoming = CmsSource.fromJson(raw);
      if (incoming.api.trim().isNotEmpty) {
        final key = _syncSourceKey(incoming.api, incoming.name);
        final existing = _findSourceBySyncKey(key);
        if (existing != null) {
          idMap[incoming.id] = existing.id;
        } else {
          final existingIds = _sources.map((source) => source.id).toSet();
          final id = existingIds.contains(incoming.id)
              ? CmsSource.newSourceId()
              : incoming.id;
          _sources.add(CmsSource(
            id: id,
            name: incoming.name,
            api: incoming.api.trim(),
            enabled: incoming.enabled,
            note: incoming.note,
          ));
          idMap[incoming.id] = id;
          addedSources++;
        }
      }
      sourceDone++;
      onProgress?.call(SyncScope.sources, sourceDone, sourceTotal);
    }

    String? localIdOf(String incomingSourceId) => idMap[incomingSourceId];

    // ---- 2. 收藏
    final favoriteKeys = <String>{
      for (final item in _favorites) '${item.sourceId}|${item.vodId}',
    };
    var addedFavorites = 0;
    final favoriteTotal = data.favorites.length;
    var favoriteDone = 0;
    if (favoriteTotal > 0)
      onProgress?.call(SyncScope.favorites, 0, favoriteTotal);
    for (final raw in data.favorites) {
      if (isCancelled?.call() ?? false) break;
      final incoming = FavoriteItem.fromJson(raw);
      final localId = localIdOf(incoming.sourceId);
      // 来源不在本机（对端那个源地址为空）就跳过
      if (localId != null) {
        final key = '$localId|${incoming.vodId}';
        if (!favoriteKeys.contains(key)) {
          final now = DateTime.now().millisecondsSinceEpoch;
          _favorites.add(FavoriteItem(
            sourceId: localId,
            sourceName: _sourceNameOf(localId, incoming.sourceName),
            vodId: incoming.vodId,
            name: incoming.name,
            pic: incoming.pic,
            remarks: incoming.remarks,
            savedAt: incoming.savedAt > 0 ? incoming.savedAt : now,
          ));
          favoriteKeys.add(key);
          addedFavorites++;
        }
      }
      favoriteDone++;
      onProgress?.call(SyncScope.favorites, favoriteDone, favoriteTotal);
    }
    if (addedFavorites > 0) {
      _favorites.sort((a, b) => b.savedAt.compareTo(a.savedAt));
    }

    // ---- 3. 历史
    var addedHistory = 0;
    var updatedHistory = 0;
    final historyTotal = data.history.length;
    var historyDone = 0;
    if (historyTotal > 0) onProgress?.call(SyncScope.history, 0, historyTotal);
    for (final raw in data.history) {
      if (isCancelled?.call() ?? false) break;
      final incoming = HistoryItem.fromJson(raw);
      final localId = localIdOf(incoming.sourceId);
      if (localId != null) {
        final name = _sourceNameOf(localId, incoming.sourceName);
        final index = _history.indexWhere(
          (item) => item.sourceId == localId && item.vodId == incoming.vodId,
        );
        final remapped = _rekeyHistory(incoming, localId, name);
        if (index < 0) {
          _history.add(remapped);
          addedHistory++;
        } else if (incoming.updatedAt > _history[index].updatedAt) {
          // 同一部片：谁的进度更新就留谁的
          _history[index] = remapped;
          updatedHistory++;
        }
      }
      historyDone++;
      onProgress?.call(SyncScope.history, historyDone, historyTotal);
    }
    if (addedHistory > 0) {
      _history.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    }
    if (_history.length > 200) {
      _history.removeRange(200, _history.length);
    }

    // ---- 4. 设置：只补本机还是默认值的项，用户改过的一律不动
    var adoptedSettings = 0;
    final incomingSettings = data.settings;
    if (incomingSettings.isNotEmpty) {
      onProgress?.call(SyncScope.settings, 0, 1);
      final theme = incomingSettings['themeMode']?.toString();
      if (_themeMode == ThemeMode.system &&
          theme != null &&
          theme != 'system') {
        final parsed =
            {'light': ThemeMode.light, 'dark': ThemeMode.dark}[theme];
        if (parsed != null) {
          _themeMode = parsed;
          adoptedSettings++;
        }
      }
      final size = PosterSize.parse(incomingSettings['posterSize']);
      if (_posterSize == PosterSize.medium && size != PosterSize.medium) {
        _posterSize = size;
        adoptedSettings++;
      }
      final mode = PosterMode.parse(incomingSettings['posterMode']);
      if (_posterMode == PosterMode.portrait && mode != PosterMode.portrait) {
        _posterMode = mode;
        adoptedSettings++;
      }
      final orientation =
          PlayerOrientation.parse(incomingSettings['playerOrientation']);
      if (_playerOrientation == PlayerOrientation.video &&
          orientation != PlayerOrientation.video) {
        _playerOrientation = orientation;
        adoptedSettings++;
      }
      if (incomingSettings['autoPlayNext'] is bool &&
          _autoPlayNext &&
          incomingSettings['autoPlayNext'] as bool == false) {
        _autoPlayNext = false;
        adoptedSettings++;
      }
      if (incomingSettings['rememberProgress'] is bool &&
          _rememberProgress &&
          incomingSettings['rememberProgress'] as bool == false) {
        _rememberProgress = false;
        adoptedSettings++;
      }
      if (incomingSettings['skipIntroAd'] is bool &&
          !_skipIntroAd &&
          incomingSettings['skipIntroAd'] as bool == true) {
        _skipIntroAd = true;
        adoptedSettings++;
      }
      if (incomingSettings.containsKey('boostRate')) {
        final rate = _parseBoostRate(incomingSettings['boostRate']);
        if (_boostRate == kDefaultBoostRate && rate != kDefaultBoostRate) {
          _boostRate = rate;
          adoptedSettings++;
        }
      }
      if (incomingSettings['showSpeedMeter'] is bool &&
          !_showSpeedMeter &&
          incomingSettings['showSpeedMeter'] as bool == true) {
        _showSpeedMeter = true;
        adoptedSettings++;
      }
      // 开关类（默认关闭）同样只补「对方打开了、本机还关着」的情况
      if (incomingSettings['autoLoadMore'] is bool &&
          !_autoLoadMore &&
          incomingSettings['autoLoadMore'] as bool == true) {
        _autoLoadMore = true;
        adoptedSettings++;
      }
      onProgress?.call(SyncScope.settings, 1, 1);
    }

    if (addedSources > 0 ||
        addedFavorites > 0 ||
        addedHistory > 0 ||
        updatedHistory > 0 ||
        adoptedSettings > 0) {
      await Future.wait([
        _persistSources(),
        _persistFavorites(),
        _persistHistory(),
        if (adoptedSettings > 0) _persistSettings(),
      ]);
      notifyListeners();
    }

    return SyncMergeResult(
      sources: addedSources,
      favorites: addedFavorites,
      history: addedHistory,
      historyUpdated: updatedHistory,
      settings: adoptedSettings,
    );
  }

  String _sourceNameOf(String sourceId, String fallback) {
    for (final source in _sources) {
      if (source.id == sourceId) return source.name;
    }
    return fallback;
  }

  HistoryItem _rekeyHistory(
      HistoryItem item, String sourceId, String sourceName) {
    return HistoryItem(
      sourceId: sourceId,
      sourceName: sourceName,
      vodId: item.vodId,
      name: item.name,
      pic: item.pic,
      groupName: item.groupName,
      episodeName: item.episodeName,
      episodeUrl: item.episodeUrl,
      episodeIndex: item.episodeIndex,
      positionMs: item.positionMs,
      durationMs: item.durationMs,
      updatedAt: item.updatedAt,
    );
  }

  // ------------------------------------------------------------ 备份 / 恢复

  /// 打包成一份可读的 JSON 备份文本（订阅源、收藏、历史、搜索记录、全部设置）。
  String exportBackupJson() {
    final payload = <String, dynamic>{
      'app': 'cinehub',
      'kind': 'backup',
      'version': kAppVersion,
      'exportedAt': DateTime.now().toIso8601String(),
      'sources':
          _sources.map((source) => source.toJson()).toList(growable: false),
      'favorites':
          _favorites.map((item) => item.toJson()).toList(growable: false),
      'history': _history.map((item) => item.toJson()).toList(growable: false),
      'searchHistory': _searchHistory,
      'liveSources':
          _liveSources.map((source) => source.toJson()).toList(growable: false),
      'liveFavorites':
          _liveFavorites.map((item) => item.toJson()).toList(growable: false),
      'settings': _settingsMap(),
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  static List<Map<String, dynamic>> _asMapList(Object? raw) {
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList(growable: false);
  }

  /// 恢复备份：订阅源 / 收藏 / 历史按「只增不覆盖」合并（本机已有的不动，
  /// 重复的跳过），搜索记录补缺失，设置按备份直接覆盖（恢复的本意就是回到那份配置）。
  ///
  /// 失败时抛 [FormatException]，消息可以直接展示给用户。
  Future<BackupRestoreResult> restoreBackupJson(String raw) async {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      throw const FormatException('这不是一个 JSON 文件，可能选错了文件');
    }
    if (decoded is! Map) {
      throw const FormatException('备份文件的内容不是一个 JSON 对象');
    }
    final map = Map<String, dynamic>.from(decoded);
    final sources = _asMapList(map['sources']);
    final favorites = _asMapList(map['favorites']);
    final history = _asMapList(map['history']);
    final liveSources = _asMapList(map['liveSources']);
    final keywords = (map['searchHistory'] is List)
        ? (map['searchHistory'] as List)
            .map((item) => item.toString().trim())
            .where((item) => item.isNotEmpty)
            .toList(growable: false)
        : const <String>[];
    final settings = map['settings'] is Map
        ? Map<String, dynamic>.from(map['settings'] as Map)
        : const <String, dynamic>{};
    final liveFavorites = _asMapList(map['liveFavorites']);

    if (sources.isEmpty &&
        favorites.isEmpty &&
        history.isEmpty &&
        keywords.isEmpty &&
        liveSources.isEmpty &&
        settings.isEmpty) {
      throw const FormatException('这个文件里没有可恢复的数据');
    }
    if (sources.isEmpty &&
        favorites.isEmpty &&
        history.isEmpty &&
        keywords.isEmpty &&
        liveSources.isEmpty &&
        settings.isEmpty) {
      throw const FormatException('这个文件里没有可恢复的数据');
    }

    var addedKeywords = 0;
    var appliedSettings = 0;

    // 数据部分：完全不碰设置，避免和下面的「覆盖设置」打架
    final merged = await mergeSyncData(LanSyncData(
      sources: sources,
      favorites: favorites,
      history: history,
    ));

    // 直播源只增不覆盖，按「地址 / 文本」去重
    var addedLiveSources = 0;
    for (final item in liveSources) {
      final source = LiveSource.fromJson(item);
      if (source.url.trim().isEmpty && !source.isInline) continue;
      final exists =
          _liveSources.any((s) => s.dedupeKey == source.dedupeKey);
      if (exists) continue;
      _liveSources.add(LiveSource(
        id: LiveSource.newId(),
        name: source.name.trim().isEmpty ? '直播源' : source.name.trim(),
        url: source.url.trim(),
        inlineText: source.inlineText,
        enabled: source.enabled,
      ));
      addedLiveSources++;
    }
    if (addedLiveSources > 0) await _persistLiveSources();

    // 直播收藏也只增不覆盖，按「分组 + 频道名」去重
    var addedLiveFavorites = 0;
    for (final item in liveFavorites) {
      final channel = LiveChannel.fromJson(item);
      if (channel.name.isEmpty) continue;
      final key = _liveFavoriteKey(channel);
      if (_liveFavoriteKeys.add(key)) {
        _liveFavorites.add(channel);
        addedLiveFavorites++;
      }
    }
    if (addedLiveFavorites > 0) {
      await _persistLiveFavorites();
      notifyListeners();
    }

    if (settings.isNotEmpty) {
      final ua = (settings['userAgent'] ?? '').toString().trim();
      if (ua.isNotEmpty) {
        _userAgent = ua;
        _api.userAgent = ua;
        _fetcher.userAgent = ua;
        appliedSettings++;
      }
      if (settings['autoPlayNext'] is bool) {
        _autoPlayNext = settings['autoPlayNext'] as bool;
        appliedSettings++;
      }
      if (settings['rememberProgress'] is bool) {
        _rememberProgress = settings['rememberProgress'] as bool;
        appliedSettings++;
      }
      if (settings['skipIntroAd'] is bool) {
        _skipIntroAd = settings['skipIntroAd'] as bool;
        appliedSettings++;
      }
      if (settings.containsKey('themeMode')) {
        _themeMode = _parseThemeMode(settings['themeMode']);
        appliedSettings++;
      }
      if (settings.containsKey('posterSize')) {
        _posterSize = PosterSize.parse(settings['posterSize']);
        appliedSettings++;
      }
      if (settings.containsKey('posterMode')) {
        _posterMode = PosterMode.parse(settings['posterMode']);
        appliedSettings++;
      }
      if (settings.containsKey('playerOrientation')) {
        _playerOrientation =
            PlayerOrientation.parse(settings['playerOrientation']);
        appliedSettings++;
      }
      if (settings.containsKey('boostRate')) {
        _boostRate = _parseBoostRate(settings['boostRate']);
        appliedSettings++;
      }
      if (settings['showViewSwitch'] is bool) {
        _showViewSwitch = settings['showViewSwitch'] as bool;
        appliedSettings++;
      }
      if (settings['showSpeedMeter'] is bool) {
        _showSpeedMeter = settings['showSpeedMeter'] as bool;
        appliedSettings++;
      }
      if (settings.containsKey('subtitleSize')) {
        _subtitleSize = _parseSubtitleSize(settings['subtitleSize']);
        appliedSettings++;
      }
      if (settings['autoLoadMore'] is bool) {
        _autoLoadMore = settings['autoLoadMore'] as bool;
        appliedSettings++;
      }
      // 外部播放器是本机应用，跨设备恢复时包名可能不存在，但照备份
      // 还原更符合「恢复成那份配置」的本意，选错了用户可以在设置里重选。
      if (settings.containsKey('externalPlayerPackage')) {
        _externalPlayerPackage =
            (settings['externalPlayerPackage'] ?? '').toString().trim();
        _externalPlayerLabel =
            (settings['externalPlayerLabel'] ?? '').toString().trim();
        appliedSettings++;
      }
      if (settings['vodPlayExternal'] is bool) {
        _vodPlayExternal = settings['vodPlayExternal'] as bool;
      }
      if (settings['livePlayExternal'] is bool) {
        _livePlayExternal = settings['livePlayExternal'] as bool;
        appliedSettings++;
      }
    }

    for (final keyword in keywords) {
      final exists = _searchHistory.any(
        (item) => item.toLowerCase() == keyword.toLowerCase(),
      );
      if (exists) continue;
      _searchHistory.add(keyword);
      addedKeywords++;
    }
    if (_searchHistory.length > 20) {
      _searchHistory.removeRange(20, _searchHistory.length);
    }

    await Future.wait([
      if (appliedSettings > 0) _persistSettings(),
      if (addedKeywords > 0) _persistSearchHistory(),
    ]);
    notifyListeners();
    return BackupRestoreResult(
      sources: merged.sources,
      favorites: merged.favorites,
      history: merged.history,
      historyUpdated: merged.historyUpdated,
      searchKeywords: addedKeywords,
      settings: appliedSettings,
    );
  }

  // ------------------------------------------------------------------ 直播

  /// 切换只看某个源（空串 = 全部源合并）。
  void selectLiveSource(String sourceId) {
    if (_liveSelectedSourceId == sourceId) return;
    _liveSelectedSourceId = sourceId;
    notifyListeners();
    // 切到一个还没拉过频道的源时，顺手补一次刷新，别让页面停在空状态
    if (sourceId.isEmpty || _liveLoading) return;
    final cached = _liveChannelCache[sourceId];
    if (cached != null && cached.channels.isNotEmpty) return;
    final enabled = _liveSources.any((s) => s.id == sourceId && s.enabled);
    if (!enabled) return;
    unawaited(refreshLiveChannels(onlyIds: {sourceId}));
  }

  /// 添加一条直播源（地址或粘贴的文本）。重复的返回 false。
  Future<bool> addLiveSource({
    required String name,
    String url = '',
    String inlineText = '',
    bool refresh = true,
  }) async {
    final trimmedUrl = url.trim();
    final trimmedText = inlineText.trim();
    if (trimmedUrl.isEmpty && trimmedText.isEmpty) return false;

    final candidate = LiveSource(
      id: LiveSource.newId(),
      name: name.trim().isEmpty
          ? (_hostOf(trimmedUrl) ?? '直播源')
          : name.trim(),
      url: trimmedUrl,
      inlineText: trimmedText,
    );
    final exists = _liveSources.any(
      (source) => source.dedupeKey == candidate.dedupeKey,
    );
    if (exists) return false;

    _liveSources.add(candidate);
    _bumpLiveRev();
    await _persistLiveSources();
    notifyListeners();
    if (refresh) await refreshLiveChannels(onlyIds: <String>{candidate.id});
    return true;
  }

  /// 订阅导入时顺带识别到的直播源：批量入库，不立即刷新（导入流程统一刷）。
  Future<int> importLiveSources(List<LiveSource> incoming) async {
    var added = 0;
    for (final source in incoming) {
      final exists = _liveSources.any(
        (item) => item.dedupeKey == source.dedupeKey,
      );
      if (exists) continue;
      _liveSources.add(LiveSource(
        id: LiveSource.newId(),
        name: source.name.trim().isEmpty ? '直播源' : source.name.trim(),
        url: source.url.trim(),
        inlineText: source.inlineText,
        lastCount: source.lastCount,
      ));
      added++;
    }
    if (added > 0) {
      await _persistLiveSources();
      notifyListeners();
    }
    return added;
  }

  Future<void> removeLiveSource(String sourceId) async {
    _liveSources.removeWhere((source) => source.id == sourceId);
    _liveChannelCache.remove(sourceId);
    _bumpLiveRev();
    if (_liveSelectedSourceId == sourceId) _liveSelectedSourceId = '';
    await _persistLive();
    notifyListeners();
  }

  Future<void> setLiveSourceEnabled(String sourceId, bool enabled) async {
    final index = _liveSources.indexWhere((source) => source.id == sourceId);
    if (index < 0) return;
    if (_liveSources[index].enabled == enabled) return;
    _liveSources[index] = _liveSources[index].copyWith(enabled: enabled);
    _bumpLiveRev();
    await _persistLiveSources();
    notifyListeners();
  }

  /// 拉取并解析直播源（[onlyIds] 指定就只刷这几个）。
  ///
  /// 单源失败不影响其它源：成功的进缓存，失败的攒成一行行提示。
  Future<LiveRefreshResult> refreshLiveChannels({Set<String>? onlyIds}) async {
    final targets = _liveSources
        .where((source) =>
            source.enabled && (onlyIds == null || onlyIds.contains(source.id)))
        .toList(growable: false);
    if (targets.isEmpty) {
      return const LiveRefreshResult(
        sources: 0,
        channels: 0,
        errors: <String>['还没有启用中的直播源'],
      );
    }

    _liveLoading = true;
    _liveDone = 0;
    _liveTotal = targets.length;
    _liveError = null;
    notifyListeners();

    var okSources = 0;
    final errors = <String>[];

    for (final source in targets) {
      try {
        final text = source.isInline
            ? source.inlineText
            : await _fetcher.downloadText(source.url);
        var bundle = parseLiveContent(text);
        // 用户直接加了分享站的导航页：从页面里捞「像直播配置」的地址再试一遍
        if (bundle.channels.isEmpty && looksLikeHtmlPage(text)) {
          for (final candidate in liveUrlCandidates(text)) {
            try {
              final nested = await _fetcher.downloadText(candidate);
              final parsed = parseLiveContent(nested);
              if (parsed.channels.length >= 2) {
                bundle = parsed;
                break;
              }
              // 候选是 TVBox 配置本身：顺着它声明的 lives 直播地址再拉一层
              final configLives = parseSourceBundle(nested).liveSources;
              var found = false;
              for (final live in configLives) {
                if (live.url.trim().isEmpty) continue;
                try {
                  final liveText = await _fetcher.downloadText(live.url);
                  final liveBundle = parseLiveContent(liveText);
                  if (liveBundle.channels.isNotEmpty) {
                    bundle = liveBundle;
                    found = true;
                    break;
                  }
                } catch (_) {}
              }
              if (found) break;
            } catch (_) {
              // 这个候选地址不通，试下一个
            }
          }
        }
        if (bundle.channels.isEmpty) {
          errors.add('${source.name}：'
              '${describeLiveUnsupported(text) ?? '没有解析到频道'}');
        } else {
          _liveChannelCache[source.id] = bundle;
          _bumpLiveRev();
          final index = _liveSources.indexWhere((item) => item.id == source.id);
          if (index >= 0) {
            _liveSources[index] = _liveSources[index]
                .copyWith(lastCount: bundle.channels.length);
          }
          okSources++;
        }
      } catch (error) {
        errors.add('${source.name}：${_liveErrorMessage(error)}');
      }
      _liveDone++;
      // 刷新进度最多每 120ms 通知一次：几十个源逐条通知会让列表在刷新期间掉帧
      final now = DateTime.now();
      if (now.difference(_lastLiveProgressNotify).inMilliseconds >= 120) {
        _lastLiveProgressNotify = now;
        notifyListeners();
      }
    }

    _liveLoading = false;
    _liveError = errors.isEmpty ? null : errors.join('\n');
    _liveSelectedSourceId = _liveSelectedSourceId.isEmpty ||
            _liveSources.any((s) => s.id == _liveSelectedSourceId)
        ? _liveSelectedSourceId
        : '';
    await _persistLive();
    notifyListeners();

    return LiveRefreshResult(
      sources: okSources,
      channels: activeLiveBundle.channels.length,
      errors: errors,
    );
  }

  static String _liveErrorMessage(Object error) {
    final text = '$error'.replaceFirst('Exception: ', '');
    if (text.contains('SocketException') || text.contains('DNS')) {
      return '网络连不上（域名解析或连接失败）';
    }
    if (text.contains('Timeout') || text.contains('timeout')) {
      return '请求超时';
    }
    return text;
  }

  static String? _hostOf(String url) {
    if (url.trim().isEmpty) return null;
    final host = Uri.tryParse(url.trim())?.host;
    return (host == null || host.isEmpty) ? null : host;
  }

  Future<void> _persistLiveSources() {
    return _store.writeList(
      LocalStore.keyLiveSources,
      _liveSources.map((source) => source.toJson()).toList(growable: false),
    );
  }

  /// 源列表 + 频道缓存一起落盘。
  Future<void> _persistLive() async {
    await Future.wait(<Future<void>>[
      _persistLiveSources(),
      _store.writeMap(LocalStore.keyLiveChannels, <String, dynamic>{
        for (final entry in _liveChannelCache.entries)
          entry.key: entry.value.channels
              .map((channel) => channel.toJson())
              .toList(growable: false),
      }),
    ]);
  }

  // ------------------------------------------------------------------ 设置

  Future<void> setUserAgent(String value) async {
    _userAgent = value.trim().isEmpty ? kDefaultUserAgent : value.trim();
    _api.userAgent = _userAgent;
    _fetcher.userAgent = _userAgent;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setAutoPlayNext(bool value) async {
    _autoPlayNext = value;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setRememberProgress(bool value) async {
    _rememberProgress = value;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setSkipIntroAd(bool value) async {
    _skipIntroAd = value;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    if (_themeMode == mode) return;
    _themeMode = mode;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setPosterSize(PosterSize size) async {
    if (_posterSize == size) return;
    _posterSize = size;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setPosterMode(PosterMode mode) async {
    if (_posterMode == mode) return;
    _posterMode = mode;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setPlayerOrientation(PlayerOrientation mode) async {
    if (_playerOrientation == mode) return;
    _playerOrientation = mode;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setBoostRate(double value) async {
    final next = value.clamp(kMinBoostRate, kMaxBoostRate).toDouble();
    if (_boostRate == next) return;
    _boostRate = next;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setShowViewSwitch(bool value) async {
    if (_showViewSwitch == value) return;
    _showViewSwitch = value;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setShowSpeedMeter(bool value) async {
    if (_showSpeedMeter == value) return;
    _showSpeedMeter = value;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setSubtitleSize(int size) async {
    final next = size.clamp(0, 3);
    if (_subtitleSize == next) return;
    _subtitleSize = next;
    await _persistSettings();
    notifyListeners();
  }

  Future<void> setAutoLoadMore(bool value) async {
    if (_autoLoadMore == value) return;
    _autoLoadMore = value;
    await _persistSettings();
    notifyListeners();
  }

  /// 指定外部播放器：包名为空表示回到「每次弹系统选择器」。
  Future<void> setExternalPlayer(String package, String label) async {
    final nextPackage = package.trim();
    final nextLabel = label.trim();
    if (_externalPlayerPackage == nextPackage &&
        _externalPlayerLabel == nextLabel) {
      return;
    }
    _externalPlayerPackage = nextPackage;
    _externalPlayerLabel = nextLabel;
    await _persistSettings();
    notifyListeners();
  }

  // ---------------------------------------------------------------- 搜索记录
  Future<void> addSearchHistory(String keyword) async {
    final value = keyword.trim();
    if (value.isEmpty) return;
    _searchHistory
        .removeWhere((item) => item.toLowerCase() == value.toLowerCase());
    _searchHistory.insert(0, value);
    if (_searchHistory.length > 20) {
      _searchHistory.removeRange(20, _searchHistory.length);
    }
    await _persistSearchHistory();
    notifyListeners();
  }

  Future<void> removeSearchHistory(String keyword) async {
    final before = _searchHistory.length;
    _searchHistory.removeWhere((item) => item == keyword);
    if (_searchHistory.length == before) return;
    await _persistSearchHistory();
    notifyListeners();
  }

  Future<void> clearSearchHistory() async {
    if (_searchHistory.isEmpty) return;
    _searchHistory.clear();
    await _persistSearchHistory();
    notifyListeners();
  }

  Future<void> _persistSearchHistory() {
    return _store.writeList(
      LocalStore.keySearchHistory,
      _searchHistory
          .map((keyword) => {'keyword': keyword})
          .toList(growable: false),
    );
  }

  /// 所有可持久化的设置键值。备份、局域网同步、落盘都复用这一份，避免漏键。
  Map<String, dynamic> _settingsMap() => {
        'userAgent': _userAgent,
        'autoPlayNext': _autoPlayNext,
        'rememberProgress': _rememberProgress,
        'skipIntroAd': _skipIntroAd,
        'themeMode': _themeMode.name,
        'posterSize': _posterSize.key,
        'posterMode': _posterMode.key,
        'playerOrientation': _playerOrientation.key,
        'boostRate': _boostRate,
        'showViewSwitch': _showViewSwitch,
        'showSpeedMeter': _showSpeedMeter,
        'subtitleSize': _subtitleSize,
        'autoLoadMore': _autoLoadMore,
        'externalPlayerPackage': _externalPlayerPackage,
        'externalPlayerLabel': _externalPlayerLabel,
        'livePlayExternal': _livePlayExternal,
        'vodPlayExternal': _vodPlayExternal,
        // 一次性迁移标记：见 init() 里对 showViewSwitch 默认值的处理
        'viewSwitchDefaultFixed': true,
      };

  Future<void> _persistSettings() {
    return _store.writeMap(LocalStore.keySettings, _settingsMap());
  }
}
