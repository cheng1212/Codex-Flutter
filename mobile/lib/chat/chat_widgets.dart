// 聊天页的各类行与小组件。布局与交互参照 Claude-Flutter（zCode）的聊天页：
// 用户气泡带投递状态、助手正文 Markdown + 一键复制、思考/工具折叠卡、
// 静默期计时提示、发送/停止双键、权限卡、模型与权限选择面板。
import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../cloud_client.dart';
import '../palette.dart';
import '../ui/common.dart';
import 'chat_state.dart';

void showToast(BuildContext context, String text) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger?.hideCurrentSnackBar();
  messenger?.showSnackBar(SnackBar(
    content: Text(text),
    behavior: SnackBarBehavior.floating,
    duration: const Duration(seconds: 2),
  ));
}

String two(int n) => n.toString().padLeft(2, '0');

String timeLabel(DateTime? t) => t == null ? '' : '${two(t.hour)}:${two(t.minute)}';

String dayLabel(DateTime t) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(t.year, t.month, t.day);
  final diff = today.difference(day).inDays;
  if (diff == 0) return '今天';
  if (diff == 1) return '昨天';
  if (t.year == now.year) return '${t.month}月${t.day}日';
  return '${t.year}年${t.month}月${t.day}日';
}

String elapsedLabel(Duration d) {
  if (d.inHours > 0) return '${d.inHours}:${two(d.inMinutes.remainder(60))}:${two(d.inSeconds.remainder(60))}';
  if (d.inMinutes > 0) return '${d.inMinutes}分${two(d.inSeconds.remainder(60))}秒';
  return '${d.inSeconds}秒';
}

/// 每秒刷新一次的小组件（计时用），只在挂载期间跑。
class Ticker extends StatefulWidget {
  final Widget Function(BuildContext context) builder;
  const Ticker({super.key, required this.builder});
  @override
  State<Ticker> createState() => _TickerState();
}

class _TickerState extends State<Ticker> {
  Timer? _t;
  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

/// 呼吸圆点：表示“活着”。
class PulseDot extends StatefulWidget {
  final Color? color;
  final double size;
  const PulseDot({super.key, this.color, this.size = 7});
  @override
  State<PulseDot> createState() => _PulseDotState();
}

class _PulseDotState extends State<PulseDot> with SingleTickerProviderStateMixin {
  late final _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))
    ..repeat(reverse: true);
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
        opacity: Tween(begin: 0.3, end: 1.0).animate(_c),
        child: Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(color: widget.color ?? teal, shape: BoxShape.circle),
        ),
      );
}

class MiniCopyButton extends StatefulWidget {
  final String text;
  final String tooltip;
  const MiniCopyButton({super.key, required this.text, this.tooltip = '复制'});
  @override
  State<MiniCopyButton> createState() => _MiniCopyButtonState();
}

class _MiniCopyButtonState extends State<MiniCopyButton> {
  bool _copied = false;
  Timer? _reset;
  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => InkResponse(
        radius: 18,
        onTap: () {
          Clipboard.setData(ClipboardData(text: widget.text));
          HapticFeedback.selectionClick();
          setState(() => _copied = true);
          _reset?.cancel();
          _reset = Timer(const Duration(milliseconds: 1500), () {
            if (mounted) setState(() => _copied = false);
          });
        },
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(_copied ? Icons.check_rounded : Icons.copy_rounded,
              size: 15, color: _copied ? teal : muted),
        ),
      );
}

// ------------------------------------------------------------------ 分隔

class DaySeparator extends StatelessWidget {
  final DateTime day;
  const DaySeparator(this.day, {super.key});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(children: [
          Expanded(child: Divider(color: border)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Text(dayLabel(day), style: TextStyle(fontSize: 11, color: muted)),
          ),
          Expanded(child: Divider(color: border)),
        ]),
      );
}

// ------------------------------------------------------------------ 用户消息

class UserBubble extends StatelessWidget {
  final UserItem item;
  final VoidCallback onRetry;
  final VoidCallback onDiscard;
  final VoidCallback onSendNow;
  final VoidCallback onEdit;
  const UserBubble({
    super.key,
    required this.item,
    required this.onRetry,
    required this.onDiscard,
    required this.onSendNow,
    required this.onEdit,
  });

  Widget _status() {
    final (IconData? icon, String text, Color color, bool spin) = switch (item.state) {
      SendState.sending => (null, '发送中', muted, true),
      SendState.queued => (Icons.schedule_rounded, '排队中 · 当前回复结束后自动发送', amber, false),
      SendState.waitingConnection => (Icons.wifi_off_rounded, '等待连接 · 恢复后自动发送', amber, false),
      SendState.failed => (Icons.error_outline_rounded, item.error ?? '发送失败', rose, false),
      SendState.delivered => (Icons.done_rounded, timeLabel(item.time), muted, false),
    };
    return Row(mainAxisSize: MainAxisSize.min, children: [
      if (spin)
        SizedBox(width: 9, height: 9, child: CircularProgressIndicator(strokeWidth: 1.5, color: muted))
      else if (icon != null)
        Icon(icon, size: 12, color: color),
      const SizedBox(width: 4),
      Flexible(
        child: Text(text,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.right,
            style: TextStyle(fontSize: 10.5, color: color)),
      ),
    ]);
  }

