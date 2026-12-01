import 'package:material_ui/material_ui.dart';

import 'chat/chat_page.dart';
import 'chat/chat_state.dart';
import 'chat/chat_widgets.dart';
import 'cloud_client.dart';
import 'palette.dart';
import 'ui/common.dart';
import 'ui/usage_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await themeController.load();
  runApp(const CloudApp());
}

class CloudApp extends StatefulWidget {
  const CloudApp({super.key});
  @override
  State<CloudApp> createState() => _CloudAppState();
}

class _CloudAppState extends State<CloudApp> {
  final client = CloudClient();
  @override
  void initState() {
    super.initState();
    client.addListener(update);
    themeController.addListener(update);
    client.restore();
  }

  void update() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    client.removeListener(update);
    themeController.removeListener(update);
    client.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Codex Flutter',
        debugShowCheckedModeBanner: false,
        theme: buildTheme(lightPalette),
        darkTheme: buildTheme(darkPalette),
        themeMode: themeController.mode,
        home: client.token.isEmpty ? LoginPage(client) : HomePage(client),
      );
}

// ======================================================================== 登录

class LoginPage extends StatefulWidget {
  final CloudClient client;
  const LoginPage(this.client, {super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final address = TextEditingController(), user = TextEditingController(), pass = TextEditingController();
  bool hide = true;
  @override
  void initState() {
    super.initState();
    address.text = widget.client.baseUrl;
  }

  @override
  void dispose() {
    address.dispose();
    user.dispose();
    pass.dispose();
    super.dispose();
  }

  Widget label(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 7),
        child: Text(t, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: muted)),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(26, 48, 26, 30),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Brand(size: 52),
                const SizedBox(width: 12),
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Codex Flutter', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: ink)),
                  Text('手机远程指挥电脑里的 AI 编程助手', style: TextStyle(fontSize: 12, color: muted)),
                ]),
              ]),
              const SizedBox(height: 40),
              Text('移动端的', style: TextStyle(fontSize: 32, height: 1.2, fontWeight: FontWeight.w800, color: ink)),
              Text('AI 编程工作台',
                  style: TextStyle(fontSize: 32, height: 1.2, fontWeight: FontWeight.w800, color: teal, letterSpacing: -0.5)),
              const SizedBox(height: 10),
              Text('发任务 · 看执行 · 审批权限 · 管代码 · 控用量', style: TextStyle(color: muted, fontSize: 13)),
              const SizedBox(height: 34),
              label('服务器地址'),
              TextField(
                controller: address,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(hintText: 'http://192.168.1.2:3005', prefixIcon: Icon(Icons.dns_outlined)),
              ),
              const SizedBox(height: 16),
              label('用户名'),
              TextField(controller: user, decoration: const InputDecoration(prefixIcon: Icon(Icons.person_outline))),
              const SizedBox(height: 16),
              label('密码'),
              TextField(
                controller: pass,
                obscureText: hide,
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.lock_outline),
                  suffixIcon: IconButton(
                    onPressed: () => setState(() => hide = !hide),
                    icon: Icon(hide ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                  ),
                ),
              ),
              if (widget.client.error != null)
                Container(
                  margin: const EdgeInsets.only(top: 14),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: roseBg, borderRadius: BorderRadius.circular(10)),
                  child: Row(children: [
                    Icon(Icons.error_outline_rounded, size: 16, color: rose),
                    const SizedBox(width: 6),
                    Expanded(child: Text(widget.client.error!, style: TextStyle(color: rose, fontSize: 12.5))),
                  ]),
                ),
              const SizedBox(height: 26),
              FilledButton(
                onPressed: widget.client.busy ? null : () => widget.client.login(address.text, user.text, pass.text),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
                child: Text(widget.client.busy ? '连接中…' : '连接工作台',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              ),
              const SizedBox(height: 14),
              Row(children: [
                Icon(Icons.shield_outlined, size: 14, color: faint),
                const SizedBox(width: 5),
                Text('远程连接建议使用 HTTPS', style: TextStyle(color: faint, fontSize: 12)),
              ]),
            ]),
          ),
        ),
      );
}

// ======================================================================== 首页（四栏）

