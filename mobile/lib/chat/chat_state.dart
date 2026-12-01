// 聊天时间线：服务端事件 / 历史记录 → 界面行。
// 纯 Dart，不依赖 Flutter，方便单测；CloudClient 持有一份实例并在事件到达时调用。
import 'dart:convert';

/// 用户消息的投递状态（气泡下方的小字就是按它显示的）。
enum SendState {
  /// 会话正在回复，排在队列里，回复结束后自动发出
  queued,

  /// 连接断开，等重连后自动发出
  waitingConnection,

  /// 已写入 WebSocket，等服务端 message_accepted
  sending,

  /// 服务端已接收
  delivered,

  /// 发送失败（超时或被服务端拒绝），可重发
  failed,
}

enum ToolState { running, done, failed }

/// 一轮对话所处阶段，决定输入框按钮和底部“正在…”提示。
enum RunPhase {
  idle,

  /// 消息已发出，等服务端确认
  sending,

  /// 服务端已接收，正在启动 Codex
  accepted,

  /// Codex 在思考 / 跑工具，还没开始回复正文
  working,

  /// 正文正在流式输出
  replying,

  /// 用户点了停止，等服务端落定
  stopping,
}

sealed class ChatItem {
  final String id;
  final DateTime? time;
  const ChatItem(this.id, this.time);
}

class UserItem extends ChatItem {
  final String text;
  final List<Map<String, dynamic>> attachments;
  final SendState state;
  final String? error;

  /// 本机发出、还没在历史记录里对上号的消息
  final bool local;
  const UserItem(
    super.id,
    super.time, {
    required this.text,
    this.attachments = const [],
    this.state = SendState.delivered,
    this.error,
    this.local = false,
  });

  UserItem copyWith({SendState? state, String? error, bool clearError = false}) => UserItem(
        id,
        time,
        text: text,
        attachments: attachments,
        state: state ?? this.state,
        error: clearError ? null : (error ?? this.error),
        local: local,
      );
}

class AssistantItem extends ChatItem {
  final String text;
  const AssistantItem(super.id, super.time, this.text);
}

class ThinkingItem extends ChatItem {
  final String text;
  const ThinkingItem(super.id, super.time, this.text);
}

class ToolItem extends ChatItem {
  final String toolId;
  final String name;
  final dynamic input;
  final String output;
  final int? exitCode;
  final ToolState state;
  final String? server;
  const ToolItem(
    super.id,
    super.time, {
    required this.toolId,
    required this.name,
    this.input,
    this.output = '',
    this.exitCode,
    this.state = ToolState.done,
    this.server,
  });

  ToolItem merge({String? output, int? exitCode, ToolState? state}) => ToolItem(
        id,
        time,
        toolId: toolId,
        name: name,
        input: input,
        output: (output == null || output.isEmpty) ? this.output : output,
        exitCode: exitCode ?? this.exitCode,
        state: state ?? this.state,
        server: server,
      );
}

/// 错误或中性提示（如“已停止生成”）。neutral = 琥珀色提示，不是红色错误。
class NoticeItem extends ChatItem {
  final String text;
  final bool neutral;

  /// 是否在卡片上给“重试”按钮（重发上一条用户消息）
  final bool retryable;
  const NoticeItem(super.id, super.time, this.text, {this.neutral = false, this.retryable = false});
}

/// 一轮回复结束后的用量小字：输入（不含缓存）· 输出 · 缓存 · 用时。
class UsageItem extends ChatItem {
  final int input, output, cached;
  final int? durationMs;
  const UsageItem(super.id, super.time, {required this.input, required this.output, required this.cached, this.durationMs});

