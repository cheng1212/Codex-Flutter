// 会话列表状态徽章与筛选(Dart,与 Flutter 页面解耦,可单测)。

/// 筛选维度(对应参考稿 chips:全部/置顶/归档/项目)。
enum SessionFilter { all, pinned, archived, project }

/// 缺失或未知引擎归 Codex，兼容存量会话。
const String kEngineCodex = 'codex';
const String kEngineOpencode = 'opencode';
const String kEngineClaude = 'claude';
const String kEngineWorkbuddy = 'workbuddy';
const List<String> kEngines = [
  kEngineCodex,
  kEngineOpencode,
  kEngineClaude,
  kEngineWorkbuddy,
];

String normalizeEngine(Object? engine) => switch (engine) {
      kEngineOpencode => kEngineOpencode,
      kEngineClaude => kEngineClaude,
      kEngineWorkbuddy => kEngineWorkbuddy,
      _ => kEngineCodex,
    };

String engineOf(Map<String, dynamic> session) => normalizeEngine(session['engine']);

String engineLabel(Object? engine) => switch (normalizeEngine(engine)) {
      kEngineOpencode => 'OpenCode',
      kEngineClaude => 'Claude Code',
      kEngineWorkbuddy => 'WorkBuddy',
      _ => 'Codex',
    };

bool isOpencode(Object? engine) => normalizeEngine(engine) == kEngineOpencode;
bool isCodex(Object? engine) => normalizeEngine(engine) == kEngineCodex;
bool supportsThinking(Object? engine) =>
    !isOpencode(engine) && normalizeEngine(engine) != kEngineWorkbuddy;

/// 「未分类」哨兵:项目 tab 点未分类卡片时作为 project 传入,
/// filterSessions 据此只保留没有项目归属的会话(AppBar 显示为「未分类」)。
const String kUncategorizedProject = '__uncategorized__';

/// A-H4 明文连接判定:地址无 scheme 时登录页默认补 http://,所以
/// 「192.168.1.5:3005」也算明文;只有 https:// 是加密连接。
/// 空地址不算(还没填,不必先警告)。
bool isCleartextBaseUrl(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return false;
  final uri = Uri.tryParse(s.contains('://') ? s : 'http://$s');
  return uri != null && uri.scheme.toLowerCase() != 'https';
}

/// 明文连接警告文案(登录页/AppShell/聊天页共用口径)。
/// 这是缓解不是修复:服务端无 TLS 时,局域网内令牌与会话内容仍未加密。
const String kCleartextWarning =
    '明文连接(http):令牌与会话内容在局域网内未加密传输,同网络设备可能嗅探。仅在可信局域网使用;公网访问请改用 https://(如反向代理)。';

/// 兼容读取:服务端 snake_case / 部分客户端 camelCase。
dynamic fieldOf(Map<String, dynamic> s, List<String> keys) {
  for (final k in keys) {
    final v = s[k];
    if (v != null) return v;
  }
  return null;
}

/// Token 数按量级自适应单位(不是一律转兆):
/// <1000 原数(`872`);百万内 K(`1.2K`/`482K`);十亿内 M 即兆(`12.3M`/`104.8M`);
/// 再往上 G。数值 ≥100(该单位)取整,否则留一位小数。
String fmtTokens(num n) {
  if (n < 1000) return '$n';
  String f(double v) => v >= 100 ? v.round().toString() : v.toStringAsFixed(1);
  if (n < 1000000) return '${f(n / 1000)}K';
  if (n < 1000000000) return '${f(n / 1000000)}M';
  return '${f(n / 1000000000)}G';
}

List<String> tagsOf(Map<String, dynamic> s) {
  final raw = fieldOf(s, ['tags']);
  if (raw is List) return [for (final t in raw) '$t'];
  if (raw is String && raw.isNotEmpty) {
    try {
      final decoded = raw.replaceAll('&#39;', "'").replaceAll('&quot;', '"');
      if (decoded.startsWith('[')) {
        final inner = decoded.substring(1, decoded.length - 1);
        if (inner.trim().isEmpty) return const [];
        return inner.split(',').map((e) => e.trim().replaceAll('"', '').replaceAll("'", '')).where((e) => e.isNotEmpty).toList();
      }
    } catch (_) {
      return const [];
    }
  }
  return const [];
}

