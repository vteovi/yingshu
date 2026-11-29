import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/clip_url.dart';
import '../models/live_channel.dart';
import '../state/app_state.dart';
import '../theme/app_palette.dart';

/// 直播源管理：新增（链接 / 粘贴文本）、启用停用、删除、单独刷新。
class LiveSourcesPage extends StatelessWidget {
  const LiveSourcesPage({super.key});

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final palette = context.palette;
    final sources = app.liveSources;

    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        backgroundColor: palette.surface,
        title: Text(
          '直播源',
          style: TextStyle(
            color: palette.textPrimary,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        actions: [
          IconButton(
            tooltip: '添加直播源',
            onPressed: () => _showAddSheet(context, app),
            icon: Icon(Icons.add, color: palette.textSecondary),
          ),
        ],
      ),
      body: sources.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.dns_outlined, size: 48, color: palette.textFaint),
                    const SizedBox(height: 12),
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
                      '点右上角「+」添加：填一个 live.txt / 直播 json 的地址，\n'
                      '或把配置文本直接粘贴进来。',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.5,
                        color: palette.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
              children: [
                for (final source in sources)
                  _SourceCard(source: source, app: app),
                const SizedBox(height: 18),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    '支持的格式：TVBox 直播源（live.txt 的「,#genre#」分组文本）、'
                    '直播频道 JSON（lives / channels）、m3u / m3u8 播放列表、XML 直播；'
                    'TVBox 加密配置也能自动解开。导入 TVBox 订阅源时，'
                    '配置里的 lives 会被自动识别成直播源。',
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.6,
                      color: palette.textFaint,
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  static void _showAddSheet(BuildContext context, AppState app) {
    final palette = context.palette;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: palette.surfaceHigh,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
              child: Row(
                children: [
                  Text(
                    '添加直播源',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: palette.textPrimary,
                    ),
                  ),
                ],
              ),
            ),
            _SheetOption(
              icon: Icons.link,
              title: '从链接添加',
              subtitle: '粘贴 live.txt / 直播 json / m3u 的地址',
              onTap: () {
                Navigator.pop(sheetContext);
                _addByUrl(context, app);
              },
            ),
            _SheetOption(
              icon: Icons.content_paste,
              title: '粘贴配置文本',
              subtitle: '整段配置贴进来，自动识别格式',
              onTap: () {
                Navigator.pop(sheetContext);
                _addByText(context, app);
              },
            ),
            const SizedBox(height: 10),
          ],
        ),
      ),
    );
  }

  static Future<void> _addByUrl(BuildContext context, AppState app) async {
    String seed = '';
    try {
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      seed = findUrlInText(clip?.text) ?? '';
    } catch (_) {}
    if (!context.mounted) return;

    final controller = TextEditingController(text: seed);
    if (seed.isNotEmpty) {
      controller.selection = TextSelection.collapsed(offset: seed.length);
    }
    final nameController = TextEditingController();
    final url = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('从链接添加直播源'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: '备注名（可不填）',
                  hintText: '如：饭太硬直播',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: controller,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: '直播源地址',
                  hintText: 'http://xxx.com/live.txt',
                  helperText:
                      seed.isEmpty ? null : '已填入剪贴板里的链接，可直接拉取',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final url = controller.text.trim();
              final name = nameController.text.trim();
              Navigator.pop(dialogContext, name.isEmpty ? url : '$name\u0000$url');
            },
            child: const Text('添加'),
          ),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 500), () {
      controller.dispose();
      nameController.dispose();
    });
    if (url == null) return;

    final parts = url.split('\u0000');
    final name = parts.length > 1 ? parts.first : '';
    final address = parts.length > 1 ? parts.last : parts.first;
    if (address.trim().isEmpty) return;
    await _addAndReport(context, app, name: name, url: address);
  }

  static Future<void> _addByText(BuildContext context, AppState app) async {
    final controller = TextEditingController();
    final nameController = TextEditingController();
    var text = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('粘贴直播配置'),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(labelText: '备注名（可不填）'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: controller,
                maxLines: 8,
                minLines: 5,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: '配置文本',
                  hintText: '央视,#genre#\nCCTV1,http://...m3u8',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(
              dialogContext,
              '${nameController.text}\u0000${controller.text}',
            ),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 500), () {
      controller.dispose();
      nameController.dispose();
    });
    if (text == null) return;

    final parts = text.split('\u0000');
    final name = parts.length > 1 ? parts.first : '';
    final body = parts.length > 1 ? parts.sublist(1).join('\u0000') : text;
    if (body.trim().isEmpty) return;
    await _addAndReport(context, app, name: name, inlineText: body);
  }

  static Future<void> _addAndReport(
    BuildContext context,
    AppState app, {
    String name = '',
    String url = '',
    String inlineText = '',
  }) async {
    final added = await app.addLiveSource(
      name: name,
      url: url,
      inlineText: inlineText,
      refresh: false,
    );
    if (!context.mounted) return;
    if (!added) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(const SnackBar(content: Text('这个直播源已经在列表里了')));
      return;
    }
    final result = await app.refreshLiveChannels();
    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.of(context)..clearSnackBars();
    if (result.errors.isNotEmpty && result.sources == 0) {
      messenger.showSnackBar(SnackBar(
        content: Text('解析失败：${result.errors.first}'),
        duration: const Duration(seconds: 3),
      ));
      return;
    }
    messenger.showSnackBar(SnackBar(
      content: Text(
        '已添加：${result.channels} 个频道'
        '${result.errors.isEmpty ? '' : '（部分源失败：${result.errors.first}）'}',
      ),
      duration: const Duration(seconds: 3),
    ));
  }
}

