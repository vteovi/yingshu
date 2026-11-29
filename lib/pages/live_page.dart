import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/external_player.dart';
import '../models/live_channel.dart';
import '../state/app_state.dart';
import '../theme/app_palette.dart';
import 'live_player_page.dart';
import 'live_sources_page.dart';
import 'sources_page.dart';

/// 直播页：分组 + 频道网格 + 搜索。
///
/// 频道来自所有「启用中」的直播源；选中的源只有一个时就直接用它的频道，
/// 多个源时在顶部给一排源切换 chips（合并 / 单源都行）。
class LivePage extends StatefulWidget {
  const LivePage({super.key});

  @override
  State<LivePage> createState() => _LivePageState();
}

/// 收藏页在标签栏里用的保留值，不会和真实分组名撞车。
const String _favTabKey = '\u0000fav';

class _LivePageState extends State<LivePage> {
  final TextEditingController _searchController = TextEditingController();

  String _keyword = '';
  bool _searching = false;

  /// 当前选中的标签栏下标：0 = 全部，中间是各分组，最后一个固定是收藏。
  /// PageView 负责左右滑动切换。
  int _tab = 0;
  final PageController _tabController = PageController();

  @override
  void initState() {
    super.initState();
    // 冷启动进直播页：有源但没频道缓存（或缓存过期）就后台刷新一次
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final app = context.read<AppState>();
      if (app.liveSources.isEmpty || app.liveLoading) return;
      if (app.liveChannels.isEmpty) {
        app.refreshLiveChannels();
      }
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final palette = context.palette;
    final all = app.liveChannels;

    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        backgroundColor: palette.surface,
        title: _searching
            ? TextField(
                controller: _searchController,
                autofocus: true,
                style: TextStyle(color: palette.textPrimary, fontSize: 15),
                decoration: const InputDecoration(
                  hintText: '搜频道，如 CCTV1、湖南卫视',
                  border: InputBorder.none,
                ),
                onChanged: (value) => setState(() => _keyword = value.trim()),
              )
            : Text(
                _tabLabelTitle,
                style: TextStyle(
                  color: palette.textPrimary,
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
              ),
        actions: [
          IconButton(
            tooltip: _searching ? '关闭搜索' : '搜索频道',
            onPressed: () {
              setState(() {
                _searching = !_searching;
                if (!_searching) {
                  _keyword = '';
                  _searchController.clear();
                }
              });
            },
            icon: Icon(
              _searching ? Icons.close : Icons.search,
              color: palette.textSecondary,
            ),
          ),
          IconButton(
            tooltip: app.livePlayExternal
                ? '当前：跳第三方应用播放，点一下改为应用内播放'
                : '当前：应用内播放，点一下改为跳第三方应用',
            onPressed: () => _togglePlayMode(app),
            icon: Icon(
              app.livePlayExternal
                  ? Icons.open_in_new
                  : Icons.smart_display_outlined,
              color: app.livePlayExternal
                  ? const Color(0xFF4D8DFF)
                  : palette.textSecondary,
            ),
          ),
          IconButton(
            tooltip: '直播源管理',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const LiveSourcesPage(),
              ),
            ),
            icon: Icon(Icons.dns_outlined, color: palette.textSecondary),
          ),
          IconButton(
            tooltip: '刷新频道',
            onPressed: app.liveLoading
                ? null
                : () => _refresh(context, app),
            icon: app.liveLoading
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      value: app.liveProgress == 0 ? null : app.liveProgress,
                      color: palette.textSecondary,
                    ),
                  )
                : Icon(Icons.refresh, color: palette.textSecondary),
          ),
        ],
      ),
      body: all.isEmpty && app.liveSources.isEmpty
          ? _EmptyLive(onManage: () => _openSources(context))
          : Column(
              children: [
                // 只要加过直播源就显示切换条，哪怕只有一个源，
                // 用户也能在这里看到「当前在看哪个源」并进管理页加源。
                // 空频道状态也要留着，否则切到一个没频道的源就退不回来了。
                if (app.liveSources.isNotEmpty)
                  _SourceStrip(
                    app: app,
                    onManage: () => _openSources(context),
                  ),
                // 顶部标签栏：全部 / 各分组 / 收藏，点标题切页，左右滑动内容区也能切
                _TabStrip(
                  tabs: _tabLabels,
                  selected: _tabIndex,
                  favoriteCount: app.liveFavorites.length,
                  onSelect: (index) => _switchTab(index),
                ),
                if (app.liveError != null)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                    child: Text(
                      app.liveError!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFFFF8A8A),
                      ),
                    ),
                  ),
                Expanded(
                  child: all.isEmpty
                      ? _WaitingLive(
                          loading: app.liveLoading,
                          progress: app.liveProgress,
                          done: app.liveDone,
                          total: app.liveTotal,
                          error: app.liveError,
                          onRefresh: () => _refresh(context, app),
                          onManage: () => _openSources(context),
                        )
                      : PageView(
                          controller: _tabController,
                          onPageChanged: (index) =>
                              setState(() => _tab = index),
                          children: [
                            for (var i = 0; i < _tabLabels.length; i++)
                              _buildTabPage(app, palette, all, i),
                          ],
                        ),
                ),
              ],
            ),
    );
  }

  /// 标签栏内容：全部、各分组，最后一个固定是收藏。
  List<String> get _tabLabels {
    final app = context.watch<AppState>();
    return <String>['', ...app.liveGroups, _favTabKey];
  }

  int get _tabIndex {
    final labels = _tabLabels;
    if (_tab < labels.length) return _tab;
    // 分组数量变了（换源 / 刷新）时，尽量停在收藏或全部，不要越界
    return labels.length <= 1 ? 0 : labels.length - 1;
  }

  Widget _buildTabPage(
    AppState app,
    AppPalette palette,
    List<LiveChannel> all,
    int index,
  ) {
    final labels = _tabLabels;
    if (index >= labels.length) return const SizedBox.shrink();
    final tab = labels[index];
    final visible = all.where((channel) {
      if (tab == _favTabKey) return app.isLiveFavorite(channel);
      if (tab.isNotEmpty && channel.group != tab) return false;
      if (_keyword.isEmpty) return true;
      return channel.name.toLowerCase().contains(_keyword.toLowerCase());
    }).toList(growable: false);

    if (tab == _favTabKey) {
      return _buildFavoriteTab(app, palette, visible);
    }
    if (visible.isEmpty) {
      return Center(
        child: Text(
          _keyword.isEmpty ? '这个分组暂时没有频道' : '没有匹配的频道',
          style: TextStyle(color: palette.textFaint),
        ),
      );
    }
    return _ChannelGrid(
      channels: visible,
      onOpen: (channel) => _openChannel(app, channel),
      onLongPress: (channel) => _toggleFavorite(app, channel),
      isFavorite: app.isLiveFavorite,
    );
  }

  Widget _buildFavoriteTab(
    AppState app,
    AppPalette palette,
    List<LiveChannel> favorites,
  ) {
    if (favorites.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(28, 0, 28, 40),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.star_border_rounded,
                  size: 38, color: palette.textFaint),
              const SizedBox(height: 12),
              Text(
                '还没有收藏的频道\n在频道上长按就能收藏，之后在这里快速打开',
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: palette.textSecondary, fontSize: 12.5, height: 1.6),
              ),
            ],
          ),
        ),
      );
    }
    return _ChannelGrid(
      channels: favorites,
      onOpen: (channel) => _openChannel(app, channel),
      onLongPress: (channel) => _toggleFavorite(app, channel),
      isFavorite: app.isLiveFavorite,
    );
  }

  String get _tabLabelTitle {
    final labels = _tabLabels;
    if (labels.isEmpty) return '电视直播';
    final index = _tabIndex;
    final tab = labels[index];
    if (tab == _favTabKey) return '收藏';
    return tab.isEmpty ? '电视直播' : tab;
  }

  void _switchTab(int index) {
    if (index == _tabIndex) return;
    setState(() => _tab = index);
    _tabController.animateToPage(
      index,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void _togglePlayMode(AppState app) {
    final next = !app.livePlayExternal;
    app.setLivePlayExternal(next);
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(SnackBar(
      content: Text(next ? '直播改由第三方应用播放' : '直播回到应用内播放'),
      duration: const Duration(seconds: 2),
    ));
  }

  void _toggleFavorite(AppState app, LiveChannel channel) {
    final wasFavorite = app.isLiveFavorite(channel);
    app.toggleLiveFavorite(channel);
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(SnackBar(
      content: Text(
          wasFavorite ? '已取消收藏：${channel.name}' : '已收藏：${channel.name}'),
      duration: const Duration(seconds: 2),
    ));
  }

  Future<void> _refresh(BuildContext context, AppState app) async {
    final result = await app.refreshLiveChannels();
    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    if (result.errors.isEmpty) {
      messenger.showSnackBar(SnackBar(
        content: Text('已刷新：${result.sources} 个源 · ${result.channels} 个频道'),
        duration: const Duration(seconds: 2),
      ));
    } else {
      messenger.showSnackBar(SnackBar(
        content: Text(
          result.sources == 0
              ? '刷新失败：${result.errors.first}'
              : '部分源失败：${result.errors.first}',
        ),
        duration: const Duration(seconds: 3),
      ));
    }
  }

  void _openChannel(AppState app, LiveChannel channel) {
    // 播放器里要能直接换频道（含跨分组的），所以把全部频道一起传进去，
    // 初始下标按「分组 + 名称」定位。
    final list = app.liveChannels;

    // 切到「第三方应用播放」时不再进内置播放器，直接把地址交给系统播放器。
    if (app.livePlayExternal) {
      _openExternally(app, channel);
      return;
    }

    final index = list.indexWhere(
      (item) => item.group == channel.group && item.name == channel.name,
    );
    // 收藏页里的频道可能来自别的直播源：当前列表找不到就单独开放，
    // 否则会把 initialIndex 归 0 播错台。
    final playable = index < 0
        ? <LiveChannel>[channel]
        : (list.isEmpty ? <LiveChannel>[channel] : list);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LivePlayerPage(
          group: channel.group,
          channels: playable,
          initialIndex: index < 0 ? 0 : index,
        ),
      ),
    );
  }

  Future<void> _openExternally(AppState app, LiveChannel channel) async {
    final url = channel.primaryUrl;
    if (url.isEmpty) {
      _toast('这个频道没有可用的播放地址');
      return;
    }
    final status = await ExternalPlayer.open(
      url,
      title: channel.name,
      package: app.externalPlayerPackage.isEmpty
          ? null
          : app.externalPlayerPackage,
    );
    if (!mounted) return;
    switch (status) {
      case 'ok':
        return;
      case 'no_player':
        _toast('已选的外部播放器接不住这个地址，换一个或在设置里清空外部播放器');
        break;
      case 'no_app':
        _toast('设备上没有能播放直播的应用，已留在应用内');
        break;
      default:
        _toast('调起外部播放失败，已留在应用内');
    }
  }

  void _toast(String message) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(SnackBar(
      content: Text(message),
      duration: const Duration(seconds: 3),
    ));
  }

  void _openSources(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const LiveSourcesPage()),
    );
  }
}

