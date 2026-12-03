// 会话列表(参考稿重设计):搜索 + 筛选 chips + 富卡片(状态/来源/模型/项目/时间)+ 行内菜单。
// 数据来源:server /api/sessions 增强字段(last_preview/last_status/project/tags/archived)。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../debug_log.dart';
import '../session_utils.dart';
import '../state/zapp.dart';
import '../theme.dart';
import 'chat_page.dart';
import 'crons_sheet.dart';
import 'toast.dart';
import 'usage_page.dart';
import 'zcode_remote_panel.dart';

/// 诊断日志查看:最近 800 条事件元数据(卡死/白屏/丢消息现场取证),
/// 一键复制,贴回来即可定位;不记任何消息内容。
/// 顶层函数:会话页抽屉与「我的」Tab 共用同一份实现。
Future<void> showDiagnosticLogDialog(BuildContext context) async {
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => zDialog(
      title: '诊断日志(最近 ${ZLog.kMax} 条)',
      icon: Icons.bug_report_outlined,
      accent: ZT.aqua,
      content: SizedBox(
        width: double.maxFinite,
        height: 380,
        child: Container(
          decoration: BoxDecoration(
            color: ZT.bg,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: ZT.line),
          ),
          padding: const EdgeInsets.all(8),
          child: SingleChildScrollView(
            child: SelectableText(
              ZLog.dump(),
              style: TextStyle(fontSize: 12, height: 1.35, fontFamily: ZT.mono, color: ZT.ink),
            ),
          ),
        ),
      ),
      actions: [
        dialogAction('清空', onPressed: () => ZLog.clear()),
        dialogAction('复制全部', primary: true, onPressed: () async {
          await Clipboard.setData(ClipboardData(text: ZLog.dump()));
          if (dialogContext.mounted) Navigator.pop(dialogContext);
          if (context.mounted) showToast(context, '诊断日志已复制,贴给开发即可');
        }),
      ],
    ),
  );
}


class SessionsPage extends StatefulWidget {
  final ZApp app;

  /// 保留参数:旧调用点与 widget 测试仍传 onLogout;登出按钮本身只在「我的」Tab。
  final VoidCallback onLogout;

  /// 由项目 tab 点入时携带的初始项目过滤(AppShell 以 Key 重挂载生效)。
  final String? initialProject;

  /// 跳到「我的」Tab(AppShell 注入);AppBar 设置图标与抽屉的唯一设置入口。
  final VoidCallback? onOpenMine;

  /// 当前引擎(AppShell 持有,与项目 tab 共用);独立使用时默认 Codex。
  final String engine;

  /// 引擎 Tab 切换回调(AppShell 同步项目 tab 的计数口径)。
  final ValueChanged<String>? onEngineChanged;

  const SessionsPage({super.key, required this.app, required this.onLogout, this.initialProject, this.onOpenMine, this.engine = kEngineCodex, this.onEngineChanged});

  @override
  State<SessionsPage> createState() => _SessionsPageState();
}

class _SessionsPageState extends State<SessionsPage> {
  static const _kSortUpdated = 'updated';
  static const _kSortCreated = 'created';
  static const _kAllProjects = '__all__'; // 顶栏项目切换「全部会话」哨兵
  static const _kNewProject = '__new__'; // 筛选弹窗「新建项目」按钮的哨兵返回值
  static const _kMenuPrefix = '__menu:'; // 项目行 ⋮ 菜单哨兵,值 = '__menu:<项目名>'

  final _search = TextEditingController();
  String _query = '';
  late String _engine = normalizeEngine(widget.engine);
  bool _showZCodeRemote = false;
  SessionFilter _filter = SessionFilter.all;
  String? _project; // 项目 chip 选中时生效
  String _sort = _kSortUpdated;
  int _restartPhase = 0; // 重启回执:0=无 1=等断开 2=等重连
  Timer? _restartTimer; // 重启回执兜底超时
  bool _picking = false; // 批量管理模式
  final Set<String> _picked = <String>{};

  /// session_id → 最早的下次触发时间(ISO):卡片 ⏰ 胶囊数据源,秒级 ticker 刷新。
  Map<String, String> _cronNext = {};
  Timer? _tick;

  ZApp get app => widget.app;