class HomePage extends StatefulWidget {
  final CloudClient client;
  const HomePage(this.client, {super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int tab = 0;

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    final pages = [SessionsTab(c), ProjectsTab(c), UsageTab(c), MeTab(c)];
    return Scaffold(
      body: SafeArea(bottom: false, child: IndexedStack(index: tab, children: pages)),
      bottomNavigationBar: DecoratedBox(
        decoration: BoxDecoration(border: Border(top: BorderSide(color: border))),
        child: NavigationBar(
          selectedIndex: tab,
          onDestinationSelected: (v) => setState(() => tab = v),
          destinations: const [
            NavigationDestination(icon: Icon(Icons.chat_bubble_outline_rounded), selectedIcon: Icon(Icons.chat_bubble_rounded), label: '会话'),
            NavigationDestination(icon: Icon(Icons.folder_outlined), selectedIcon: Icon(Icons.folder_rounded), label: '项目'),
            NavigationDestination(icon: Icon(Icons.bar_chart_rounded), selectedIcon: Icon(Icons.insert_chart_rounded), label: '用量'),
            NavigationDestination(icon: Icon(Icons.person_outline_rounded), selectedIcon: Icon(Icons.person_rounded), label: '我的'),
          ],
        ),
      ),
      floatingActionButton: tab == 0
          ? FloatingActionButton(
              tooltip: '新建会话',
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => NewChatPage(c, null))),
              child: const Icon(Icons.add_rounded, size: 30),
            )
          : null,
    );
  }
}

/// 打开会话：先进页面再加载，失败给提示。
Future<void> openChat(BuildContext context, CloudClient c, String sessionId) async {
  final loading = c.openSession(sessionId);
  Navigator.push(context, MaterialPageRoute(builder: (_) => ChatPage(c)));
  try {
    await loading;
  } catch (e) {
    if (context.mounted) showToast(context, '加载会话失败，请重试：$e');
  }
}

// ------------------------------------------------------------------------ 会话

class SessionsTab extends StatefulWidget {
  final CloudClient client;
  const SessionsTab(this.client, {super.key});
  @override
  State<SessionsTab> createState() => _SessionsTabState();
}

class _SessionsTabState extends State<SessionsTab> {
  String filter = 'all';
  String? project; // projectId
  String search = '';

  CloudClient get c => widget.client;