  /// 服务端字段：inputTokens 含缓存命中，cachedTokens 是其中命中缓存的部分。
  static UsageItem? fromBudget(String id, DateTime? time, Map budget) {
    int n(dynamic v) => v is num ? v.round() : int.tryParse('${v ?? ''}') ?? 0;
    final input = n(budget['inputTokens']);
    final cached = n(budget['cachedTokens']);
    final output = n(budget['outputTokens']);
    if (input + output <= 0) return null;
    final d = budget['durationMs'];
    return UsageItem(id, time,
        input: (input - cached).clamp(0, input), output: output, cached: cached, durationMs: d is num ? d.round() : null);
  }
}

DateTime? parseTime(dynamic v) {
  if (v is String && v.isNotEmpty) return DateTime.tryParse(v)?.toLocal();
  if (v is int) return DateTime.fromMillisecondsSinceEpoch(v);
  return null;
}

String stringify(dynamic v) {
  if (v == null) return '';
  if (v is String) return v;
  // MCP 结果常见形状：{content:[{type:text,text:...}]}
  if (v is Map && v['content'] is List) {
    final parts = (v['content'] as List)
        .whereType<Map>()
        .map((p) => p['text']?.toString() ?? '')
        .where((t) => t.isNotEmpty)
        .toList();
    if (parts.isNotEmpty) return parts.join('\n');
  }
  try {
    return const JsonEncoder.withIndent('  ').convert(v);
  } catch (_) {
    return v.toString();
  }
}

/// 工具入参：可能是 Map、JSON 字符串、列表（文件改动）。统一尽量解成结构。
dynamic decodeInput(dynamic v) {
  if (v is String) {
    final t = v.trim();
    if (t.startsWith('{') || t.startsWith('[')) {
      try {
        return jsonDecode(t);
      } catch (_) {}
    }
  }
  return v;
}

ToolState toolStateOf(Map<String, dynamic> e) {
  final status = e['status']?.toString() ?? '';
  final result = e['toolResult'];
  final exit = e['exitCode'];
  if (status == 'failed' || status == 'declined') return ToolState.failed;
  if (e['error'] != null && e['error'].toString().isNotEmpty) return ToolState.failed;
  if (result is Map && result['isError'] == true) return ToolState.failed;
  if (exit is int && exit != 0) return ToolState.failed;
  if (status == 'in_progress' || status == 'running') return ToolState.running;
  return ToolState.done;
}

String toolOutputOf(Map<String, dynamic> e) {
  final result = e['toolResult'];
  for (final v in [e['output'], if (result is Map) result['content'], e['result'], e['error']]) {
    final s = stringify(v);
    if (s.trim().isNotEmpty) return s;
  }
  return '';
}

bool _isUser(Map<String, dynamic> e) => e['role'] == 'user' || e['kind'] == 'user';

List<Map<String, dynamic>> _attachmentsOf(Map<String, dynamic> e) {
  final out = <Map<String, dynamic>>[];
  for (final key in ['attachments', 'images', 'files']) {
    final v = e[key];
    if (v is List) {
      for (final a in v) {
        if (a is Map) {
          out.add(Map<String, dynamic>.from(a));
        } else if (a is String) {
          out.add({'name': a.split(RegExp(r'[/\\]')).last, 'path': a});
        }
      }
    }
  }
  return out;
}

/// 把一条规范化消息转成界面行（历史与实时共用）。不认识的返回 null。
ChatItem? itemFromMessage(Map<String, dynamic> e, {required String fallbackId}) {
  final id = e['id']?.toString() ?? fallbackId;
  final time = parseTime(e['timestamp']);
  final kind = e['kind']?.toString() ?? e['type']?.toString() ?? '';
  switch (kind) {
    case 'text':
    case 'message':
    case 'assistant':
    case 'user':
      final text = e['content']?.toString() ?? '';
      if (_isUser(e)) {
        final atts = _attachmentsOf(e);
        if (text.trim().isEmpty && atts.isEmpty) return null;
        return UserItem(id, time, text: text, attachments: atts);
      }
      if (text.trim().isEmpty) return null;
      return AssistantItem(id, time, text);
    case 'thinking':
      final text = e['content']?.toString() ?? e['text']?.toString() ?? '';
      if (text.trim().isEmpty) return null;
      return ThinkingItem(id, time, text);
    case 'tool_use':
      return ToolItem(
        id,
        time,
        toolId: e['toolId']?.toString() ?? id,
        name: e['toolName']?.toString() ?? '工具',
        input: decodeInput(e['toolInput']),
        output: toolOutputOf(e),
        exitCode: e['exitCode'] is int ? e['exitCode'] as int : null,
        state: toolStateOf(e),
        server: e['server']?.toString(),
      );
    case 'error':
      final text = e['content']?.toString() ?? e['error']?.toString() ?? '未知错误';
      return NoticeItem(id, time, text, retryable: true);
    case 'status':
      if (e['text'] == 'turn_usage' && e['tokenBudget'] is Map) {
        return UsageItem.fromBudget(id, time, e['tokenBudget'] as Map);
      }
  }
  return null;
}

