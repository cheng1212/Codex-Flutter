import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class CloudClient extends ChangeNotifier {
  final _secure = const FlutterSecureStorage();
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  String baseUrl = 'http://192.168.31.194:3005';
  String token = '';
  bool connected = false;
  bool busy = false;
  String? error;
  List<Map<String, dynamic>> projects = [];
  List<Map<String, dynamic>> sessions = [];
  List<Map<String, dynamic>> messages = [];
  List<Map<String, dynamic>> permissions = [];
  String? currentSession;
  String streaming = '';
  String thinking = '';
  final List<Map<String, dynamic>> _pendingUserMessages = [];
  List<Map<String, dynamic>> models = [];
  String model = '';
  String effort = 'medium';
  String deliveryStatus = '';
  String confirmedModel = '';
  Timer? _deliveryTimer;
  void saveSelection() {
    if (currentSession != null) unawaited(_secure.write(key: 'selection:$currentSession', value: jsonEncode({'model': model, 'effort': effort})));
  }
  List<String> get efforts {
    final selected = models.where((m) => m['value'] == model);
    final config = selected.isEmpty ? null : selected.first['effort'];
    return config is Map && config['values'] is List && (config['values'] as List).isNotEmpty
        ? (config['values'] as List).map((v) => v['value'].toString()).toList()
        : ['low', 'medium', 'high', 'xhigh'];
  }

  void selectModel(String value) {
    model = value;
    if (!efforts.contains(effort)) effort = efforts.first;
    confirmedModel = '';
    deliveryStatus = '模型已选择，将在下一条消息生效';
    saveSelection();
    notifyListeners();
  }

  void selectEffort(String value) {
    effort = value;
    saveSelection();
    notifyListeners();
  }

  Future<void> loadModels() async {
    final result = await request('GET', '/api/providers/codex/models');
    models = _maps(result['models']['OPTIONS']);
    if (model.isEmpty) model = result['models']['DEFAULT']?.toString() ?? '';
    notifyListeners();
  }

  int lastSeq = 0;
  WebSocket? _socket;
  Timer? _reconnect;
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
    messages = [];
    currentSession = null;
    await _secure.delete(key: 'token');
    notifyListeners();
  }

  Future<void> refresh() async {
    await loadModels();
    final results = await Future.wait([
      request('GET', '/api/projects?skipSynchronization=1'),
      request('GET', '/api/providers/sessions/recent?limit=100'),
    ]);
    projects = _maps(results[0]);
    sessions = _maps((results[1] as Map?)?['conversations']);
    notifyListeners();
  }

  static List<Map<String, dynamic>> _maps(dynamic value) => value is List
      ? value.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
      : [];

  Future<void> openSession(String id) async {
    busy = false;
    currentSession = id;
    deliveryStatus = '正在加载会话…';
    confirmedModel = '';
    final saved = await _secure.read(key: 'selection:$id');
    if (currentSession != id) return;
    if (saved != null) {
      final selection = jsonDecode(saved) as Map;
      model = selection['model'].toString();
      effort = selection['effort'].toString();
    }
    streaming = '';
    thinking = '';
    _pendingUserMessages.clear();
    permissions = [];
    lastSeq = 0;
    messages = [];
    notifyListeners();
    await loadHistory();
    deliveryStatus = '会话已加载';
    subscribe();
  }

  Future<void> loadHistory() async {
    final id = currentSession;
    if (id == null) return;
    final data = await request('GET', '/api/providers/sessions/$id/messages');
    if (currentSession != id) return;
    final history = _maps((data as Map?)?['messages']);
    // Keep outgoing bubbles visible while persisted history catches up.
    for (final pending in _pendingUserMessages.toList()) {
      final text = pending['content']?.toString() ?? '';
      final match = history.indexWhere((item) =>
          (item['kind'] == 'user' || item['role'] == 'user') &&
          item['content']?.toString() == text);
      if (match >= 0) {
        _pendingUserMessages.remove(pending);
      } else {
        history.add(pending);
      }
    }
    messages = history;
    notifyListeners();
  }

  Future<String> createSession(String projectPath, String firstMessage) async {
    final data = await request('POST', '/api/providers/sessions', {
      'provider': 'codex',
      'projectPath': projectPath,
      'initialMessage': firstMessage,
    });
    final id = data['sessionId'] as String;
    await openSession(id);
    await refresh();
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

  Future<void> send(
    String message,
    List<Map<String, dynamic>> attachments,
  ) async {
    if (currentSession == null || _socket?.readyState != WebSocket.open) {
      throw StateError('连接尚未恢复，请稍后重试');
    }
    deliveryStatus = '正在发送到服务器…';
    saveSelection();
    _deliveryTimer?.cancel();
    _deliveryTimer = Timer(const Duration(seconds: 20), () {
      if (deliveryStatus == '正在发送到服务器…') {
        deliveryStatus = '尚未收到服务器确认，请检查连接；避免重复发送';
        notifyListeners();
      }
    });
    _socket!.add(
      jsonEncode({
        'type': 'chat.send',
        'sessionId': currentSession,
        'content': message,
        'options': {
          'attachments': attachments,
          if (model.isNotEmpty) 'model': model,
          'effort': effort,
        },
      }),
    );
    final outgoing = <String, dynamic>{
      'kind': 'user',
      'content': message,
      'attachments': attachments,
      '_localPending': true,
    };
    messages.add(outgoing);
    _pendingUserMessages.add(outgoing);
    busy = true;
    notifyListeners();
  }

  void abort() => _socket?.add(
    jsonEncode({'type': 'chat.abort', 'sessionId': currentSession}),
  );
  void approve(String requestId, bool allow) {
    _socket?.add(
      jsonEncode({
        'type': 'chat.permission-response',
        'requestId': requestId,
        'allow': allow,
      }),
    );
    permissions.removeWhere((e) => e['requestId'] == requestId);
    notifyListeners();
  }

  void subscribe() {
    if (currentSession != null && _socket?.readyState == WebSocket.open) {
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

  void connectSocket() async {
    if (_closed || token.isEmpty) return;
    _reconnect?.cancel();
    try {
      final httpUri = uri('/ws?token=${Uri.encodeQueryComponent(token)}');
      final wsUri = httpUri.replace(
        scheme: httpUri.scheme == 'https' ? 'wss' : 'ws',
      );
      _socket = await WebSocket.connect(wsUri.toString());
      connected = true;
      error = null;
      notifyListeners();
      subscribe();
      _socket!.listen(
        _onEvent,
        onDone: _disconnected,
        onError: (_) => _disconnected(),
      );
    } catch (e) {
      error = e.toString();
      _disconnected();
    }
  }

  void _disconnected() {
    connected = false;
    _socket = null;
    notifyListeners();
    if (!_closed && token.isNotEmpty) {
      _reconnect = Timer(const Duration(seconds: 3), connectSocket);
    }
  }

  void _onEvent(dynamic raw) {
    try {
      final event = Map<String, dynamic>.from(jsonDecode(raw as String) as Map);
      final sid = event['sessionId'];
      if (sid != null && sid != currentSession) return;
      if (event['seq'] is int && event['seq'] <= lastSeq) return;
      if (event['seq'] is int && event['seq'] > lastSeq) {
        lastSeq = event['seq'] as int;
      }
      switch (event['kind']) {
        case 'message_accepted':
          _deliveryTimer?.cancel();
          deliveryStatus = '服务器已接收 · 正在启动 Codex';
        case 'status':
          if (event['text'] == 'model_routed') {
            confirmedModel = event['model']?.toString() ?? '';
            deliveryStatus = '正在生成 · 实际模型 $confirmedModel · 思考 $effort';
          }
        case 'chat_subscribed':
          busy = event['isProcessing'] == true;
          permissions = _maps(event['pendingPermissions']);
        case 'protocol_error':
          busy = false;
          deliveryStatus = '发送失败：${event['error'] ?? event['message'] ?? '服务器拒绝请求'}';
          messages.add({
            'kind': 'error',
            'content': event['message']?.toString() ?? '请求失败',
          });
        case 'stream_delta':
          deliveryStatus = '正在接收回复 · $confirmedModel';
          streaming += event['content']?.toString() ?? '';
        case 'stream_end':
          if (streaming.isNotEmpty) {
            messages.add({'kind': 'assistant', 'content': streaming});
          }
          streaming = '';
          thinking = '';
        case 'permission_request':
          permissions.add(event);
        case 'complete':
          busy = false;
          deliveryStatus = event['success'] == false ? '生成失败，请查看错误信息' : '回复完成';
          if (event['success'] != false) unawaited(loadHistory());
          unawaited(refresh());
        case 'tool_use':
        case 'error':
        case 'thinking':
          if (event['kind'] == 'error') deliveryStatus = '生成失败：${event['content'] ?? '未知错误'}';
          if (event['kind'] == 'thinking') deliveryStatus = 'Codex 正在思考…';
          if (event['kind'] == 'thinking') {
            final text = event['content']?.toString() ?? event['text']?.toString() ?? '';
            if (text.isNotEmpty) thinking = text;
          }
          messages.add(event);
        case 'message':
        case 'text':
        case 'assistant':
        case 'user':
          messages.add(event);
      }
      notifyListeners();
    } catch (_) {}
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
    _socket?.close();
    _http.close();
    super.dispose();
  }
}