  Future<void> archivedSessions() async {
    try {
      final result = await c.request('GET', '/api/providers/sessions/archived');
      final rows = (result['sessions'] as List? ?? []).whereType<Map>().toList();
      if (!mounted) return;
      await showModalBottomSheet(
        context: context,
        builder: (ctx) => SafeArea(
          child: ListView(shrinkWrap: true, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text('已归档会话', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink)),
            ),
            if (rows.isEmpty) ListTile(title: Text('暂无归档会话', style: TextStyle(color: muted))),
            for (final row in rows)
              ListTile(
                title: Text((row['sessionTitle'] ?? row['sessionId']).toString(), maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(row['projectDisplayName']?.toString() ?? '', style: TextStyle(color: muted)),
                trailing: TextButton(
                  child: const Text('恢复'),
                  onPressed: () async {
                    await c.manageSession(row['sessionId'].toString(), 'restore');
                    if (ctx.mounted) Navigator.pop(ctx);
                  },
                ),
              ),
          ]),
        ),
      );
    } catch (e) {
      if (mounted) showToast(context, e.toString());
    }
  }

  Future<void> sessionAction(Map<String, dynamic> session, String action) async {
    String? title;
    if (action == 'rename') {
      final controller = TextEditingController(text: session['sessionTitle']?.toString() ?? '');
      title = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('重命名会话'),
          content: TextField(controller: controller, autofocus: true),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, controller.text.trim()), child: const Text('保存')),
          ],
        ),
      );
      if (title == null || title.isEmpty) return;
    }
    if (action == 'delete') {
      if (!mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('永久删除此会话？'),
          content: const Text('会话记录将被删除，此操作无法撤销。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: rose),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    try {
      await c.manageSession(session['sessionId'].toString(), action, title: title, pinned: session['isPinned'] != true);
      if (action == 'fork' && mounted) {
        Navigator.push(context, MaterialPageRoute(builder: (_) => ChatPage(c)));
      }
    } catch (e) {
      if (mounted) showToast(context, e.toString());
    }
  }

  void sessionMenu(Map<String, dynamic> s) => showModalBottomSheet(
        context: context,
        builder: (ctx) {
          Widget item(IconData icon, String text, String action, {bool danger = false}) => ListTile(
                leading: Icon(icon, color: danger ? rose : muted),
                title: Text(text, style: TextStyle(color: danger ? rose : ink)),
                onTap: () {
                  Navigator.pop(ctx);
                  sessionAction(s, action);
                },
              );
          return SafeArea(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              item(s['isPinned'] == true ? Icons.push_pin_outlined : Icons.push_pin_rounded,
                  s['isPinned'] == true ? '取消置顶' : '置顶', 'pin'),
              item(Icons.edit_outlined, '重命名', 'rename'),
              item(Icons.call_split_rounded, '复制为独立会话', 'fork'),
              item(Icons.archive_outlined, '归档', 'archive'),
              item(Icons.delete_outline_rounded, '永久删除', 'delete', danger: true),
            ]),
          );
        },
      );

  List<Map<String, dynamic>> get visible {
    final q = search.trim().toLowerCase();
    final list = c.sessions.where((s) {
      if (s['provider'] != 'codex') return false;
      final id = s['sessionId'].toString();
      if (q.isNotEmpty) {
        final hay = [s['sessionTitle'], s['projectDisplayName'], c.overview[id]?['preview']].join(' ').toLowerCase();
        if (!hay.contains(q)) return false;
      }
      if (project != null && s['projectId']?.toString() != project) return false;
      final status = c.sessionStatus(id);
      return switch (filter) {
        'running' => status == 'running' || status == 'queued',
        'done' => status == 'completed',
        'failed' => status == 'failed' || status == 'interrupted' || status == 'aborted',
        'pinned' => s['isPinned'] == true,
        _ => true,
      };
    }).toList()
      ..sort((a, b) => (b['isPinned'] == true ? 1 : 0).compareTo(a['isPinned'] == true ? 1 : 0));
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final list = visible;
    return RefreshIndicator(
      onRefresh: c.refresh,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 100),
        children: [
          PageTitle('会话', actions: [
            _ConnectionDot(c.connected),
            PopupMenuButton<String>(
              icon: Icon(Icons.more_vert_rounded, color: ink),
              onSelected: (v) => v == 'archived' ? archivedSessions() : c.refresh(),
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'archived', child: Text('已归档会话')),
                PopupMenuItem(value: 'refresh', child: Text('刷新')),
              ],
            ),
          ]),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: TextField(
              onChanged: (v) => setState(() => search = v),
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: Icon(Icons.search_rounded, color: faint),
                hintText: '搜索会话（标题、内容、项目…）',
                contentPadding: const EdgeInsets.symmetric(vertical: 12),
                fillColor: surface,
              ),
            ),
          ),
          SizedBox(
            height: 38,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                for (final (v, t) in const [
                  ('all', '全部'),
                  ('running', '进行中'),
                  ('done', '已完成'),
                  ('failed', '失败'),
                  ('pinned', '置顶'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(t),
                      selected: filter == v,
                      labelStyle: TextStyle(
                        fontSize: 13,
                        fontWeight: filter == v ? FontWeight.w700 : FontWeight.w500,
                        color: filter == v ? pal.primaryText : ink,
                      ),
                      onSelected: (_) => setState(() => filter = v),
                    ),
                  ),
                _projectChip(),
              ],
            ),
          ),
          const SizedBox(height: 12),
          if (list.isEmpty)
            EmptyState(
              Icons.forum_outlined,
              c.sessions.isEmpty ? '还没有 Codex 会话' : '没有符合条件的会话',
              c.sessions.isEmpty ? '点右下角的 + 发起第一个任务。' : '换个筛选条件试试。',
            ),
          for (final s in list) _sessionCard(s),
        ],
      ),
    );
  }

  Widget _projectChip() {
    final name = project == null
        ? '按项目'
        : (c.projects.firstWhere((p) => p['projectId']?.toString() == project, orElse: () => {})['displayName']
                ?.toString() ??
            '项目');
    return PopupMenuButton<String>(
      onSelected: (v) => setState(() => project = v.isEmpty ? null : v),
      itemBuilder: (_) => [
        const PopupMenuItem(value: '', child: Text('全部项目')),
        for (final p in c.projects)
          PopupMenuItem(value: p['projectId']?.toString() ?? '', child: Text(p['displayName']?.toString() ?? '项目')),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: project == null ? surface : primarySoft,
          borderRadius: BorderRadius.circular(Radii.chip),
          border: Border.all(color: project == null ? border : teal),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(name, style: TextStyle(fontSize: 13, color: project == null ? ink : teal, fontWeight: FontWeight.w600)),
          Icon(Icons.expand_more_rounded, size: 16, color: project == null ? muted : teal),
        ]),
      ),
    );
  }

  Widget _sessionCard(Map<String, dynamic> s) {
    final id = s['sessionId'].toString();
    final info = c.overview[id];
    final status = c.sessionStatus(id);
    final (kind, label) = StatusBadge.forSession(status);
    final icon = switch (status) {
      'running' || 'queued' => Icons.terminal_rounded,
      'failed' => Icons.report_gmailerrorred_rounded,
      'completed' => Icons.task_alt_rounded,
      _ => Icons.code_rounded,
    };
    final iconColor = switch (status) {
      'failed' => rose,
      'completed' => green,
      'queued' => amber,
      _ => teal,
    };
    final preview = info?['preview']?.toString() ?? '';
    final tokens = info?['total'];
    final last = DateTime.tryParse((info?['lastAt'] ?? s['lastActivity'] ?? '').toString())?.toLocal();
    return SurfaceCard(
      onTap: () => openChat(context, c, id),
      onLongPress: () => sessionMenu(s),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(color: iconColor.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(10)),
          child: Icon(icon, size: 20, color: iconColor),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (s['isPinned'] == true)
                Padding(
                  padding: const EdgeInsets.only(top: 2, right: 4),
                  child: Icon(Icons.push_pin_rounded, size: 14, color: teal),
                ),
              Expanded(
                child: Text(s['sessionTitle']?.toString() ?? '未命名会话',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: ink)),
              ),
              const SizedBox(width: 6),
              StatusBadge(kind, label),
            ]),
            const SizedBox(height: 3),
            Text(s['projectDisplayName']?.toString() ?? '项目',
                style: TextStyle(fontSize: 12.5, color: teal, fontWeight: FontWeight.w600)),
            if (preview.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(preview.replaceAll('\n', ' '),
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: muted)),
            ],
            const SizedBox(height: 8),
            Row(children: [
              if (tokens is num && tokens > 0) ...[
                Icon(Icons.data_usage_rounded, size: 13, color: faint),
                const SizedBox(width: 3),
                Text(formatTokens(tokens), style: TextStyle(fontSize: 11.5, color: faint)),
              ],
              const Spacer(),
              Text(activityLabel(last), style: TextStyle(fontSize: 11.5, color: faint)),
              const SizedBox(width: 2),
              InkResponse(
                radius: 16,
                onTap: () => sessionMenu(s),
                child: Padding(padding: const EdgeInsets.all(2), child: Icon(Icons.more_horiz_rounded, size: 18, color: faint)),
              ),
            ]),
          ]),
        ),
      ]),
    );
  }
}