/// 一个会话的消息时间线。
class ChatTimeline {
  final List<ChatItem> items = [];

  /// 正在流式输出、尚未落定的正文
  String streaming = '';
  DateTime? streamingSince;
  int _seq = 0;

  String nextId(String prefix) => '$prefix-${DateTime.now().microsecondsSinceEpoch}-${_seq++}';

  void clear() {
    items.clear();
    streaming = '';
    streamingSince = null;
  }

  /// 本机还没被服务端历史“认领”的用户消息（排队、待发、发送中、失败）
  List<UserItem> get localUsers => items.whereType<UserItem>().where((u) => u.local).toList();

  /// 用历史记录整体替换；本机未落库的用户消息按文本对号，对不上的保留在末尾。
  void loadHistory(List<Map<String, dynamic>> history) {
    final locals = localUsers;
    final next = <ChatItem>[];
    for (var i = 0; i < history.length; i++) {
      final e = history[i];
      if (e['kind'] == 'tool_result') {
        final toolId = e['toolId']?.toString();
        final idx = next.lastIndexWhere((x) => x is ToolItem && x.toolId == toolId);
        if (idx >= 0) {
          final t = next[idx] as ToolItem;
          next[idx] = t.merge(
            output: stringify(e['content']),
            state: e['isError'] == true ? ToolState.failed : null,
          );
        }
        continue;
      }
      final item = itemFromMessage(e, fallbackId: 'h$i');
      if (item != null) next.add(item);
    }
    // 认领：历史里出现了同样文本的用户消息 → 本机副本丢弃
    final historyUsers = next.whereType<UserItem>().map((u) => u.text.trim()).toList();
    for (final local in locals) {
      if (local.state == SendState.delivered || local.state == SendState.sending) {
        final at = historyUsers.lastIndexOf(local.text.trim());
        if (at >= 0) {
          historyUsers.removeAt(at);
          continue;
        }
      }
      next.add(local);
    }
    items
      ..clear()
      ..addAll(next);
  }

  void addLocalUser(String id, String text, List<Map<String, dynamic>> attachments, SendState state) {
    items.add(UserItem(id, DateTime.now(), text: text, attachments: attachments, state: state, local: true));
  }

  UserItem? userById(String id) {
    for (final i in items) {
      if (i is UserItem && i.id == id) return i;
    }
    return null;
  }

  void setUserState(String id, SendState state, {String? error}) {
    final idx = items.indexWhere((i) => i is UserItem && i.id == id);
    if (idx < 0) return;
    final u = items[idx] as UserItem;
    items[idx] = u.copyWith(state: state, error: error, clearError: error == null);
  }

  void removeItem(String id) => items.removeWhere((i) => i.id == id);

  /// 把指定用户消息挪到末尾（重发时让它出现在最新位置）
  void moveToEnd(String id) {
    final idx = items.indexWhere((i) => i.id == id);
    if (idx < 0) return;
    final item = items.removeAt(idx);
    items.add(item);
  }

  void appendDelta(String delta) {
    if (delta.isEmpty) return;
    streaming += delta;
    streamingSince ??= DateTime.now();
  }

