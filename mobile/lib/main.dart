import 'dart:io';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'cloud_client.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const CloudApp());
}

const ink = Color(0xFF152A31),
    teal = Color(0xFF0D8B83),
    paper = Color(0xFFF5F7F5),
    muted = Color(0xFF6B7D83),
    border = Color(0xFFE1E8E5);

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
    client.restore();
  }

  void update() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    client.removeListener(update);
    client.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Codex Flutter',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      scaffoldBackgroundColor: paper,
      colorScheme: ColorScheme.fromSeed(seedColor: teal, surface: paper),
      appBarTheme: const AppBarTheme(
        backgroundColor: paper,
        foregroundColor: ink,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(17),
          borderSide: const BorderSide(color: border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(17),
          borderSide: const BorderSide(color: border),
        ),
        contentPadding: const EdgeInsets.all(15),
      ),
    ),
    home: client.token.isEmpty ? LoginPage(client) : HomePage(client),
  );
}

class Brand extends StatelessWidget {
  final double size;
  const Brand({super.key, this.size = 48});
  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      gradient: const LinearGradient(colors: [Color(0xFF173D42), teal]),
      borderRadius: BorderRadius.circular(size * .3),
      boxShadow: const [
        BoxShadow(
          color: Color(0x330D8B83),
          blurRadius: 18,
          offset: Offset(0, 7),
        ),
      ],
    ),
    child: Icon(Icons.terminal_rounded, color: Colors.white, size: size * .55),
  );
}

class ModelControls extends StatelessWidget {
  final CloudClient client;
  const ModelControls(this.client, {super.key});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
    child: Row(
      children: [
        Expanded(
          child: DropdownButton<String>(
            isExpanded: true,
            value: client.models.any((m) => m['value'] == client.model)
                ? client.model
                : null,
            hint: const Text('选择模型'),
            underline: const SizedBox.shrink(),
            selectedItemBuilder: (context) => [
              for (final group in client.models.map((m) => m['group']?.toString() ?? '模型').toSet()) ...[
                const SizedBox.shrink(),
                ...client.models.where((m) => (m['group']?.toString() ?? '模型') == group)
                .map((m) => Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        m['label']?.toString() ?? m['value'].toString(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ))
                .toList(),
              ],
            ],
            items: [
              for (final group in client.models
                  .map((m) => m['group']?.toString() ?? '模型')
                  .toSet()) ...[
                DropdownMenuItem<String>(
                  enabled: false,
                  child: Text(group, style: const TextStyle(color: muted, fontSize: 12)),
                ),
                ...client.models
                    .where((m) => (m['group']?.toString() ?? '模型') == group)
                    .map((m) => DropdownMenuItem<String>(
                          value: m['value'].toString(),
                          child: Text(m['label']?.toString() ?? m['value'].toString()),
                        )),
              ],
            ],
            onChanged: client.busy
                ? null
                : (v) {
                    if (v != null) client.selectModel(v);
                  },
          ),
        ),
        const SizedBox(width: 12),
        DropdownButton<String>(
          value: client.efforts.contains(client.effort)
              ? client.effort
              : client.efforts.first,
          underline: const SizedBox.shrink(),
          items: client.efforts
              .map((v) => DropdownMenuItem(value: v, child: Text('思考 · $v')))
              .toList(),
          onChanged: client.busy
              ? null
              : (v) {
                  if (v != null) client.selectEffort(v);
                },
        ),
      ],
    ),
  );
}

