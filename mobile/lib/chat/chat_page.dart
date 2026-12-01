// 聊天页：消息列表（reverse，新消息钉在底部）+ 状态提示 + 权限卡 + 输入区。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cloud_client.dart';
import '../palette.dart';
import 'chat_state.dart';
import 'chat_widgets.dart';

class UploadItem {
  final File file;
  final String name, mime;
  double progress = 0;
  String? error, id;
  Map<String, dynamic>? attachment;
  bool cancelled = false;
  UploadItem(this.file, this.name, this.mime);
  Map<String, dynamic> toJson() => {
        'path': file.path,
        'name': name,
        'mime': mime,
        'id': id,
        'attachment': attachment,
      };
  static UploadItem fromJson(Map<String, dynamic> data) {
    final item = UploadItem(
      File(data['path'].toString()),
      data['name'].toString(),
      data['mime'].toString(),
    );
    item.id = data['id']?.toString();
    if (data['attachment'] is Map) {
      item.attachment = Map<String, dynamic>.from(data['attachment'] as Map);
    }
    item.progress = item.attachment == null ? 0 : 1;
    return item;
  }
}

class ChatPage extends StatefulWidget {
  final CloudClient client;
  const ChatPage(this.client, {super.key});
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final input = TextEditingController();
  final scroll = ScrollController();
  final focus = FocusNode();
  final uploads = <UploadItem>[];
  bool uploading = false;
  bool awayFromBottom = false;

  /// 离开底部时的消息数：之后新增的算“未读”
  int _seenCount = 0;
  StreamSubscription<String>? _toastSub;

  CloudClient get c => widget.client;

  @override
  void initState() {
    super.initState();
    c.addListener(_update);
    input.addListener(_onInput);
    _toastSub = c.toasts.listen((t) {
      if (mounted) showToast(context, t);
    });
    restoreQueue();
    scroll.addListener(() {
      // reverse 列表：offset 0 = 底部（最新）
      final away = scroll.hasClients && scroll.offset > 160;
      if (away != awayFromBottom && mounted) {
        setState(() {
          awayFromBottom = away;
          if (away) _seenCount = c.timeline.items.length;
        });
      }
    });
  }

  void _update() {
    if (mounted) setState(() {});
  }

  bool _hadText = false;
  void _onInput() {
    final has = input.text.trim().isNotEmpty;
    if (has != _hadText) {
      _hadText = has;
      setState(() {});
    }
  }

  @override
  void dispose() {
    c.removeListener(_update);
    _toastSub?.cancel();
    input.dispose();
    scroll.dispose();
    focus.dispose();
    super.dispose();
  }

  void jumpLatest({bool animate = true}) {
    if (!scroll.hasClients) return;
    if (animate) {
      scroll.animateTo(0, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic);
    } else {
      scroll.jumpTo(0);
    }
  }

  // ---------------------------------------------------------------- 上传