  void _menu(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (item.text.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.copy_rounded),
              title: const Text('复制'),
              onTap: () {
                Navigator.pop(ctx);
                Clipboard.setData(ClipboardData(text: item.text));
                showToast(context, '已复制');
              },
            ),
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: const Text('编辑后重新发送'),
            subtitle: const Text('把这段文字放回输入框'),
            onTap: () {
              Navigator.pop(ctx);
              onEdit();
            },
          ),
          if (item.state == SendState.failed)
            ListTile(
              leading: Icon(Icons.refresh_rounded, color: teal),
              title: const Text('重新发送'),
              onTap: () {
                Navigator.pop(ctx);
                onRetry();
              },
            ),
          if (item.state == SendState.queued)
            ListTile(
              leading: Icon(Icons.bolt_rounded, color: teal),
              title: const Text('打断当前回复，立即发送'),
              onTap: () {
                Navigator.pop(ctx);
                onSendNow();
              },
            ),
          if (item.state == SendState.queued ||
              item.state == SendState.failed ||
              item.state == SendState.waitingConnection)
            ListTile(
              leading: Icon(Icons.delete_outline_rounded, color: rose),
              title: Text('删除这条消息', style: TextStyle(color: rose)),
              onTap: () {
                Navigator.pop(ctx);
                onDiscard();
              },
            ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final failed = item.state == SendState.failed;
    final delivered = item.state == SendState.delivered;
    final pending = !delivered && !failed;
    final width = MediaQuery.sizeOf(context).width;
    final fg = failed ? ink : pal.userBubbleText;
    return Padding(
      padding: const EdgeInsets.only(top: 12, left: 44),
      child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
        GestureDetector(
          onLongPress: () {
            HapticFeedback.mediumImpact();
            _menu(context);
          },
          onTap: failed ? () => _menu(context) : null,
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 200),
            opacity: pending ? 0.72 : 1,
            child: Container(
              constraints: BoxConstraints(maxWidth: width * 0.8),
              padding: const EdgeInsets.fromLTRB(14, 10, 12, 8),
              decoration: BoxDecoration(
                color: failed ? roseBg : pal.userBubble,
                border: failed ? Border.all(color: rose.withValues(alpha: 0.5)) : null,
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(Radii.bubble),
                  topRight: Radius.circular(6),
                  bottomLeft: Radius.circular(Radii.bubble),
                  bottomRight: Radius.circular(Radii.bubble),
                ),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
                if (item.attachments.isNotEmpty)
                  Padding(
                    padding: EdgeInsets.only(bottom: item.text.isEmpty ? 0 : 7),
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 6,
                      runSpacing: 6,
                      children: [for (final a in item.attachments) _AttachmentChip(a)],
                    ),
                  ),
                if (item.text.isNotEmpty)
                  Align(
                    alignment: Alignment.centerLeft,
                    widthFactor: 1,
                    child: Text(item.text, style: TextStyle(fontSize: 15, height: 1.5, color: fg)),
                  ),
                if (delivered)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text(timeLabel(item.time), style: TextStyle(fontSize: 10.5, color: fg.withValues(alpha: 0.55))),
                      const SizedBox(width: 3),
                      Icon(Icons.done_all_rounded, size: 13, color: teal),
                    ]),
                  ),
              ]),
            ),
          ),
        ),
        if (!delivered)
          Padding(
            padding: const EdgeInsets.only(top: 3, right: 2),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (failed) ...[
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: teal,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh_rounded, size: 15),
                  label: const Text('重发', style: TextStyle(fontSize: 12)),
                ),
                const SizedBox(width: 2),
              ],
              Flexible(child: _status()),
            ]),
          ),
      ]),
    );
  }
}

class _AttachmentChip extends StatelessWidget {
  final Map<String, dynamic> a;
  const _AttachmentChip(this.a);
  @override
  Widget build(BuildContext context) {
    final name = (a['name'] ?? a['originalName'] ?? a['path'] ?? '附件').toString().split(RegExp(r'[/\\]')).last;
    final mime = (a['mimeType'] ?? a['mime'] ?? '').toString();
    final icon = mime.startsWith('image/')
        ? Icons.image_outlined
        : mime.startsWith('video/')
            ? Icons.movie_outlined
            : Icons.insert_drive_file_outlined;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(color: surface.withValues(alpha: 0.7), borderRadius: BorderRadius.circular(9)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 14, color: teal),
        const SizedBox(width: 5),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 150),
          child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: ink)),
        ),
      ]),
    );
  }
}

// ------------------------------------------------------------------ 助手消息