/// 状态徽章:label + 语义色(kind 与 theme.dart 角色色对应)。
({String label, String kind})? statusBadgeOf(Map<String, dynamic> s) {
  if (fieldOf(s, ['isRunning']) == true) return (label: '进行中', kind: 'running');
  switch ('${fieldOf(s, ['last_status', 'lastStatus']) ?? ''}') {
    case 'success':
      return (label: '已完成', kind: 'done');
    case 'error':
      return (label: '失败', kind: 'failed');
    case 'aborted':
    case 'interrupted':
      return (label: '已暂停', kind: 'paused');
    default:
      return (label: '已结束', kind: 'ended');
  }
}

bool _archivedOf(Map<String, dynamic> s) {
  final v = fieldOf(s, ['archived']);
  return v == 1 || v == true;
}

bool _pinnedOf(Map<String, dynamic> s) {
  final v = fieldOf(s, ['isPinned', 'is_pinned']);
  return v == 1 || v == true;
}

/// 会话排序:置顶优先(服务端 listSessions 本就 is_pinned 在前,但 App 若再按
/// 纯时间重排会把置顶冲掉 —— 置顶只 bump 一次 updated_at,别的会话一更新就沉),
/// 同组内按所选维度倒序(最近更新 updated_at / 最近创建 created_at)。
/// 不改入参,返回新列表。
List<Map<String, dynamic>> sortSessions(
  List<Map<String, dynamic>> sessions, {
  required bool byCreated,
}) {
  final key = byCreated ? 'created_at' : 'updated_at';
  return [...sessions]..sort((a, b) {
      final pa = _pinnedOf(a);
      final pb = _pinnedOf(b);
      if (pa != pb) return pa ? -1 : 1;
      return '${b[key] ?? ''}'.compareTo('${a[key] ?? ''}');
    });
}

/// 按引擎 + 维度 + 关键词过滤(标题/预览/项目名/模型/引擎包含,大小写不敏感)。
/// [engine] 为 null 时不过滤引擎(兼容旧调用);给了就与搜索/置顶/归档/项目叠加。
List<Map<String, dynamic>> filterSessions(
  List<Map<String, dynamic>> sessions, {
  required SessionFilter filter,
  String? query,
  String? project,
  String? engine,
}) {
  final q = (query ?? '').trim().toLowerCase();
  bool matchQuery(Map<String, dynamic> s) {
    if (q.isEmpty) return true;
    final preview = '${fieldOf(s, ['last_preview', 'lastMessage', 'last_message'])}';
    final hay = '${s['title'] ?? ''} $preview ${s['project'] ?? ''} ${s['model'] ?? ''} ${engineOf(s)} ${engineLabel(engineOf(s))} ${tagsOf(s).join(' ')}'.toLowerCase();
    return hay.contains(q);
  }

  return sessions.where((s) {
    if (engine != null && engineOf(s) != normalizeEngine(engine)) return false;
    final archived = _archivedOf(s);
    switch (filter) {
      case SessionFilter.all:
        if (archived) return false;
      case SessionFilter.pinned:
        if (archived || !_pinnedOf(s)) return false;
      case SessionFilter.archived:
        if (!archived) return false;
      case SessionFilter.project:
        if (archived) return false;
        if (project == kUncategorizedProject) {
          if ('${s['project'] ?? ''}'.isNotEmpty) return false; // 未分类 = 无项目归属
        } else if (project != null && '${s['project'] ?? ''}' != project) {
          return false;
        }
    }
    return matchQuery(s);
  }).toList();
}

/// 倒计时格式:1天2小时 / 2小时03分 / 5分12秒 / 8秒。
String formatCountdown(Duration d) {
  if (d.isNegative) return '已到点';
  if (d.inDays > 0) return '${d.inDays}天${d.inHours % 24}小时';
  if (d.inHours > 0) return '${d.inHours}小时${(d.inMinutes % 60).toString().padLeft(2, '0')}分';
  if (d.inMinutes > 0) return '${d.inMinutes}分${(d.inSeconds % 60).toString().padLeft(2, '0')}秒';
  return '${d.inSeconds}秒';
}