  String get queueKey => 'upload-queue-${c.currentSession ?? ''}';
  Future<void> saveQueue() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(queueKey, jsonEncode(uploads.map((e) => e.toJson()).toList()));
  }

  Future<void> restoreQueue() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(queueKey);
    if (raw == null || !mounted) return;
    try {
      final data = jsonDecode(raw) as List;
      uploads.addAll(data.whereType<Map>().map((e) => UploadItem.fromJson(Map<String, dynamic>.from(e))));
      for (final item in uploads) {
        if (!await item.file.exists()) item.error = '手机上的原文件已不存在';
      }
      if (mounted) setState(() {});
      await processUploads();
    } catch (_) {}
  }

  Future<void> pick(FileType type) async {
    final files = await FilePicker.pickFiles(type: type);
    if (files.isEmpty) return;
    if (type == FileType.image && files.length + uploads.where((e) => e.mime.startsWith('image/')).length > 30) {
      if (mounted) showToast(context, '一次最多选择 30 张图片');
      return;
    }
    for (final f in files) {
      String? local = f.path;
      if (local == null) {
        final temp = await getTemporaryDirectory();
        local =
            '${temp.path}${Platform.pathSeparator}${DateTime.now().microsecondsSinceEpoch}-${f.name.replaceAll(RegExp(r'[/\\]'), '_')}';
        await f.xFile.saveTo(local);
      }
      final ext = (f.extension ?? '').toLowerCase();
      final mime = type == FileType.image
          ? 'image/${ext == 'jpg' || ext.isEmpty ? 'jpeg' : ext}'
          : type == FileType.video
              ? 'video/${ext.isEmpty ? 'mp4' : ext}'
              : 'application/octet-stream';
      uploads.add(UploadItem(File(local), f.name, mime));
    }
    if (mounted) setState(() {});
    await saveQueue();
    await processUploads();
  }

  Future<void> processUploads() async {
    if (uploading) return;
    uploading = true;
    for (final item in uploads.where((e) => e.attachment == null && e.error == null).toList()) {
      try {
        item.attachment = await c.upload(
          item.file,
          item.name,
          item.mime,
          (p) {
            if (mounted) setState(() => item.progress = p);
          },
          resumeId: item.id,
          onCreated: (id) async {
            item.id = id;
            await saveQueue();
          },
          cancelled: () => item.cancelled,
        );
      } catch (e) {
        if (!item.cancelled) item.error = e.toString().replaceFirst(RegExp(r'^(Exception|Bad state):\s*'), '');
      }
      if (mounted) setState(() {});
      await saveQueue();
    }
    uploading = false;
    if (mounted) setState(() {});
  }

  bool get hasContent => input.text.trim().isNotEmpty || uploads.isNotEmpty;

  // ---------------------------------------------------------------- 发送

  Future<void> send() async {
    final text = input.text.trim();
    if (text.isEmpty && uploads.isEmpty) return;
    if (uploads.any((e) => e.error != null)) {
      showToast(context, '有附件上传失败，点它重试或移除后再发');
      return;
    }
    if (uploads.any((e) => e.attachment == null)) {
      showToast(context, '附件还在上传，完成后再发');
      return;
    }
    var interrupt = false;
    if (c.running) {
      final choice = await showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('Codex 正在回复', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: ink)),
              ),
            ),
            ListTile(
              leading: Icon(Icons.schedule_rounded, color: teal),
              title: const Text('排队发送'),
              subtitle: const Text('等这一轮结束后自动发出'),
              onTap: () => Navigator.pop(ctx, 'queue'),
            ),
            ListTile(
              leading: Icon(Icons.bolt_rounded, color: rose),
              title: const Text('打断并立即发送'),
              subtitle: const Text('停止当前回复，马上发这条'),
              onTap: () => Navigator.pop(ctx, 'now'),
            ),
            const SizedBox(height: 8),
          ]),
        ),
      );
      if (choice == null || !mounted) return;
      interrupt = choice == 'now';
    }
    c.send(text, uploads.map((e) => e.attachment!).toList(), interrupt: interrupt);
    input.clear();
    uploads.clear();
    await saveQueue();
    HapticFeedback.lightImpact();
    if (mounted) {
      setState(() => awayFromBottom = false);
      WidgetsBinding.instance.addPostFrameCallback((_) => jumpLatest());
    }
  }

  void resendLast() {
    final last = c.timeline.lastUser;
    if (last == null) return;
    if (last.state == SendState.failed) {
      c.retry(last.id);
    } else {
      c.send(last.text, last.attachments);
    }
  }

  // ---------------------------------------------------------------- 构建

  @override
  Widget build(BuildContext context) {
    final match = c.sessions.where((e) => e['sessionId'] == c.currentSession);
    final title = match.isEmpty ? 'Codex 会话' : match.first['sessionTitle']?.toString() ?? 'Codex 会话';
    final project = match.isEmpty ? '' : match.first['projectDisplayName']?.toString() ?? '';
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800, color: ink)),
          _statusLine(project),
        ]),
        actions: [
          IconButton(
            tooltip: '刷新聊天记录',
            onPressed: c.historyLoading
                ? null
                : () => c.loadHistory().catchError((_) {}),
            icon: c.historyLoading
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh_rounded),
          ),
          IconButton(tooltip: '本会话的工具调用', onPressed: showTasks, icon: const Icon(Icons.checklist_rounded)),
        ],
      ),
      body: Column(children: [
        if (!c.connected) _connectionBanner(),
        Expanded(
          child: Stack(children: [
            GestureDetector(
              onTap: () => FocusScope.of(context).unfocus(),
              child: _messageList(),
            ),
            if (awayFromBottom)
              Positioned(
                right: 14,
                bottom: 12,
                child: _jumpButton(),
              ),
          ]),
        ),
        for (final p in c.permissions.take(1))
          PermissionCard(
            key: ValueKey(p['requestId']),
            request: p,
            onAnswer: (allow, message) => c.approve(p['requestId'].toString(), allow, message: message),
          ),
        if (c.outbox.isNotEmpty) _queueHint(),
        if (uploads.isNotEmpty) _uploadStrip(),
        _composer(),
      ]),
    );
  }

  Widget _statusLine(String project) {
    final (Color color, String text) = !c.connected
        ? (amber, '连接中断 · 正在重连')
        : switch (c.phase) {
            RunPhase.idle => (teal, '已连接'),
            RunPhase.sending => (teal, '正在发送…'),
            RunPhase.accepted => (teal, '已送达 · 正在启动'),
            RunPhase.working => (teal, 'Codex 正在工作'),
            RunPhase.replying => (teal, 'Codex 正在回复'),
            RunPhase.stopping => (amber, '正在停止…'),
          };
    return Row(children: [
      if (c.running && c.connected)
        PulseDot(color: color, size: 6)
      else
        Icon(Icons.circle, size: 6, color: color),
      const SizedBox(width: 5),
      Flexible(
        child: Text.rich(
          TextSpan(children: [
            if (project.isNotEmpty) TextSpan(text: '$project · ', style: TextStyle(color: muted)),
            TextSpan(text: text, style: TextStyle(color: color)),
          ]),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 11.5),
        ),
      ),
    ]);
  }

  Widget _connectionBanner() => Material(
        color: amberBg,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
          child: Row(children: [
            Icon(Icons.wifi_off_rounded, size: 16, color: amber),
            const SizedBox(width: 8),
            Expanded(
              child: Ticker(builder: (_) {
                final at = c.nextReconnectAt;
                final left = at == null ? 0 : at.difference(DateTime.now()).inSeconds.clamp(0, 99);
                return Text(
                  at == null || left == 0 ? '连接已断开，正在重连…' : '连接已断开，$left 秒后重连。发出的消息会在恢复后自动送达',
                  style: TextStyle(fontSize: 12, color: amber),
                );
              }),
            ),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: amber, visualDensity: VisualDensity.compact),
              onPressed: c.reconnectNow,
              child: const Text('立即重连'),
            ),
          ]),
        ),
      );

  Widget _jumpButton() {
    final unseen = (c.timeline.items.length - _seenCount).clamp(0, 999);
    return Material(
      color: teal,
      elevation: 3,
      shape: const StadiumBorder(),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: () => jumpLatest(),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.arrow_downward_rounded, size: 16, color: Colors.white),
            const SizedBox(width: 4),
            Text(unseen > 0 ? '$unseen 条新消息' : (c.running ? '看最新进展' : '回到底部'),
                style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700)),
          ]),
        ),
      ),
    );
  }

  /// 列表条目（旧 → 新），含日期分隔与底部的流式/状态行。
  List<Widget> _entries() {
    final out = <Widget>[];
    DateTime? lastDay;
    for (final item in c.timeline.items) {
      final t = item.time;
      if (t != null) {
        final day = DateTime(t.year, t.month, t.day);
        if (lastDay == null || day != lastDay) {
          out.add(DaySeparator(day, key: ValueKey('day-$day')));
          lastDay = day;
        }
      }
      out.add(KeyedSubtree(key: ValueKey(item.id), child: _row(item)));
    }
    if (c.timeline.streaming.isNotEmpty) {
      out.add(StreamingMessage(key: const ValueKey('streaming'), text: c.timeline.streaming));
    } else if (c.running) {
      out.add(WorkingIndicator(key: const ValueKey('working'), client: c));
    }
    return out;
  }

  Widget _row(ChatItem item) => switch (item) {
        UserItem u => UserBubble(
            item: u,
            onRetry: () => c.retry(u.id),
            onDiscard: () => c.discard(u.id),
            onSendNow: () => c.sendQueuedNow(u.id),
            onEdit: () {
              input.text = u.text;
              input.selection = TextSelection.collapsed(offset: input.text.length);
              focus.requestFocus();
            },
          ),
        AssistantItem a => AssistantMessage(text: a.text, time: a.time),
        ThinkingItem t => ThinkingCard(text: t.text),
        ToolItem t => ToolCard(item: t),
        NoticeItem n => NoticeCard(item: n, onRetry: c.running ? null : resendLast),
        UsageItem u => UsageLine(item: u),
      };

  Widget _messageList() {
    final entries = _entries();
    return ListView.builder(
      controller: scroll,
      reverse: true,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      itemCount: entries.length + 1,
      itemBuilder: (context, i) {
        if (i == entries.length) return _listHead(entries.isEmpty);
        return entries[entries.length - 1 - i];
      },
    );
  }

  /// 列表最顶端：加载中 / 加载失败 / 空会话引导。
  Widget _listHead(bool empty) {
    if (c.historyLoading && empty) {
      return Padding(
        padding: EdgeInsets.symmetric(vertical: 60),
        child: Column(children: [
          SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
          SizedBox(height: 10),
          Text('正在加载聊天记录…', style: TextStyle(color: muted, fontSize: 12.5)),
        ]),
      );
    }
    if (c.historyError != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(children: [
          Text(c.historyError!, textAlign: TextAlign.center, style: TextStyle(color: rose, fontSize: 12.5)),
          TextButton(onPressed: () => c.loadHistory().catchError((_) {}), child: const Text('重新加载')),
        ]),
      );
    }
    if (empty) {
      return Padding(
        padding: EdgeInsets.symmetric(vertical: 70, horizontal: 20),
        child: Column(children: [
          Icon(Icons.forum_outlined, size: 42, color: faint),
          SizedBox(height: 12),
          Text('开始和 Codex 对话', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink)),
          SizedBox(height: 4),
          Text('描述你想完成的事，它会在项目目录里动手做。', textAlign: TextAlign.center, style: TextStyle(color: muted, fontSize: 12.5)),
        ]),
      );
    }
    return const SizedBox(height: 8);
  }

  Widget _queueHint() => Container(
        width: double.infinity,
        color: amberBg,
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
        child: Row(children: [
          Icon(Icons.schedule_rounded, size: 15, color: amber),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              c.connected
                  ? '${c.outbox.length} 条消息排队中，当前回复结束后按顺序发送 · 长按气泡可删除或立即发送'
                  : '${c.outbox.length} 条消息等待连接恢复后发送',
              style: TextStyle(fontSize: 11.5, color: amber),
            ),
          ),
        ]),
      );

  Widget _uploadStrip() => Container(
        height: 64,
        color: surface,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          itemCount: uploads.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (_, i) {
            final item = uploads[i];
            final failed = item.error != null;
            final done = item.attachment != null;
            return Tooltip(
              message: failed ? '${item.error} · 点击重试' : item.name,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: failed
                    ? () {
                        setState(() => item.error = null);
                        saveQueue();
                        processUploads();
                      }
                    : null,
                child: Container(
                  width: 168,
                  padding: const EdgeInsets.fromLTRB(8, 6, 2, 6),
                  decoration: BoxDecoration(
                    color: failed ? roseBg : paper,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: failed ? rose.withValues(alpha: 0.5) : border),
                  ),
                  child: Row(children: [
                    SizedBox(
                      width: 36,
                      height: 36,
                      child: item.mime.startsWith('image/')
                          ? ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: Image.file(item.file,
                                  fit: BoxFit.cover,
                                  cacheWidth: 120,
                                  errorBuilder: (_, _, _) => Icon(Icons.image_outlined, color: teal)),
                            )
                          : Icon(item.mime.startsWith('video/') ? Icons.movie_outlined : Icons.insert_drive_file_outlined,
                              color: teal),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
                        Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: ink)),
                        const SizedBox(height: 3),
                        if (failed)
                          Text('上传失败 · 点我重试', style: TextStyle(fontSize: 10.5, color: rose))
                        else if (done)
                          Text('已就绪', style: TextStyle(fontSize: 10.5, color: teal))
                        else
                          LinearProgressIndicator(value: item.progress, minHeight: 3, color: teal, backgroundColor: border),
                      ]),
                    ),
                    InkResponse(
                      radius: 16,
                      onTap: () => setState(() {
                        item.cancelled = true;
                        uploads.remove(item);
                        saveQueue();
                      }),
                      child: Padding(padding: EdgeInsets.all(4), child: Icon(Icons.close_rounded, size: 16, color: muted)),
                    ),
                  ]),
                ),
              ),
            );
          },
        ),
      );

  Widget _composer() {
    final hint = !c.connected
        ? '连接恢复后自动发送…'
        : c.running
            ? '补充说明（会排队或打断当前回复）…'
            : '发送给 Codex…';
    final pill = OutlineInputBorder(
      borderRadius: BorderRadius.circular(Radii.input),
      borderSide: BorderSide(color: border),
    );
    return Container(
      decoration: BoxDecoration(
        color: surface,
        border: Border(top: BorderSide(color: border)),
      ),
      padding: EdgeInsets.fromLTRB(0, 0, 0, MediaQuery.paddingOf(context).bottom + 8),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ComposerOptionsBar(client: c),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
          child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Expanded(
              child: TextField(
                controller: input,
                focusNode: focus,
                minLines: 1,
                maxLines: 6,
                style: TextStyle(fontSize: 15, color: ink),
                textInputAction: TextInputAction.newline,
                decoration: InputDecoration(
                  hintText: hint,
                  isDense: true,
                  filled: true,
                  fillColor: surfaceAlt,
                  border: pill,
                  enabledBorder: pill,
                  focusedBorder: pill.copyWith(borderSide: BorderSide(color: teal)),
                  prefixIcon: IconButton(
                    onPressed: attachmentSheet,
                    icon: Icon(Icons.attach_file_rounded, color: muted, size: 21),
                    tooltip: '添加图片、视频或文件',
                  ),
                  contentPadding: const EdgeInsets.fromLTRB(4, 12, 14, 12),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SendStopButtons(
              running: c.running,
              stopping: c.phase == RunPhase.stopping,
              hasContent: hasContent,
              onSend: send,
              onStop: c.abort,
            ),
          ]),
        ),
      ]),
    );
  }

  void attachmentSheet() => showModalBottomSheet(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 4, 18, 20),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Align(
                alignment: Alignment.centerLeft,
                child: Text('添加到对话', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
              ),
              const SizedBox(height: 12),
              ListTile(
                leading: Icon(Icons.photo_library_outlined, color: teal),
                title: const Text('图片'),
                subtitle: const Text('一次可选 30 张'),
                onTap: () {
                  Navigator.pop(ctx);
                  pick(FileType.image);
                },
              ),
              ListTile(
                leading: Icon(Icons.videocam_outlined, color: teal),
                title: const Text('视频'),
                subtitle: const Text('上传到电脑供 Codex 读取'),
                onTap: () {
                  Navigator.pop(ctx);
                  pick(FileType.video);
                },
              ),
              ListTile(
                leading: Icon(Icons.upload_file_outlined, color: teal),
                title: const Text('文件'),
                subtitle: const Text('单个文件最大 1 GB，断点续传'),
                onTap: () {
                  Navigator.pop(ctx);
                  pick(FileType.any);
                },
              ),
            ]),
          ),
        ),
      );

  void showTasks() {
    final tools = c.timeline.items.whereType<ToolItem>().toList().reversed.toList();
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => FractionallySizedBox(
        heightFactor: 0.7,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('工具调用 · ${tools.length}', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink)),
            const SizedBox(height: 8),
            Expanded(
              child: tools.isEmpty
                  ? Center(child: Text('这个会话还没有调用工具', style: TextStyle(color: muted)))
                  : ListView(children: [for (final t in tools) ToolCard(item: t)]),
            ),
          ]),
        ),
      ),
    );
  }
}