class _ConnectionDot extends StatelessWidget {
  final bool connected;
  const _ConnectionDot(this.connected);
  @override
  Widget build(BuildContext context) => Tooltip(
        message: connected ? '实时连接正常' : '正在重连',
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(color: connected ? greenBg : amberBg, borderRadius: BorderRadius.circular(20)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(connected ? Icons.wifi_rounded : Icons.wifi_off_rounded, size: 13, color: connected ? green : amber),
            const SizedBox(width: 4),
            Text(connected ? '在线' : '重连中',
                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: connected ? green : amber)),
          ]),
        ),
      );
}

// ------------------------------------------------------------------------ 项目

class ProjectsTab extends StatelessWidget {
  final CloudClient client;
  const ProjectsTab(this.client, {super.key});

  @override
  Widget build(BuildContext context) {
    final c = client;
    return RefreshIndicator(
      onRefresh: c.refresh,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          const PageTitle('项目'),
          if (c.projects.isEmpty)
            const EmptyState(Icons.folder_off_outlined, '暂无项目', '在电脑上用 Codex 打开过的目录会自动出现在这里。'),
          for (final p in c.projects) _projectCard(context, c, p),
        ],
      ),
    );
  }

  Widget _projectCard(BuildContext context, CloudClient c, Map<String, dynamic> p) {
    final id = p['projectId']?.toString();
    final sessions = c.sessions.where((s) => s['projectId']?.toString() == id && s['provider'] == 'codex').toList();
    final running = sessions.where((s) => c.sessionStatus(s['sessionId'].toString()) == 'running').length;
    num tokens = 0;
    DateTime? last;
    for (final s in sessions) {
      final info = c.overview[s['sessionId'].toString()];
      if (info?['total'] is num) tokens += info!['total'] as num;
      final t = DateTime.tryParse((info?['lastAt'] ?? s['lastActivity'] ?? '').toString())?.toLocal();
      if (t != null && (last == null || t.isAfter(last))) last = t;
    }
    return SurfaceCard(
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => ProjectPage(c, p))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(color: primarySoft, borderRadius: BorderRadius.circular(11)),
            child: Icon(Icons.folder_rounded, color: teal, size: 21),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p['displayName']?.toString() ?? '项目',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: ink)),
              Text(p['path']?.toString() ?? '',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: faint, fontSize: 11.5, fontFamily: monoFont)),
            ]),
          ),
          if (running > 0) StatusBadge(BadgeKind.running, '$running 个运行中'),
          Icon(Icons.chevron_right_rounded, color: faint),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          _meta(Icons.chat_bubble_outline_rounded, '${sessions.length} 个会话'),
          const SizedBox(width: 14),
          if (tokens > 0) _meta(Icons.data_usage_rounded, formatTokens(tokens)),
          const Spacer(),
          Text(activityLabel(last), style: TextStyle(fontSize: 11.5, color: faint)),
        ]),
      ]),
    );
  }

  Widget _meta(IconData icon, String text) => Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 13, color: muted),
        const SizedBox(width: 4),
        Text(text, style: TextStyle(fontSize: 12, color: muted)),
      ]);
}