  @override
  void initState() {
    super.initState();
    app.addListener(_onApp);
    if (widget.initialProject != null) {
      _project = widget.initialProject;
      _filter = SessionFilter.project;
    }
    if (!isCodex(_engine)) unawaited(app.ensureModels(_engine));
    app.refreshSessions();
    _loadCrons();
    // 「下次 HH:MM」显示粒度是分钟,30s 刷一次足够;1s 全页 setState 会让
    // 有定时任务的设备持续整页重建(几十张卡片/秒),纯耗电
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && _cronNext.isNotEmpty) setState(() {});
    });
  }

  @override
  void didUpdateWidget(SessionsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final e = normalizeEngine(widget.engine);
    if (e != _engine) {
      _engine = e;
      _picked.clear(); // 批量选择不跨引擎,免得删到看不见的会话
      if (!isCodex(_engine)) unawaited(app.ensureModels(_engine));
    }
  }

  /// 切引擎 Tab:与搜索/置顶/归档/项目筛选叠加,不清掉它们;
  /// OpenCode 模型此时懒拉(不可用时空态/横条如实显示服务端原因)。
  void _setEngine(String engine) {
    final e = normalizeEngine(engine);
    final engineChanged = e != _engine;
    if (!engineChanged && !_showZCodeRemote) return;
    setState(() {
      _showZCodeRemote = false;
      _engine = e;
      _picked.clear();
    });
    if (engineChanged) {
      widget.onEngineChanged?.call(e);
      if (!isCodex(e)) unawaited(app.ensureModels(e));
    }
  }

  @override
  void dispose() {
    app.removeListener(_onApp);
    _tick?.cancel();
    _restartTimer?.cancel();
    _search.dispose();
    super.dispose();
  }

  /// 拉全部会话的定时任务,取每个会话最早的 next_fire。
  Future<void> _loadCrons() async {
    final list = await app.crons();
    if (!mounted) return;
    final map = <String, String>{};
    for (final c in list) {
      final sid = '${c['session_id']}';
      final iso = '${c['next_fire'] ?? ''}';
      if (iso.isEmpty) continue;
      final cur = map[sid];
      if (cur == null || iso.compareTo(cur) < 0) map[sid] = iso;
    }
    setState(() => _cronNext = map);
  }

  void _onApp() {
    if (!mounted) return;
    if (_picking) {
      final visible = _visibleSessions().map((row) => row['id'].toString()).toSet();
      _picked.retainAll(visible);
    }
    // 重启回执走两段状态机:先等连接断(证明 server 真的在重启),再等重连成功。
    // 只看"是否已连接"会在请求刚发出、WS 还没断的那一帧就误报"已恢复"。
    if (_restartPhase == 1 && !app.linked) {
      _restartPhase = 2;
    } else if (_restartPhase == 2 && app.linked) {
      _restartPhase = 0;
      _restartTimer?.cancel();
      showToast(context, '服务器已重启,连接恢复正常');
    }
    _safeSetState();
  }

  /// 聊天页 initState 里 openSession 会同步 notify,而那时正处在路由
  /// build 阶段,直接 setState 会抛「setState during build」;延到帧后。
  void _safeSetState() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  /// 重启服务器:确认 → 调接口 → 等自动重连 → 回执。失败(如旧版 server 无此接口)如实报错。
  Future<void> _restartServer() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => zDialog(
        title: '重启服务器',
        icon: Icons.restart_alt_rounded,
        accent: ZT.rose,
        content: const Text(
          '服务器会中断约 5~10 秒(正在回复的回合会被打断),之后自动恢复。\n\n确定现在重启?',
          style: TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx, false)),
          dialogAction('重启', primary: true, color: ZT.rose, onPressed: () => Navigator.pop(ctx, true)),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await app.restartServer();
    } on Object catch (e) {
      if (mounted) showToast(context, '重启请求没发出去:$e');
      return;
    }
    if (!mounted) return;
    _restartPhase = 1;
    showToast(context, '服务器重启中,连上后会自动恢复…');
    // 兜底:若 30 秒内没走完两段(请求没生效/网络异常),清状态免得下次误报
    _restartTimer?.cancel();
    _restartTimer = Timer(const Duration(seconds: 30), () {
      if (mounted && _restartPhase != 0) setState(() => _restartPhase = 0);
    });
  }

  // ---------------------------------------------------------------- actions

  Future<void> _openChat(Map<String, dynamic> session) async {
    final id = '${session['id']}';
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ChatPage(app: app, sessionId: id),
    ));
    unawaited(app.refreshSessions());
    unawaited(_loadCrons());
  }

  Future<void> _newSession() async {
    final created = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _NewSessionDialog(app: app, engine: _engine),
    );
    if (created == null || !mounted) return;
    final id = '${created['id']}';
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ChatPage(app: app, sessionId: id),
    ));
    unawaited(app.refreshSessions());
  }

  Future<void> _rename(Map<String, dynamic> session) async {
    final controller = TextEditingController(text: '${session['title'] ?? ''}');
    final title = await showDialog<String>(
      context: context,
      builder: (ctx) => zDialog(
        title: '重命名',
        icon: Icons.edit_rounded,
        content: TextField(controller: controller, autofocus: true),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx)),
          dialogAction('确定', primary: true,
              onPressed: () => Navigator.pop(ctx, controller.text.trim())),
        ],
      ),
    );
    if (title == null || title.isEmpty) return;
    try {
      await app.patchSession('${session['id']}', title: title);
    } on Object catch (e) {
      _toast('重命名失败: $e');
    }
  }

  Future<void> _moveToProject(Map<String, dynamic> session) async {
    final cwd = await _pickProjectCwd();
    if (cwd == null || cwd.isEmpty) return;
    try {
      await app.patchSession('${session['id']}', cwd: cwd);
      _toast('已移动到项目');
    } on Object catch (e) {
      _toast('移动失败: $e');
    }
  }

  /// 项目选择弹层:总目录下的项目文件夹列表,可现场新建,也可自定义路径。返回 cwd。
  Future<String?> _pickProjectCwd() async {
    final pro = await app.projects();
    if (!mounted) return null;
    return showDialog<String>(
      context: context,
      builder: (ctx) => _ProjectPickerDialog(app: app, root: pro.root, names: pro.names),
    );
  }

  Future<void> _editTags(Map<String, dynamic> session) async {
    final current = tagsOf(session);
    final controller = TextEditingController(text: current.join(', '));
    final raw = await showDialog<String>(
      context: context,
      builder: (ctx) => zDialog(
        title: '添加标签',
        icon: Icons.sell_rounded,
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: '用逗号分隔,如 Flutter, 重要'),
        ),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx)),
          dialogAction('确定', primary: true,
              onPressed: () => Navigator.pop(ctx, controller.text)),
        ],
      ),
    );
    if (raw == null) return;
    final tags = raw.split(',').map((t) => t.trim()).where((t) => t.isNotEmpty).toList();
    try {
      await app.patchSession('${session['id']}', tags: tags);
    } on Object catch (e) {
      _toast('标签保存失败: $e');
    }
  }

  Future<void> _fork(Map<String, dynamic> session) async {
    _toast('正在复制「${session['title']}」…');
    try {
      final copy = await app.forkSession('${session['id']}');
      if (!mounted) return;
      showToast(
        context,
        '已创建副本「${copy['title'] ?? ''}」',
        actionLabel: '打开',
        onAction: () {
          Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => ChatPage(app: app, sessionId: '${copy['id']}'),
          ));
        },
      );
    } on Object catch (e) {
      _toast('复制失败: $e');
    }
  }

  Future<void> _export(Map<String, dynamic> session) async {
    final id = '${session['id']}';
    final title = '${session['title'] ?? '会话'}';
    await showModalBottomSheet(
      context: context,
      backgroundColor: ZT.surface,
      isScrollControlled: true,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => SafeArea(
        child: FutureBuilder<({String filename, String markdown})?>(
          future: app.exportSession(id),
          builder: (ctx, snap) {
            final out = snap.data;
            return Container(
              constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.65),
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                sheetHandle(),
                const SizedBox(height: 10),
                Row(children: [
                  Icon(Icons.ios_share_rounded, size: 18, color: ZT.aqua),
                  const SizedBox(width: 8),
                  Expanded(child: Text('导出 · $title', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
                  if (out != null)
                    IconButton(
                      tooltip: '复制全文',
                      icon: const Icon(Icons.content_copy_rounded, size: 18),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: out.markdown));
                        showToast(ctx, '已复制到剪贴板');
                      },
                    ),
                  IconButton(
                    tooltip: '关闭',
                    icon: Icon(Icons.close_rounded, size: 18, color: ZT.inkSoft),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ]),
                const SizedBox(height: 8),
                Flexible(
                  child: out == null
                      ? Text('导出失败,请稍后再试。', style: TextStyle(fontSize: 12, color: ZT.inkSoft))
                      : SingleChildScrollView(
                          child: SelectableText(
                            out.markdown,
                            style: TextStyle(fontSize: 12, height: 1.5, fontFamily: ZT.mono, color: ZT.inkSoft),
                          ),
                        ),
                ),
              ]),
            );
          },
        ),
      ),
    );
  }

  Future<void> _delete(Map<String, dynamic> session) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => zDialog(
        title: '删除会话?',
        icon: Icons.delete_outline_rounded,
        accent: ZT.rose,
        content: Text("'${session['title'] ?? ''}' 及其全部历史将被删除,此操作不可撤销。",
            style: const TextStyle(fontSize: 13, height: 1.5)),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx, false)),
          dialogAction('删除', primary: true, color: ZT.rose, onPressed: () => Navigator.pop(ctx, true)),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await app.deleteSession('${session['id']}');
    } on Object catch (e) {
      _toast('删除失败: $e');
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    showToast(context, msg);
  }

  // ---------------------------------------------------------------- helpers

  List<Map<String, dynamic>> _visibleSessions() {
    // 置顶优先,不能只按时间排(会把服务端 is_pinned 顺序冲掉,置顶等于没置)
    final sorted = sortSessions(app.sessions, byCreated: _sort == _kSortCreated);
    return filterSessions(sorted, filter: _filter, query: _query, project: _project, engine: _engine);
  }

  String _previewOf(Map<String, dynamic> s) {
    final v = s['last_preview'] ?? s['last_message'] ?? '';
    return '$v'.trim();
  }

  String _timeLabel(Map<String, dynamic> s) {
    final raw = '${s['updated_at'] ?? s['created_at'] ?? ''}';
    final t = DateTime.tryParse(raw);
    if (t == null) return '';
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return '刚刚';
    if (d.inHours < 1) return '${d.inMinutes} 分钟前';
    if (d.inDays < 1) return '${d.inHours} 小时前';
    if (d.inDays < 30) return '${d.inDays} 天前';
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
  }

  // ---------------------------------------------------------------- 批量管理

  AppBar _normalAppBar() {
    return AppBar(
      leading: Builder(
        builder: (ctx) => IconButton(
          tooltip: '菜单',
          icon: const Icon(Icons.menu_rounded, size: 22),
          onPressed: () => Scaffold.of(ctx).openDrawer(),
        ),
      ),
      // 标题去胶囊:裸图标+文字+下拉箭头(胶囊壳与贴纸主题的圆角硬阴影语言
      // 不符,且占掉一半标题宽度);点击仍进项目切换
      title: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _pickProject,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Flexible(
            child: Text(_projectTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: ZT.ink)),
          ),
          Icon(Icons.keyboard_arrow_down_rounded, size: 20, color: ZT.inkSoft),
        ]),
      ),
      actions: [
        IconButton(
          tooltip: '批量管理',
          icon: const Icon(Icons.checklist_rounded, size: 21),
          onPressed: () => _enterPicking(),
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  AppBar _pickingAppBar() {
    final all = _visibleSessions();
    final allPicked = all.isNotEmpty && all.every((row) => _picked.contains(row['id'].toString()));
    return AppBar(
      leading: IconButton(
        tooltip: '退出批量管理',
        icon: const Icon(Icons.close_rounded, size: 22),
        onPressed: _exitPicking,
      ),
      title: Text('已选 ${_picked.length} / ${all.length}',
          style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: ZT.ink)),
      actions: [
        IconButton(
          tooltip: allPicked ? '取消全选' : '全选',
          icon: Icon(allPicked ? Icons.deselect_rounded : Icons.select_all_rounded, size: 21),
          onPressed: _pickAll,
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  void _enterPicking([String? firstId]) {
    setState(() {
      _picking = true;
      if (firstId != null) _picked.add(firstId);
    });
  }

  void _exitPicking() => setState(() {
        _picking = false;
        _picked.clear();
      });

  void _togglePick(String id) => setState(() {
        if (!_picked.remove(id)) _picked.add(id);
      });

  void _pickAll() => setState(() {
        final all = _visibleSessions().map((s) => '${s['id']}').toSet();
        if (all.isNotEmpty && _picked.containsAll(all)) {
          _picked.clear();
        } else {
          _picked
            ..clear()
            ..addAll(all);
        }
      });

  /// 批量置顶/归档:目标态按已选项推断(全已置顶=取消置顶,否则置顶;归档同理)。
  Future<void> _batchPatch({bool? isPinned, bool? archived}) async {
    final ids = _picked.toList();
    if (ids.isEmpty) return;
    var failed = 0;
    for (final id in ids) {
      try {
        await app.patchSession(id, isPinned: isPinned, archived: archived);
      } on Object {
        failed++;
      }
    }
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _picked.clear());
    });
    showToast(context, failed == 0 ? '已更新 ${ids.length} 个会话' : '$failed 个失败,其余已更新');
  }

  Future<void> _batchDelete() async {
    final ids = _picked.toList();
    if (ids.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => zDialog(
        title: '删除 ${ids.length} 个会话',
        icon: Icons.delete_outline_rounded,
        accent: ZT.rose,
        content: const Text('将连同全部聊天记录删除,不可恢复。',
            style: TextStyle(fontSize: 13, height: 1.5)),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx, false)),
          // 删除按钮保持 TextButton:widget 测试按 TextButton 类型定位它。
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('删除', style: TextStyle(color: ZT.rose, fontWeight: FontWeight.w600))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    late final ({int deleted, List<String> missing}) result;
    try {
      result = await app.deleteSessions(ids);
    } on Object catch (e) {
      if (mounted) showToast(context, '批量删除失败: $e');
      return;
    }
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _picked.clear());
    });
    showToast(context, result.missing.isEmpty
        ? '已删除 ${result.deleted} 个会话'
        : '已删除 ${result.deleted} 个，另有 ${result.missing.length} 个已不存在');
  }

  /// 批量操作条:置顶/归档的目标态按已选项推断,全空时按钮禁用。
  Widget _batchBar() {
    final pickedRows =
        app.sessions.where((s) => _picked.contains('${s['id']}')).toList();
    bool flagOf(Map<String, dynamic> s, String key) =>
        (s[key] ?? 0) == 1 || s[key] == true;
    final allPinned = pickedRows.isNotEmpty && pickedRows.every((s) => flagOf(s, 'is_pinned'));
    final allArchived = pickedRows.isNotEmpty && pickedRows.every((s) => flagOf(s, 'archived'));
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 8),
      child: Row(children: [
        _batchBtn(allPinned ? '取消置顶' : '置顶', Icons.push_pin_rounded,
            () => _batchPatch(isPinned: !allPinned)),
        const SizedBox(width: 8),
        _batchBtn(allArchived ? '取消归档' : '归档', Icons.archive_outlined,
            () => _batchPatch(archived: !allArchived)),
        const SizedBox(width: 8),
        _batchBtn('删除', Icons.delete_outline_rounded, _batchDelete, danger: true),
      ]),
    );
  }

  Widget _batchBtn(String label, IconData icon, VoidCallback onTap, {bool danger = false}) {
    final enabled = _picked.isNotEmpty;
    return Expanded(
      child: Opacity(
        opacity: enabled ? 1 : 0.45,
        child: InkWell(
          borderRadius: BorderRadius.circular(ZT.radius),
          onTap: enabled ? onTap : null,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 9),
            decoration: ShapeDecoration(
              color: ZT.surface,
              shape: StadiumBorder(
                  side: ZT.inkSide(w: 1.2, color: danger ? ZT.rose : ZT.edge)),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(icon, size: 15, color: danger ? ZT.rose : ZT.inkSoft),
              const SizedBox(width: 5),
              Text(label,
                  style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: danger ? ZT.rose : ZT.ink)),
            ]),
          ),
        ),
      ),
    );
  }

  /// 项目过滤的显示名:哨兵「未分类」、空 =「全部会话」,其余显示项目名。
  String get _projectTitle => switch (_project) {
        kUncategorizedProject => '未分类',
        null => '全部会话',
        _ => _project!,
      };

  // ---------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    if (_showZCodeRemote) {
      return Scaffold(
        backgroundColor: ZT.bg,
        appBar: AppBar(
          title: const Text('会话'),
          automaticallyImplyLeading: false,
        ),
        body: Column(children: [
          _engineTabs(),
          const Expanded(child: ZCodeRemotePanel()),
        ]),
      );
    }
    final sessions = _visibleSessions();
    return Scaffold(
      backgroundColor: ZT.bg,
      appBar: _picking ? _pickingAppBar() : _normalAppBar(),
      drawer: Drawer(
        width: (MediaQuery.of(context).size.width * 0.8).clamp(280.0, 340.0),
        backgroundColor: ZT.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.horizontal(right: Radius.circular(24)),
        ),
        child: SafeArea(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
              child: Row(children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: ZT.primary,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Icon(Icons.terminal_rounded, size: 22, color: Colors.white),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('Remote',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: ZT.ink)),
                    const SizedBox(height: 2),
                    Text('远程指挥 · 三引擎',
                        style: TextStyle(fontSize: 12, color: ZT.inkSoft)),
                  ]),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
              child: Container(height: 1, color: ZT.primaryBorder),
            ),
            Expanded(
              child: ListView(padding: const EdgeInsets.fromLTRB(12, 8, 12, 12), children: [
                _drawerRow(Icons.chat_bubble_outline_rounded, '全部会话', ZT.primaryText,
                    selected: _filter == SessionFilter.all && _project == null, onTap: () {
                  Navigator.pop(context);
                  setState(() {
                    _filter = SessionFilter.all;
                    _project = null;
                  });
                }),
                _drawerRow(Icons.schedule_rounded, '定时任务', ZT.inkSoft, onTap: () {
                  Navigator.pop(context);
                  showModalBottomSheet(
                    context: context,
                    backgroundColor: ZT.surfaceRaised,
                    isScrollControlled: true,
                    shape: RoundedRectangleBorder(
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
                      side: BorderSide(color: ZT.edge, width: 1),
                    ),
                    builder: (_) => AllCronsSheet(app: app),
                  ).then((_) => _loadCrons());
                }),
                _drawerRow(Icons.pie_chart_outline_rounded, '用量信息', ZT.inkSoft, onTap: () {
                  Navigator.pop(context);
                  Navigator.push(context, MaterialPageRoute(builder: (_) => UsagePage(app: app, engine: _engine)));
                }),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                  child: Divider(height: 1, color: ZT.line),
                ),
                _drawerRow(Icons.bug_report_outlined, '诊断日志', ZT.aquaText,
                    subtitle: '卡死/白屏时点这里复制', onTap: () {
                  Navigator.pop(context);
                  showDiagnosticLogDialog(context);
                }),
                _drawerRow(Icons.restart_alt_rounded, '重启服务器', ZT.roseText,
                    subtitle: '服务器卡住/改了配置时用,约 10 秒恢复', onTap: () {
                  Navigator.pop(context);
                  _restartServer();
                }),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Divider(height: 1, color: ZT.line),
                const SizedBox(height: 12),
                Text('关于 Remote',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: ZT.inkSoft)),
                const SizedBox(height: 4),
                FutureBuilder<PackageInfo>(
                  future: PackageInfo.fromPlatform(),
                  builder: (context, snap) => Text(
                    'v${snap.data?.version ?? '…'} (build ${snap.data?.buildNumber ?? '…'})',
                    style: TextStyle(fontSize: 12, color: ZT.inkFaint),
                  ),
                ),
              ]),
            ),
          ]),
        ),
      ),
      floatingActionButton: _picking ? null : FloatingActionButton.extended(
        backgroundColor: ZT.primary,
        foregroundColor: ZT.onInk,
        elevation: 2,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        onPressed: _newSession,
        icon: const Icon(Icons.add_rounded, size: 22),
        label: const Text('新建会话'),
      ),
      body: Column(children: [
        if (!app.linked) _linkStrip(),
        // 批量管理模式:搜索/筛选让位给批量操作条(不再额外包 ZDotBg,AppShell 已有)
        if (_picking) _batchBar() else ...[
        _engineTabs(),
        if (!isCodex(_engine) &&
            app.modelsLoadedFor(_engine) &&
            !app.modelsAvailableFor(_engine))
          _engineUnavailableStrip(),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
          child: SizedBox(
            height: 48,
            child: TextField(
            controller: _search,
            onChanged: (v) => setState(() => _query = v),
            style: TextStyle(fontSize: 14, color: ZT.ink),
            decoration: InputDecoration(
              hintText: '搜索会话、项目或任务…',
              fillColor: ZT.surface,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(ZT.radiusSearch),
                borderSide: BorderSide(width: 1, color: ZT.edge),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(ZT.radiusSearch),
                borderSide: BorderSide(width: 1, color: ZT.edge),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(ZT.radiusSearch),
                borderSide: BorderSide(width: 1.5, color: ZT.primary),
              ),
              prefixIcon: Icon(Icons.search_rounded, size: 21, color: ZT.inkSoft),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () {
                        _search.clear();
                        setState(() => _query = '');
                      },
                    ),
            ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              _chip('全部', SessionFilter.all),
              const SizedBox(width: 8),
              _chip('置顶', SessionFilter.pinned),
              const SizedBox(width: 8),
              _chip('归档', SessionFilter.archived),
              const SizedBox(width: 8),
              const SizedBox(width: 6),
              InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: _showSortSheet,
                child: Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  alignment: Alignment.center,
                  decoration: ShapeDecoration(
                    color: _sort != _kSortUpdated ? ZT.primaryTint : Colors.transparent,
                    shape: StadiumBorder(
                        side: BorderSide(
                            width: 1,
                            color: _sort != _kSortUpdated ? ZT.primaryBorder : ZT.edge)),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.swap_vert_rounded,
                        size: 15,
                        color: _sort != _kSortUpdated ? ZT.primaryText : ZT.inkSoft),
                    const SizedBox(width: 4),
                    Text('排序',
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: _sort != _kSortUpdated ? ZT.primaryText : ZT.inkSoft)),
                  ]),
                ),
              ),
            ]),
          ),
        ),
        ],
        Expanded(
          child: RefreshIndicator(
            color: ZT.primary,
            backgroundColor: ZT.surface,
            onRefresh: () async {
              final r = await app.refreshSessions();
              if (!mounted) return;
              final mine = app.sessions.where((s) => engineOf(s) == _engine).length;
              // ignore: use_build_context_synchronously —— 上面已按 State.mounted 守卫
              showToast(context, r.ok ? '已刷新 · $mine 个 ${engineLabel(_engine)} 会话' : '刷新失败:${r.error ?? '未知原因'}');
            },
            child: sessions.isEmpty
                ? (app.sessionsLoaded
                    ? ListView(children: [
                        SizedBox(
                          height: MediaQuery.of(context).size.height * 0.55,
                          child: Center(
                            child: Column(mainAxisSize: MainAxisSize.min, children: [
                              Icon(Icons.chat_bubble_outline_rounded, size: 40, color: ZT.inkFaint),
                              const SizedBox(height: 12),
                              Text(
                                  !app.linked
                                      ? '等待连接…'
                                      : (_filter == SessionFilter.all && _query.isEmpty && _project == null
                                          ? '还没有 ${engineLabel(_engine)} 会话,点右下角新建'
                                          : '这里空空如也'),
                                  style: TextStyle(fontSize: 13, color: ZT.inkFaint)),
                            ]),
                          ),
                        ),
                      ])
                    : ListView(children: [
                        SizedBox(
                          height: MediaQuery.of(context).size.height * 0.55,
                          child: Center(
                              child: CircularProgressIndicator(strokeWidth: 2, color: ZT.primary)),
                        ),
                      ]))
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 88),
                    itemCount: sessions.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 12),
                    itemBuilder: (context, i) => _sessionCard(sessions[i]),
                  ),
          ),
        ),
      ]),
    );
  }

  /// 三个服务端引擎，以及不进入服务端引擎路由的 ZCode 官方远控。
  Widget _engineTabs() {
    Widget seg(String label, {required bool selected, required VoidCallback onTap}) {
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Container(
            height: 44,
            alignment: Alignment.center,
            decoration: ShapeDecoration(
              color: selected ? ZT.primaryTint : Colors.transparent,
              shape: StadiumBorder(
                side: BorderSide(
                    width: selected ? 1.2 : 1,
                    color: selected ? ZT.primary : Colors.transparent),
              ),
            ),
            child: Text(label,
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? ZT.primaryText : ZT.inkSoft)),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: ShapeDecoration(
          color: ZT.surface,
          shape: StadiumBorder(side: BorderSide(width: 1, color: ZT.edge)),
        ),
        child: Row(children: [
          for (final engine in kEngines)
            seg(engineLabel(engine),
                selected: !_showZCodeRemote && _engine == engine,
                onTap: () => _setEngine(engine)),
          seg('ZCode',
              selected: _showZCodeRemote,
              onTap: () {
                if (_showZCodeRemote) return;
                setState(() => _showZCodeRemote = true);
              }),
        ]),
      ),
    );
  }

  /// OpenCode 不可用横条:服务端给的原因原样显示(CLI 缺失/未登录等),
  /// 不装作只是「没有会话」。
  Widget _engineUnavailableStrip() {
    final error = app.modelsErrorFor(_engine);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: ZStatus.of(ZStatusState.failed, dark: ZT.isDark).bg,
          borderRadius: BorderRadius.circular(ZT.radius),
          border: Border.all(width: 1, color: ZT.rose.withValues(alpha: 0.35)),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(Icons.error_outline_rounded, size: 15, color: ZT.roseText),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
                error ?? '${engineLabel(_engine)} 暂不可用，请检查电脑端安装与登录。',
                style: TextStyle(fontSize: 12, height: 1.45, color: ZT.roseText)),
          ),
        ]),
      ),
    );
  }

  Widget _chip(String label, SessionFilter f) {
    final selected = _filter == f && (f != SessionFilter.project || _project != null);
    return InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: () {
          if (f == SessionFilter.project) {
            _pickProject();
            return;
          }
          setState(() {
            _filter = f;
            _project = null;
          });
        },
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: ShapeDecoration(
            color: selected ? ZT.primaryTint : Colors.transparent,
            shape: StadiumBorder(
              side: BorderSide(width: 1, color: selected ? ZT.primaryBorder : ZT.edge),
            ),
          ),
          child: Text(label,
              style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: selected ? ZT.primaryText : ZT.inkSoft)),
        ),
      );
  }

  /// 排序方式选择:自家风格底部弹层(把手+墨线圆角+柠黄选中),替代 Material 灰底菜单。
  Future<void> _showSortSheet() async {
    final v = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: ZT.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: ZT.inkSide(w: 1),
      ),
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          sheetHandle(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
            child: Row(children: [
              Icon(Icons.swap_vert_rounded, size: 18, color: ZT.primary),
              const SizedBox(width: 8),
              const Expanded(
                  child: Text('排序', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
              IconButton(
                tooltip: '关闭',
                icon: Icon(Icons.close_rounded, size: 18, color: ZT.inkSoft),
                onPressed: () => Navigator.pop(ctx),
              ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
            child: Column(children: [
              for (final (value, label, icon) in [
                (_kSortUpdated, '最近更新', Icons.schedule_rounded),
                (_kSortCreated, '最近创建', Icons.event_rounded),
              ])
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () => Navigator.pop(ctx, value),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                      decoration: ShapeDecoration(
                        color: _sort == value ? ZT.lemon.withValues(alpha: 0.55) : ZT.bg,
                        shape: StadiumBorder(
                            side: ZT.inkSide(w: _sort == value ? 1.6 : 1.2)),
                      ),
                      child: Row(children: [
                        Icon(icon, size: 16, color: _sort == value ? ZT.ink : ZT.inkSoft),
                        const SizedBox(width: 8),
                        Text(label,
                            style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: _sort == value ? ZT.ink : ZT.inkSoft)),
                        const Spacer(),
                        if (_sort == value)
                          Icon(Icons.check_rounded, size: 17, color: ZT.primaryText),
                      ]),
                    ),
                  ),
                ),
            ]),
          ),
        ]),
      ),
    );
    if (v != null && v != _sort) setState(() => _sort = v);
  }

  Future<void> _pickProject() async {
    final projects = <String>{};
    for (final s in app.sessions) {
      if (engineOf(s) != _engine) continue; // 只列当前引擎有会话的项目
      final p = '${s['project'] ?? ''}';
      final arch = s['archived'];
      if (p.isNotEmpty && !(arch == 1 || arch == true)) projects.add(p);
    }
    // 总目录来自 server /api/projects;拿不到就不显示路径副标题,弹层照常可用
    String root = '';
    try {
      root = (await app.projects()).root;
    } on Object {
      root = '';
    }
    if (!mounted) return;
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => zDialog(
        title: '切换项目',
        icon: Icons.folder_open_rounded,
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          InkWell(
            onTap: () => Navigator.pop(ctx, _kAllProjects),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('全部会话',
                  style: TextStyle(
                      fontSize: 13.5, fontWeight: FontWeight.w600, color: ZT.primaryText)),
            ),
          ),
          const Divider(height: 14),
          if (projects.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text('还没有项目,在下面新建一个',
                  style: TextStyle(fontSize: 12.5, color: ZT.inkFaint)),
            ),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 260),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final p in projects.toList()..sort)
                    InkWell(
                      onTap: () => Navigator.pop(ctx, p),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 9),
                        child: Row(children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(p, style: const TextStyle(fontSize: 13.5)),
                                // 项目在电脑上的实际位置(总目录+项目名),供用户核对会话 cwd
                                if (root.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 1),
                                    child: Text(joinProjectCwd(root, p),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                                  ),
                              ],
                            ),
                          ),
                          // ⋮ 只开菜单,不触发选中(内层 InkWell 吃掉点击)
                          InkWell(
                            borderRadius: BorderRadius.circular(99),
                            onTap: () => Navigator.pop(ctx, _kMenuPrefix + p),
                            child: Padding(
                              padding: const EdgeInsets.all(4),
                              child: Icon(Icons.more_vert_rounded, size: 17, color: ZT.inkSoft),
                            ),
                          ),
                        ]),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const Divider(height: 16),
          BigButton(
            label: '＋ 新建项目',
            icon: Icons.create_new_folder_outlined,
            expand: true,
            onPressed: () => Navigator.pop(ctx, _kNewProject),
          ),
        ]),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx)),
        ],
      ),
    );
    if (!mounted || picked == null) return; // 点外部关闭 = 维持现状
    if (picked == _kAllProjects) {
      setState(() {
        _project = null;
        _filter = SessionFilter.all;
      });
      return;
    }
    if (picked.startsWith(_kMenuPrefix)) {
      await _projectMenu(picked.substring(_kMenuPrefix.length));
      return;
    }
    if (picked == _kNewProject) {
      final name = await _promptNewProjectName();
      if (name == null || !mounted) return;
      try {
        await app.createProject(name);
      } on Object catch (e) {
        if (!mounted) return;
        showToast(context, '新建失败: $e');
        return;
      }
      // 新项目还没有会话,筛选选中它 = 空列表占位,建会话即入列
      setState(() {
        _project = name;
        _filter = SessionFilter.project;
      });
      return;
    }
    setState(() {
      _project = picked; // 剩余分支 picked 必为具体项目名
      _filter = SessionFilter.project;
    });
  }

  /// 新建项目名输入框;zDialog 统一风格。返回 null = 取消/空名。
  Future<String?> _promptNewProjectName() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => zDialog(
        title: '新建项目',
        icon: Icons.create_new_folder_outlined,
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '项目名,如 商城后端'),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx)),
          dialogAction('创建', primary: true, onPressed: () => Navigator.pop(ctx, ctrl.text.trim())),
        ],
      ),
    );
    ctrl.dispose();
    return (name == null || name.isEmpty) ? null : name;
  }

  /// 项目行 ⋮ 菜单:重命名 / 删除(级联删会话)。
  Future<void> _projectMenu(String name) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: ZT.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          sheetHandle(),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 10, 18, 2),
            child: Row(children: [
              Icon(Icons.folder_open_rounded, size: 18, color: ZT.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(name,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              ),
              IconButton(
                tooltip: '关闭',
                icon: Icon(Icons.close_rounded, size: 18, color: ZT.inkSoft),
                onPressed: () => Navigator.pop(ctx),
              ),
            ]),
          ),
          ListTile(
            leading: Icon(Icons.edit_outlined, size: 19, color: ZT.inkSoft),
            title: const Text('重命名', style: TextStyle(fontSize: 14)),
            onTap: () => Navigator.pop(ctx, 'rename'),
          ),
          ListTile(
            leading: Icon(Icons.delete_outline_rounded, size: 19, color: ZT.rose),
            title: Text('删除项目(连同其下会话)', style: TextStyle(fontSize: 14, color: ZT.rose)),
            onTap: () => Navigator.pop(ctx, 'delete'),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'rename') await _renameProjectFlow(name);
    if (action == 'delete') await _deleteProjectFlow(name);
  }

  /// 重命名项目:文件夹改名 + 其下会话 cwd 迁移(server 完成);当前筛选跟随新名。
  Future<void> _renameProjectFlow(String oldName) async {
    final ctrl = TextEditingController(text: oldName);
    ctrl.selection = TextSelection.fromPosition(TextPosition(offset: oldName.length));
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => zDialog(
        title: '重命名项目',
        icon: Icons.edit_outlined,
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '新的项目名'),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx)),
          dialogAction('重命名', primary: true, onPressed: () => Navigator.pop(ctx, ctrl.text.trim())),
        ],
      ),
    );
    ctrl.dispose();
    if (newName == null || newName.isEmpty || newName == oldName || !mounted) return;
    try {
      await app.renameProject(oldName, newName);
    } on Object catch (e) {
      if (!mounted) return;
      showToast(context, '重命名失败: $e');
      return;
    }
    unawaited(app.refreshSessions());
    if (!mounted) return;
    showToast(context, '已重命名为「$newName」');
    if (_project == oldName) setState(() => _project = newName);
  }

  /// 删除项目:递归删文件夹(含文件)+ 级联删其下会话;当前筛选若是它则回「全部」。
  Future<void> _deleteProjectFlow(String name) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => zDialog(
        title: '删除项目',
        icon: Icons.delete_forever_outlined,
        accent: ZT.rose,
        content: Text('将删除项目「$name」的文件夹(含其中文件)及其下全部会话,不可恢复!',
            style: TextStyle(fontSize: 13, height: 1.5, color: ZT.ink)),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx, false)),
          dialogAction('删除', color: ZT.rose, primary: true, onPressed: () => Navigator.pop(ctx, true)),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await app.deleteProject(name);
    } on Object catch (e) {
      if (!mounted) return;
      showToast(context, '删除失败: $e');
      return;
    }
    unawaited(app.refreshSessions());
    if (!mounted) return;
    showToast(context, '项目已删除');
    if (_project == name) {
      setState(() {
        _project = null;
        _filter = SessionFilter.all;
      });
    }
  }

  Widget _drawerRow(IconData icon, String label, Color iconColor,
      {String? subtitle, bool selected = false, required VoidCallback onTap}) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        height: subtitle == null ? 58 : 64,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: selected ? ZT.primaryTint : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(children: [
          Icon(icon, size: 22, color: iconColor),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: iconColor == ZT.roseText ? ZT.roseText : ZT.ink)),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                ],
              ],
            ),
          ),
          Icon(Icons.chevron_right_rounded, size: 20, color: ZT.inkFaint),
        ]),
      ),
    );
  }

  Widget _linkStrip() {
    return Material(
      color: ZStatus.of(ZStatusState.queued, dark: ZT.isDark).bg,
      child: InkWell(
        onTap: () => app.bootstrap(),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          child: Row(children: [
            PulseDot(color: ZT.rose, animate: true, size: 7),
            const SizedBox(width: 8),
            Expanded(
              child: Text('未连接(${app.linkFailure ?? app.error ?? '连接中'})—— 点此重连',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: ZT.ink)),
            ),
            Icon(Icons.refresh_rounded, size: 16, color: ZT.ink),
          ]),
        ),
      ),
    );
  }

  Widget _sessionCard(Map<String, dynamic> s) {
    final pinned = (s['is_pinned'] ?? 0) == 1 || s['is_pinned'] == true;
    final id = s['id'].toString();
    final selected = _picking && _picked.contains(id);
    final awaiting = s['awaitingApproval'] == true;
    final badge = statusBadgeOf(s);
    // 常规已完成、已结束不重复着色；需处理的状态用文字和色点提示。
    final liveBadge = badge != null &&
        {'running', 'paused', 'failed'}.contains(badge.kind) ? badge : null;
    final preview = _previewOf(s);
    final rawModel = (s['model'] ?? '').toString().trim();
    final model = rawModel.isEmpty || rawModel == 'default' ? '默认模型' : rawModel;
    final mode = normalizePermissionMode(s['permissionMode'] ?? s['permission_mode']);
    final modeLabel = permissionModeLabel(mode, engine: engineOf(s));
    final project = (s['project'] ?? '').toString().trim();
    final cronIso = _cronNext[id];
    final meta = [if (project.isNotEmpty) project, model].join(' · ');
    final radius = BorderRadius.circular(16);
    return Material(
      color: selected ? ZT.primaryTint : ZT.surface,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: BorderSide(color: selected ? ZT.primaryBorder : ZT.edge),
      ),
      child: InkWell(
        borderRadius: radius,
        onTap: () => _picking ? _togglePick(id) : _openChat(s),
        onLongPress: _picking ? null : () => _enterPicking(id),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 3, 10, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              if (_picking) ...[
                Icon(selected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                    size: 19, color: selected ? ZT.primary : ZT.inkSoft),
                const SizedBox(width: 8),
              ] else if (pinned) ...[
                Icon(Icons.push_pin_rounded, size: 13, color: ZT.inkSoft),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text('${s['title'] ?? '未命名会话'}',
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ZT.ink)),
              ),
              const SizedBox(width: 8),
              Text(_timeLabel(s),
                  style: TextStyle(fontSize: 11, color: ZT.inkSoft)),
              if (!_picking)
                IconButton(
                  tooltip: '会话操作',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 42, minHeight: 44),
                  icon: Icon(Icons.more_vert_rounded, size: 18, color: ZT.inkSoft),
                  onPressed: () => _sessionMenu(s),
                )
              else
                const SizedBox(height: 37),
            ]),
            Row(children: [
              Expanded(
                child: Text(meta, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: ZT.inkSoft)),
              ),
              const SizedBox(width: 8),
              Text(modeLabel, maxLines: 1,
                  style: TextStyle(fontSize: 11,
                      fontWeight: mode == 'default' ? FontWeight.w400 : FontWeight.w700,
                      color: mode == 'default' ? ZT.inkSoft : ZT.lemonText)),
            ]),
            if (awaiting || liveBadge != null || cronIso != null || preview.isNotEmpty) ...[
              const SizedBox(height: 7),
              Row(children: [
                if (awaiting)
                  _pill('待确认', 'paused', maxWidth: 80)
                else if (liveBadge != null)
                  _pill(liveBadge.label, liveBadge.kind, maxWidth: 80)
                else if (cronIso != null)
                  Tooltip(message: cronNextLabel(cronIso, DateTime.now()),
                      child: _pill(_cronCountdown(cronIso), 'cron', maxWidth: 88)),
                if (preview.isNotEmpty) ...[
                  if (awaiting || liveBadge != null || cronIso != null) const SizedBox(width: 8),
                  Expanded(child: Text(preview, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: ZT.inkSoft))),
                ],
              ]),
            ],
          ]),
        ),
      ),
    );
  }

  /// 卡片上的紧凑倒计时;完整「时刻 · 倒计时」放 Tooltip。
  String _cronCountdown(String iso) {
    final t = DateTime.tryParse(iso)?.toLocal();
    if (t == null) return '定时';
    final d = t.difference(DateTime.now());
    return d.isNegative ? '待触发' : formatCountdown(d);
  }

  Widget _pill(String label, String kind, {double? maxWidth}) {
    // 柑橘工坊:状态 = 色点 + 状态色文字;模型/项目 = 中性纯文字,不做药丸底。
    final statusColor = switch (kind) {
      'running' => ZStatus.of(ZStatusState.running, dark: ZT.isDark).fg,
      'done' => ZStatus.of(ZStatusState.done, dark: ZT.isDark).fg,
      'paused' || 'local' || 'cron' =>
        ZStatus.of(ZStatusState.queued, dark: ZT.isDark).fg,
      'failed' => ZStatus.of(ZStatusState.failed, dark: ZT.isDark).fg,
      'subagent' => ZT.grapeText,
      _ => ZT.inkSoft,
    };
    const statusKinds = {'running', 'done', 'paused', 'failed', 'ended', 'local', 'cron'};
    final isStatus = statusKinds.contains(kind);
    final text = Text(label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
            fontSize: 12,
            fontWeight: isStatus ? FontWeight.w500 : FontWeight.w400,
            color: isStatus ? statusColor : ZT.inkSoft,
            fontFamily: ZT.sans));
    final Widget row = isStatus
        ? Row(mainAxisSize: MainAxisSize.min, children: [
            Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle)),
            const SizedBox(width: 6),
            Flexible(child: text),
          ])
        : text;
    return maxWidth == null
        ? row
        : ConstrainedBox(constraints: BoxConstraints(maxWidth: maxWidth), child: row);
  }

  Future<void> _sessionMenu(Map<String, dynamic> s) {
    final pinned = (s['is_pinned'] ?? 0) == 1 || s['is_pinned'] == true;
    final archived = (s['archived'] ?? 0) == 1 || s['archived'] == true;
    return showModalBottomSheet(
      context: context,
      backgroundColor: ZT.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          sheetHandle(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
            child: Row(children: [
              Icon(Icons.chat_bubble_outline_rounded, size: 18, color: ZT.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text('${s['title'] ?? '未命名会话'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              ),
              IconButton(
                tooltip: '关闭',
                icon: Icon(Icons.close_rounded, size: 18, color: ZT.inkSoft),
                onPressed: () => Navigator.pop(ctx),
              ),
            ]),
          ),
          for (final item in [
            (Icons.edit_rounded, '重命名', ZT.ink, () => _rename(s)),
            (Icons.push_pin_rounded, pinned ? '取消置顶' : '置顶', ZT.ink, () => app.patchSession('${s['id']}', isPinned: !pinned)),
            (Icons.folder_open_rounded, '移动到项目', ZT.ink, () => _moveToProject(s)),
            (Icons.sell_rounded, '添加标签', ZT.ink, () => _editTags(s)),
            (Icons.copy_rounded, '复制会话', ZT.ink, () => _fork(s)),
            (Icons.ios_share_rounded, '导出', ZT.ink, () => _export(s)),
            (
              archived ? Icons.unarchive_rounded : Icons.archive_rounded,
              archived ? '取消归档' : '归档',
              ZT.ink,
              () => app.patchSession('${s['id']}', archived: !archived)
            ),
            (Icons.delete_outline_rounded, '删除', ZT.rose, () => _delete(s)),
          ])
            ListTile(
              leading: Icon(item.$1, size: 19, color: item.$3),
              title: Text(item.$2, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: item.$3)),
              onTap: () async {
                Navigator.pop(ctx);
                await item.$4();
              },
            ),
          const SizedBox(height: 6),
        ]),
      ),
    );
  }
}