  /// 流式正文落定成一条助手消息
  void flushStreaming() {
    final text = streaming;
    streaming = '';
    streamingSince = null;
    if (text.trim().isEmpty) return;
    final last = items.isEmpty ? null : items.last;
    if (last is AssistantItem && last.text == text) return;
    items.add(AssistantItem(nextId('a'), DateTime.now(), text));
  }

  /// 实时事件里的工具/思考/错误/正文行；同 toolId 原地更新。
  void addLiveMessage(Map<String, dynamic> e) {
    final item = itemFromMessage(e, fallbackId: nextId('e'));
    if (item == null) return;
    if (item is UserItem) return; // 用户消息由本机乐观行负责，服务端回显不重复加
    if (item is ToolItem) {
      final idx = items.lastIndexWhere((x) => x is ToolItem && x.toolId == item.toolId);
      if (idx >= 0) {
        final old = items[idx] as ToolItem;
        items[idx] = old.merge(output: item.output, exitCode: item.exitCode, state: item.state);
        return;
      }
    }
    if (item is AssistantItem) {
      // 有的路径既发 stream_delta 又发整段 text：流里已经有了就不重复
      if (streaming.trim() == item.text.trim()) return;
      final last = items.isEmpty ? null : items.last;
      if (last is AssistantItem && last.text.trim() == item.text.trim()) return;
    }
    // 工具/思考出现在正文之前：先把已输出的正文落定，保证顺序
    if (item is! AssistantItem && streaming.isNotEmpty) flushStreaming();
    items.add(item);
  }

  /// 实时回合结束时的用量（status/token_budget）
  void addUsage(Map budget) {
    final item = UsageItem.fromBudget(nextId('u'), DateTime.now(), budget);
    if (item == null) return;
    if (streaming.isNotEmpty) flushStreaming();
    items.add(item);
  }

  void addNotice(String text, {bool neutral = false, bool retryable = false}) {
    items.add(NoticeItem(nextId('n'), DateTime.now(), text, neutral: neutral, retryable: retryable));
  }

  /// 最后一条用户消息（错误卡上的“重试”用）
  UserItem? get lastUser {
    for (var i = items.length - 1; i >= 0; i--) {
      final x = items[i];
      if (x is UserItem) return x;
    }
    return null;
  }

  bool get hasRunningTool => items.whereType<ToolItem>().any((t) => t.state == ToolState.running);
}

/// 推理强度的中文名。
String effortLabel(String v) => switch (v) {
      'none' => '关闭',
      'minimal' => '最低',
      'low' => '低',
      'medium' => '中',
      'high' => '高',
      'xhigh' => '很高',
      'max' => '最高',
      'ultra' => '极致',
      _ => v,
    };

/// 权限模式（与服务端 codex-runtime 的映射一致）。
class PermissionModeInfo {
  final String value;
  final String label;
  final String detail;
  final bool dangerous;

  /// 输入框上方药丸里的短名
  final String short;
  const PermissionModeInfo(this.value, this.label, this.detail, {this.dangerous = false, required this.short});
}

const kPermissionModes = [
  PermissionModeInfo(
    'default',
    '工作区 · 越权拦截',
    '只能读写项目目录；需要越出工作区（装依赖、联网、改系统文件）的操作会被拦下并告诉你。',
    short: '读写权限',
  ),
  PermissionModeInfo(
    'acceptEdits',
    '工作区 · 自动执行',
    '同样只在项目目录内工作，但不再申请提权，适合放手让它连续改代码。',
    short: '自动执行',
  ),
  PermissionModeInfo(
    'bypassPermissions',
    '完全访问',
    '关闭沙箱，可访问整台电脑和网络。只在你信任这次任务时使用。',
    dangerous: true,
    short: '完全访问',
  ),
];

PermissionModeInfo permissionModeOf(String value) =>
    kPermissionModes.firstWhere((m) => m.value == value, orElse: () => kPermissionModes.first);