// ------------------------------------------------------------------------ 我的

class MeTab extends StatelessWidget {
  final CloudClient client;
  const MeTab(this.client, {super.key});

  @override
  Widget build(BuildContext context) {
    final c = client;
    Widget row(IconData icon, String title, {String? sub, Widget? trailing, VoidCallback? onTap, Color? color}) => InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(children: [
              Icon(icon, size: 20, color: color ?? teal),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: color ?? ink)),
                  if (sub != null) Text(sub, style: TextStyle(fontSize: 12, color: muted)),
                ]),
              ),
              ?trailing,
            ]),
          ),
        );
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        const PageTitle('我的'),
        SurfaceCard(
          child: Row(children: [
            const Brand(size: 46),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('服务器', style: TextStyle(fontSize: 12, color: muted)),
                SelectableText(c.baseUrl, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink, fontFamily: monoFont)),
              ]),
            ),
            _ConnectionDot(c.connected),
          ]),
        ),
        const SectionLabel('外观'),
        SurfaceCard(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('主题', style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: ink)),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<ThemeMode>(
                showSelectedIcon: false,
                style: SegmentedButton.styleFrom(
                  selectedBackgroundColor: primarySoft,
                  selectedForegroundColor: teal,
                  foregroundColor: muted,
                  side: BorderSide(color: border),
                ),
                segments: const [
                  ButtonSegment(value: ThemeMode.light, icon: Icon(Icons.light_mode_outlined, size: 18), label: Text('浅色')),
                  ButtonSegment(value: ThemeMode.dark, icon: Icon(Icons.dark_mode_outlined, size: 18), label: Text('深色')),
                  ButtonSegment(value: ThemeMode.system, icon: Icon(Icons.brightness_auto_outlined, size: 18), label: Text('跟随系统')),
                ],
                selected: {themeController.mode},
                onSelectionChanged: (v) => themeController.setMode(v.first),
              ),
            ),
          ]),
        ),
        const SectionLabel('默认设置'),
        SurfaceCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
          child: Column(children: [
            row(Icons.auto_awesome_rounded, '模型与推理强度',
                sub: '${c.modelLabel()} · ${effortLabel(c.effort)}',
                trailing: Icon(Icons.chevron_right_rounded, color: faint),
                onTap: () => showModelSheet(context, c)),
            Divider(height: 1, color: border),
            row(Icons.shield_outlined, '权限说明',
                sub: '只读 · 读写 · 完全访问，在每个会话的输入框上方切换',
                trailing: Icon(Icons.chevron_right_rounded, color: faint),
                onTap: () => _permissionHelp(context)),
          ]),
        ),
        const SectionLabel('账号'),
        SurfaceCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
          child: Column(children: [
            row(Icons.info_outline_rounded, '关于 Codex Flutter', sub: '手机远程指挥电脑里的 AI 编程助手'),
            Divider(height: 1, color: border),
            row(Icons.logout_rounded, '退出登录', color: rose, onTap: () async {
              final ok = await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('退出登录？'),
                  content: const Text('退出后需要重新输入服务器地址和账号。'),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
                    FilledButton(
                      style: FilledButton.styleFrom(backgroundColor: rose),
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('退出'),
                    ),
                  ],
                ),
              );
              if (ok == true) c.logout();
            }),
          ]),
        ),
      ],
    );
  }

  void _permissionHelp(BuildContext context) => showModalBottomSheet(
        context: context,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('权限模式', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink)),
              const SizedBox(height: 12),
              for (final m in kPermissionModes)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Icon(m.dangerous ? Icons.gpp_maybe_rounded : Icons.shield_outlined, size: 20, color: m.dangerous ? rose : teal),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(m.label, style: TextStyle(fontWeight: FontWeight.w800, color: m.dangerous ? rose : ink)),
                        Text(m.detail, style: TextStyle(fontSize: 12.5, color: muted, height: 1.4)),
                      ]),
                    ),
                  ]),
                ),
            ]),
          ),
        ),
      );
}