MarkdownStyleSheet chatMarkdownStyle(BuildContext context) {
  final body = TextStyle(fontSize: 15, height: 1.6, color: ink);
  return MarkdownStyleSheet(
    p: body,
    listBullet: body,
    a: TextStyle(color: teal, decoration: TextDecoration.underline, decorationColor: teal),
    strong: TextStyle(fontWeight: FontWeight.w800, color: ink),
    h1: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink, height: 1.4),
    h2: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: ink, height: 1.4),
    h3: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink, height: 1.4),
    code: TextStyle(fontFamily: monoFont, fontSize: 13, color: pal.codeText, backgroundColor: codeBg),
    codeblockPadding: const EdgeInsets.all(12),
    codeblockDecoration: BoxDecoration(
      color: codeBg,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: border),
    ),
    blockquote: TextStyle(color: muted),
    blockquoteDecoration: BoxDecoration(border: Border(left: BorderSide(color: teal, width: 3))),
    blockquotePadding: const EdgeInsets.only(left: 12),
    tableBorder: TableBorder.all(color: border),
    tableBody: TextStyle(color: ink, fontSize: 13.5),
    tableHead: TextStyle(color: ink, fontSize: 13.5, fontWeight: FontWeight.w800),
    horizontalRuleDecoration: BoxDecoration(border: Border(top: BorderSide(color: border))),
  );
}

/// 去掉 Markdown 记号，复制到微信/备忘录时不带 ** 和 ```。
String markdownToPlain(String md) => md
    .replaceAll(RegExp(r'```[a-zA-Z0-9_-]*\n?'), '')
    .replaceAllMapped(RegExp(r'\*\*(.+?)\*\*'), (m) => m[1]!)
    .replaceAllMapped(RegExp(r'`([^`]+)`'), (m) => m[1]!)
    .replaceAll(RegExp(r'^#{1,6}\s+', multiLine: true), '');

/// 助手头像（Codex 的 </>）
class CodexAvatar extends StatelessWidget {
  final double size;
  const CodexAvatar({super.key, this.size = 26});
  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: primarySoft, borderRadius: BorderRadius.circular(size * 0.32)),
        child: Icon(Icons.code_rounded, size: size * 0.62, color: teal),
      );
}

class AssistantMessage extends StatelessWidget {
  final String text;
  final DateTime? time;
  const AssistantMessage({super.key, required this.text, this.time});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 14, right: 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Padding(padding: EdgeInsets.only(top: 2), child: CodexAvatar()),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              MarkdownBody(data: text, selectable: true, styleSheet: chatMarkdownStyle(context)),
              Row(children: [
                MiniCopyButton(text: markdownToPlain(text), tooltip: '复制回复'),
                InkResponse(
                  radius: 18,
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: text));
                    showToast(context, '已复制 Markdown 原文');
                  },
                  child: Padding(padding: const EdgeInsets.all(6), child: Icon(Icons.data_object_rounded, size: 15, color: faint)),
                ),
                if (time != null) Text(timeLabel(time), style: TextStyle(fontSize: 10.5, color: faint)),
              ]),
            ]),
          ),
        ]),
      );
}

/// 正在流式输出的正文：与落定后同一套 Markdown 样式，落定时不跳变。
class StreamingMessage extends StatelessWidget {
  final String text;
  const StreamingMessage({super.key, required this.text});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 14, right: 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Padding(padding: EdgeInsets.only(top: 2), child: CodexAvatar()),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              MarkdownBody(data: _closeFence(text), styleSheet: chatMarkdownStyle(context)),
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(children: [
                  PulseDot(size: 6, color: teal),
                  const SizedBox(width: 6),
                  Text('正在回复…', style: TextStyle(fontSize: 11, color: teal, fontWeight: FontWeight.w700)),
                ]),
              ),
            ]),
          ),
        ]),
      );

  /// 流式中代码块还没闭合时补上结尾，避免整段被当成代码渲染后又跳回。
  static String _closeFence(String s) => '```'.allMatches(s).length.isOdd ? '$s\n```' : s;
}

/// 一轮结束后的小字：用量：输入 3.2k | 输出 4.8k | 缓存 1.1k | 用时 18.6 s
class UsageLine extends StatelessWidget {
  final UsageItem item;
  const UsageLine({super.key, required this.item});
  @override
  Widget build(BuildContext context) {
    final parts = [
      '输入 ${formatTokens(item.input)}',
      '输出 ${formatTokens(item.output)}',
      if (item.cached > 0) '缓存 ${formatTokens(item.cached)}',
      if (item.durationMs != null) '用时 ${formatDuration(item.durationMs!)}',
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 8, left: 36),
      child: Row(children: [
        Icon(Icons.data_usage_rounded, size: 12, color: faint),
        const SizedBox(width: 4),
        Flexible(
          child: Text('用量：${parts.join('  |  ')}',
              maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: faint)),
        ),
      ]),
    );
  }
}

// ------------------------------------------------------------------ 思考

class ThinkingCard extends StatefulWidget {
  final String text;
  const ThinkingCard({super.key, required this.text});
  @override
  State<ThinkingCard> createState() => _ThinkingCardState();
}

class _ThinkingCardState extends State<ThinkingCard> {
  // 列表回收会销毁 State：展开状态按内容存，滚出去再回来不会自动收起
  static final Set<int> _open = {};
  bool get open => _open.contains(widget.text.hashCode);