/// 新建会话弹窗:引擎由会话页 Tab 决定,只列该引擎的模型;
/// OpenCode 不可用时显示服务端原因并禁用开始,不建一个注定跑不了的会话。
class _NewSessionDialog extends StatefulWidget {
  final ZApp app;
  final String engine;

  const _NewSessionDialog({required this.app, this.engine = kEngineCodex});

  @override
  State<_NewSessionDialog> createState() => _NewSessionDialogState();
}

class _NewSessionDialogState extends State<_NewSessionDialog> {
  final _title = TextEditingController();
  String _model = 'default';
  String? _cwd; // 选中的项目文件夹;null = 默认(服务器目录)
  String _projectLabel = '默认';

  String get _engine => normalizeEngine(widget.engine);

  @override
  void initState() {
    super.initState();
    widget.app.addListener(_onApp);
    // 只拉本引擎的模型(友好名来自分组接口):Codex 与 OpenCode 两份缓存
    // 严格隔离,这里绝不能串到另一个引擎的列表。不可用时也重拉一次,
    // 拿到服务端最新原因(用户可能刚装好 CLI)。
    unawaited(widget.app.ensureModels(_engine));
    if (widget.app.modelGroupsFor(_engine).isEmpty &&
        widget.app.modelsAvailableFor(_engine)) {
      widget.app.apiGroups(engine: _engine).then((_) {
        if (mounted) setState(() {});
      }, onError: (_) {});
    }
  }