class LoginPage extends StatefulWidget {
  final CloudClient client;
  const LoginPage(this.client, {super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final address = TextEditingController(),
      user = TextEditingController(),
      pass = TextEditingController();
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

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(27, 65, 27, 30),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Brand(size: 62),
            const SizedBox(height: 40),
            const Text(
              '随时回到\n你的工作台。',
              style: TextStyle(
                fontSize: 38,
                height: 1.12,
                fontWeight: FontWeight.w800,
                color: ink,
                letterSpacing: -1.5,
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              '连接 Codex Flutter 服务端，继续与 Codex 协作。',
              style: TextStyle(color: muted),
            ),
            const SizedBox(height: 38),
            const Text('服务器地址'),
            const SizedBox(height: 7),
            TextField(
              controller: address,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                hintText: 'http://192.168.1.2:3005',
                prefixIcon: Icon(Icons.dns_outlined),
              ),
            ),
            const SizedBox(height: 18),
            const Text('用户名'),
            const SizedBox(height: 7),
            TextField(
              controller: user,
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.person_outline),
              ),
            ),
            const SizedBox(height: 18),
            const Text('密码'),
            const SizedBox(height: 7),
            TextField(
              controller: pass,
              obscureText: hide,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.lock_outline),
                suffixIcon: IconButton(
                  onPressed: () => setState(() => hide = !hide),
                  icon: Icon(
                    hide
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                  ),
                ),
              ),
            ),
            if (widget.client.error != null)
              Padding(
                padding: const EdgeInsets.only(top: 14),
                child: Text(
                  widget.client.error!,
                  style: const TextStyle(color: Colors.red),
                ),
              ),
            const SizedBox(height: 26),
            FilledButton(
              onPressed: widget.client.busy
                  ? null
                  : () =>
                        widget.client.login(address.text, user.text, pass.text),
              style: FilledButton.styleFrom(
                backgroundColor: ink,
                minimumSize: const Size.fromHeight(55),
              ),
              child: Text(
                widget.client.busy ? '连接中…' : '连接工作台  →',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(height: 17),
            const Text(
              '远程连接建议使用 HTTPS。',
              style: TextStyle(color: muted, fontSize: 12),
            ),
          ],
        ),
      ),
    ),
  );
}