  @override
  Widget build(BuildContext context) {
    final text = widget.text.trim();
    return Container(
      margin: const EdgeInsets.only(top: 10, left: 36),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: border),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => setState(() => open ? _open.remove(widget.text.hashCode) : _open.add(widget.text.hashCode)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 9, 10, 10),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(color: grapeBg, borderRadius: BorderRadius.circular(6)),
                child: Icon(Icons.psychology_rounded, size: 15, color: grape),
              ),
              const SizedBox(width: 8),
              Text('思考过程', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: ink)),
              const Spacer(),
              Icon(open ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 20, color: muted),
            ]),
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 2),
              child: open
                  ? SelectableText(text, style: TextStyle(fontSize: 13, height: 1.55, color: muted))
                  : Text(text.replaceAll('\n', ' '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: faint, fontStyle: FontStyle.italic)),
            ),
          ]),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ 工具

/// 把工具调用翻成人话：图标、标题、一行摘要。
({IconData icon, String title, String summary}) describeTool(ToolItem t) {
  final name = t.name;
  final input = t.input;
  String field(String key) => input is Map ? (input[key]?.toString() ?? '') : '';
  switch (name) {
    case 'Bash':
    case 'shell':
    case 'shell_command':
      final cmd = input is Map ? field('command') : stringify(input);
      return (icon: Icons.terminal_rounded, title: '运行命令', summary: cmd.split('\n').first);
    case 'FileChanges':
    case 'Edit':
    case 'apply_patch':
      final changes = input is List
          ? input
          : (input is Map && input['changes'] is List ? input['changes'] as List : const []);
      final paths = changes
          .whereType<Map>()
          .map((c) => '${_changeVerb(c['kind']?.toString())} ${c['path']?.toString().split(RegExp(r'[/\\]')).last ?? ''}')
          .toList();
      final fallback = field('file_path').isNotEmpty ? field('file_path') : field('path');
      return (
        icon: Icons.edit_note_rounded,
        title: paths.length > 1 ? '修改了 ${paths.length} 个文件' : '修改文件',
        summary: paths.isNotEmpty ? paths.join('，') : fallback,
      );
    case 'WebSearch':
    case 'web_search':
      return (icon: Icons.travel_explore_rounded, title: '联网搜索', summary: field('query'));
    case 'TodoList':
    case 'update_plan':
      final items = input is Map && input['items'] is List ? input['items'] as List : const [];
      final done = items.whereType<Map>().where((i) => i['completed'] == true).length;
      return (icon: Icons.checklist_rounded, title: '任务计划', summary: '$done/${items.length} 已完成');
    case 'Task':
      return (icon: Icons.hub_outlined, title: '子任务', summary: field('description').isNotEmpty ? field('description') : field('prompt'));
  }
  final n = name.toLowerCase();
  if (n.contains('read') || n.contains('view')) {
    return (icon: Icons.description_outlined, title: name, summary: field('file_path').isNotEmpty ? field('file_path') : field('path'));
  }
  if (n.contains('search') || n.contains('grep') || n.contains('glob')) {
    return (icon: Icons.search_rounded, title: name, summary: field('pattern').isNotEmpty ? field('pattern') : field('query'));
  }
  final server = t.server == null || t.server!.isEmpty ? '' : '${t.server} · ';
  return (
    icon: Icons.extension_outlined,
    title: '$server${name.isEmpty ? '工具调用' : name}',
    summary: stringify(input).replaceAll('\n', ' '),
  );
}

String _changeVerb(String? kind) => switch (kind) {
      'add' => '新建',
      'delete' => '删除',
      _ => '修改',
    };

class ToolCard extends StatefulWidget {
  final ToolItem item;
  const ToolCard({super.key, required this.item});
  @override
  State<ToolCard> createState() => _ToolCardState();
}

/// 统计 diff 里的增删行数（修改文件卡上的 +172 -4）
(int, int) diffStats(String text) {
  var add = 0, del = 0;
  for (final line in text.split('\n')) {
    if (line.startsWith('+') && !line.startsWith('+++')) add++;
    if (line.startsWith('-') && !line.startsWith('---')) del++;
  }
  return (add, del);
}

class _ToolCardState extends State<ToolCard> {
  static final Set<String> _open = {};
  bool get open => _open.contains(widget.item.toolId);