// ======================================================================== 新建会话

class NewChatPage extends StatefulWidget {
  final CloudClient client;
  final Map<String, dynamic>? initial;
  const NewChatPage(this.client, this.initial, {super.key});
  @override
  State<NewChatPage> createState() => _NewChatPageState();
}

class _NewChatPageState extends State<NewChatPage> {
  Map<String, dynamic>? project;
  final prompt = TextEditingController();
  bool busy = false;
  @override
  void initState() {
    super.initState();
    project = widget.initial ?? (widget.client.projects.isEmpty ? null : widget.client.projects.first);
    widget.client.addListener(_update);
  }

  void _update() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.client.removeListener(_update);
    prompt.dispose();
    super.dispose();
  }

  Future<void> start() async {
    if (prompt.text.trim().isEmpty || project == null) return;
    setState(() => busy = true);
    try {
      await widget.client.createSession(project!['path'].toString(), prompt.text.trim());
      widget.client.send(prompt.text.trim(), []);
      if (mounted) {
        Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => ChatPage(widget.client)));
      }
    } catch (e) {
      if (mounted) showToast(context, e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('新建会话')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(18, 6, 18, 18),
            children: [
              Text('从一个想法开始', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: ink)),
              const SizedBox(height: 4),
              Text('选好项目，Codex 会在这个目录里动手。', style: TextStyle(color: muted)),
              const SizedBox(height: 20),
              Text('工作项目', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: muted)),
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                initialValue: project?['path']?.toString(),
                dropdownColor: surface,
                decoration: const InputDecoration(prefixIcon: Icon(Icons.folder_outlined)),
                items: widget.client.projects
                    .map((p) => DropdownMenuItem(
                          value: p['path'].toString(),
                          child: Text(p['displayName']?.toString() ?? p['path'].toString(), overflow: TextOverflow.ellipsis),
                        ))
                    .toList(),
                onChanged: (v) => setState(() => project = widget.client.projects.firstWhere((p) => p['path'] == v)),
              ),
              const SizedBox(height: 18),
              Text('模型与权限', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: muted)),
              const SizedBox(height: 4),
              ComposerOptionsBar(client: widget.client, showUsage: false, padding: EdgeInsets.zero),
              const SizedBox(height: 18),
              Text('第一条任务', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: muted)),
              const SizedBox(height: 8),
              TextField(
                controller: prompt,
                minLines: 6,
                maxLines: 10,
                decoration: const InputDecoration(hintText: '描述你想让 Codex 完成的工作…'),
              ),
              const SizedBox(height: 22),
              FilledButton.icon(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
                onPressed: busy || project == null || !widget.client.connected ? null : start,
                icon: busy
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.send_rounded),
                label: Text(busy ? '正在创建…' : (widget.client.connected ? '开始对话' : '等待连接…'),
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              ),
            ],
          ),
        ),
      );
}

// ======================================================================== 项目详情

class ProjectPage extends StatefulWidget {
  final CloudClient client;
  final Map<String, dynamic> project;
  const ProjectPage(this.client, this.project, {super.key});
  @override
  State<ProjectPage> createState() => _ProjectPageState();
}