class HomePage extends StatefulWidget {
  final CloudClient client;
  const HomePage(this.client, {super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  String filter = '全部';
  Future<void> archivedSessions(CloudClient c) async {
    try {
      final result = await c.request('GET', '/api/providers/sessions/archived');
      final rows = (result['sessions'] as List? ?? [])
          .whereType<Map>()
          .toList();
      if (!mounted) return;
      await showModalBottomSheet(
        context: context,
        showDragHandle: true,
        builder: (ctx) => ListView(
          children: [
            const ListTile(title: Text('已归档会话')),
            if (rows.isEmpty) const ListTile(title: Text('暂无归档会话')),
            for (final row in rows)
              ListTile(
                title: Text(
                  (row['sessionTitle'] ?? row['sessionId']).toString(),
                ),
                trailing: TextButton(
                  child: const Text('恢复'),
                  onPressed: () async {
                    await c.manageSession(
                      row['sessionId'].toString(),
                      'restore',
                    );
                    if (ctx.mounted) Navigator.pop(ctx);
                  },
                ),
              ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  Future<void> sessionAction(
    CloudClient c,
    Map<String, dynamic> session,
    String action,
  ) async {
    String? title;
    if (action == 'rename') {
      final controller = TextEditingController(
        text: session['sessionTitle']?.toString() ?? '',
      );
      title = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('重命名会话'),
          content: TextField(controller: controller, autofocus: true),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text.trim()),
              child: const Text('保存'),
            ),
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
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    try {
      await c.manageSession(
        session['sessionId'].toString(),
        action,
        title: title,
        pinned: session['isPinned'] != true,
      );
      if (action == 'fork' && mounted) {
        Navigator.push(context, MaterialPageRoute(builder: (_) => ChatPage(c)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  int tab = 0;
  String search = '';
  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    return Scaffold(
      body: SafeArea(
        child: tab == 0
            ? sessions(c)
            : tab == 1
            ? projects(c)
            : settings(c),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: (v) => setState(() => tab = v),
        backgroundColor: Colors.white,
        indicatorColor: const Color(0xFFE0F2EE),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.chat_bubble_outline),
            label: '会话',
          ),
          NavigationDestination(icon: Icon(Icons.folder_outlined), label: '项目'),
          NavigationDestination(icon: Icon(Icons.tune_rounded), label: '设置'),
        ],
      ),
      floatingActionButton: tab == 0
          ? FloatingActionButton.extended(
              backgroundColor: ink,
              foregroundColor: Colors.white,
              onPressed: () => newChat(c),
              icon: const Icon(Icons.add),
              label: const Text('新建会话'),
            )
          : null,
    );
  }

  Widget header(String title, String detail, CloudClient c) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 22, 20, 22),
    child: Row(
      children: [
        const Brand(size: 43),
        const SizedBox(width: 13),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 23,
                  fontWeight: FontWeight.w800,
                  color: ink,
                ),
              ),
              Text(detail, style: const TextStyle(fontSize: 12, color: muted)),
            ],
          ),
        ),
        Icon(Icons.circle, size: 9, color: c.connected ? teal : Colors.orange),
        const SizedBox(width: 5),
        Text(
          c.connected ? '在线' : '重连中',
          style: const TextStyle(fontSize: 11, color: muted),
        ),
      ],
    ),
  );
  Widget sessions(CloudClient c) {
    final list =
        c.sessions
            .where(
              (s) =>
                  s['provider'] == 'codex' &&
                  (s['sessionTitle']?.toString().toLowerCase().contains(
                        search.toLowerCase(),
                      ) ??
                      false),
            )
            .where((s) => filter != '置顶' || s['isPinned'] == true)
            .toList()
          ..sort(
            (a, b) => (b['isPinned'] == true ? 1 : 0).compareTo(
              a['isPinned'] == true ? 1 : 0,
            ),
          );
    return RefreshIndicator(
      onRefresh: c.refresh,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 100),
        children: [
          header('工作台', '继续你的 Codex 工作', c),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                ChoiceChip(
                  label: const Text('全部'),
                  selected: filter == '全部',
                  onSelected: (_) => setState(() => filter = '全部'),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: const Text('置顶'),
                  selected: filter == '置顶',
                  onSelected: (_) => setState(() => filter = '置顶'),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => archivedSessions(c),
                  child: const Text('归档'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: TextField(
              onChanged: (v) => setState(() => search = v),
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: '搜索会话',
              ),
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(21, 26, 21, 12),
            child: Text(
              '最近会话',
              style: TextStyle(
                fontWeight: FontWeight.w800,
                fontSize: 16,
                color: ink,
              ),
            ),
          ),
          if (list.isEmpty)
            const EmptyState(
              Icons.forum_outlined,
              '还没有 Codex 会话',
              '点击右下角开始新任务。',
            ),
          for (final s in list)
            SurfaceCard(
              onTap: () async {
                final loading = c.openSession(s['sessionId'].toString());
                Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => ChatPage(c)),
                  );
                try {
                  await loading;
                } catch (e) {
                  if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('加载会话失败，请重试：$e')));
                }
              },
              child: Row(
                children: [
                  const Icon(Icons.code_rounded, color: teal),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s['sessionTitle']?.toString() ?? '未命名会话',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: ink,
                          ),
                        ),
                        Text(
                          s['projectDisplayName']?.toString() ?? '项目',
                          style: const TextStyle(fontSize: 12, color: muted),
                        ),
                      ],
                    ),
                  ),
                  PopupMenuButton<String>(
                    onSelected: (action) => sessionAction(c, s, action),
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'pin',
                        child: Text(s['isPinned'] == true ? '取消置顶' : '置顶'),
                      ),
                      const PopupMenuItem(value: 'rename', child: Text('重命名')),
                      const PopupMenuItem(
                        value: 'fork',
                        child: Text('复制为独立会话'),
                      ),
                      const PopupMenuItem(value: 'archive', child: Text('归档')),
                      const PopupMenuItem(value: 'delete', child: Text('永久删除')),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget projects(CloudClient c) => RefreshIndicator(
    onRefresh: c.refresh,
    child: ListView(
      children: [
        header('项目', '选择工作目录', c),
        for (final p in c.projects)
          SurfaceCard(
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => ProjectPage(c, p)),
            ),
            child: Row(
              children: [
                const Icon(Icons.folder_open_rounded, color: teal),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        p['displayName']?.toString() ?? '项目',
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        p['path']?.toString() ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: muted, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                const Icon(Icons.chevron_right, color: muted),
              ],
            ),
          ),
        if (c.projects.isEmpty)
          const EmptyState(
            Icons.folder_off_outlined,
            '暂无项目',
            '在电脑上用 Codex 打开过的目录会自动出现在这里。',
          ),
      ],
    ),
  );
  Widget settings(CloudClient c) => ListView(
    children: [
      header('设置', '连接与客户端', c),
      SurfaceCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('当前服务器', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            SelectableText(c.baseUrl, style: const TextStyle(color: muted)),
            const SizedBox(height: 16),
            Text(
              c.connected ? '● 实时连接正常' : '● 正在重连',
              style: TextStyle(color: c.connected ? teal : Colors.orange),
            ),
          ],
        ),
      ),
      SurfaceCard(
        onTap: c.logout,
        child: const Row(
          children: [
            Icon(Icons.logout, color: Colors.red),
            SizedBox(width: 12),
            Text('退出登录'),
          ],
        ),
      ),
    ],
  );
  void newChat(CloudClient c, [Map<String, dynamic>? p]) => Navigator.push(
    context,
    MaterialPageRoute(builder: (_) => NewChatPage(c, p)),
  );
}

