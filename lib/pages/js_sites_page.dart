import 'package:flutter/material.dart';

import '../models/episode.dart';
import '../models/js_site.dart';
import '../models/vod.dart';
import '../spider/js_bundle.dart';
import '../spider/js_site_runner.dart';
import '../spider/sync_proxy.dart';
import '../state/app_state.dart';
import '../theme/app_palette.dart';
import '../widgets/state_views.dart';
import '../widgets/vod_card.dart';
import 'player_page.dart';

/// drpy（type:3）站点列表：导入配置后，能跑的那些会出现在这里。
class JsSitesPage extends StatelessWidget {
  const JsSitesPage({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final sites = state.drpySites;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        backgroundColor: palette.surface,
        title: Text(
          'JS 站点（${sites.length}）',
          style: TextStyle(
            color: palette.textPrimary,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        actions: [
          if (sites.isNotEmpty)
            IconButton(
              tooltip: '清空',
              onPressed: () async {
                await state.clearDrpySites();
              },
              icon: Icon(Icons.delete_sweep_outlined, color: palette.textSecondary),
            ),
        ],
      ),
      body: sites.isEmpty
          ? const EmptyView(
              icon: Icons.extension_outlined,
              title: '还没有 JS 站点',
              subtitle: '在订阅管理里导入 TVBox 配置，带规则脚本（ext 是 .js 地址）的 '
                  'type:3 站点会自动收进来；csp_* 站点要 Java 插件，这类跑不了。',
            )
          : ListView.separated(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
              itemCount: sites.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (context, index) {
                final site = sites[index];
                return Material(
                  color: palette.surfaceHigh,
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => JsBrowsePage(state: state, site: site),
                        ),
                      );
                    },
                    onLongPress: () => _confirmRemove(context, site),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                      child: Row(
                        children: [
                          Icon(Icons.travel_explore_rounded, color: palette.textSecondary, size: 20),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  site.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: palette.textPrimary,
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  site.ruleUrl,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(color: palette.textFaint, fontSize: 11.5),
                                ),
                              ],
                            ),
                          ),
                          Icon(Icons.chevron_right_rounded, color: palette.textFaint),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
    );
  }

  void _confirmRemove(BuildContext context, DrpySite site) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: context.palette.surface,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(
                site.name,
                style: TextStyle(color: context.palette.textPrimary, fontSize: 15, fontWeight: FontWeight.w600),
              ),
            ),
            ListTile(
              leading: Icon(Icons.delete_outline, color: context.palette.textSecondary),
              title: Text('移除这个站点', style: TextStyle(color: context.palette.textPrimary, fontSize: 14)),
              onTap: () async {
                Navigator.of(sheetContext).pop();
                await state.removeDrpySite(site);
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 一个 JS 站点的浏览页：分类 → 片单 → 详情 → 播放。
class JsBrowsePage extends StatefulWidget {
  const JsBrowsePage({super.key, required this.state, required this.site});

  final AppState state;
  final DrpySite site;

  @override
  State<JsBrowsePage> createState() => _JsBrowsePageState();
}

class _JsBrowsePageState extends State<JsBrowsePage> {
  SyncProxyServer? _proxy;
  Map<String, String>? _bundle;
  JsSiteRunner? _runner;

  final List<Map<String, String>> _categories = <Map<String, String>>[];
  String? _currentTid;
  final List<VodItem> _items = <VodItem>[];
  bool _busy = false;
  String? _tip;
  String? _lastKeyword;

  @override
  void dispose() {
    _runner?.dispose();
    _proxy?.dispose();
    super.dispose();
  }

  Future<JsSiteRunner> _ensureRunner() async {
    final existing = _runner;
    if (existing != null) return existing;
    final proxy = _proxy ??= await SyncProxyServer.start();
    _bundle ??= await loadJsBundle();
    final runner = _runner = await JsSiteRunner.spawn(
      proxyPort: proxy.port,
      drpyUrl: widget.site.ruleUrl,
      modules: _bundle!,
    );
    return runner;
  }

  Future<void> _open() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _tip = null;
    });
    try {
      final runner = await _ensureRunner();
      final home = await runner.home(widget.site.ruleUrl);
      if (home['ok'] != true) {
        setState(() => _tip = '打开失败：${home['error']}');
        return;
      }
      final data = home['data'];
      final classes = <Map<String, String>>[];
      if (data is Map) {
        final raw = data['class'];
        if (raw is List) {
          for (final item in raw) {
            if (item is Map) {
              final tid = (item['type_id'] ?? '').toString();
              final name = (item['type_name'] ?? '').toString();
              if (tid.isNotEmpty) {
                classes.add(<String, String>{'tid': tid, 'name': name.isEmpty ? tid : name});
              }
            }
          }
        }
      }
      setState(() {
        _categories
          ..clear()
          ..addAll(classes);
      });
      if (classes.isNotEmpty) {
        await _loadCategory(classes.first['tid']!);
      } else {
        setState(() => _tip = '这个站点没有解析出分类');
      }
    } catch (error) {
      setState(() => _tip = '打开失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadCategory(String tid) async {
    setState(() {
      _currentTid = tid;
      _items.clear();
    });
    final runner = await _ensureRunner();
    final result = await runner.category(widget.site.ruleUrl, tid, 1);
    if (result['ok'] != true) {
      setState(() => _tip = '拉取片单失败：${result['error']}');
      return;
    }
    setState(() => _items
      ..clear()
      ..addAll(_itemsFrom(result['data'])));
  }

  /// drpy 的 home / category / detail / search 都返回 `{list: [...]}`。
  List<VodItem> _itemsFrom(Object? data) {
    final items = <VodItem>[];
    if (data is! Map) return items;
    final list = data['list'];
    if (list is! List) return items;
    for (final raw in list) {
      if (raw is! Map) continue;
      final id = (raw['vod_id'] ?? '').toString();
      if (id.isEmpty || id == 'no_data') continue;
      items.add(VodItem(
        vodId: id,
        name: (raw['vod_name'] ?? '').toString().trim().replaceAll(RegExp(r'\s+'), ' '),
        pic: (raw['vod_pic'] ?? '').toString(),
        remarks: (raw['vod_remarks'] ?? '').toString(),
      ));
    }
    return items;
  }

  Future<void> _askSearch() async {
    final palette = context.palette;
    final keyword = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: palette.surface,
      isScrollControlled: true,
      builder: (sheetContext) {
        final controller = TextEditingController(text: _lastKeyword ?? '');
        return Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(sheetContext).viewInsets.bottom),
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: controller,
                      autofocus: true,
                      style: TextStyle(color: palette.textPrimary, fontSize: 14),
                      cursorColor: palette.textSecondary,
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '在这个站点里搜片名',
                        hintStyle: TextStyle(color: palette.textFaint, fontSize: 13),
                        enabledBorder: UnderlineInputBorder(
                          borderSide: BorderSide(color: palette.border),
                        ),
                        focusedBorder: UnderlineInputBorder(
                          borderSide: BorderSide(color: palette.textSecondary),
                        ),
                      ),
                      onSubmitted: (value) => Navigator.of(sheetContext).pop(value),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(
                    onPressed: () => Navigator.of(sheetContext).pop(controller.text),
                    child: const Text('搜索'),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
    final text = keyword?.trim() ?? '';
    if (text.isEmpty) return;
    await _search(text);
  }

  Future<void> _search(String keyword) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _tip = null;
      _currentTid = null;
    });
    try {
      final runner = await _ensureRunner();
      final result = await runner.search(widget.site.ruleUrl, keyword);
      if (!mounted) return;
      if (result['ok'] != true) {
        setState(() => _tip = '搜索失败：${result['error']}');
        return;
      }
      final items = _itemsFrom(result['data']);
      setState(() {
        _lastKeyword = keyword;
        _items
          ..clear()
          ..addAll(items);
        _tip = items.isEmpty ? '没搜到「$keyword」' : '「$keyword」共 ${items.length} 条';
      });
    } catch (error) {
      if (mounted) setState(() => _tip = '搜索失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openDetail(VodItem item) async {    final runner = await _ensureRunner();
    final result = await runner.detail(widget.site.ruleUrl, item.vodId);
    if (!mounted) return;
    if (result['ok'] != true) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('打开详情失败：${result['error']}')),
      );
      return;
    }
    final data = result['data'];
    String playFrom = '';
    String playUrl = '';
    String name = item.name;
    if (data is Map) {
      final list = data['list'];
      if (list is List && list.isNotEmpty && list.first is Map) {
        final one = list.first as Map;
        playFrom = (one['vod_play_from'] ?? '').toString();
        playUrl = (one['vod_play_url'] ?? '').toString();
        final detailName = (one['vod_name'] ?? '').toString().trim();
        if (detailName.isNotEmpty) name = detailName.replaceAll(RegExp(r'\s+'), ' ');
      }
    }
    final groups = parsePlayGroups(playFrom, playUrl);
    if (!mounted) return;
    if (groups.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('这个条目还没有可播的线路（可能比赛未开始）')),
      );
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: context.palette.surface,
      isScrollControlled: true,
      builder: (sheetContext) => _EpisodeSheet(
        vodName: name,
        groups: groups,
        onPick: (group, episode, index) async {
          Navigator.of(sheetContext).pop();
          await _play(group, episode, index);
        },
      ),
    );
  }

  Future<void> _play(PlaySourceGroup group, Episode episode, int index) async {
    final runner = await _ensureRunner();
    final result = await runner.play(widget.site.ruleUrl, group.from, episode.url);
    if (!mounted) return;
    String url = episode.url;
    if (result['ok'] == true) {
      final data = result['data'];
      if (data is Map && (data['url'] ?? '').toString().isNotEmpty) {
        url = (data['url'] ?? '').toString();
      } else if (data is String && data.isNotEmpty) {
        url = data;
      }
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('解析播放地址失败：${result['error']}')),
      );
      return;
    }
    final resolved = <Episode>[Episode(name: episode.name, url: url)];
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerPage(
          sourceId: 'drpy:${widget.site.ruleUrl}',
          sourceName: widget.site.name,
          vodId: 'drpy',
          vodName: widget.site.name,
          groupName: group.from,
          episodes: resolved,
          initialIndex: 0,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        backgroundColor: palette.surface,
        title: Text(
          widget.site.name,
          style: TextStyle(color: palette.textPrimary, fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: [
          IconButton(
            tooltip: '在这个站点里搜索',
            onPressed: _busy ? null : _askSearch,
            icon: Icon(Icons.search_rounded, color: palette.textSecondary),
          ),
        ],
      ),
      body: !_busy && _categories.isEmpty && _items.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(28, 0, 28, 40),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.hub_outlined, size: 40, color: palette.textFaint),
                    const SizedBox(height: 14),
                    Text(
                      _tip ?? '点下面的按钮，用内置 JS 引擎打开这个站点。',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: palette.textSecondary, fontSize: 12.5, height: 1.6),
                    ),
                    const SizedBox(height: 18),
                    FilledButton.icon(
                      onPressed: _busy ? null : _open,
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: const Text('打开站点'),
                    ),
                  ],
                ),
              ),
            )
          : Column(
              children: [
                if (_busy) LinearProgressIndicator(minHeight: 2, color: palette.textFaint),
                if (_categories.isNotEmpty)
                  SizedBox(
                    height: 46,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                      itemCount: _categories.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (context, index) {
                        final category = _categories[index];
                        final active = category['tid'] == _currentTid;
                        return ChoiceChip(
                          selected: active,
                          label: Text(
                            category['name']!,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: active ? palette.textPrimary : palette.textSecondary,
                            ),
                          ),
                          onSelected: (_) => _loadCategory(category['tid']!),
                        );
                      },
                    ),
                  ),
                if (_tip != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                    child: Text(
                      _tip!,
                      style: TextStyle(color: palette.textSecondary, fontSize: 12),
                    ),
                  ),
                Expanded(
                  child: _items.isEmpty
                      ? Center(
                          child: Text(
                            _busy ? '正在解析…' : '这一分类暂时没有内容',
                            style: TextStyle(color: palette.textSecondary, fontSize: 12.5),
                          ),
                        )
                      : GridView.builder(
                          padding: const EdgeInsets.fromLTRB(12, 10, 12, 20),
                          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 3,
                            mainAxisSpacing: 12,
                            crossAxisSpacing: 10,
                            childAspectRatio: 0.56,
                          ),
                          itemCount: _items.length,
                          itemBuilder: (context, index) {
                            final item = _items[index];
                            return VodCard(vod: item, onTap: () => _openDetail(item));
                          },
                        ),
                ),
              ],
            ),
    );
  }
}

class _EpisodeSheet extends StatelessWidget {
  const _EpisodeSheet({
    required this.vodName,
    required this.groups,
    required this.onPick,
  });

  final String vodName;
  final List<PlaySourceGroup> groups;
  final void Function(PlaySourceGroup group, Episode episode, int index) onPick;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final group = groups.first;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              vodName,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: palette.textPrimary, fontSize: 15, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text(
              group.from,
              style: TextStyle(color: palette.textFaint, fontSize: 12),
            ),
            const SizedBox(height: 12),
            Flexible(
              child: SingleChildScrollView(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (var i = 0; i < group.episodes.length; i++)
                      ActionChip(
                        label: Text(
                          group.episodes[i].name,
                          style: TextStyle(fontSize: 12.5, color: palette.textSecondary),
                        ),
                        onPressed: () => onPick(group, group.episodes[i], i),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