  @override
  Widget build(BuildContext context) {
    final t = widget.item;
    final d = describeTool(t);
    final running = t.state == ToolState.running;
    final failed = t.state == ToolState.failed || (t.exitCode != null && t.exitCode != 0);
    final isPlan = t.name == 'TodoList' || t.name == 'update_plan';
    final isShell = d.icon == Icons.terminal_rounded;
    final isEdit = d.icon == Icons.edit_note_rounded;
    final inputText = t.input == null ? '' : stringify(t.input);
    final (add, del) = isEdit ? diffStats(t.output) : (0, 0);
    final (BadgeKind kind, String label) = running
        ? (BadgeKind.running, '运行中')
        : failed
            ? (BadgeKind.failed, t.exitCode != null && t.exitCode != 0 ? '退出码 ${t.exitCode}' : '失败')
            : (BadgeKind.success, '已完成');
    return Container(
      margin: const EdgeInsets.only(top: 8, left: 36),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: failed ? rose.withValues(alpha: 0.45) : border),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => setState(() => open ? _open.remove(t.toolId) : _open.add(t.toolId)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(color: surfaceAlt, borderRadius: BorderRadius.circular(6)),
                child: running
                    ? Padding(padding: const EdgeInsets.all(4), child: CircularProgressIndicator(strokeWidth: 2, color: teal))
                    : Icon(d.icon, size: 15, color: failed ? rose : ink),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(d.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: ink)),
              ),
              if (isEdit && (add > 0 || del > 0)) ...[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(color: greenBg, borderRadius: BorderRadius.circular(6)),
                  child: Text.rich(TextSpan(children: [
                    TextSpan(text: '+$add', style: TextStyle(color: pal.diffAdd)),
                    TextSpan(text: '  -$del', style: TextStyle(color: pal.diffRemove)),
                  ]), style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800, fontFamily: monoFont)),
                ),
                const SizedBox(width: 6),
              ] else ...[
                StatusBadge(kind, label),
                const SizedBox(width: 2),
              ],
              Icon(open ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 20, color: muted),
            ]),
            if (isPlan)
              _PlanList(t.input)
            else if (!open && d.summary.trim().isNotEmpty)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 8),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(color: codeBg, borderRadius: BorderRadius.circular(8)),
                child: Text('${isShell ? '\$ ' : ''}${d.summary.trim()}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, height: 1.4, fontFamily: monoFont, color: ink)),
              ),
            if (open && !isPlan) ...[
              if (inputText.trim().isNotEmpty) _MonoBlock(title: '输入', body: inputText),
              if (t.output.trim().isNotEmpty) _MonoBlock(title: '输出', body: t.output, diff: isEdit),
              if (t.output.trim().isEmpty && !running)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('没有输出', style: TextStyle(fontSize: 12, color: muted)),
                ),
            ],
          ]),
        ),
      ),
    );
  }
}

class _PlanList extends StatelessWidget {
  final dynamic input;
  const _PlanList(this.input);
  @override
  Widget build(BuildContext context) {
    final items = input is Map && input['items'] is List ? (input['items'] as List).whereType<Map>().toList() : const <Map>[];
    final firstOpen = items.indexWhere((i) => i['completed'] != true);
    return Padding(
      padding: const EdgeInsets.only(top: 6, left: 2),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (var i = 0; i < items.length; i++)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(
                items[i]['completed'] == true
                    ? Icons.check_circle_rounded
                    : (i == firstOpen ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded),
                size: 15,
                color: items[i]['completed'] == true ? teal : (i == firstOpen ? amber : muted),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(items[i]['text']?.toString() ?? '',
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.35,
                      color: items[i]['completed'] == true ? muted : ink,
                      decoration: items[i]['completed'] == true ? TextDecoration.lineThrough : null,
                    )),
              ),
            ]),
          ),
      ]),
    );
  }
}

class _MonoBlock extends StatelessWidget {
  final String title;
  final String body;
  final bool diff;
  const _MonoBlock({required this.title, required this.body, this.diff = false});

  Color? _fg(String line) {
    if (!diff) return null;
    if (line.startsWith('+') && !line.startsWith('+++')) return pal.diffAdd;
    if (line.startsWith('-') && !line.startsWith('---')) return rose;
    if (line.startsWith('@@')) return grape;
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final shown = body.length > 20000 ? '${body.substring(0, 20000)}\n…（已截断，共 ${body.length} 字）' : body;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Text(title, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: muted, letterSpacing: 1)),
          const Spacer(),
          MiniCopyButton(text: body),
        ]),
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(maxHeight: 260),
          padding: const EdgeInsets.all(9),
          decoration: BoxDecoration(color: codeBg, borderRadius: BorderRadius.circular(9)),
          child: SingleChildScrollView(
            child: SelectableText.rich(TextSpan(children: [
              for (final line in shown.split('\n'))
                TextSpan(
                  text: '$line\n',
                  style: TextStyle(fontSize: 11.5, height: 1.4, fontFamily: 'monospace', color: _fg(line) ?? ink),
                ),
            ])),
          ),
        ),
      ]),
    );
  }
}

// ------------------------------------------------------------------ 提示/错误

class NoticeCard extends StatelessWidget {
  final NoticeItem item;
  final VoidCallback? onRetry;
  const NoticeCard({super.key, required this.item, this.onRetry});
  @override
  Widget build(BuildContext context) {
    final color = item.neutral ? amber : rose;
    return Container(
      margin: const EdgeInsets.only(top: 10, right: 20),
      padding: const EdgeInsets.fromLTRB(12, 9, 8, 9),
      decoration: BoxDecoration(
        color: item.neutral ? amberBg : roseBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(item.neutral ? Icons.info_outline_rounded : Icons.error_outline_rounded, size: 16, color: color),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: SelectableText(item.text, style: TextStyle(fontSize: 13, height: 1.45, color: color)),
        ),
        if (item.retryable && onRetry != null)
          TextButton(
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact, foregroundColor: teal),
            onPressed: onRetry,
            child: const Text('重试'),
          ),
      ]),
    );
  }
}

/// 回合进行中、正文还没出来时的状态行：说清楚在等什么、等了多久。
class WorkingIndicator extends StatelessWidget {
  final CloudClient client;
  const WorkingIndicator({super.key, required this.client});