/// 多个直播源时的源切换条：第一个是「全部」。
class _SourceStrip extends StatelessWidget {
  const _SourceStrip({required this.app, required this.onManage});

  final AppState app;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final sources = app.liveSources.where((source) => source.enabled).toList();
    return SizedBox(
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        children: [
          for (final entry in <MapEntry<String, String>>[
            const MapEntry<String, String>('', '全部'),
            for (final source in sources)
              MapEntry<String, String>(source.id, source.name),
          ])
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: _Pill(
                label: entry.key.isEmpty
                    ? '全部'
                    : '${entry.value}·${app.liveChannelCountOf(entry.key)}',
                selected: app.liveSelectedSourceId == entry.key,
                onTap: () => app.selectLiveSource(entry.key),
                fontSize: 11.5,
              ),
            ),
          // 末尾常驻「管理」入口，避免用户以为这里只能看不能换
          GestureDetector(
            onTap: onManage,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: palette.border),
              ),
              child: Row(
                children: [
                  Icon(Icons.add, size: 13, color: palette.textSecondary),
                  const SizedBox(width: 4),
                  Text(
                    '源管理',
                    style: TextStyle(fontSize: 11.5, color: palette.textSecondary),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 顶部标签栏：全部、各分组，最后一个固定是收藏。
/// 横向滚动；点哪个就切哪页，内容区左右滑动时它会自动把当前标签滚到中间。
class _TabStrip extends StatefulWidget {
  const _TabStrip({
    required this.tabs,
    required this.selected,
    required this.favoriteCount,
    required this.onSelect,
  });

  final List<String> tabs;
  final int selected;
  final int favoriteCount;
  final ValueChanged<int> onSelect;

  @override
  State<_TabStrip> createState() => _TabStripState();
}

class _TabStripState extends State<_TabStrip> {
  final ScrollController _controller = ScrollController();
  final Map<int, GlobalKey> _keys = <int, GlobalKey>{};

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _TabStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selected != widget.selected) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
    }
  }

  void _reveal() {
    final key = _keys[widget.selected];
    final target = key?.currentContext;
    if (target == null || !target.mounted) return;
    Scrollable.ensureVisible(
      target,
      alignment: 0.5,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  String _label(String tab) {
    if (tab.isEmpty) return '全部';
    if (tab == _favTabKey) {
      return widget.favoriteCount > 0 ? '收藏 ${widget.favoriteCount}' : '收藏';
    }
    return tab;
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Container(
      height: 44,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: palette.border, width: 0.6)),
      ),
      child: ListView.builder(
        controller: _controller,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        itemCount: widget.tabs.length,
        itemBuilder: (context, index) {
          final key = _keys.putIfAbsent(index, () => GlobalKey());
          final tab = widget.tabs[index];
          return Padding(
            key: key,
            padding: const EdgeInsets.only(right: 8),
            child: _Pill(
              label: _label(tab),
              selected: widget.selected == index,
              onTap: () => widget.onSelect(index),
            ),
          );
        },
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({
    required this.label,
    required this.selected,
    required this.onTap,
    this.fontSize = 13,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? const Color(0xFF4D8DFF) : const Color(0xFF2F6BFF);
    return Material(
      color: selected
          ? accent.withValues(alpha: isDark ? 0.18 : 0.12)
          : palette.surfaceHigh,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Text(
            label,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? accent : palette.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

/// 频道网格：列数跟着屏宽走，手机 3 列、平板 5~8 列。
class _ChannelGrid extends StatelessWidget {
  const _ChannelGrid({
    required this.channels,
    required this.onOpen,
    this.onLongPress,
    this.isFavorite,
  });

  final List<LiveChannel> channels;
  final ValueChanged<LiveChannel> onOpen;
  final ValueChanged<LiveChannel>? onLongPress;
  final bool Function(LiveChannel channel)? isFavorite;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = (constraints.maxWidth / 108).floor().clamp(3, 8);
        return GridView.builder(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 2.1,
          ),
          itemCount: channels.length,
          itemBuilder: (context, index) {
            final channel = channels[index];
            final favorited = isFavorite?.call(channel) ?? false;
            return Material(
              color: palette.surfaceHigh,
              borderRadius: BorderRadius.circular(10),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => onOpen(channel),
                onLongPress:
                    onLongPress == null ? null : () => onLongPress!(channel),
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: palette.border, width: 0.8),
                  ),
                  child: Stack(
                    children: [
                      Positioned.fill(
                        // 底部留出一条给「N 路」角标，频道名不会被压住
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(8, 6, 8, 16),
                          child: Center(
                            child: Text(
                              channel.name,
                              maxLines: 2,
                              textAlign: TextAlign.center,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                height: 1.2,
                                color: palette.textPrimary,
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (favorited)
                        Positioned(
                          left: 5,
                          top: 3,
                          child: Icon(
                            Icons.star_rounded,
                            size: 11,
                            color: const Color(0xFF4D8DFF).withValues(alpha: 0.9),
                          ),
                        ),
                      if (channel.hasBackup)
                        Positioned(
                          right: 7,
                          bottom: 3,
                          child: Text(
                            '${channel.urls.length} 路',
                            style: TextStyle(
                              fontSize: 9,
                              height: 1.1,
                              color: palette.textFaint,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class _EmptyLive extends StatelessWidget {
  const _EmptyLive({required this.onManage});

  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.live_tv_outlined, size: 52, color: palette.textFaint),
            const SizedBox(height: 14),
            Text(
              '还没有直播源',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: palette.textPrimary,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '支持 TVBox 的直播源：live.txt 分组文本、直播 JSON、m3u 列表；\n'
              '导入 TVBox 配置时会自动识别其中的直播地址。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, height: 1.5, color: palette.textSecondary),
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: onManage,
              icon: const Icon(Icons.add, size: 18),
              label: const Text('添加直播源'),
            ),
            const SizedBox(height: 6),
            TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const SourcesPage()),
              ),
              child: const Text('先去导入 TVBox 订阅源'),
            ),
          ],
        ),
      ),
    );
  }
}

class _WaitingLive extends StatelessWidget {
  const _WaitingLive({
    required this.loading,
    required this.progress,
    required this.done,
    required this.total,
    required this.error,
    required this.onRefresh,
    required this.onManage,
  });

  final bool loading;
  final double progress;
  final int done;
  final int total;
  final String? error;
  final VoidCallback onRefresh;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loading) ...[
              SizedBox(
                width: 180,
                child: LinearProgressIndicator(
                  value: progress == 0 ? null : progress,
                  minHeight: 3,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                '正在解析直播源 $done/$total',
                style: TextStyle(fontSize: 12, color: palette.textSecondary),
              ),
            ] else if (error != null) ...[
              Icon(Icons.error_outline, size: 40, color: palette.textFaint),
              const SizedBox(height: 10),
              Text(
                error!,
                textAlign: TextAlign.center,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, height: 1.5, color: palette.textSecondary),
              ),
              const SizedBox(height: 16),
              FilledButton.tonal(onPressed: onRefresh, child: const Text('重新解析')),
            ] else ...[
              Icon(Icons.live_tv_outlined, size: 48, color: palette.textFaint),
              const SizedBox(height: 12),
              Text(
                '还没有解析出频道',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: palette.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '点右上角刷新，或检查直播源是否可用',
                style: TextStyle(fontSize: 12, color: palette.textSecondary),
              ),
              const SizedBox(height: 16),
              FilledButton.tonal(onPressed: onRefresh, child: const Text('刷新频道')),
            ],
            const SizedBox(height: 10),
            TextButton(onPressed: onManage, child: const Text('管理直播源')),
          ],
        ),
      ),
    );
  }
}