  void _onApp() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    widget.app.removeListener(_onApp);
    _title.dispose();
    super.dispose();
  }

  Future<void> _pickProject() async {
    final pro = await widget.app.projects();
    if (!mounted) return;
    final cwd = await showDialog<String>(
      context: context,
      builder: (ctx) => _ProjectPickerDialog(app: widget.app, root: pro.root, names: pro.names),
    );
    if (cwd == null || !mounted) return;
    setState(() {
      _cwd = cwd;
      final segs = cwd.split(RegExp(r'[\\/]'));
      _projectLabel = segs.isNotEmpty && segs.last.isNotEmpty ? segs.last : cwd;
    });
  }

  Future<void> _create() async {
    try {
      final s = await widget.app.createSession(
        title: _title.text.trim().isEmpty ? null : _title.text.trim(),
        model: _model == 'default' ? null : _model,
        cwd: _cwd,
        engine: _engine,
      );
      if (mounted) Navigator.pop(context, s);
    } on Object catch (e) {
      if (mounted) showToast(context, '创建失败: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final unavailable = widget.app.modelsLoadedFor(_engine) &&
        !widget.app.modelsAvailableFor(_engine);
    final checkingClaude = _engine == kEngineClaude && !widget.app.modelsLoadedFor(_engine);
    final models = ['default', ...widget.app.modelsFor(_engine).where((m) => m != 'default')];
    if (!models.contains(_model)) _model = 'default';
    // 显示友好名(与聊天页的模型弹层同源、同引擎)。
    final labels = <String, String>{};
    for (final g in widget.app.modelGroupsFor(_engine)) {
      for (final m in (g['models'] as List? ?? const [])) {
        if (m is Map) labels['${m['id']}'] = '${m['label'] ?? m['id']}';
      }
    }
    return zDialog(
      title: '新 ${engineLabel(_engine)} 会话',
      icon: Icons.add_rounded,
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        if (unavailable) ...[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: ZStatus.of(ZStatusState.failed, dark: ZT.isDark).bg,
              borderRadius: BorderRadius.circular(ZT.radius),
              border: Border.all(width: 1, color: ZT.rose.withValues(alpha: 0.35)),
            ),
            child: Text(
                widget.app.modelsErrorFor(_engine) ??
                    '${engineLabel(_engine)} 暂不可用，请检查电脑端安装与登录。',
                style: TextStyle(fontSize: 12, height: 1.45, color: ZT.roseText)),
          ),
          const SizedBox(height: 12),
        ],
        TextField(
          controller: _title,
          autofocus: true,
          decoration: const InputDecoration(labelText: '标题(可空)'),
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          initialValue: _model,
          dropdownColor: ZT.surface,
          decoration: const InputDecoration(labelText: '模型'),
          items: [
            for (final m in models)
              DropdownMenuItem(
                  value: m, child: Text(labels[m] ?? m, style: const TextStyle(fontSize: 13))),
          ],
          onChanged: (v) => setState(() => _model = v ?? 'default'),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.folder_open_rounded, size: 19, color: ZT.grape),
          title: Text('项目:$_projectLabel', style: const TextStyle(fontSize: 13.5)),
          subtitle: _cwd == null ? null : Text(_cwd!, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
          trailing: Icon(Icons.chevron_right_rounded, size: 18, color: ZT.inkSoft),
          onTap: _pickProject,
        ),
      ]),
      actions: [
        dialogAction('取消', onPressed: () => Navigator.pop(context)),
        dialogAction('开始', primary: true, onPressed: unavailable || checkingClaude ? null : _create),
      ],
    );
  }
}