class _ProjectPageState extends State<ProjectPage> {
  List<Map<String, dynamic>> files = [];
  Map<String, dynamic> git = {};
  bool loading = true;
  String? error;
  int tab = 0;
  String get id => widget.project['projectId']?.toString() ?? '';
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final results = await Future.wait<dynamic>([widget.client.projectFiles(id), widget.client.gitStatus(id)]);
      files = results[0] as List<Map<String, dynamic>>;
      git = results[1] as Map<String, dynamic>;
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(widget.project['displayName']?.toString() ?? '项目', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: ink)),
            Text(widget.project['path']?.toString() ?? '',
                maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: faint, fontFamily: monoFont)),
          ]),
          actions: [IconButton(onPressed: load, icon: const Icon(Icons.refresh_rounded))],
        ),
        body: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: SizedBox(
              width: double.infinity,
              child: SegmentedButton<int>(
                showSelectedIcon: false,
                style: SegmentedButton.styleFrom(
                  selectedBackgroundColor: primarySoft,
                  selectedForegroundColor: teal,
                  foregroundColor: muted,
                  side: BorderSide(color: border),
                ),
                segments: const [
                  ButtonSegment(value: 0, label: Text('会话'), icon: Icon(Icons.chat_bubble_outline_rounded, size: 17)),
                  ButtonSegment(value: 1, label: Text('文件'), icon: Icon(Icons.folder_outlined, size: 17)),
                  ButtonSegment(value: 2, label: Text('Git'), icon: Icon(Icons.commit_rounded, size: 17)),
                ],
                selected: {tab},
                onSelectionChanged: (v) => setState(() => tab = v.first),
              ),
            ),
          ),
          Expanded(
            child: tab == 0
                ? _sessions()
                : loading
                    ? const Center(child: CircularProgressIndicator())
                    : error != null
                        ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(error!, style: TextStyle(color: rose))))
                        : tab == 1
                            ? ListView(children: files.map((f) => fileNode(f, 0)).toList())
                            : gitView(),
          ),
        ]),
        floatingActionButton: FloatingActionButton(
          tooltip: '在此项目新建会话',
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => NewChatPage(widget.client, widget.project))),
          child: const Icon(Icons.add_rounded, size: 30),
        ),
      );

  Widget _sessions() {
    final c = widget.client;
    final list = c.sessions.where((s) => s['projectId']?.toString() == id && s['provider'] == 'codex').toList();
    if (list.isEmpty) return const EmptyState(Icons.forum_outlined, '这个项目还没有会话', '点右下角的 + 开始。');
    return ListView(padding: const EdgeInsets.only(bottom: 90), children: [
      for (final s in list)
        Builder(builder: (context) {
          final sid = s['sessionId'].toString();
          final (kind, label) = StatusBadge.forSession(c.sessionStatus(sid));
          final tokens = c.overview[sid]?['total'];
          return SurfaceCard(
            onTap: () => openChat(context, c, sid),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(s['sessionTitle']?.toString() ?? '未命名会话',
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontWeight: FontWeight.w700, color: ink)),
                  const SizedBox(height: 4),
                  Text(
                    '${activityLabel(DateTime.tryParse(s['lastActivity']?.toString() ?? '')?.toLocal())}'
                    '${tokens is num && tokens > 0 ? ' · ${formatTokens(tokens)}' : ''}',
                    style: TextStyle(fontSize: 11.5, color: faint),
                  ),
                ]),
              ),
              StatusBadge(kind, label),
            ]),
          );
        }),
    ]);
  }

  Widget fileNode(Map<String, dynamic> node, int depth) {
    final children = node['children'];
    final folder = node['type'] == 'directory';
    if (folder) {
      return ExpansionTile(
        tilePadding: EdgeInsets.only(left: 18.0 + depth * 12, right: 18),
        shape: const Border(),
        leading: Icon(Icons.folder_rounded, color: teal, size: 20),
        title: Text(node['name']?.toString() ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink, fontSize: 14)),
        children: children is List
            ? children.whereType<Map>().map((e) => fileNode(Map<String, dynamic>.from(e), depth + 1)).toList()
            : [],
      );
    }
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.only(left: 22.0 + depth * 12, right: 18),
      leading: Icon(Icons.insert_drive_file_outlined, size: 19, color: muted),
      title: Text(node['name']?.toString() ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink, fontSize: 14)),
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => FilePage(widget.client, id, node['path'].toString(), node['name'].toString())),
      ),
    );
  }

  Widget gitView() {
    if (git['error'] != null) return Center(child: Text(git['error'].toString(), style: TextStyle(color: muted)));
    final changed = <(String, String)>[];
    for (final key in ['staged', 'modified', 'added', 'deleted', 'untracked']) {
      final entries = git[key];
      if (entries is List) {
        for (final item in entries) {
          final path = item is Map ? (item['path'] ?? item['file'] ?? '').toString() : item.toString();
          if (path.isNotEmpty && !changed.any((e) => e.$1 == path)) changed.add((path, key));
        }
      }
    }
    return ListView(padding: const EdgeInsets.only(bottom: 90), children: [
      SurfaceCard(
        child: Row(children: [
          Icon(Icons.call_split_rounded, color: teal, size: 20),
          const SizedBox(width: 10),
          Text('当前分支', style: TextStyle(color: muted)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(git['branch']?.toString() ?? '—',
                style: TextStyle(fontWeight: FontWeight.w800, color: ink, fontFamily: monoFont), overflow: TextOverflow.ellipsis),
          ),
          Text('${changed.length} 处改动', style: TextStyle(fontSize: 12, color: muted)),
        ]),
      ),
      if (changed.isEmpty) const EmptyState(Icons.check_circle_outline_rounded, '工作区干净', '没有待审阅的改动。'),
      for (final (file, kind) in changed)
        SurfaceCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => FilePage(widget.client, id, file, file, startDiff: true)),
          ),
          child: Row(children: [
            _gitMark(kind),
            const SizedBox(width: 10),
            Expanded(
              child: Text(file, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: ink, fontFamily: monoFont)),
            ),
            Icon(Icons.chevron_right_rounded, color: faint),
          ]),
        ),
    ]);
  }

  Widget _gitMark(String kind) {
    final (String t, Color c) = switch (kind) {
      'added' || 'untracked' => ('A', green),
      'deleted' => ('D', rose),
      'staged' => ('S', teal),
      _ => ('M', amber),
    };
    return Container(
      width: 22,
      height: 22,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: c.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(6)),
      child: Text(t, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c)),
    );
  }
}