  @override
  Widget build(BuildContext context) => Ticker(builder: (context) {
        final c = client;
        final since = c.phaseSince ?? DateTime.now();
        final secs = DateTime.now().difference(since).inSeconds;
        final model = c.routedModel.isNotEmpty ? c.routedModel : c.modelLabel();
        final String label;
        String hint = '';
        switch (c.phase) {
          case RunPhase.sending:
            label = '正在发送 ${secs}s';
            if (secs >= 5) hint = '网络较慢，再等等';
          case RunPhase.accepted:
            label = '已送达，正在启动 Codex ${secs}s';
            if (secs >= 8) hint = '首次启动或恢复长会话会慢一些';
          case RunPhase.stopping:
            label = '正在停止 ${secs}s';
          case RunPhase.replying:
            label = '$model 正在回复';
          case RunPhase.working:
          case RunPhase.idle:
            label = c.timeline.hasRunningTool ? '$model 正在执行 ${elapsedLabel(Duration(seconds: secs))}' : '$model 正在思考 ${elapsedLabel(Duration(seconds: secs))}';
            if (secs >= 60) {
              hint = '在跑耗时的命令或深度思考，可随时点停止';
            } else if (secs >= 15) {
              hint = 'Codex 会在一步做完后一次性显示结果';
            }
        }
        final color = c.phase == RunPhase.stopping ? amber : teal;
        return Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 2),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.only(top: 5), child: PulseDot(color: color, size: 7)),
            const SizedBox(width: 8),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: color)),
                if (hint.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(hint, style: TextStyle(fontSize: 11.5, color: muted)),
                  ),
              ]),
            ),
          ]),
        );
      });
}

// ------------------------------------------------------------------ 发送/停止

class SendStopButtons extends StatelessWidget {
  final bool running;
  final bool stopping;
  final bool hasContent;
  final bool enabled;
  final VoidCallback onSend;
  final VoidCallback onStop;
  const SendStopButtons({
    super.key,
    required this.running,
    required this.stopping,
    required this.hasContent,
    required this.onSend,
    required this.onStop,
    this.enabled = true,
  });

  Widget _btn({required Color color, required Widget child, VoidCallback? onTap, String? tip, Color? side}) => Tooltip(
        message: tip ?? '',
        child: Material(
          color: color,
          shape: CircleBorder(side: side == null ? BorderSide.none : BorderSide(color: side)),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap == null
                ? null
                : () {
                    HapticFeedback.lightImpact();
                    onTap();
                  },
            child: SizedBox(width: 42, height: 42, child: Center(child: child)),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final can = hasContent && enabled;
    final send = _btn(
      color: can ? teal : surfaceAlt,
      tip: running ? '排队发送' : '发送',
      onTap: can ? onSend : null,
      child: Icon(Icons.send_rounded, color: can ? pal.primaryText : faint, size: 20),
    );
    final stop = _btn(
      color: surfaceAlt,
      side: border,
      tip: '停止生成',
      onTap: stopping ? null : onStop,
      child: stopping
          ? SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: muted))
          : Icon(Icons.stop_rounded, color: ink, size: 22),
    );
    if (!running) return send;
    return Row(mainAxisSize: MainAxisSize.min, children: [stop, const SizedBox(width: 6), send]);
  }
}

// ------------------------------------------------------------------ 权限卡

class PermissionCard extends StatefulWidget {
  final Map<String, dynamic> request;
  final void Function(bool allow, String message) onAnswer;
  const PermissionCard({super.key, required this.request, required this.onAnswer});
  @override
  State<PermissionCard> createState() => _PermissionCardState();
}

class _PermissionCardState extends State<PermissionCard> {
  final _message = TextEditingController();
  bool _note = false;
  @override
  void dispose() {
    _message.dispose();
    super.dispose();
  }

  /// 命令类请求只显示命令本身；其他工具显示格式化后的参数。
  (String, bool) _body(dynamic input) {
    if (input is Map) {
      final cmd = input['command'];
      if (cmd is String && cmd.trim().isNotEmpty) return (cmd, true);
      if (cmd is List && cmd.isNotEmpty) return (cmd.join(' '), true);
    }
    try {
      return (input is String ? input : const JsonEncoder.withIndent('  ').convert(input), false);
    } catch (_) {
      return ('$input', false);
    }
  }

