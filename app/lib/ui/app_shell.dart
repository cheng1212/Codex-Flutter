// 底部导航壳:会话 / 项目 / 我的(参考稿三 tab)。
// 项目 tab 点某个项目 → 切到会话 tab 并按该项目过滤(SessionsPage 以 Key 重挂载带初始过滤)。
// 「我的」Tab 即设置页:连接卡片 + 设置分组(深色模式/通知/诊断日志) + 底部登出。
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../notify.dart';
import '../session_utils.dart';
import '../state/zapp.dart';
import '../theme.dart';
import 'sessions_page.dart';
import 'toast.dart';

class AppShell extends StatefulWidget {
  final ZApp app;
  final VoidCallback onLogout;

  const AppShell({super.key, required this.app, required this.onLogout});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int _tab = 0;
  String? _projectFilter; // 项目 tab 选中的项目

  /// 当前引擎(Codex | OpenCode):会话页 Tab 与项目 tab 共用同一份状态,
  /// 项目计数只算当前引擎,点项目进会话页时引擎原样带过去,不悄悄藏会话。
  String _engine = kEngineCodex;

  ZApp get app => widget.app;

  @override
  Widget build(BuildContext context) {
    final projects = <String, int>{};
    for (final s in app.sessions) {
      if (engineOf(s) != _engine) continue; // 项目计数只含当前引擎
      final arch = s['archived'];
      if (arch == 1 || arch == true) continue;
      final p = '${s['project'] ?? ''}';
      if (p.isNotEmpty) projects[p] = (projects[p] ?? 0) + 1;
    }
    final projectNames = projects.keys.toList()..sort();

    return Scaffold(
      backgroundColor: ZT.bg,
      body: ZDotBg(
        child: Column(children: [
          // A-H4 持久明文指示:http 连接时常驻横幅(不挡局域网使用,
          // 但未加密状态不能只在登录页闪一下就没了)。
          if (app.cleartextConnection)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              color: ZStatus.of(ZStatusState.failed, dark: ZT.isDark).bg,
              child: SafeArea(
                bottom: false,
                child: Row(children: [
                  Icon(Icons.lock_open_rounded, size: 15, color: ZT.roseText),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text('明文连接(http):令牌与会话内容未加密,仅限可信局域网',
                        style: TextStyle(fontSize: 12, color: ZT.roseText, height: 1.4)),
                  ),
                ]),
              ),
            ),
          Expanded(
            child: IndexedStack(index: _tab, children: [
              SessionsPage(
                key: ValueKey('sess-$_projectFilter'),
                app: app,
                onLogout: widget.onLogout,
                initialProject: _projectFilter,
                engine: _engine,
                onEngineChanged: (e) => setState(() => _engine = e),
                onOpenMine: () => setState(() => _tab = 2),
              ),
              _projectsTab(projectNames, projects),
              _mineTab(),
            ]),
          ),
        ]),
      ),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          color: ZT.surface,
          border: Border(top: BorderSide(width: 1, color: ZT.line)),
        ),
        child: NavigationBar(
          selectedIndex: _tab,
          onDestinationSelected: (i) => setState(() => _tab = i),
          backgroundColor: ZT.surface,
          surfaceTintColor: Colors.transparent,
          indicatorColor: ZT.primaryTint,
          indicatorShape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          destinations: [
            NavigationDestination(
              icon: Icon(Icons.chat_bubble_outline_rounded, size: 23, color: ZT.inkSoft),
              selectedIcon: Icon(Icons.chat_bubble_rounded, size: 23, color: ZT.primaryText),
              label: '会话',
            ),
            NavigationDestination(
              icon: Icon(Icons.folder_outlined, size: 23, color: ZT.inkSoft),
              selectedIcon: Icon(Icons.folder_rounded, size: 23, color: ZT.primaryText),
              label: '项目',
            ),
            NavigationDestination(
              icon: Icon(Icons.person_outline_rounded, size: 23, color: ZT.inkSoft),
              selectedIcon: Icon(Icons.person_rounded, size: 23, color: ZT.primaryText),
              label: '我的',
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 项目 tab

  Widget _projectsTab(List<String> projectNames, Map<String, int> counts) {
    final uncategorized = app.sessions
        .where((s) {
          if (engineOf(s) != _engine) return false;
          final arch = s['archived'];
          return !(arch == 1 || arch == true) && '${s['project'] ?? ''}'.isEmpty;
        })
        .length;
    return Scaffold(
      backgroundColor: ZT.bg,
      appBar: AppBar(
        title: Text('项目', style: TextStyle(fontSize: 25, fontWeight: FontWeight.w700, color: ZT.ink)),
        actions: [
          TextButton(
            onPressed: _newProjectFromTab,
            child: Text('+ 新建项目',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: ZT.primaryText)),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: ListView(padding: const EdgeInsets.fromLTRB(20, 12, 20, 24), children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Text('${engineLabel(_engine)} 会话 · 计数只含当前引擎,在会话页切换',
              style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
        ),
        for (final p in projectNames)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: HardCard(
              onTap: () => setState(() {
                _projectFilter = p;
                _tab = 0;
              }),
              child: Row(children: [
                Icon(Icons.folder_rounded, size: 22, color: ZT.primaryText),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(p,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: ZT.ink)),
                    const SizedBox(height: 2),
                    Text('${counts[p]} 个 ${engineLabel(_engine)} 会话',
                        style: TextStyle(fontSize: 12, color: ZT.inkSoft)),
                  ]),
                ),
                const SizedBox(width: 2),
                IconButton(
                  tooltip: '项目菜单',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(Icons.more_vert_rounded, size: 18, color: ZT.inkSoft),
                  onPressed: () => _projectMenuSheet(p),
                ),
              ]),
            ),
          ),
        if (uncategorized > 0)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: HardCard(
              onTap: () => setState(() {
                _projectFilter = kUncategorizedProject; // 未分类 = 只看无项目归属的会话
                _tab = 0;
              }),
              child: Row(children: [
                Icon(Icons.folder_off_rounded, size: 22, color: ZT.inkFaint),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('未分类',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: ZT.ink)),
                    const SizedBox(height: 2),
                    Text('$uncategorized 个 ${engineLabel(_engine)} 会话',
                        style: TextStyle(fontSize: 12, color: ZT.inkSoft)),
                  ]),
                ),
              ]),
            ),
          ),
        if (projectNames.isEmpty && uncategorized == 0)
          Center(
            child: Padding(
              padding: const EdgeInsets.only(top: 80),
              child: Text('还没有可分组的项目', style: TextStyle(fontSize: 13, color: ZT.inkFaint)),
            ),
          ),
      ]),
    );
  }

  /// 项目 tab 顶部「+ 新建项目」:现场输名创建,成功后留在本页(列表即刷新)。
  Future<void> _newProjectFromTab() async {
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
    if (name == null || name.isEmpty || !mounted) return;
    try {
      await app.createProject(name);
    } on Object catch (e) {
      if (!mounted) return;
      showToast(context, '新建失败: $e');
      return;
    }
    if (!mounted) return;
    showToast(context, '已新建项目「$name」');
    setState(() {});
  }

  /// 项目卡片 ⋮ 菜单:重命名 / 删除(与会话卡片菜单同款底部弹层)。
  Future<void> _projectMenuSheet(String name) async {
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
    await app.refreshSessions();
    if (!mounted) return;
    showToast(context, '已重命名为「$newName」');
    setState(() {
      if (_projectFilter == oldName) _projectFilter = newName;
    });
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
    await app.refreshSessions();
    if (!mounted) return;
    showToast(context, '项目已删除');
    setState(() {
      if (_projectFilter == name) _projectFilter = null;
    });
  }

  // ---------------------------------------------------------------- 我的 tab

  /// 「我的」Tab = 设置页:连接卡片 + 设置分组(深色模式/通知/诊断日志) + 底部登出。
  /// 登出按钮与连接信息只在这里出现(会话页独立设置弹层已删除)。
  Widget _mineTab() {
    final link = app.linked ? '已连接' : (app.linkFailure ?? '连接中…');
    return Scaffold(
      backgroundColor: ZT.bg,
      appBar: AppBar(
        title: Text('我的', style: TextStyle(fontSize: 25, fontWeight: FontWeight.w700, color: ZT.ink)),
      ),
      body: ListView(padding: const EdgeInsets.fromLTRB(20, 12, 20, 24), children: [
        HardCard(
          radius: ZT.radiusSettingsCard,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(Icons.terminal_rounded, size: 20, color: ZT.inkSoft),
              const SizedBox(width: 8),
              Text('连接',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: ZT.ink)),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: app.linked
                      ? ZStatus.of(ZStatusState.done, dark: ZT.isDark).bg
                      : ZStatus.of(ZStatusState.failed, dark: ZT.isDark).bg,
                  borderRadius: BorderRadius.circular(ZT.radiusSm),
                ),
                child: Text(link,
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: app.linked
                            ? ZStatus.of(ZStatusState.done, dark: ZT.isDark).fg
                            : ZStatus.of(ZStatusState.failed, dark: ZT.isDark).fg)),
              ),
            ]),
            if (app.cleartextConnection) ...[
              const SizedBox(height: 10),
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(Icons.lock_open_rounded, size: 15, color: ZT.roseText),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(kCleartextWarning,
                      style: TextStyle(fontSize: 12, color: ZT.roseText, height: 1.5)),
                ),
              ]),
            ],
            const SizedBox(height: 12),
            Divider(height: 1, color: ZT.line),
            _row('引擎', 'Codex / OpenCode / Claude Code'),
            Divider(height: 1, color: ZT.line),
            _row('会话数', '${app.sessions.length}', big: true),
            Divider(height: 1, color: ZT.line),
            _row('${engineLabel(_engine)} 模型数', '${app.modelsFor(_engine).length}', big: true),
            Divider(height: 1, color: ZT.line),
            FutureBuilder<PackageInfo>(
              future: PackageInfo.fromPlatform(),
              builder: (context, snap) => _row(
                  '版本', 'v${snap.data?.version ?? '…'} (build ${snap.data?.buildNumber ?? '…'})'),
            ),
          ]),
        ),
        const SizedBox(height: 24),
        _sectionHeader('外观', Icons.palette_outlined),
        const SizedBox(height: 8),
        HardCard(
          radius: ZT.radiusSettingsCard,
          child: ValueListenableBuilder<ZDarkMode>(
            valueListenable: ZThemeController.darkModeNotifier,
            builder: (context, mode, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('深色模式', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text('跟随系统设置,或手动指定浅色/深色',
                    style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                const SizedBox(height: 10),
                Row(children: [
                  Expanded(child: _modeChip('跟随系统', ZDarkMode.system, mode)),
                  const SizedBox(width: 6),
                  Expanded(child: _modeChip('浅色', ZDarkMode.light, mode)),
                  const SizedBox(width: 6),
                  Expanded(child: _modeChip('深色', ZDarkMode.dark, mode)),
                ]),
              ],
            ),
          ),
        ),
        const SizedBox(height: 24),
        _sectionHeader('通知', Icons.notifications_outlined),
        const SizedBox(height: 8),
        HardCard(
          radius: ZT.radiusSettingsCard,
          child: Column(children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('状态变化通知', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
              subtitle: Text('完成 / 出错 / 等审批时弹系统通知',
                  style: TextStyle(fontSize: 12, color: ZT.inkSoft)),
              value: NotifyPrefs.enabled,
              activeThumbColor: ZT.primary,
              onChanged: (v) async {
                await NotifyPrefs.setEnabled(v);
                if (mounted) setState(() {});
              },
            ),
            if (NotifyPrefs.enabled) ...[
              Row(children: [
                Expanded(child: _notifyModeChip('铃声 + 震动', 'sound')),
                const SizedBox(width: 6),
                Expanded(child: _notifyModeChip('仅震动', 'vibrate')),
                const SizedBox(width: 6),
                Expanded(child: _notifyModeChip('静音', 'silent')),
              ]),
              const SizedBox(height: 8),
              InkWell(
                onTap: () {
                  final ok = Notify.test();
                  showToast(context, ok
                      ? '已发测试通知——听到/感到震动了吗?没反应请看系统通知设置'
                      : '发不出去:通知未初始化或被总开关关掉');
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(children: [
                    Icon(Icons.notifications_active_outlined, size: 16, color: ZT.primary),
                    const SizedBox(width: 8),
                    Text('发一条测试通知',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ZT.primaryText)),
                    const Spacer(),
                    Text('验证铃声/震动', style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                  ]),
                ),
              ),
            ],
          ]),
        ),
        const SizedBox(height: 24),
        _sectionHeader('诊断', Icons.bug_report_outlined),
        const SizedBox(height: 8),
        HardCard(
          radius: ZT.radiusSettingsCard,
          child: InkWell(
            onTap: () => showDiagnosticLogDialog(context),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(children: [
                Icon(Icons.bug_report_outlined, size: 16, color: ZT.aqua),
                const SizedBox(width: 8),
                const Text('诊断日志', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
                const Spacer(),
                Text('卡死/白屏时点这里复制',
                    style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
              ]),
            ),
          ),
        ),
        const SizedBox(height: 32),
        SizedBox(
          width: double.infinity,
          child: BigButton(
            label: '切换服务器(登出)',
            icon: Icons.swap_horiz_rounded,
            color: ZT.danger,
            textColor: Colors.white,
            onPressed: widget.onLogout,
          ),
        ),
      ]),
    );
  }

  Widget _sectionHeader(String label, IconData icon) {
    return Text(label,
        style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: ZT.ink));
  }

  /// 深色模式三档:系统/浅色/深色(走 ZThemeController.darkModeNotifier)。
  Widget _modeChip(String label, ZDarkMode value, ZDarkMode current) {
    final selected = value == current;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => ZThemeController.setDarkMode(value),
      child: Container(
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? ZT.primaryTint : ZT.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(width: 1, color: selected ? ZT.primary : ZT.edge),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (selected) ...[
            Icon(Icons.check_rounded, size: 15, color: ZT.primaryText),
            const SizedBox(width: 4),
          ],
          Text(label,
              style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: selected ? ZT.primaryText : ZT.inkSoft)),
        ]),
      ),
    );
  }

  Widget _notifyModeChip(String label, String mode) {
    final selected = NotifyPrefs.mode == mode;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () async {
        await NotifyPrefs.setMode(mode);
        if (mounted) setState(() {});
      },
      child: Container(
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? ZT.primaryTint : ZT.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(width: 1, color: selected ? ZT.primary : ZT.edge),
        ),
        child: Text(label,
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color: selected ? ZT.primaryText : ZT.inkSoft)),
      ),
    );
  }

  Widget _row(String label, String value, {bool big = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(children: [
        Text(label, style: TextStyle(fontSize: 13, color: ZT.inkSoft)),
        const Spacer(),
        Text(value,
            style: TextStyle(
                fontSize: big ? 20 : 14,
                fontWeight: big ? FontWeight.w700 : FontWeight.w500,
                color: ZT.ink)),
      ]),
    );
  }
}