// ======================================================================== 文件 / Diff

class FilePage extends StatefulWidget {
  final CloudClient client;
  final String projectId, path, name;
  final bool startDiff;
  const FilePage(this.client, this.projectId, this.path, this.name, {super.key, this.startDiff = false});
  @override
  State<FilePage> createState() => _FilePageState();
}

class _FilePageState extends State<FilePage> {
  String content = '', diff = '';
  String? error;
  bool loading = true;
  late bool showDiff;
  @override
  void initState() {
    super.initState();
    showDiff = widget.startDiff;
    load();
  }

  Future<void> load() async {
    try {
      content = await widget.client.fileContent(widget.projectId, widget.path);
      diff = await widget.client.gitDiff(widget.projectId, widget.path);
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
  }

  Color _lineColor(String line) {
    if (!showDiff) return ink;
    if (line.startsWith('+') && !line.startsWith('+++')) return pal.diffAdd;
    if (line.startsWith('-') && !line.startsWith('---')) return pal.diffRemove;
    if (line.startsWith('@@')) return grape;
    return ink;
  }

  @override
  Widget build(BuildContext context) {
    final text = showDiff ? (diff.isEmpty ? '没有改动' : diff) : content;
    return Scaffold(
      appBar: AppBar(title: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
          child: SizedBox(
            width: double.infinity,
            child: SegmentedButton<bool>(
              showSelectedIcon: false,
              style: SegmentedButton.styleFrom(
                selectedBackgroundColor: primarySoft,
                selectedForegroundColor: teal,
                foregroundColor: muted,
                side: BorderSide(color: border),
              ),
              segments: const [
                ButtonSegment(value: false, label: Text('文件内容')),
                ButtonSegment(value: true, label: Text('Diff')),
              ],
              selected: {showDiff},
              onSelectionChanged: (v) => setState(() => showDiff = v.first),
            ),
          ),
        ),
        Expanded(
          child: loading
              ? const Center(child: CircularProgressIndicator())
              : error != null
                  ? Center(child: Text(error!, style: TextStyle(color: rose)))
                  : Container(
                      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      decoration: BoxDecoration(
                        color: codeBg,
                        borderRadius: BorderRadius.circular(Radii.card),
                        border: Border.all(color: border),
                      ),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(14),
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: SelectableText.rich(TextSpan(children: [
                            for (final line in text.split('\n'))
                              TextSpan(
                                text: '$line\n',
                                style: TextStyle(fontFamily: monoFont, fontSize: 12.5, height: 1.5, color: _lineColor(line)),
                              ),
                          ])),
                        ),
                      ),
                    ),
        ),
      ]),
    );
  }
}
