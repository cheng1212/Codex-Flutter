import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'chat/chat_state.dart';

/// 排队等发的消息（会话正在回复，或连接断开时发的）。
class OutgoingMessage {
  final String id;
  final String text;
  final List<Map<String, dynamic>> attachments;
  const OutgoingMessage(this.id, this.text, this.attachments);
}

class CloudClient extends ChangeNotifier {
  final _secure = const FlutterSecureStorage();
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  String baseUrl = 'http://192.168.31.194:3005';
  String token = '';
  bool connected = false;

  /// 登录按钮的转圈（与聊天回合无关）
  bool busy = false;
  String? error;
  List<Map<String, dynamic>> projects = [];
  List<Map<String, dynamic>> sessions = [];
  List<Map<String, dynamic>> permissions = [];
  String? currentSession;

  // ------------------------------------------------------------ 聊天状态
  final timeline = ChatTimeline();
  RunPhase phase = RunPhase.idle;
  DateTime? phaseSince;
  bool get running => phase != RunPhase.idle;
  bool historyLoading = false;
  String? historyError;

  /// 服务端回报的实际路由模型（status/model_routed）
  String routedModel = '';

  /// 上一轮的上下文用量：{used,total}
  Map<String, dynamic>? tokenBudget;

  /// 排队区：回复结束 / 重连后按顺序自动发出
  final List<OutgoingMessage> outbox = [];

  /// 已写进 socket、等 message_accepted 的那条
  String? _inflightId;
  Timer? _ackTimer;
  Timer? _stopTimer;

  /// 一次性提示（界面用 SnackBar 展示）
  final _toasts = StreamController<String>.broadcast();
  Stream<String> get toasts => _toasts.stream;
  void _toast(String text) {
    if (!_toasts.isClosed) _toasts.add(text);
  }

  void _setPhase(RunPhase next) {
    if (phase != next) phaseSince = DateTime.now();
    phase = next;
  }

  // ------------------------------------------------------------ 模型与权限
  List<Map<String, dynamic>> models = [];
  String model = '';
  String effort = 'medium';
  String permissionMode = 'default';

  void saveSelection() {
    if (currentSession != null) {
      unawaited(_secure.write(
        key: 'selection:$currentSession',
        value: jsonEncode({'model': model, 'effort': effort, 'permissionMode': permissionMode}),
      ));
    }
  }

  Map<String, dynamic>? modelInfo(String value) {
    for (final m in models) {
      if (m['value'] == value) return m;
    }
    return null;
  }

  String modelLabel([String? value]) {
    final v = value ?? model;
    if (v.isEmpty) return '默认模型';
    return modelInfo(v)?['label']?.toString() ?? v;
  }

  List<String> effortsFor(String value) {
    final config = modelInfo(value)?['effort'];
    return config is Map && config['values'] is List && (config['values'] as List).isNotEmpty
        ? (config['values'] as List).map((v) => v is Map ? v['value'].toString() : v.toString()).toList()
        : ['low', 'medium', 'high', 'xhigh'];
  }

  List<String> get efforts => effortsFor(model);

  /// 一次设好模型、推理强度、权限模式；回合进行中改动从下一条消息生效。
  void applySelection({String? model, String? effort, String? permissionMode}) {
    if (model != null) this.model = model;
    if (effort != null) this.effort = effort;
    if (permissionMode != null) this.permissionMode = permissionMode;
    final allowed = efforts;
    if (!allowed.contains(this.effort)) {
      this.effort = allowed.contains('medium') ? 'medium' : allowed.first;
    }
    saveSelection();
    if (running) _toast('已切换，将从下一条消息开始生效');
    notifyListeners();
  }

  void selectModel(String value) => applySelection(model: value);
  void selectEffort(String value) => applySelection(effort: value);

  Future<void> loadModels() async {
    final result = await request('GET', '/api/providers/codex/models');
    models = _maps(result['models']['OPTIONS']);
    if (model.isEmpty || modelInfo(model) == null) {
      model = result['models']['DEFAULT']?.toString() ?? (models.isEmpty ? '' : models.first['value'].toString());
    }
    notifyListeners();
  }

