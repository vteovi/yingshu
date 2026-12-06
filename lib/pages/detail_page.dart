import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/external_player.dart';
import '../core/image_cache.dart';
import '../core/image_util.dart';
import '../core/play_resolver.dart';
import '../data/cms_api.dart';
import '../models/cms_source.dart';
import '../models/episode.dart';
import '../models/media_record.dart';
import '../models/vod.dart';
import '../state/app_state.dart';
import '../widgets/state_views.dart';
import 'player_page.dart';
import 'player_page_desktop.dart';
import '../theme/app_palette.dart';

class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.source,
    required this.vodId,
    this.initialName = '',
    this.initialPic = '',
    this.autoPlayEpisodeUrl,
  });

  final CmsSource source;
  final String vodId;
  final String initialName;
  final String initialPic;

  /// 从历史记录续播时传入上次的剧集地址，详情加载完成后自动跳转播放。
  final String? autoPlayEpisodeUrl;

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  Future<VodItem?>? _future;
  int _groupIndex = 0;
  bool _descriptionExpanded = false;
  bool _autoPlayHandled = false;
  bool _openingExternal = false;

  /// 选集区横向滑动的累计位移，用于判断是「滑动切线路」还是误触。
  double _dragDx = 0;

  /// 线路标签条的横向滚动，切换线路后自动把选中的标签滚进可视区。
  final ScrollController _groupScroll = ScrollController();
  final GlobalKey _groupBarKey = GlobalKey();
  final Map<int, GlobalKey> _groupChipKeys = {};

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  @override
  void dispose() {
    _groupScroll.dispose();
    super.dispose();
  }

  Future<VodItem?> _load() async {
    final app = context.read<AppState>();
    final VodItem? vod = await app.api.fetchDetail(widget.source, widget.vodId);

    if (vod != null && widget.autoPlayEpisodeUrl != null && !_autoPlayHandled) {
      _autoPlayHandled = true;
      final groups = parsePlayGroups(vod.playFrom, vod.playUrl);
      int groupIndex = -1;
      int episodeIndex = -1;
      for (var i = 0; i < groups.length && groupIndex < 0; i++) {
        final index = groups[i]
            .episodes
            .indexWhere((e) => e.url == widget.autoPlayEpisodeUrl);
        if (index >= 0) {
          groupIndex = i;
          episodeIndex = index;
        }
      }
      if (groupIndex >= 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          setState(() => _groupIndex = groupIndex);
          _revealGroupChip(groupIndex);
          final history = app.historyFor(widget.source.id, vod.vodId);
          _playOrExternal(
            vod,
            groups[groupIndex],
            episodeIndex,
            startPosition: history?.position,
          );
        });
      }
    }
    return vod;
  }

  /// 统一的「点了就播」入口：开关在外部播放时交给第三方应用，否则进内置播放页。
  /// 选集按钮、自动续播、底部主按钮都走这里，避免各处判断不一致。
  void _playOrExternal(
    VodItem vod,
    PlaySourceGroup group,
    int index, {
    Duration? startPosition,
  }) {
    if (context.read<AppState>().vodPlayExternal) {
      _openExternal(vod, group, index);
      return;
    }
    _openPlayer(vod, group, index, startPosition: startPosition);
  }

  void _openPlayer(
    VodItem vod,
    PlaySourceGroup group,
    int index, {
    Duration? startPosition,
  }) {
    Navigator.of(context).push(
      MaterialPageRoute(
        // 桌面端 video_player 没有原生实现，走 media_kit 那个页面
        builder: (_) => useDesktopPlayer
            ? DesktopPlayerPage(
                sourceId: widget.source.id,
                sourceName: widget.source.name,
                vodId: vod.vodId,
                vodName: vod.name,
                vodPic: vod.pic,
                groupName: group.from,
                episodes: group.episodes,
                initialIndex: index,
                initialPosition: startPosition,
              )
            : PlayerPage(
                sourceId: widget.source.id,
                sourceName: widget.source.name,
                vodId: vod.vodId,
                vodName: vod.name,
                vodPic: vod.pic,
                groupName: group.from,
                episodes: group.episodes,
                initialIndex: index,
                initialPosition: startPosition,
              ),
      ),
    );
  }

  /// 切换「应用内播放 / 外部播放」：和直播页那颗开关一样，点一下切模式，
  /// 状态记在设置里，下次进来还是这个选择。
  Future<void> _togglePlayMode(AppState app) async {
    final next = !app.vodPlayExternal;
    await app.setVodPlayExternal(next);
    if (!mounted) return;
    final label = app.externalPlayerLabel.isEmpty ? '第三方播放器' : app.externalPlayerLabel;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(next ? '点「播放」时交给$label' : '点「播放」时在应用内播放'),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  /// 用第三方播放器打开当前选集：先解析出真正的 m3u8/mp4 地址，再交给系统。
  Future<void> _openExternal(
    VodItem vod,
    PlaySourceGroup group,
    int index,
  ) async {
    if (_openingExternal) return;
    setState(() => _openingExternal = true);
    final app = context.read<AppState>();
    final episode = group.episodes[index];
    try {
      final url = await PlayResolver().resolve(
        episode.url,
        userAgent: app.userAgent,
      );
      if (!mounted) return;
      final pkg = app.externalPlayerPackage;
      final status = await ExternalPlayer.open(
        url,
        title: '${vod.name} · ${episode.name}',
        package: pkg.isEmpty ? null : pkg,
      );
      if (!mounted) return;
      final label = app.externalPlayerLabel.isEmpty ? '已选播放器' : app.externalPlayerLabel;
      final message = switch (status) {
        'ok' => pkg.isEmpty ? '已交给系统选择播放器：$url' : '已用 $label 打开：$url',
        'no_player' => '「$label」打不开这个地址，请到设置 → 外部播放器里重选一个',
        'no_app' => '设备上没有能播放视频的应用，请先安装 VLC / MX Player 等播放器',
        _ => '打开外部播放器失败，请重试',
      };
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(message),
            duration: const Duration(seconds: 4),
          ),
        );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('打开失败：$error')));
    } finally {
      if (mounted) setState(() => _openingExternal = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<VodItem?>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return Scaffold(
            appBar: AppBar(
                title: Text(
                    widget.initialName.isEmpty ? '详情' : widget.initialName)),
            body: const LoadingView(text: '正在获取详情…'),
          );
        }
        if (snapshot.hasError) {
          final error = snapshot.error;
          return Scaffold(
            appBar: AppBar(
                title: Text(
                    widget.initialName.isEmpty ? '详情' : widget.initialName)),
            body: ErrorView(
              message: error is CmsException ? error.message : '详情加载失败：$error',
              onRetry: () => setState(() => _future = _load()),
            ),
          );
        }
        final vod = snapshot.data;
        if (vod == null) {
          return Scaffold(
            appBar: AppBar(
                title: Text(
                    widget.initialName.isEmpty ? '详情' : widget.initialName)),
            body: EmptyView(
              icon: Icons.movie_filter_outlined,
              title: '没有找到这部片子的详情',
              subtitle: '可能是源站已下架，换一个源再搜索试试。',
              actionLabel: '重试',
              onAction: () => setState(() => _future = _load()),
            ),
          );
        }
        return _buildDetail(context, vod);
      },
    );
  }

  Widget _buildDetail(BuildContext context, VodItem vod) {
    final app = context.watch<AppState>();
    final groups = parsePlayGroups(vod.playFrom, vod.playUrl);
    final groupIndex =
        groups.isEmpty ? 0 : _groupIndex.clamp(0, groups.length - 1).toInt();
    final isFavorite = app.isFavorite(widget.source.id, vod.vodId);
    final history = app.historyFor(widget.source.id, vod.vodId);

    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: Text(
          vod.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
      ),
      extendBodyBehindAppBar: true,
      body: _withGroupSwipe(
        groups: groups,
        groupIndex: groupIndex,
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: _buildHeader(context, vod)),
            SliverToBoxAdapter(child: _buildInfo(context, vod)),
            if (groups.isNotEmpty)
              SliverToBoxAdapter(
                child: _buildEpisodes(
                  context,
                  vod: vod,
                  groups: groups,
                  groupIndex: groupIndex,
                  historyEpisodeUrl: history?.episodeUrl,
                ),
              ),
            const SliverToBoxAdapter(child: SizedBox(height: 24)),
          ],
        ),
      ),
      bottomNavigationBar: _buildBottomBar(
        context,
        vod: vod,
        groups: groups,
        groupIndex: groupIndex,
        isFavorite: isFavorite,
        history: history,
      ),
    );
  }

  Widget _buildHeader(BuildContext context, VodItem vod) {
    final pic = normalizeImageUrl(
      vod.pic.isNotEmpty ? vod.pic : widget.initialPic,
      api: widget.source.api,
    );
    return SizedBox(
      height: 320,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (pic.isNotEmpty)
            Image(
              image: PosterImageProvider(
                pic,
                headers: imageHeadersFor(widget.source.api),
                width: 900,
              ),
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, __, ___) =>
                  ColoredBox(color: context.palette.surfaceHigh),
            )
          else
            ColoredBox(color: context.palette.surfaceHigh),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  context.palette.background.withValues(alpha: 0.80),
                  context.palette.background.withValues(alpha: 0.53),
                  context.palette.background,
                ],
                stops: [0.0, 0.45, 1.0],
              ),
            ),
          ),
          Positioned(
            left: 16,
            right: 16,
            bottom: 16,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (vod.score.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF5C518),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '评分 ${vod.score}',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: Colors.black,
                      ),
                    ),
                  ),
                Text(
                  vod.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 24,
                    height: 1.25,
                    fontWeight: FontWeight.w800,
                    color: context.palette.textPrimary,
                  ),
                ),
                if (vod.metaLine.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    vod.metaLine,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 13, color: context.palette.textSecondary),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInfo(BuildContext context, VodItem vod) {
    final theme = Theme.of(context);
    final hasLongContent = vod.cleanContent.length > 80;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (vod.actor.isNotEmpty || vod.director.isNotEmpty)
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: context.palette.surface,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (vod.director.isNotEmpty)
                    _InfoRow(label: '导演', value: vod.director),
                  if (vod.actor.isNotEmpty)
                    _InfoRow(
                        label: '主演',
                        value: vod.actor,
                        spaced: vod.director.isNotEmpty),
                  if (vod.lang.isNotEmpty || vod.updatedAt.isNotEmpty)
                    _InfoRow(
                      label: '信息',
                      value: [
                        if (vod.lang.isNotEmpty) vod.lang,
                        if (vod.updatedAt.isNotEmpty) '更新 ${vod.updatedAt}',
                      ].join(' · '),
                      spaced: vod.actor.isNotEmpty || vod.director.isNotEmpty,
                    ),
                ],
              ),
            ),
          const SizedBox(height: 18),
          Row(
            children: [
              Text(
                '剧情简介',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: theme.colorScheme.onSurface,
                ),
              ),
              const Spacer(),
              if (vod.score.isNotEmpty)
                Text('评分 ${vod.score}',
                    style: TextStyle(
                        fontSize: 12, color: context.palette.textFaint)),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            vod.cleanContent.isEmpty ? '暂无简介' : vod.cleanContent,
            maxLines: _descriptionExpanded ? null : 4,
            overflow: _descriptionExpanded
                ? TextOverflow.visible
                : TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 13,
                height: 1.7,
                color: context.palette.textSecondary),
          ),
          if (hasLongContent)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => setState(
                    () => _descriptionExpanded = !_descriptionExpanded),
                style: TextButton.styleFrom(
                    padding: EdgeInsets.zero, minimumSize: const Size(0, 32)),
                child: Text(_descriptionExpanded ? '收起' : '展开全部'),
              ),
            ),
        ],
      ),
    );
  }

  /// 切到相邻线路：横向滑动、线路标签、左右箭头都走这里。
  void _switchGroup(List<PlaySourceGroup> groups, int current, int delta) {
    if (groups.length <= 1 || delta == 0) return;
    final next = (current + delta).clamp(0, groups.length - 1).toInt();
    if (next == current) return;
    HapticFeedback.selectionClick();
    setState(() => _groupIndex = next);
    _revealGroupChip(next);
  }

  /// 把当前线路标签滚到标签条正中间；到头/到尾时受滚动范围限制自然停在边上。
  void _revealGroupChip(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_groupScroll.hasClients) return;
      final chipCtx = _groupChipKeys[index]?.currentContext;
      final barCtx = _groupBarKey.currentContext;
      if (chipCtx == null || barCtx == null) return;
      final chipBox = chipCtx.findRenderObject() as RenderBox?;
      final barBox = barCtx.findRenderObject() as RenderBox?;
      if (chipBox == null || barBox == null) return;
      if (!chipBox.hasSize || !barBox.hasSize) return;

      final left = chipBox.localToGlobal(Offset.zero, ancestor: barBox).dx;
      final center = left + chipBox.size.width / 2;
      final barWidth = barBox.size.width;
      final position = _groupScroll.position;
      // 让标签中心对齐可视区中心；clamp 负责在首尾两端停在边界
      var target = position.pixels + center - barWidth / 2;
      target = target.clamp(position.minScrollExtent, position.maxScrollExtent);
      if ((target - position.pixels).abs() < 1.5) return;
      _groupScroll.animateTo(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  GlobalKey _groupChipKey(int index) =>
      _groupChipKeys.putIfAbsent(index, () => GlobalKey());

  void _handleSwipeStart() => _dragDx = 0;

  void _handleSwipeUpdate(DragUpdateDetails details) =>
      _dragDx += details.delta.dx;

  void _handleSwipeEnd(
    List<PlaySourceGroup> groups,
    int groupIndex,
    DragEndDetails details,
  ) {
    final dx = _dragDx;
    _dragDx = 0;
    if (groups.length <= 1) return;
    final velocity = details.primaryVelocity ?? 0;
    // 快速甩动看速度，慢速拖动看累计位移，避免「轻轻一蹭就跳线路」。
    var delta = 0;
    if (dx <= -60 || velocity <= -300) {
      delta = 1; // 向左滑 → 下一条线路
    } else if (dx >= 60 || velocity >= 300) {
      delta = -1; // 向右滑 → 上一条线路
    }
    _switchGroup(groups, groupIndex, delta);
  }

  /// 整页横向滑动都能切线路：海报、简介、选集都一样响应。
  Widget _withGroupSwipe({
    required List<PlaySourceGroup> groups,
    required int groupIndex,
    required Widget child,
  }) {
    if (groups.length <= 1) return child;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragStart: (_) => _handleSwipeStart(),
      onHorizontalDragUpdate: _handleSwipeUpdate,
      onHorizontalDragEnd: (details) =>
          _handleSwipeEnd(groups, groupIndex, details),
      child: child,
    );
  }

  Widget _buildEpisodes(
    BuildContext context, {
    required VodItem vod,
    required List<PlaySourceGroup> groups,
    required int groupIndex,
    required String? historyEpisodeUrl,
  }) {
    final group = groups[groupIndex];
    final canSwipe = groups.length > 1;
    return SizedBox(
      width: double.infinity,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Divider(height: 24),
            Row(
              children: [
                const Text(
                  '选集',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
                const SizedBox(width: 8),
                Text(
                  '共 ${group.episodes.length} 集',
                  style:
                      TextStyle(fontSize: 12, color: context.palette.textFaint),
                ),
                const Spacer(),
                if (canSwipe)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.swipe_rounded,
                          size: 13, color: context.palette.textFaint),
                      const SizedBox(width: 4),
                      Text(
                        '左右滑动切线路',
                        style: TextStyle(
                            fontSize: 11, color: context.palette.textFaint),
                      ),
                    ],
                  ),
              ],
            ),
            if (canSwipe) ...[
              const SizedBox(height: 10),
              SizedBox(
                height: 38,
                child: Row(
                  children: [
                    Expanded(
                      // 用 SingleChildScrollView + Row 而不是 ListView：
                      // 标签数量不多，一次性构建完才能精确算滚动位置
                      child: SizedBox(
                        key: _groupBarKey,
                        height: 38,
                        child: SingleChildScrollView(
                          controller: _groupScroll,
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              for (var i = 0; i < groups.length; i++)
                                Padding(
                                  key: _groupChipKey(i),
                                  padding: EdgeInsets.only(
                                      right: i == groups.length - 1 ? 0 : 8),
                                  child: Center(
                                    child: ChoiceChip(
                                      label: Text(groups[i].from),
                                      selected: i == groupIndex,
                                      onSelected: (_) => _switchGroup(
                                          groups, groupIndex, i - groupIndex),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    // 线路多、标签被挤到屏外时，用箭头也能切，不只能靠滑
                    _LineArrow(
                      icon: Icons.chevron_left_rounded,
                      enabled: groupIndex > 0,
                      onTap: () => _switchGroup(groups, groupIndex, -1),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: Text(
                        '${groupIndex + 1}/${groups.length}',
                        style: TextStyle(
                            fontSize: 11, color: context.palette.textFaint),
                      ),
                    ),
                    _LineArrow(
                      icon: Icons.chevron_right_rounded,
                      enabled: groupIndex < groups.length - 1,
                      onTap: () => _switchGroup(groups, groupIndex, 1),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 14),
            // 换线路时选集做一次淡入淡出：只改透明度，不再做横向位移，
            // 避免滑动时内容被推出屏幕边界造成「切出屏幕外」的错觉
            ClipRect(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 160),
                switchInCurve: Curves.easeOut,
                switchOutCurve: Curves.easeIn,
                layoutBuilder: (current, previous) => Stack(
                  alignment: Alignment.topLeft,
                  children: [...previous, if (current != null) current],
                ),
                child: Wrap(
                  key: ValueKey<String>('episodes-$groupIndex'),
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    for (var i = 0; i < group.episodes.length; i++)
                      _EpisodeButton(
                        label: group.episodes[i].name,
                        highlight: historyEpisodeUrl != null &&
                            group.episodes[i].url == historyEpisodeUrl,
                        onTap: () => _playOrExternal(vod, group, i),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomBar(
    BuildContext context, {
    required VodItem vod,
    required List<PlaySourceGroup> groups,
    required int groupIndex,
    required bool isFavorite,
    required HistoryItem? history,
  }) {
    // watch 而不是 read：这颗开关的状态变了要立刻重画图标和主按钮
    final app = context.watch<AppState>();
    String label = '暂无播放源';
    int? resumeIndex;

    if (groups.isNotEmpty) {
      final group = groups[groupIndex];
      final historyUrl = history?.episodeUrl;
      if (historyUrl != null && historyUrl.isNotEmpty) {
        final index = group.episodes.indexWhere((e) => e.url == historyUrl);
        if (index >= 0) {
          resumeIndex = index;
          label = '继续播放 · ${group.episodes[index].name}';
        }
      }
      label =
          resumeIndex == null ? '立即播放 · ${group.episodes.first.name}' : label;
    }

    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
        decoration: BoxDecoration(
          color: context.palette.surfaceHigh,
          border: Border(top: BorderSide(color: Color(0xFF1A2436))),
        ),
        child: Row(
          children: [
            // 应用内 / 外部播放的切换开关放在「立即播放」左边，
            // 位置和播放方式绑定在一起，点之前就能看出会交给谁播
            IconButton.filledTonal(
              isSelected: app.vodPlayExternal,
              style: IconButton.styleFrom(
                foregroundColor: app.vodPlayExternal
                    ? const Color(0xFF4D8DFF)
                    : null,
              ),
              tooltip: app.vodPlayExternal
                  ? '外部播放（点一下回到应用内）'
                  : '应用内播放（点一下改为外部播放）',
              onPressed: groups.isEmpty ? null : () => _togglePlayMode(app),
              icon: Icon(app.vodPlayExternal
                  ? Icons.open_in_new_rounded
                  : Icons.smart_display_outlined),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                onPressed: (groups.isEmpty || _openingExternal)
                    ? null
                    : () => _playOrExternal(
                          vod,
                          groups[groupIndex],
                          resumeIndex ?? 0,
                          startPosition: resumeIndex != null
                              ? history?.position
                              : null,
                        ),
                icon: Icon(app.vodPlayExternal
                    ? Icons.open_in_new_rounded
                    : Icons.play_arrow_rounded),
                label:
                    Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filledTonal(
              tooltip: isFavorite ? '取消收藏' : '收藏',
              onPressed: () async {
                final added =
                    await app.toggleFavorite(source: widget.source, vod: vod);
                if (!context.mounted) return;
                ScaffoldMessenger.of(context)
                  ..hideCurrentSnackBar()
                  ..showSnackBar(
                      SnackBar(content: Text(added ? '已加入收藏' : '已取消收藏')));
              },
              icon: Icon(isFavorite ? Icons.favorite : Icons.favorite_border),
            ),
          ],
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow(
      {required this.label, required this.value, this.spaced = false});

  final String label;
  final String value;
  final bool spaced;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(top: spaced ? 6 : 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 36,
            child: Text(label,
                style:
                    TextStyle(fontSize: 12, color: context.palette.textFaint)),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: context.palette.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

class _LineArrow extends StatelessWidget {
  const _LineArrow({
    required this.icon,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkResponse(
      onTap: enabled ? onTap : null,
      radius: 18,
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: Icon(
          icon,
          size: 20,
          color: enabled
              ? context.palette.textSecondary
              : context.palette.textFaint.withOpacity(0.4),
        ),
      ),
    );
  }
}

class _EpisodeButton extends StatelessWidget {
  const _EpisodeButton(
      {required this.label, required this.onTap, this.highlight = false});

  final String label;
  final VoidCallback onTap;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 不再写死 78×38：短标签保持原来的小方块观感，长标签（“第12集 大结局”这类）
    // 会自动变宽、最多折两行，不会再被截成省略号。
    return ConstrainedBox(
      constraints:
          const BoxConstraints(minWidth: 78, maxWidth: 168, minHeight: 38),
      child: Material(
        color: highlight
            ? theme.colorScheme.primary.withOpacity(0.22)
            : context.palette.surfaceHigh,
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          borderRadius: BorderRadius.circular(9),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Center(
              child: Text(
                label,
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.3,
                  color: highlight
                      ? context.palette.textPrimary
                      : context.palette.textSecondary,
                  fontWeight: highlight ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