class _SheetOption extends StatelessWidget {
  const _SheetOption({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: Material(
        color: palette.background,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Row(
              children: [
                Icon(icon, size: 20, color: palette.textSecondary),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: palette.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: palette.textFaint,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right, size: 18, color: palette.textFaint),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({required this.source, required this.app});

  final LiveSource source;
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final count = app.liveChannelCountOf(source.id);
    final preview = source.inlineText.trim().replaceAll('\n', ' ');
    final detail = source.isInline
        ? '内联文本 · ${preview.length > 40 ? '${preview.substring(0, 40)}…' : preview}'
        : source.url;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
      decoration: BoxDecoration(
        color: palette.surfaceHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: palette.border, width: 0.8),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        source.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: source.enabled
                              ? palette.textPrimary
                              : palette.textFaint,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      count > 0 ? '$count 个频道' : '未解析',
                      style: TextStyle(
                        fontSize: 10.5,
                        color: count > 0 ? palette.textSecondary : palette.textFaint,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  detail,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: palette.textFaint),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '刷新该源',
            onPressed: source.enabled
                ? () => _refreshOne(context)
                : null,
            icon: Icon(Icons.refresh, size: 18, color: palette.textSecondary),
          ),
          Switch(
            value: source.enabled,
            onChanged: (value) => app.setLiveSourceEnabled(source.id, value),
          ),
          IconButton(
            tooltip: '删除',
            onPressed: () => _confirmDelete(context),
            icon: Icon(Icons.delete_outline, size: 18, color: palette.textSecondary),
          ),
        ],
      ),
    );
  }

  Future<void> _refreshOne(BuildContext context) async {
    final result = await app.refreshLiveChannels(onlyIds: <String>{source.id});
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(
          result.errors.isEmpty
              ? '「${source.name}」已更新：${app.liveChannelCountOf(source.id)} 个频道'
              : result.errors.first,
        ),
        duration: const Duration(seconds: 2),
      ));
  }

  Future<void> _confirmDelete(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除直播源'),
        content: Text('删除「${source.name}」？它的频道缓存也会一起清掉。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await app.removeLiveSource(source.id);
  }
}