  int lastSeq = 0;
  WebSocket? _socket;
  Timer? _reconnect;
  int _reconnectAttempt = 0;
  bool _closed = false;

  Future<void> restore() async {
    baseUrl =
        await _secure.read(key: 'baseUrl') ?? 'http://192.168.31.194:3005';
    token = await _secure.read(key: 'token') ?? '';
    if (baseUrl.isNotEmpty && token.isNotEmpty) {
      try {
        await refresh();
        connectSocket();
      } catch (_) {
        token = '';
      }
    }
    notifyListeners();
  }

  Uri uri(String route) =>
      Uri.parse(baseUrl.replaceFirst(RegExp(r'/$'), '') + route);

  Future<dynamic> request(String method, String route, [Object? data]) async {
    final req = await _http.openUrl(method, uri(route));
    if (token.isNotEmpty) req.headers.set('Authorization', 'Bearer $token');
    if (data != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(data));
    }
    final response = await req.close().timeout(const Duration(seconds: 30));
    final body = await utf8.decoder.bind(response).join();
    final refreshed = response.headers.value('x-refreshed-token');
    if (refreshed != null && refreshed.isNotEmpty) {
      token = refreshed;
      await _secure.write(key: 'token', value: token);
    }
    dynamic json;
    try {
      json = jsonDecode(body);
    } catch (_) {
      json = {'error': body};
    }
    if (response.statusCode >= 400) {
      throw Exception(
        json is Map
            ? (json['error'] ?? 'HTTP ${response.statusCode}')
            : 'HTTP ${response.statusCode}',
      );
    }
    if (json is Map && json['success'] == true && json.containsKey('data')) {
      return json['data'];
    }
    return json;
  }

  Future<bool> login(String address, String username, String password) async {
    busy = true;
    error = null;
    notifyListeners();
    try {
      baseUrl = address.trim().replaceFirst(RegExp(r'/$'), '');
      if (!baseUrl.startsWith('http://') && !baseUrl.startsWith('https://')) {
        baseUrl = 'http://$baseUrl';
      }
      final result = await request('POST', '/api/auth/login', {
        'username': username,
        'password': password,
      });
      token = result['token'] as String;
      await _secure.write(key: 'baseUrl', value: baseUrl);
      await _secure.write(key: 'token', value: token);
      await refresh();
      connectSocket();
      return true;
    } catch (e) {
      error = e.toString();
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> logout() async {
    _reconnect?.cancel();
    await _socket?.close();
    _socket = null;
    token = '';
    connected = false;
    projects = [];
    sessions = [];
    timeline.clear();
    outbox.clear();
    _setPhase(RunPhase.idle);
    currentSession = null;
    await _secure.delete(key: 'token');
    notifyListeners();
  }

  Future<void> refresh() async {
    await loadModels();
    await refreshSessions();
  }

  Future<void> refreshSessions() async {
    final results = await Future.wait([
      request('GET', '/api/projects?skipSynchronization=1'),
      request('GET', '/api/providers/sessions/recent?limit=100'),
    ]);
    projects = _maps(results[0]);
    sessions = _maps((results[1] as Map?)?['conversations']);
    notifyListeners();
    unawaited(refreshOverview());
  }

  /// 会话卡片上的 Token / 状态 / 摘要（旧服务端没有这个接口时静默跳过）
  Map<String, Map<String, dynamic>> overview = {};
  Future<void> refreshOverview() async {
    try {
      final data = await request('GET', '/api/usage/sessions');
      final raw = (data as Map?)?['sessions'];
      if (raw is Map) {
        overview = raw.map((k, v) => MapEntry(k.toString(), v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{}));
        notifyListeners();
      }
    } catch (_) {}
  }

  /// 用量页：range = today | 7d | 30d
  Future<Map<String, dynamic>> usageSummary(String range) async {
    final offset = DateTime.now().timeZoneOffset.inMinutes;
    final data = await request('GET', '/api/usage/summary?range=$range&utcOffset=$offset');
    return Map<String, dynamic>.from(data as Map);
  }

  /// 会话状态：running / completed / failed / aborted / interrupted / idle / queued
  String sessionStatus(String id) {
    if (id == currentSession) {
      if (outbox.isNotEmpty && running) return 'queued';
      if (running) return 'running';
    }
    return overview[id]?['status']?.toString() ?? 'idle';
  }

  static List<Map<String, dynamic>> _maps(dynamic value) => value is List
      ? value.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
      : [];

  Future<void> openSession(String id) async {
    currentSession = id;
    _setPhase(RunPhase.idle);
    _inflightId = null;
    _ackTimer?.cancel();
    _stopTimer?.cancel();
    routedModel = '';
    tokenBudget = null;
    permissions = [];
    outbox.clear();
    timeline.clear();
    lastSeq = 0;
    final saved = await _secure.read(key: 'selection:$id');
    if (currentSession != id) return;
    if (saved != null) {
      try {
        final selection = jsonDecode(saved) as Map;
        final m = selection['model']?.toString() ?? '';
        if (m.isNotEmpty && (models.isEmpty || modelInfo(m) != null)) model = m;
        effort = selection['effort']?.toString() ?? effort;
        permissionMode = selection['permissionMode']?.toString() ?? 'default';
      } catch (_) {}
    } else {
      permissionMode = 'default';
    }
    if (!efforts.contains(effort)) effort = efforts.contains('medium') ? 'medium' : efforts.first;
    notifyListeners();
    await loadHistory();
    subscribe();
  }

  Future<void> loadHistory() async {
    final id = currentSession;
    if (id == null) return;
    historyLoading = true;
    historyError = null;
    notifyListeners();
    try {
      final data = await request('GET', '/api/providers/sessions/$id/messages');
      if (currentSession != id) return;
      timeline.loadHistory(_maps((data as Map?)?['messages']));
    } catch (e) {
      if (currentSession == id) historyError = '历史记录加载失败：${_short(e)}';
      rethrow;
    } finally {
      if (currentSession == id) {
        historyLoading = false;
        notifyListeners();
      }
    }
  }

  Future<String> createSession(String projectPath, String firstMessage) async {
    final data = await request('POST', '/api/providers/sessions', {
      'provider': 'codex',
      'projectPath': projectPath,
      'initialMessage': firstMessage,
    });
    final id = data['sessionId'] as String;
    // 新建页上选的模型/强度/权限要带进新会话（openSession 会按会话读存档）
    final picked = (model, effort, permissionMode);
    await openSession(id);
    model = picked.$1;
    effort = picked.$2;
    permissionMode = picked.$3;
    saveSelection();
    unawaited(refreshSessions().catchError((_) {}));
    return id;
  }

  Future<void> manageSession(
    String id,
    String action, {
    String? title,
    bool pinned = false,
  }) async {
    final route = '/api/providers/sessions/$id';
    if (action == 'rename') await request('PUT', route, {'summary': title});
    if (action == 'pin') {
      await request('PATCH', '$route/pin', {'pinned': pinned});
    }
    if (action == 'archive') await request('DELETE', route);
    if (action == 'delete') await request('DELETE', '$route?force=true');
    if (action == 'restore') await request('POST', '$route/restore');
    if (action == 'fork') {
      final result = await request('POST', '$route/fork');
      await openSession(result['sessionId'].toString());
    }
    await refresh();
  }

  Future<List<Map<String, dynamic>>> projectFiles(String projectId) async {
    final data = await request(
      'GET',
      '/api/file-tree/projects/${Uri.encodeComponent(projectId)}/files?respectGitignore=true',
    );
    return _maps(data);
  }

  Future<String> fileContent(String projectId, String filePath) async {
    final data = await request(
      'GET',
      '/api/file-tree/projects/${Uri.encodeComponent(projectId)}/file?filePath=${Uri.encodeQueryComponent(filePath)}',
    );
    return (data as Map)['content']?.toString() ?? '';
  }

  Future<Map<String, dynamic>> gitStatus(String projectId) async {
    final data = await request(
      'GET',
      '/api/git/status?project=${Uri.encodeQueryComponent(projectId)}',
    );
    return Map<String, dynamic>.from(data as Map);
  }

  Future<String> gitDiff(String projectId, String filePath) async {
    final data = await request(
      'GET',
      '/api/git/diff?project=${Uri.encodeQueryComponent(projectId)}&file=${Uri.encodeQueryComponent(filePath)}',
    );
    return (data as Map)['diff']?.toString() ?? '';
  }

  // ------------------------------------------------------------ 发送

  bool get _socketOpen => _socket?.readyState == WebSocket.open;

  /// 发送一条消息。永不抛错：正在回复时进入排队，断线时等重连自动发。
  /// [interrupt] = 打断当前回复后立即发送（排在队首并请求停止）。
  void send(String message, List<Map<String, dynamic>> attachments, {bool interrupt = false}) {
    if (currentSession == null) {
      _toast('会话还没准备好');
      return;
    }
    final text = message.trim();
    if (text.isEmpty && attachments.isEmpty) return;
    final id = timeline.nextId('u');
    final out = OutgoingMessage(id, text, attachments);
    if (running) {
      timeline.addLocalUser(id, text, attachments, SendState.queued);
      if (interrupt) {
        outbox.insert(0, out);
        abort();
      } else {
        outbox.add(out);
      }
    } else if (!_socketOpen) {
      timeline.addLocalUser(id, text, attachments, SendState.waitingConnection);
      outbox.add(out);
      _toast('连接已断开，恢复后会自动发送');
    } else {
      timeline.addLocalUser(id, text, attachments, SendState.sending);
      _dispatch(out);
    }
    notifyListeners();
  }

  void _dispatch(OutgoingMessage out) {
    saveSelection();
    timeline.setUserState(out.id, SendState.sending);
    timeline.moveToEnd(out.id);
    try {
      _socket!.add(jsonEncode({
        'type': 'chat.send',
        'sessionId': currentSession,
        'content': out.text,
        'options': {
          'attachments': out.attachments,
          if (model.isNotEmpty) 'model': model,
          'effort': effort,
          'permissionMode': permissionMode,
        },
      }));
    } catch (e) {
      timeline.setUserState(out.id, SendState.failed, error: '连接异常，没有发出去');
      notifyListeners();
      return;
    }
    _inflightId = out.id;
    _setPhase(RunPhase.sending);
    _ackTimer?.cancel();
    _ackTimer = Timer(const Duration(seconds: 15), () {
      if (_inflightId == out.id && phase == RunPhase.sending) {
        timeline.setUserState(out.id, SendState.failed,
            error: '15 秒内没收到服务器确认，可能没送达');
        _inflightId = null;
        _setPhase(RunPhase.idle);
        notifyListeners();
      }
    });
  }

  /// 回复结束 / 重连后：排队的消息按顺序发出一条。
  void _flushOutbox() {
    if (running || !_socketOpen || outbox.isEmpty || currentSession == null) return;
    final next = outbox.removeAt(0);
    if (timeline.userById(next.id) == null) {
      timeline.addLocalUser(next.id, next.text, next.attachments, SendState.sending);
    }
    _dispatch(next);
    notifyListeners();
  }

  /// 重发一条失败的消息。
  void retry(String id) {
    final item = timeline.userById(id);
    if (item == null) return;
    final out = OutgoingMessage(id, item.text, item.attachments);
    timeline.moveToEnd(id);
    if (running) {
      timeline.setUserState(id, SendState.queued);
      outbox.add(out);
    } else if (!_socketOpen) {
      timeline.setUserState(id, SendState.waitingConnection);
      outbox.add(out);
    } else {
      _dispatch(out);
    }
    notifyListeners();
  }

  /// 删除排队 / 失败的本机消息。
  void discard(String id) {
    outbox.removeWhere((o) => o.id == id);
    timeline.removeItem(id);
    notifyListeners();
  }

  /// 排队消息：打断当前回复并立即发它。
  void sendQueuedNow(String id) {
    final idx = outbox.indexWhere((o) => o.id == id);
    if (idx < 0) return;
    outbox.insert(0, outbox.removeAt(idx));
    if (running) {
      abort();
    } else {
      _flushOutbox();
    }
    notifyListeners();
  }

  void abort() {
    if (!running || currentSession == null) return;
    if (!_socketOpen) {
      _toast('连接断开，停止指令发不出去，重连后再试');
      return;
    }
    _socket!.add(jsonEncode({'type': 'chat.abort', 'sessionId': currentSession}));
    _setPhase(RunPhase.stopping);
    _stopTimer?.cancel();
    _stopTimer = Timer(const Duration(seconds: 20), () {
      if (phase == RunPhase.stopping) {
        _toast('停止指令 20 秒没有回应，正在重新同步状态');
        subscribe();
      }
    });
    notifyListeners();
  }

  void approve(String requestId, bool allow, {String? message}) {
    if (_socketOpen) {
      _socket!.add(jsonEncode({
        'type': 'chat.permission-response',
        'requestId': requestId,
        'allow': allow,
        if (message != null && message.isNotEmpty) 'message': message,
      }));
    } else {
      _toast('连接断开，审批没发出去；重连后卡片会重新出现');
    }
    permissions.removeWhere((e) => e['requestId'] == requestId);
    notifyListeners();
  }

  void subscribe() {
    if (currentSession != null && _socketOpen) {
      _socket!.add(
        jsonEncode({
          'type': 'chat.subscribe',
          'sessions': [
            {'sessionId': currentSession, 'lastSeq': lastSeq},
          ],
        }),
      );
    }
  }

  // ------------------------------------------------------------ 连接

  /// 断线后下一次重连的时刻（界面显示倒计时用）
  DateTime? nextReconnectAt;

  void connectSocket() async {
    if (_closed || token.isEmpty) return;
    _reconnect?.cancel();
    nextReconnectAt = null;
    try {
      final httpUri = uri('/ws?token=${Uri.encodeQueryComponent(token)}');
      final wsUri = httpUri.replace(
        scheme: httpUri.scheme == 'https' ? 'wss' : 'ws',
      );
      final socket = await WebSocket.connect(wsUri.toString())
          .timeout(const Duration(seconds: 15));
      socket.pingInterval = const Duration(seconds: 20);
      _socket = socket;
      connected = true;
      _reconnectAttempt = 0;
      error = null;
      notifyListeners();
      subscribe();
      socket.listen(
        _onEvent,
        onDone: () => _disconnected(socket),
        onError: (_) => _disconnected(socket),
      );
    } catch (e) {
      error = e.toString();
      _disconnected(null);
    }
  }

  /// 手动“立即重连”
  void reconnectNow() {
    _reconnect?.cancel();
    connectSocket();
  }

  void _disconnected(WebSocket? socket) {
    if (socket != null && !identical(socket, _socket)) return;
    connected = false;
    _socket = null;
    // 已写出但没收到确认的那条：不确定是否送达，交给用户决定是否重发
    final inflight = _inflightId;
    if (inflight != null && phase == RunPhase.sending) {
      _ackTimer?.cancel();
      timeline.setUserState(inflight, SendState.failed, error: '连接中断，不确定是否送达');
      _inflightId = null;
      _setPhase(RunPhase.idle);
    }
    if (!_closed && token.isNotEmpty) {
      final delay = Duration(seconds: [1, 2, 4, 8, 10][_reconnectAttempt.clamp(0, 4)]);
      _reconnectAttempt++;
      nextReconnectAt = DateTime.now().add(delay);
      _reconnect = Timer(delay, connectSocket);
    }
    notifyListeners();
  }

  // ------------------------------------------------------------ 事件

  void _onEvent(dynamic raw) {
    Map<String, dynamic> event;
    try {
      event = Map<String, dynamic>.from(jsonDecode(raw as String) as Map);
    } catch (_) {
      return;
    }
    final sid = event['sessionId'];
    if (sid != null && sid != '' && sid != currentSession) return;
    final seq = event['seq'];
    if (seq is int) {
      if (seq <= lastSeq) return;
      lastSeq = seq;
    }
    try {
      _apply(event);
    } catch (e) {
      debugPrint('chat event failed: $e');
    }
    notifyListeners();
  }

  void _markWorking() {
    if (phase == RunPhase.sending || phase == RunPhase.accepted || phase == RunPhase.idle) {
      _setPhase(RunPhase.working);
    }
  }

  void _apply(Map<String, dynamic> event) {
    switch (event['kind']) {
      case 'message_accepted':
        _ackTimer?.cancel();
        final id = _inflightId;
        if (id != null) timeline.setUserState(id, SendState.delivered);
        _inflightId = null;
        if (phase == RunPhase.sending || phase == RunPhase.idle) _setPhase(RunPhase.accepted);
      case 'status':
        if (event['text'] == 'model_routed') {
          routedModel = event['model']?.toString() ?? '';
          if (phase == RunPhase.accepted) _setPhase(RunPhase.working);
        } else if (event['text'] == 'token_budget' && event['tokenBudget'] is Map) {
          tokenBudget = Map<String, dynamic>.from(event['tokenBudget'] as Map);
          timeline.addUsage(tokenBudget!);
        }
      case 'chat_subscribed':
        permissions = _maps(event['pendingPermissions']);
        final processing = event['isProcessing'] == true;
        if (processing) {
          if (phase == RunPhase.idle) _setPhase(RunPhase.working);
        } else if (running && phase != RunPhase.sending) {
          // 断线期间这一轮已经结束：补齐历史，再发排队的消息
          timeline.flushStreaming();
          _setPhase(RunPhase.idle);
          _stopTimer?.cancel();
          unawaited(loadHistory().catchError((_) {}).whenComplete(_flushOutbox));
          return;
        }
        if (!processing) _flushOutbox();
      case 'protocol_error':
        _onProtocolError(event);
      case 'stream_delta':
        if (phase != RunPhase.stopping) _setPhase(RunPhase.replying);
        timeline.appendDelta(event['content']?.toString() ?? '');
      case 'stream_end':
        timeline.flushStreaming();
        if (phase == RunPhase.replying) _setPhase(RunPhase.working);
      case 'permission_request':
        final rid = event['requestId'];
        if (!permissions.any((p) => p['requestId'] == rid)) permissions.add(event);
      case 'permission_cancelled':
      case 'permission_resolved':
        permissions.removeWhere((p) => p['requestId'] == event['requestId']);
      case 'complete':
        _onComplete(event);
      case 'thinking':
      case 'tool_use':
      case 'tool_result':
      case 'error':
      case 'text':
      case 'message':
      case 'assistant':
        if (event['kind'] == 'tool_result') {
          // 结果单独到达：并入对应工具卡
          timeline.addLiveMessage({
            'kind': 'tool_use',
            'toolId': event['toolId'],
            'toolName': '',
            'output': event['content'],
            'status': event['isError'] == true ? 'failed' : 'completed',
          });
        } else {
          timeline.addLiveMessage(event);
        }
        if (phase != RunPhase.stopping) _markWorking();
    }
  }

  void _onProtocolError(Map<String, dynamic> event) {
    final code = event['code']?.toString() ?? '';
    final text = event['error']?.toString() ?? event['message']?.toString() ?? '服务器拒绝了请求';
    final id = _inflightId;
    if (code == 'NO_ACTIVE_RUN') {
      // 点停止时其实已经结束了
      _stopTimer?.cancel();
      timeline.flushStreaming();
      _setPhase(RunPhase.idle);
      _flushOutbox();
      return;
    }
    if (id != null) {
      _ackTimer?.cancel();
      _inflightId = null;
      if (code == 'RUN_IN_PROGRESS') {
        // 服务端还有一轮在跑（可能是别的设备发的）：排队等它结束
        final item = timeline.userById(id);
        if (item != null) {
          timeline.setUserState(id, SendState.queued);
          outbox.insert(0, OutgoingMessage(id, item.text, item.attachments));
        }
        _setPhase(RunPhase.working);
        _toast('这个会话还有一轮在运行，你的消息已排队');
        return;
      }
      timeline.setUserState(id, SendState.failed, error: _protocolText(code, text));
      _setPhase(RunPhase.idle);
      return;
    }
    timeline.addNotice(_protocolText(code, text));
  }

  String _protocolText(String code, String fallback) => switch (code) {
        'SESSION_NOT_FOUND' => '服务器上找不到这个会话，可能已被删除',
        'UNSUPPORTED_PROVIDER' => '服务器没有可用的 Codex',
        'SESSION_ID_REQUIRED' => '会话还没准备好',
        _ => fallback,
      };

  void _onComplete(Map<String, dynamic> event) {
    _ackTimer?.cancel();
    _stopTimer?.cancel();
    final id = _inflightId;
    if (id != null) timeline.setUserState(id, SendState.delivered);
    _inflightId = null;
    timeline.flushStreaming();
    unawaited(refreshOverview());
    // 工具卡不会再更新了：仍显示运行中的统一收尾
    for (var i = 0; i < timeline.items.length; i++) {
      final t = timeline.items[i];
      if (t is ToolItem && t.state == ToolState.running) {
        timeline.items[i] = t.merge(state: event['aborted'] == true ? ToolState.failed : ToolState.done);
      }
    }
    final last = timeline.items.isEmpty ? null : timeline.items.last;
    if (event['aborted'] == true) {
      timeline.addNotice('已停止生成', neutral: true);
    } else if (event['success'] == false && !(last is NoticeItem && !last.neutral)) {
      timeline.addNotice('这一轮没有正常结束，可以点重试再发一次', retryable: true);
    }
    permissions = [];
    _setPhase(RunPhase.idle);
    unawaited(refreshSessions().catchError((_) {}));
    _flushOutbox();
  }

  static String _short(Object e) {
    final s = e.toString().replaceFirst(RegExp(r'^(Exception|StateError|Bad state):\s*'), '');
    return s.length > 120 ? '${s.substring(0, 120)}…' : s;
  }

  Future<Map<String, dynamic>> upload(
    File file,
    String name,
    String mimeType,
    void Function(double progress) onProgress, {
    String? resumeId,
    Future<void> Function(String id)? onCreated,
    bool Function()? cancelled,
  }) async {
    final size = await file.length();
    if (size <= 0 || size > 1024 * 1024 * 1024) {
      throw StateError('文件大小须在 1 字节到 1 GB 之间');
    }
    final init = resumeId == null
        ? await request('POST', '/api/assets/uploads', {
            'name': name,
            'size': size,
            'mimeType': mimeType,
          })
        : await request('GET', '/api/assets/uploads/$resumeId');
    final id = resumeId ?? init['uploadId'] as String;
    if (resumeId != null && init['size'] != size) {
      throw StateError('原文件大小已变化，无法续传');
    }
    if (onCreated != null) await onCreated(id);
    final chunkSize = init['chunkSize'] as int;
    final handle = await file.open();
    try {
      var offset = 0;
      while (offset < size) {
        if (cancelled?.call() == true) {
          await request('DELETE', '/api/assets/uploads/$id');
          throw StateError('已取消上传');
        }
        final state = await request('GET', '/api/assets/uploads/$id');
        offset = state['offset'] as int;
        if (offset >= size) break;
        await handle.setPosition(offset);
        final bytes = await handle.read((size - offset).clamp(0, chunkSize));
        var attempts = 0;
        while (true) {
          try {
            final req = await _http.putUrl(
              uri('/api/assets/uploads/$id/chunks/${offset ~/ chunkSize}'),
            );
            req.headers.set('Authorization', 'Bearer $token');
            req.headers.contentType = ContentType.binary;
            req.contentLength = bytes.length;
            req.add(bytes);
            final response = await req.close();
            final body = await utf8.decoder.bind(response).join();
            if (response.statusCode >= 400) throw Exception(body);
            offset = (jsonDecode(body) as Map)['offset'] as int;
            onProgress(offset / size);
            break;
          } catch (_) {
            attempts++;
            if (attempts >= 5) rethrow;
            await Future.delayed(Duration(seconds: attempts));
            final latest = await request('GET', '/api/assets/uploads/$id');
            final confirmed = latest['offset'] as int;
            if (confirmed > offset) {
              offset = confirmed;
              onProgress(offset / size);
              break;
            }
          }
        }
      }
      if (cancelled?.call() == true) {
        await request('DELETE', '/api/assets/uploads/$id');
        throw StateError('已取消上传');
      }
      final done = await request('POST', '/api/assets/uploads/$id/complete');
      return Map<String, dynamic>.from(done['attachment'] as Map);
    } finally {
      await handle.close();
    }
  }

  @override
  void dispose() {
    _closed = true;
    _reconnect?.cancel();
    _ackTimer?.cancel();
    _stopTimer?.cancel();
    _socket?.close();
    _http.close();
    _toasts.close();
    super.dispose();
  }
}