  static final _risky = RegExp(r'\brm\s+-[a-z]*r|\bsudo\b|\bchmod\b|\bchown\b|\bmkfs\b|\bdd\s|git\s+push\s+.*--force|git\s+reset\s+--hard|curl\s.*\|\s*(sh|bash)');

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final tool = r['toolName']?.toString() ?? '工具操作';
    final (body, isCommand) = _body(r['input'] ?? r['toolInput']);
    final risky = isCommand && _risky.hasMatch(body);
    final reason = r['reason']?.toString() ?? '';
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(Radii.card),
        border: Border.all(color: risky ? rose.withValues(alpha: 0.5) : amberLine),
        boxShadow: [BoxShadow(color: pal.shadow, blurRadius: 16, offset: const Offset(0, -2))],
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.5),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            Icon(Icons.gpp_maybe_rounded, size: 20, color: risky ? rose : amber),
            const SizedBox(width: 7),
            Expanded(child: Text('需要权限审批', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15, color: ink))),
            Text(tool, style: TextStyle(fontSize: 11.5, color: faint)),
          ]),
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(reason.isNotEmpty ? reason : (isCommand ? 'Codex 请求执行以下命令：' : 'Codex 请求执行以下操作：'),
                style: TextStyle(fontSize: 12.5, color: muted)),
          ),
          if (body.trim().isNotEmpty && body != 'null')
            Flexible(
              child: Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 8),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(color: codeBg, borderRadius: BorderRadius.circular(10), border: Border.all(color: border)),
                child: SingleChildScrollView(
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    if (isCommand) ...[
                      Icon(Icons.terminal_rounded, size: 15, color: muted),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: SelectableText(body,
                          style: TextStyle(fontFamily: monoFont, fontSize: 12.5, height: 1.45, color: ink)),
                    ),
                  ]),
                ),
              ),
            ),
          if (risky)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(top: 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(color: roseBg, borderRadius: BorderRadius.circular(10)),
              child: Row(children: [
                Icon(Icons.warning_amber_rounded, size: 16, color: rose),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('这条命令可能删除文件或改动系统，风险较高，确认后再允许。',
                      style: TextStyle(fontSize: 12, color: rose, fontWeight: FontWeight.w600)),
                ),
              ]),
            ),
          if (_note)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: TextField(
                controller: _message,
                autofocus: true,
                style: TextStyle(fontSize: 13, color: ink),
                decoration: const InputDecoration(isDense: true, hintText: '给 Codex 的留言（例如拒绝原因）'),
              ),
            )
          else
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: muted, visualDensity: VisualDensity.compact, padding: EdgeInsets.zero),
                onPressed: () => setState(() => _note = true),
                icon: const Icon(Icons.edit_note_rounded, size: 16),
                label: const Text('加一句留言', style: TextStyle(fontSize: 12)),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(children: [
              Expanded(
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: surfaceAlt,
                    foregroundColor: ink,
                    minimumSize: const Size.fromHeight(46),
                  ),
                  onPressed: () => widget.onAnswer(false, _message.text.trim()),
                  child: const Text('拒绝', style: TextStyle(fontWeight: FontWeight.w700)),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: risky ? rose : teal,
                    minimumSize: const Size.fromHeight(46),
                  ),
                  onPressed: () => widget.onAnswer(true, _message.text.trim()),
                  child: const Text('允许', style: TextStyle(fontWeight: FontWeight.w700)),
                ),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

// ------------------------------------------------------------------ 模型 / 权限选择

/// 输入框上方一行：模型、推理强度、权限三个药丸，右侧是上下文占用环。
class ComposerOptionsBar extends StatelessWidget {
  final CloudClient client;
  final bool showUsage;
  final EdgeInsets padding;
  const ComposerOptionsBar({
    super.key,
    required this.client,
    this.showUsage = true,
    this.padding = const EdgeInsets.fromLTRB(12, 8, 12, 4),
  });

  Widget _pill({
    required IconData icon,
    required String text,
    required VoidCallback onTap,
    Color? color,
    Color? bg,
    bool chevron = false,
  }) {
    final fg = color ?? ink;
    return Material(
      color: bg ?? surface,
      shape: StadiumBorder(side: BorderSide(color: color == null ? border : fg.withValues(alpha: 0.45))),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 14, color: fg),
            const SizedBox(width: 4),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 130),
              child: Text(text,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: fg)),
            ),
            if (chevron) Icon(Icons.expand_more_rounded, size: 15, color: fg),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = client;
    final mode = permissionModeOf(c.permissionMode);
    final budget = c.tokenBudget;
    final used = budget?['used'] is num ? (budget!['used'] as num).toDouble() : 0.0;
    final total = budget?['total'] is num ? (budget!['total'] as num).toDouble() : 0.0;
    final pct = total > 0 ? (used / total * 100).clamp(0.0, 100.0) : null;
    final (Color mColor, Color mBg) = mode.dangerous
        ? (rose, roseBg)
        : mode.value == 'acceptEdits'
            ? (amber, amberBg)
            : (green, greenBg);
    return Padding(
      padding: padding,
      child: Row(children: [
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              _pill(
                icon: Icons.auto_awesome_rounded,
                text: c.modelLabel(),
                chevron: true,
                onTap: () => showModelSheet(context, c),
              ),
              const SizedBox(width: 6),
              _pill(
                icon: Icons.bolt_rounded,
                text: '推理·${effortLabel(c.effort)}',
                onTap: () => showModelSheet(context, c),
              ),
              const SizedBox(width: 6),
              _pill(
                icon: mode.dangerous ? Icons.gpp_maybe_rounded : Icons.shield_outlined,
                text: mode.short,
                color: mColor,
                bg: mBg,
                onTap: () => showPermissionSheet(context, c),
              ),
            ]),
          ),
        ),
        if (showUsage && pct != null) ...[
          const SizedBox(width: 8),
          Tooltip(
            message: '上下文占用 ${formatTokens(used)} / ${formatTokens(total)} tokens',
            triggerMode: TooltipTriggerMode.tap,
            child: ContextRing(percent: pct, size: 36),
          ),
        ],
      ]),
    );
  }
}