String _clock(DateTime t) =>
    '${t.month}月${t.day}日 ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// 定时任务下次触发文案:本地钟表时刻 + 剩余倒计时;
/// 已过点只给时刻(服务端调度器下次扫描时补触发);空/坏值给「无排期」。
String cronNextLabel(String? nextFireIso, DateTime now) {
  final t = DateTime.tryParse(nextFireIso ?? '')?.toLocal();
  if (t == null) return '无排期';
  final d = t.difference(now);
  return d.isNegative ? _clock(t) : '${_clock(t)} · ${formatCountdown(d)}后';
}

/// 循环任务的 7 天自动过期文案;一次性任务/无创建时间不显示(返回 null)。
String? cronExpiryLabel(String? createdAtIso, {required bool recurring}) {
  if (!recurring) return null;
  final t = DateTime.tryParse(createdAtIso ?? '')?.toLocal();
  if (t == null) return null;
  return '${_clock(t.add(const Duration(days: 7)))} 自动过期';
}

/// 会话相位:状态 chip 与发送/停止按钮的唯一判据。
/// 连接不在位时一律「断线」——运行中状态在断网期间会冻结成假象
/// (complete 事件永远到不了),此时停止无效、发送必败,UI 不许装作还在运行。
String chatPhase({required bool running, required bool hasPermission, required bool socketOpen}) {
  if (!socketOpen) return 'reconnecting';
  if (hasPermission) return 'permission';
  if (running) return 'running';
  return 'idle';
}

/// 项目 cwd 拼接:分隔符认服务器的(总目录里带 \ 就是 Windows 路径),
/// 手机端是 Android,不能用本机分隔符。
String joinProjectCwd(String root, String name) {
  if (root.isEmpty) return name;
  if (root.endsWith('\\') || root.endsWith('/')) return '$root$name';
  final sep = root.contains('\\') ? '\\' : '/';
  return '$root$sep$name';
}

/// 推理强度中文标签(Codex model_reasoning_effort 取值)。
const Map<String, String> kEffortLabels = {
  'none': '关',
  'minimal': '最低',
  'low': '低',
  'medium': '中',
  'high': '高',
  'xhigh': '极高',
  'max': '最大',
  'ultra': '超高',
};

/// 服务端 /api/models/grouped 里该模型声明的推理强度(efforts);找不到返回 null。
List<String>? effortsOf(List<Map<String, dynamic>> groups, String modelId) {
  for (final g in groups) {
    final models = g['models'];
    if (models is! List) continue;
    for (final m in models) {
      if (m is Map && '${m['id']}' == modelId) {
        final e = m['efforts'];
        if (e is List) return [for (final x in e) if (x is String && x.isNotEmpty) x];
        return null;
      }
    }
  }
  return null;
}

/// 「思考等级」= Codex 的推理强度(reasoning effort),选项随模型变:
/// 优先用服务端给的该模型可选值(来自 ~/.codex/models_cache.json),拿不到退回 低/中/高/极高。
/// value 原样随 chat.send 的 options.thinking 发给服务端;不选(null)= 模型默认强度。
List<(String, String)> thinkingOptionsFor(String modelId, {List<String>? efforts}) {
  final list = (efforts == null || efforts.isEmpty) ? const ['low', 'medium', 'high', 'xhigh'] : efforts;
  return [for (final e in list) (kEffortLabels[e] ?? e, e)];
}

/// 权限模式(Codex 语义,服务端据此选沙箱):(取值, 短标签, 说明)。
/// - default:workspace-write 沙箱自动跑,越界写/联网被拦 → 回合末弹「放开沙箱」卡,批准后以完全访问重试;
/// - plan:read-only 沙箱只出计划,回合末弹「批准计划」卡,批准后切回 default 执行;
/// - dontAsk:同样 workspace-write 沙箱,被拦就拦了,不弹提权卡;
/// - bypassPermissions:danger-full-access,不设沙箱,MCP 工具自动批准。
const List<(String, String, String)> kPermissionModes = [
  ('default', '工作区沙箱', '工作区内读写自动跑;越界写或联网被拦时,回合结束弹「放开沙箱」卡,批准后重试'),
  ('plan', '计划模式', '只读调研、先出计划,批准后再动手'),
  ('dontAsk', '沙箱不提权', '同样在工作区沙箱里跑,被拦就算了,不弹「放开沙箱」卡'),
  ('bypassPermissions', '完全访问', '不设沙箱,命令和 MCP 工具全部放行,慎用'),
];