class SurfaceCard extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  const SurfaceCard({super.key, required this.child, this.onTap});
  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.fromLTRB(20, 0, 20, 10),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(19),
      border: Border.all(color: border),
      boxShadow: const [
        BoxShadow(
          color: Color(0x090C2525),
          blurRadius: 17,
          offset: Offset(0, 5),
        ),
      ],
    ),
    child: Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(19),
      child: InkWell(
      borderRadius: BorderRadius.circular(19),
      onTap: onTap,
      child: Padding(padding: const EdgeInsets.all(17), child: child),
      ),
    ),
  );
}

class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title, detail;
  const EmptyState(this.icon, this.title, this.detail, {super.key});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 85),
    child: Column(
      children: [
        Icon(icon, size: 45, color: const Color(0xFFB3C3C0)),
        const SizedBox(height: 14),
        Text(
          title,
          style: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: ink,
          ),
        ),
        Text(detail, style: const TextStyle(color: muted)),
      ],
    ),
  );
}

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
    project =
        widget.initial ??
        (widget.client.projects.isEmpty ? null : widget.client.projects.first);
  }

  @override
  void dispose() {
    prompt.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('新建会话')),
    body: Padding(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Brand(),
          const SizedBox(height: 25),
          const Text(
            '从一个想法开始',
            style: TextStyle(
              fontSize: 26,
              fontWeight: FontWeight.w800,
              color: ink,
            ),
          ),
          const SizedBox(height: 8),
          const Text('选择项目，让 Codex 在正确目录中工作。', style: TextStyle(color: muted)),
          const SizedBox(height: 25),
          const Text('工作项目'),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: project?['path']?.toString(),
            items: widget.client.projects
                .map(
                  (p) => DropdownMenuItem(
                    value: p['path'].toString(),
                    child: Text(
                      p['displayName']?.toString() ?? p['path'].toString(),
                    ),
                  ),
                )
                .toList(),
            onChanged: (v) => setState(
              () => project = widget.client.projects.firstWhere(
                (p) => p['path'] == v,
              ),
            ),
          ),
          const SizedBox(height: 20),
          ModelControls(widget.client),
          const Text('第一条任务'),
          const SizedBox(height: 8),
          TextField(
            controller: prompt,
            minLines: 5,
            maxLines: 8,
            decoration: const InputDecoration(hintText: '描述你想让 Codex 完成的工作…'),
          ),
          const Spacer(),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: ink,
              minimumSize: const Size.fromHeight(55),
            ),
            onPressed: busy || project == null || !widget.client.connected
                ? null
                : () async {
                    if (prompt.text.trim().isEmpty) return;
                    setState(() => busy = true);
                    try {
                      await widget.client.createSession(
                        project!['path'].toString(),
                        prompt.text.trim(),
                      );
                      await widget.client.send(prompt.text.trim(), []);
                      if (context.mounted) {
                        Navigator.pushReplacement(
                          context,
                          MaterialPageRoute(
                            builder: (_) => ChatPage(widget.client),
                          ),
                        );
                      }
                    } catch (e) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(
                          context,
                        ).showSnackBar(SnackBar(content: Text(e.toString())));
                      }
                    } finally {
                      if (mounted) setState(() => busy = false);
                    }
                  },
            child: Text(busy ? '正在创建…' : '开始对话  →'),
          ),
        ],
      ),
    ),
  );
}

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
  final input = TextEditingController(), scroll = ScrollController();
  final uploads = <UploadItem>[];
  bool uploading = false;
  bool awayFromBottom = false;
  @override
  void initState() {
    super.initState();
    widget.client.addListener(update);
    restoreQueue();
    scroll.addListener(() {
      final away = scroll.hasClients && scroll.position.extentAfter > 120;
      if (away != awayFromBottom && mounted) {
        setState(() => awayFromBottom = away);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => jumpLatest());
  }

  void jumpLatest() {
    if (mounted && scroll.hasClients) {
      scroll.jumpTo(scroll.position.maxScrollExtent);
    }
  }

  String get queueKey => 'upload-queue-${widget.client.currentSession ?? ''}';
  Future<void> saveQueue() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      queueKey,
      jsonEncode(uploads.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> restoreQueue() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(queueKey);
    if (raw == null || !mounted) return;
    try {
      final data = jsonDecode(raw) as List;
      uploads.addAll(
        data.whereType<Map>().map(
          (e) => UploadItem.fromJson(Map<String, dynamic>.from(e)),
        ),
      );
      for (final item in uploads) {
        if (!await item.file.exists()) item.error = '手机上的原文件已不存在';
      }
      setState(() {});
      await processUploads();
    } catch (_) {}
  }

  void update() {
    final follow = !scroll.hasClients || scroll.position.extentAfter < 100;
    if (mounted) setState(() {});
    if (follow) {
      WidgetsBinding.instance.addPostFrameCallback((_) => jumpLatest());
    }
  }

  @override
  void dispose() {
    widget.client.removeListener(update);
    input.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> pick(FileType type) async {
    final result = await FilePicker.pickFiles(type: type);
    if (result.isEmpty) return;
    if (type == FileType.image &&
        result.length +
                uploads.where((e) => e.mime.startsWith('image/')).length >
            30) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('一次最多选择 30 张图片')));
      }
      return;
    }
    for (final f in result) {
      String? local = f.path;
      if (local == null) {
        final temp = await getTemporaryDirectory();
        local =
            '${temp.path}${Platform.pathSeparator}${DateTime.now().microsecondsSinceEpoch}-${f.name.replaceAll(RegExp(r'[/\\]'), '_')}';
        await f.xFile.saveTo(local);
      }
      final mime = type == FileType.image
          ? 'image/${f.extension == 'jpg' ? 'jpeg' : (f.extension ?? 'jpeg')}'
          : type == FileType.video
          ? 'video/${f.extension ?? 'mp4'}'
          : 'application/octet-stream';
      uploads.add(UploadItem(File(local), f.name, mime));
    }
    setState(() {});
    await saveQueue();
    await processUploads();
  }

  Future<void> processUploads() async {
    if (uploading) return;
    uploading = true;
    for (final item
        in uploads
            .where((e) => e.attachment == null && e.error == null)
            .toList()) {
      try {
        item.attachment = await widget.client.upload(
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
        item.error = e.toString();
      }
      if (mounted) setState(() {});
      await saveQueue();
    }
    uploading = false;
    if (mounted) setState(() {});
  }

  void send() async {
    final text = input.text.trim();
    if (text.isEmpty && uploads.isEmpty) return;
    if (uploads.any((e) => e.attachment == null)) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请等待上传完成或移除失败文件')));
      return;
    }
    try {
      await widget.client.send(
        text,
        uploads.map((e) => e.attachment!).toList(),
      );
      input.clear();
      uploads.clear();
      setState(() {});
      await saveQueue();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (scroll.hasClients) {
          scroll.animateTo(
            scroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOut,
          );
        }
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    final match = c.sessions.where((e) => e['sessionId'] == c.currentSession);
    final title = match.isEmpty
        ? 'Codex 会话'
        : match.first['sessionTitle']?.toString() ?? 'Codex 会话';
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
            ),
            Text(
              c.connected ? (c.busy ? 'Codex 正在工作' : '已连接') : '连接中断 · 正在重连',
              style: TextStyle(
                fontSize: 11,
                color: c.connected ? teal : Colors.orange,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(onPressed: c.loadHistory, icon: const Icon(Icons.refresh)),
          IconButton(onPressed: showTasks, icon: const Icon(Icons.checklist)),
        ],
      ),
      body: Column(
        children: [
          if (awayFromBottom)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: jumpLatest,
                icon: const Icon(Icons.arrow_downward, size: 17),
                label: const Text('回到最新消息'),
              ),
            ),
          if (c.permissions.isNotEmpty) permissionCard(c, c.permissions.first),
          Expanded(
            child: ListView.builder(
              controller: scroll,
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 20),
              itemCount: c.messages.length + (c.streaming.isNotEmpty ? 1 : 0),
              itemBuilder: (_, i) => i == c.messages.length
                  ? message({'kind': 'assistant', 'content': c.streaming}, true)
                  : message(c.messages[i], false),
            ),
          ),
          if (c.deliveryStatus.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
              child: Row(children: [
                if (c.busy) const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 8),
                Expanded(child: Text(c.deliveryStatus, style: const TextStyle(color: muted, fontSize: 12))),
              ]),
            ),
          ModelControls(c),
          if (uploads.isNotEmpty)
            Container(
              constraints: const BoxConstraints(maxHeight: 155),
              color: Colors.white,
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: uploads.length,
                itemBuilder: (_, i) {
                  final item = uploads[i];
                  return ListTile(
                    dense: true,
                    leading: item.mime.startsWith('image/')
                        ? ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: Image.file(
                              item.file,
                              width: 40,
                              height: 40,
                              fit: BoxFit.cover,
                              cacheWidth: 160,
                              errorBuilder: (_, _, _) =>
                                  const Icon(Icons.image_outlined, color: teal),
                            ),
                          )
                        : Icon(
                            item.mime.startsWith('image/')
                                ? Icons.image_outlined
                                : item.mime.startsWith('video/')
                                ? Icons.movie_outlined
                                : Icons.insert_drive_file_outlined,
                            color: teal,
                          ),
                    title: Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: item.error == null
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.attachment != null
                                    ? '上传完成'
                                    : '已上传 \${(item.progress * 100).round()}%',
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: muted,
                                ),
                              ),
                              const SizedBox(height: 4),
                              LinearProgressIndicator(
                                value: item.progress,
                                color: teal,
                                backgroundColor: border,
                              ),
                            ],
                          )
                        : const Text(
                            '上传失败 · 点击重试',
                            style: TextStyle(color: Colors.red),
                          ),
                    onTap: item.error == null
                        ? null
                        : () {
                            setState(() => item.error = null);
                            saveQueue();
                            processUploads();
                          },
                    trailing: IconButton(
                      onPressed: () => setState(() {
                        item.cancelled = true;
                        uploads.remove(item);
                        saveQueue();
                      }),
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  );
                },
              ),
            ),
          Container(
            color: Colors.white,
            padding: EdgeInsets.fromLTRB(
              12,
              9,
              12,
              MediaQuery.paddingOf(context).bottom + 10,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton.filledTonal(
                  onPressed: attachmentSheet,
                  icon: const Icon(Icons.add),
                  tooltip: '添加图片、视频或文件',
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: input,
                    minLines: 1,
                    maxLines: 5,
                    decoration: const InputDecoration(
                      hintText: '发送给 Codex…',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  style: IconButton.styleFrom(backgroundColor: ink),
                  onPressed: c.busy ? c.abort : send,
                  icon: Icon(c.busy ? Icons.stop : Icons.arrow_upward),
                  tooltip: c.busy ? '停止' : '发送',
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget message(Map<String, dynamic> item, bool live) {
    final kind = item['kind']?.toString() ?? item['type']?.toString() ?? '';
    final user = item['role'] == 'user' || kind == 'user';
    final tool = kind == 'tool_use';
    final content =
        item['content']?.toString() ?? item['toolInput']?.toString() ?? '';
    if (kind == 'thinking') {
      if (content.isEmpty) return const SizedBox.shrink();
      return Align(
        alignment: Alignment.centerLeft,
        child: Container(
          margin: const EdgeInsets.only(bottom: 12),
          constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .9),
          child: Card(
            color: const Color(0xFFF0F3F2),
            elevation: 0,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            child: ExpansionTile(
              dense: true,
              leading: const Icon(Icons.psychology_outlined, color: teal, size: 20),
              title: const Text('思考过程', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ink)),
              childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              children: [Align(alignment: Alignment.centerLeft, child: SelectableText(content, style: const TextStyle(color: muted, height: 1.5)))],
            ),
          ),
        ),
      );
    }
    if (content.isEmpty && !tool) return const SizedBox.shrink();
    return Align(
      alignment: user ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(15),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * .88,
        ),
        decoration: BoxDecoration(
          color: user
              ? ink
              : tool
              ? const Color(0xFFE8F3F0)
              : Colors.transparent,
          border: tool ? Border.all(color: border) : null,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!user)
              Text(
                tool ? item['toolName']?.toString() ?? '工具调用' : 'CODEX',
                style: const TextStyle(
                  color: teal,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.2,
                ),
              ),
            if (!user) const SizedBox(height: 7),
            if (user && item['_localPending'] == true)
              const Padding(
                padding: EdgeInsets.only(bottom: 6),
                child: Text('你 · 刚刚发送', style: TextStyle(color: Color(0xFFB9D9D4), fontSize: 10, fontWeight: FontWeight.w700)),
              ),
            if (!user && !tool) MarkdownBody(data: content, selectable: true)
            else SelectableText(
              content,
              style: TextStyle(
                color: user ? Colors.white : ink,
                fontFamily: tool ? 'monospace' : null,
                height: 1.5,
              ),
            ),
            if (live)
              const Padding(
                padding: EdgeInsets.only(top: 7),
                child: SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget permissionCard(CloudClient c, Map<String, dynamic> p) => Container(
    margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: const Color(0xFFFFF7E8),
      borderRadius: BorderRadius.circular(18),
      border: Border.all(color: const Color(0xFFE9C88E)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Row(
          children: [
            Icon(Icons.verified_user_outlined, color: Color(0xFF9D6E17)),
            SizedBox(width: 8),
            Text('等待你的批准', style: TextStyle(fontWeight: FontWeight.w800)),
          ],
        ),
        const SizedBox(height: 8),
        Text(p['toolName']?.toString() ?? '工具操作'),
        Text(
          p['input']?.toString() ?? '',
          maxLines: 4,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            OutlinedButton(
              onPressed: () => c.approve(p['requestId'].toString(), false),
              child: const Text('拒绝'),
            ),
            const SizedBox(width: 10),
            FilledButton(
              onPressed: () => c.approve(p['requestId'].toString(), true),
              child: const Text('允许一次'),
            ),
          ],
        ),
      ],
    ),
  );
  void attachmentSheet() => showModalBottomSheet(
    context: context,
    showDragHandle: true,
    builder: (_) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 4, 18, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '添加到对话',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
            ),
            const SizedBox(height: 12),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined, color: teal),
              title: const Text('图片'),
              subtitle: const Text('一次可选 30 张'),
              onTap: () {
                Navigator.pop(context);
                pick(FileType.image);
              },
            ),
            ListTile(
              leading: const Icon(Icons.videocam_outlined, color: teal),
              title: const Text('视频'),
              subtitle: const Text('上传到电脑供 Codex 读取'),
              onTap: () {
                Navigator.pop(context);
                pick(FileType.video);
              },
            ),
            ListTile(
              leading: const Icon(Icons.upload_file_outlined, color: teal),
              title: const Text('文件'),
              subtitle: const Text('单个文件最大 1 GB，分块上传'),
              onTap: () {
                Navigator.pop(context);
                pick(FileType.any);
              },
            ),
          ],
        ),
      ),
    ),
  );
  void showTasks() => showModalBottomSheet(
    context: context,
    showDragHandle: true,
    builder: (_) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '任务动态',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 14),
            for (final e
                in widget.client.messages
                    .where((m) => m['kind'] == 'tool_use')
                    .toList()
                    .reversed
                    .take(8))
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.check_circle_outline, color: teal),
                title: Text(e['toolName']?.toString() ?? '工具调用'),
                subtitle: Text(
                  e['toolInput']?.toString() ?? '',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (widget.client.messages
                .where((m) => m['kind'] == 'tool_use')
                .isEmpty)
              const Text('暂无工具调用', style: TextStyle(color: muted)),
          ],
        ),
      ),
    ),
  );
}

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
      final results = await Future.wait<dynamic>([
        widget.client.projectFiles(id),
        widget.client.gitStatus(id),
      ]);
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
      title: Text(widget.project['displayName']?.toString() ?? '项目'),
      actions: [IconButton(onPressed: load, icon: const Icon(Icons.refresh))],
    ),
    body: Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
          child: SurfaceCard(
            child: Row(
              children: [
                const Icon(Icons.folder_open, color: teal),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    widget.project['path']?.toString() ?? '',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: muted, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ),
        SegmentedButton<int>(
          segments: const [
            ButtonSegment(
              value: 0,
              label: Text('文件'),
              icon: Icon(Icons.folder_outlined),
            ),
            ButtonSegment(
              value: 1,
              label: Text('Git 改动'),
              icon: Icon(Icons.difference_outlined),
            ),
          ],
          selected: {tab},
          onSelectionChanged: (v) => setState(() => tab = v.first),
        ),
        Expanded(
          child: loading
              ? const Center(child: CircularProgressIndicator())
              : error != null
              ? Center(child: Text(error!))
              : tab == 0
              ? ListView(children: files.map((f) => fileNode(f, 0)).toList())
              : gitView(),
        ),
      ],
    ),
    floatingActionButton: FloatingActionButton.extended(
      backgroundColor: ink,
      foregroundColor: Colors.white,
      onPressed: () => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => NewChatPage(widget.client, widget.project),
        ),
      ),
      icon: const Icon(Icons.add),
      label: const Text('新建 Codex 会话'),
    ),
  );
  Widget fileNode(Map<String, dynamic> node, int depth) {
    final children = node['children'];
    final folder = node['type'] == 'directory';
    if (folder) {
      return ExpansionTile(
        tilePadding: EdgeInsets.only(left: 18.0 + depth * 9, right: 18),
        leading: const Icon(Icons.folder_outlined, color: teal, size: 21),
        title: Text(
          node['name']?.toString() ?? '',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        children: children is List
            ? children
                  .whereType<Map>()
                  .map((e) => fileNode(Map<String, dynamic>.from(e), depth + 1))
                  .toList()
            : [],
      );
    }
    return ListTile(
      contentPadding: EdgeInsets.only(left: 23.0 + depth * 12, right: 18),
      leading: const Icon(
        Icons.insert_drive_file_outlined,
        size: 20,
        color: muted,
      ),
      title: Text(
        node['name']?.toString() ?? '',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => FilePage(
            widget.client,
            id,
            node['path'].toString(),
            node['name'].toString(),
          ),
        ),
      ),
    );
  }

  Widget gitView() {
    if (git['error'] != null) {
      return Center(child: Text(git['error'].toString()));
    }
    final changed = <String>{};
    for (final key in ['modified', 'added', 'deleted', 'untracked', 'staged']) {
      final entries = git[key];
      if (entries is List) {
        for (final item in entries) {
          changed.add(
            item is Map
                ? (item['path'] ?? item['file'] ?? '').toString()
                : item.toString(),
          );
        }
      }
    }
    return ListView(
      children: [
        Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            '分支  ${git['branch']?.toString() ?? '—'}',
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w800,
              color: ink,
            ),
          ),
        ),
        if (changed.isEmpty)
          const EmptyState(Icons.check_circle_outline, '工作区干净', '没有待审阅的改动。'),
        for (final file in changed.where((e) => e.isNotEmpty))
          SurfaceCard(
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) =>
                    FilePage(widget.client, id, file, file, startDiff: true),
              ),
            ),
            child: Row(
              children: [
                const Icon(Icons.difference_outlined, color: teal),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    file,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class FilePage extends StatefulWidget {
  final CloudClient client;
  final String projectId, path, name;
  final bool startDiff;
  const FilePage(
    this.client,
    this.projectId,
    this.path,
    this.name, {
    super.key,
    this.startDiff = false,
  });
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

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
    ),
    body: Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('文件内容')),
              ButtonSegment(value: true, label: Text('Diff')),
            ],
            selected: {showDiff},
            onSelectionChanged: (v) => setState(() => showDiff = v.first),
          ),
        ),
        Expanded(
          child: loading
              ? const Center(child: CircularProgressIndicator())
              : error != null
              ? Center(child: Text(error!))
              : SingleChildScrollView(
                  padding: const EdgeInsets.all(15),
                  scrollDirection: Axis.vertical,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SelectableText(
                      showDiff ? (diff.isEmpty ? '没有改动' : diff) : content,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12.5,
                        height: 1.5,
                        color: ink,
                      ),
                    ),
                  ),
                ),
        ),
      ],
    ),
  );
}