Future<void> showModelSheet(BuildContext context, CloudClient c) async {
  final result = await showModalBottomSheet<(String, String)>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.78,
      child: _ModelSheet(client: c),
    ),
  );
  if (result != null) c.applySelection(model: result.$1, effort: result.$2);
}

class _ModelSheet extends StatefulWidget {
  final CloudClient client;
  const _ModelSheet({required this.client});
  @override
  State<_ModelSheet> createState() => _ModelSheetState();
}

class _ModelSheetState extends State<_ModelSheet> {
  late String _model = widget.client.model;
  late String _effort = widget.client.effort;

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    final groups = <String, List<Map<String, dynamic>>>{};
    for (final m in c.models) {
      groups.putIfAbsent(m['group']?.toString() ?? '模型', () => []).add(m);
    }
    final efforts = c.effortsFor(_model);
    final effort = efforts.contains(_effort) ? _effort : (efforts.contains('medium') ? 'medium' : efforts.first);
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('模型', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink)),
        if (c.running)
          Padding(
            padding: EdgeInsets.only(top: 4),
            child: Text('当前回复不受影响，从下一条消息开始生效。', style: TextStyle(fontSize: 12, color: amber)),
          ),
        const SizedBox(height: 10),
        Expanded(
          child: c.models.isEmpty
              ? Center(child: Text('服务器没有返回模型列表，将使用默认模型', style: TextStyle(color: muted)))
              : ListView(children: [
                  for (final entry in groups.entries) ...[
                    Padding(
                      padding: const EdgeInsets.only(top: 6, bottom: 6),
                      child: Text(entry.key,
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: muted, letterSpacing: 0.5)),
                    ),
                    for (final m in entry.value) _modelRow(m),
                  ],
                ]),
        ),
        const SizedBox(height: 10),
        Text('推理强度', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: ink)),
        Padding(
          padding: EdgeInsets.only(top: 2, bottom: 8),
          child: Text('越高想得越久、越仔细，也越慢。', style: TextStyle(fontSize: 11.5, color: muted)),
        ),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final e in efforts)
            ChoiceChip(
              label: Text(effortLabel(e)),
              selected: e == effort,
              selectedColor: teal.withValues(alpha: 0.15),
              onSelected: (_) => setState(() => _effort = e),
            ),
        ]),
        const SizedBox(height: 14),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            style: FilledButton.styleFrom(backgroundColor: ink, minimumSize: const Size.fromHeight(48)),
            onPressed: () => Navigator.pop(context, (_model, effort)),
            child: const Text('完成'),
          ),
        ),
      ]),
    );
  }

  Widget _modelRow(Map<String, dynamic> m) {
    final value = m['value'].toString();
    final selected = value == _model;
    final desc = m['description']?.toString() ?? '';
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected ? teal.withValues(alpha: 0.08) : surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: selected ? teal : border, width: selected ? 1.4 : 1),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => setState(() => _model = value),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(m['label']?.toString() ?? value,
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: selected ? teal : ink)),
                  if (desc.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(desc, style: TextStyle(fontSize: 11.5, color: muted)),
                    ),
                ]),
              ),
              if (selected) Icon(Icons.check_rounded, color: teal, size: 18),
            ]),
          ),
        ),
      ),
    );
  }
}

Future<void> showPermissionSheet(BuildContext context, CloudClient c) async {
  final picked = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 0, 18, 14),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('权限', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink)),
          Padding(
            padding: EdgeInsets.only(top: 3, bottom: 12),
            child: Text('决定 Codex 能动哪些文件、能不能联网。只对这个会话生效。',
                style: TextStyle(fontSize: 12, color: muted)),
          ),
          for (final m in kPermissionModes)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Material(
                color: m.value == c.permissionMode
                    ? (m.dangerous ? roseBg : teal.withValues(alpha: 0.08))
                    : surface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(
                    color: m.value == c.permissionMode ? (m.dangerous ? rose : teal) : border,
                    width: m.value == c.permissionMode ? 1.4 : 1,
                  ),
                ),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => Navigator.pop(ctx, m.value),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Icon(m.dangerous ? Icons.lock_open_rounded : Icons.shield_outlined,
                          size: 20, color: m.dangerous ? rose : teal),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(m.label,
                              style: TextStyle(
                                  fontSize: 14, fontWeight: FontWeight.w800, color: m.dangerous ? rose : ink)),
                          const SizedBox(height: 3),
                          Text(m.detail, style: TextStyle(fontSize: 12, height: 1.4, color: muted)),
                        ]),
                      ),
                      if (m.value == c.permissionMode)
                        Icon(Icons.check_rounded, size: 18, color: m.dangerous ? rose : teal),
                    ]),
                  ),
                ),
              ),
            ),
        ]),
      ),
    ),
  );
  if (picked == null || picked == c.permissionMode || !context.mounted) return;
  if (permissionModeOf(picked).dangerous) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('开启完全访问？'),
        content: const Text('Codex 将不受沙箱限制，可以读写这台电脑上的任意文件、执行任意命令并联网。确认你信任这次任务。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: rose),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('开启'),
          ),
        ],
      ),
    );
    if (ok != true) return;
  }
  c.applySelection(permissionMode: picked);
}