/// 权限模式(OpenCode 语义):同一个四档取值,真实含义与 Codex 沙箱完全不同,
/// 标签/说明必须如实写,不能借用「工作区沙箱/完全访问」那套说法。
/// - default/dontAsk:build agent、不自动批准;非交互运行里需要确认(ask)的
///   操作会被 OpenCode 直接拒绝,不会弹审批卡(两档当前实际效果相同);
/// - plan:plan agent,只出计划;
/// - bypassPermissions:build agent + 自动批准,但显式 deny 规则仍然生效。
const List<(String, String, String)> kOpenCodePermissionModes = [
  ('default', '默认权限', 'build agent;需要确认(ask)的操作会被拒绝,不会弹审批卡'),
  ('plan', '计划模式', 'plan agent,只读调研、先出计划,不直接动手'),
  ('dontAsk', '不询问', 'build agent;需要确认(ask)的操作直接被拒绝,不会弹审批卡'),
  ('bypassPermissions', '自动批准', '自动批准非拒绝权限;显式 deny 规则仍然生效,慎用'),
];

const List<(String, String, String)> kClaudePermissionModes = [
  ('default', '默认审批', '由 Claude Code 处理默认权限；需要确认时显示原生审批卡'),
  ('plan', '计划模式', '先调研和制定计划，经批准后再执行'),
  ('dontAsk', '不询问', '需要询问的工具请求不弹批准卡，由 Claude Code 拒绝'),
  ('bypassPermissions', '跳过审批', '使用 Claude Code 的跳过权限提示模式'),
];

const List<(String, String, String)> kWorkbuddyPermissionModes = [
  ('default', 'CLI 权限', '权限由 WorkBuddy CLI 处理，CodeX Remote 不自动批准工具。'),
];

List<(String, String, String)> permissionModesFor(Object? engine) =>
    switch (normalizeEngine(engine)) {
      kEngineOpencode => kOpenCodePermissionModes,
      kEngineClaude => kClaudePermissionModes,
      kEngineWorkbuddy => kWorkbuddyPermissionModes,
      _ => kPermissionModes,
    };

/// 归一权限模式:四个有效值原样;旧版存下的 acceptEdits/auto、空值与未知值 → default。
String normalizePermissionMode(Object? mode) {
  final m = mode == null ? '' : '$mode';
  for (final (value, _, _) in kPermissionModes) {
    if (value == m) return m;
  }
  return 'default';
}

/// 权限模式短标签(先归一;标签随引擎)。
String permissionModeLabel(Object? mode, {Object? engine}) {
  final m = normalizePermissionMode(mode);
  final modes = permissionModesFor(engine);
  return modes.firstWhere((e) => e.$1 == m, orElse: () => modes.first).$2;
}

/// 刷新按钮说明:Codex 是从转录补回,OpenCode 只是重载服务器保存的记录
/// (服务端 reload 对 OpenCode 是 DB 权威的 no-op),文案不能混。
String reloadTooltip(Object? engine) => !isCodex(engine)
    ? '刷新:重新加载服务器保存的会话记录'
    : '全量重载:从 Codex 转录补回丢失消息';

/// 刷新完成回执([merged] 为服务端补回条数;负数 = 重载接口失败后本地重建)。
String reloadResultLabel(Object? engine, int merged) {
  if (!isCodex(engine)) {
    return switch (merged) {
      > 0 => '完整重载:补回 $merged 条消息',
      == 0 => '已刷新会话记录',
      _ => '已重新加载会话记录',
    };
  }
  return switch (merged) {
    > 0 => '完整重载:补回 $merged 条丢失消息',
    == 0 => '已对齐 Codex 转录,没有缺失消息',
    _ => '已按 Codex 转录重建(清掉了 ${-merged} 条旧进程残留事件)',
  };
}