/// 项目选择弹层:总目录下的项目文件夹列表 + 现场新建 + 自定义路径。返回 cwd。
class _ProjectPickerDialog extends StatefulWidget {
  final ZApp app;
  final String root;
  final List<String> names;

  const _ProjectPickerDialog({required this.app, required this.root, required this.names});

  @override
  State<_ProjectPickerDialog> createState() => _ProjectPickerDialogState();
}

class _ProjectPickerDialogState extends State<_ProjectPickerDialog> {
  final _name = TextEditingController();
  bool _creating = false;
  bool _custom = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _createNew() async {
    final n = _name.text.trim();
    if (n.isEmpty) return;
    try {
      final cwd = await widget.app.createProject(n);
      if (mounted) Navigator.pop(context, cwd);
    } on Object catch (e) {
      if (mounted) showToast(context, '新建失败: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return zDialog(
      title: '选择项目文件夹',
      icon: Icons.folder_open_rounded,
      content: SizedBox(
        width: 320,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (widget.root.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text('总目录:${widget.root}\n电脑上在这里建子文件夹,就会出现在下面',
                  style: TextStyle(fontSize: 12, color: ZT.inkFaint, height: 1.45)),
            ),
          if (_custom)
            TextField(
              controller: _name,
              autofocus: true,
              decoration: const InputDecoration(hintText: r'完整工作目录,如 D:\work\myapp'),
            )
          else if (_creating)
            TextField(
              controller: _name,
              autofocus: true,
              decoration: const InputDecoration(hintText: '项目名,如 商城后端'),
            )
          else ...[
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: widget.names.isEmpty
                  ? Padding(
                      padding: EdgeInsets.symmetric(vertical: 14),
                      child: Text('总目录下还没有项目文件夹。点下面「新建项目」创建第一个。',
                          style: TextStyle(fontSize: 12, color: ZT.inkFaint, height: 1.5)),
                    )
                  : SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final n in widget.names)
                            ListTile(
                              dense: true,
                              leading: Icon(Icons.folder_rounded, size: 19, color: ZT.lemon),
                              title: Text(n, style: const TextStyle(fontSize: 13.5)),
                              onTap: () => Navigator.pop(context, joinProjectCwd(widget.root, n)),
                            ),
                        ],
                      ),
                    ),
            ),
            ListTile(
              dense: true,
              leading: Icon(Icons.create_new_folder_rounded, size: 19, color: ZT.grape),
              title: const Text('新建项目…', style: TextStyle(fontSize: 13.5)),
              onTap: () => setState(() => _creating = true),
            ),
            ListTile(
              dense: true,
              leading: Icon(Icons.edit_location_alt_outlined, size: 19, color: ZT.inkSoft),
              title: const Text('自定义路径…', style: TextStyle(fontSize: 13.5)),
              onTap: () => setState(() => _custom = true),
            ),
          ],
        ]),
      ),
      actions: [
        dialogAction(
          _creating || _custom ? '返回' : '取消',
          onPressed: () {
            if (_creating || _custom) {
              setState(() {
                _creating = false;
                _custom = false;
              });
            } else {
              Navigator.pop(context);
            }
          },
        ),
        if (_creating)
          dialogAction('创建并选择', primary: true, onPressed: _createNew)
        else if (_custom)
          dialogAction('确定', primary: true,
              onPressed: () => Navigator.pop(context, _name.text.trim())),
      ],
    );
  }
}
