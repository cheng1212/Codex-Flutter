import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

/// WS 通道 seam:测试注入内存假件,运行时走 web_socket_channel。
abstract class ZChannel {
  Stream<Map<String, dynamic>> get messages;
  void send(Object? data);
  Future<void> close();
}

typedef ZChannelFactory = Future<ZChannel> Function(Uri uri);

enum ZSocketState { idle, connecting, open, reconnecting, closed }

class ZSocketException implements Exception {
  final String message;
  const ZSocketException(this.message);
  @override
  String toString() => message;
}

/// codex-flutter-server WS 客户端:auth → 订阅(seq 续传) → 心跳 → 断线指数退避重连。
class ZSocket {
  ZSocket({
    required this.uri,
    required this.token,
    ZChannelFactory? factory,
    this.backoffBase = const Duration(seconds: 1),
    this.maxBackoff = const Duration(seconds: 30),
    this.pingEvery = const Duration(seconds: 25),
    DateTime Function()? clock,
    this.onChanged,
    this.onUnauthorized,
  })  : _factory = factory ?? ioChannelFactory,
        _now = clock ?? DateTime.now;

  final Uri uri; // ws://host:3005
  final String token;
  final ZChannelFactory _factory;
  final Duration backoffBase;
  final Duration maxBackoff;
  final Duration pingEvery;
  /// 时钟 seam:测试注入假时针,判活逻辑不依赖真实时间的快慢。
  final DateTime Function() _now;
  /// 连接状态变化回调(ZApp 挂 notifyListeners;可换绑)。
  void Function()? onChanged;

  /// 服务器明确回 unauthorized(令牌错误/失效)时触发:宿主据此自动登出。
  /// 连不上/掉线/超时不算令牌失效,不触发;并发触发可能多次,宿主侧须幂等。
  void Function()? onUnauthorized;

  ZSocketState state = ZSocketState.idle;
  String? failure;
  int attempts = 0;

  final _events = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get events => _events.stream;

  final _wantSubs = <String>{};
  final _lastSeq = <String, int>{};
  ZChannel? _channel;
  StreamSubscription<Map<String, dynamic>>? _sub;
  Timer? _retry;
  Timer? _ping;
  DateTime _lastInbound = DateTime.now();
  bool _disposed = false;
  bool _chatSendAck = false;
  bool get supportsChatSendAck => _chatSendAck;
  Future<void>? _dialing;
  Future<void>? _resuming;
  Completer<bool>? _probe;


  /// 连接并鉴权;失败抛 ZSocketException。
  Future<void> connect() {
    _checkDisposed();
    if (state == ZSocketState.open) return Future<void>.value();
    _retry?.cancel();
    return _dialOnce();
  }

  Future<void> _dialOnce() {
    final current = _dialing;
    if (current != null) return current;
    final next = _dial().whenComplete(() => _dialing = null);
    _dialing = next;
    return next;
  }

  /// Android may suspend timers while the socket silently becomes invalid.
  /// Probe it now rather than waiting for the normal heartbeat/backoff.
  Future<void> recoverOnForeground({
    Duration probeTimeout = const Duration(milliseconds: 1500),
  }) {
    if (_disposed) return Future<void>.value();
    final pending = _resuming;
    if (pending != null) return pending;
    final next = _recoverOnForeground(probeTimeout).whenComplete(() => _resuming = null);
    _resuming = next;
    return next;
  }

  Future<void> _recoverOnForeground(Duration timeout) async {
    if (state == ZSocketState.open) {
      final channel = _channel;
      final probe = Completer<bool>();
      _probe = probe;
      var healthy = false;
      try {
        channel!.send({'type': 'ping'});
        healthy = await probe.future.timeout(timeout, onTimeout: () => false);
      } on Object {
        // A failed probe falls through to reconnect.
      } finally {
        if (identical(_probe, probe)) _probe = null;
      }
      if (_disposed || healthy) return;
      if (identical(_channel, channel)) _onDown();
    }
    if (_disposed) return;
    try {
      await connect();
    } on Object {
      if (!_disposed && state != ZSocketState.reconnecting) _onDown();
    }
  }

  Future<void> _dial() async {
    _checkDisposed();
    _setState(ZSocketState.connecting);
    final ZChannel ch;
    try {
      ch = await _factory(uri);
    } on Object catch (e) {
      failure = '$e';
      throw ZSocketException(failure!);
    }
    if (_disposed) {
      await ch.close();
      _checkDisposed();
    }
    _channel = ch;
    final first = Completer<Map<String, dynamic>>();
    late final StreamSubscription<Map<String, dynamic>> handshaker;
    handshaker = ch.messages.listen((m) {
      if (!first.isCompleted) first.complete(m);
    }, onDone: () {
      if (!first.isCompleted) first.completeError(const ZSocketException('连接被关闭'));
    }, onError: (Object e) {
      if (!first.isCompleted) first.completeError(e);
    });
    try {
      ch.send({'type': 'auth', 'token': token});
      final reply = await first.future.timeout(const Duration(seconds: 8));
      if (reply['kind'] != 'authenticated') {
        // 服务器明确回 unauthorized = 令牌错误/失效(区别于连不上/掉线):通知宿主自动登出,
        // 不再让 WS 无限退避重连、页面反复弹同一个错(审计 #5)
        if ('${reply['content'] ?? ''}' == 'unauthorized') onUnauthorized?.call();
        throw ZSocketException('${reply['content'] ?? reply['kind'] ?? '鉴权失败'}');
      }
      _chatSendAck = reply['chatSendAck'] == true;
    } on Object {
      await ch.close();
      _channel = null;
      rethrow;
    } finally {
      await handshaker.cancel();
    }
    _checkDisposed();
    _sub = ch.messages.listen(
      (event) {
        if (identical(_channel, ch)) _onData(event);
      },
      onDone: () {
        if (identical(_channel, ch)) _onDown();
      },
      onError: (Object _) {
        if (identical(_channel, ch)) _onDown();
      },
    );
    failure = null;
    attempts = 0;
    _setState(ZSocketState.open);
    _startPing();
    _resubscribe();
  }

  void _onData(Map<String, dynamic> m) {
    _lastInbound = _now();
    final kind = m['kind'];
    final probe = _probe;
    if (kind == 'pong' && probe != null && !probe.isCompleted) probe.complete(true);
    final sessionId = m['sessionId'] as String?;
    if (kind == 'replay') {
      final list = m['events'] as List? ?? const [];
      for (final e in list) {
        if (e is Map) _track(e.cast<String, dynamic>());
      }
    }
    if (sessionId is String) _track(m);
    if (!_events.isClosed) _events.add(m);
  }

  void _track(Map<String, dynamic> m) {
    final sessionId = m['sessionId'] as String?;
    final seq = m['seq'] as num?;
    if (sessionId == null || seq == null) return;
    final cur = _lastSeq[sessionId] ?? 0;
    if (seq.toInt() > cur) _lastSeq[sessionId] = seq.toInt();
  }

  void _onDown() {
    _ping?.cancel();
    _ping = null;
    _sub?.cancel();
    _sub = null;
    final channel = _channel;
    _channel = null;
    if (channel != null) unawaited(Future<void>.sync(channel.close).catchError((Object _) {}));
    final probe = _probe;
    if (probe != null && !probe.isCompleted) probe.complete(false);
    _retry?.cancel();
    if (_disposed || state == ZSocketState.closed) return;
    _setState(ZSocketState.reconnecting);
    final delay = backoffBase * (1 << attempts.clamp(0, 20));
    final capped = delay > maxBackoff ? maxBackoff : delay;
    attempts++;
    _retry = Timer(capped, () {
      _dialOnce().catchError((Object _) => _onDown());
    });
  }

  void _setState(ZSocketState s) {
    state = s;
    onChanged?.call();
  }

  void _send(Map<String, dynamic> payload) {
    final ch = _channel;
    if (state != ZSocketState.open || ch == null) {
      throw ZSocketException('未连接');
    }
    ch.send(payload);
  }

  void _startPing() {
    _ping?.cancel();
    _lastInbound = _now();
    _ping = Timer.periodic(pingEvery, (_) {
      // 假死连接:TCP 没断但对面早不在了(服务器重启/中间设备静默丢弃),
      // 本地永远等不到 onDone。两个周期没收到任何来包(含 pong)→ 主动判死重连。
      if (_now().difference(_lastInbound) > pingEvery * 2) {
        _onDown();
        return;
      }
      try {
        _channel?.send({'type': 'ping'});
      } on Object {
        // 发送失败视为断线,交给 onDone/onError 路径处理
      }
    });
  }

  void _resubscribe() {
    if (_wantSubs.isEmpty) return;
    _send({
      'type': 'chat.subscribe',
      'sessions': [
        for (final id in _wantSubs) {'sessionId': id, 'lastSeq': _lastSeq[id] ?? 0},
      ],
    });
  }

  int lastSeq(String sessionId) => _lastSeq[sessionId] ?? 0;

  /// 用 REST 历史推到的 seq 播种(只前进);重连补订从这儿续。
  void seedLastSeq(String sessionId, int seq) {
    if (seq > (_lastSeq[sessionId] ?? 0)) _lastSeq[sessionId] = seq;
  }

  /// 订阅会话;已连接时立即发送,否则等重连后统一补订。
  void subscribeSession(String sessionId) {
    _wantSubs.add(sessionId);
    if (state == ZSocketState.open) _resubscribe();
  }

  void sendChat(String sessionId, String content, {String? model, String? permissionMode, String? thinking, List<String> images = const [], List<String> imagePaths = const [], String? clientMessageId}) {
    // default 不占 options:显式发 'default' 会在服务端压掉 DB 里 PATCH 过的模式
    // (UI 列表偶发没拉到时 _mode 兜底 'default',那一轮权限就被悄悄降级),缺省让服务端读 DB。
    final options = <String, dynamic>{
      if (model != null && model.isNotEmpty && model != 'default') 'model': model,
      if (permissionMode != null && permissionMode.isNotEmpty && permissionMode != 'default')
        'permissionMode': permissionMode,
      if (thinking != null && thinking.isNotEmpty) 'thinking': thinking,
    };
    _send({
      'type': 'chat.send',
      'sessionId': sessionId,
      'content': content,
      'clientMessageId': ?clientMessageId,
      if (images.isNotEmpty) 'images': images,
      // 已落盘图片走路径(不走 data URI):服务端校验 uploads//chat-images/ 前缀与 30 张上限
      if (imagePaths.isNotEmpty) 'imagePaths': imagePaths,
      if (options.isNotEmpty) 'options': options,
    });
  }

  /// Await an explicit receipt; retries reuse the same ID even across reconnects.
  /// Null means delivery is unknown, not that the server rejected the message.
  Future<({bool accepted, String? content})?> sendChatWithAck(
    String sessionId, String content, String clientMessageId, {
    String? model,
    String? permissionMode,
    String? thinking,
    List<String> images = const [],
    List<String> imagePaths = const [],
    Duration timeout = const Duration(seconds: 12),
    Duration retryEvery = const Duration(seconds: 2),
  }) async {
    final receipt = Completer<({bool accepted, String? content})?>();
    final watch = events.listen((event) {
      if (receipt.isCompleted || event['sessionId'] != sessionId ||
          event['clientMessageId'] != clientMessageId) {
        return;
      }
      if (event['kind'] == 'chat_send_ack' && event['accepted'] is bool) {
        receipt.complete((accepted: event['accepted'] as bool,
            content: event['content'] as String?));
      }
    }, onDone: () {
      if (!receipt.isCompleted) receipt.complete(null);
    });
    void attempt() {
      if (receipt.isCompleted || !_chatSendAck || state != ZSocketState.open) return;
      try {
        sendChat(sessionId, content, clientMessageId: clientMessageId,
            model: model, permissionMode: permissionMode, thinking: thinking,
            images: images, imagePaths: imagePaths);
      } on Object {
        // The socket may have dropped between the state check and writing.
        // Never translate this ambiguity into a new message ID.
      }
    }
    attempt();
    final retry = Timer.periodic(retryEvery, (_) => attempt());
    final deadline = Timer(timeout, () {
      if (!receipt.isCompleted) receipt.complete(null);
    });
    try {
      return await receipt.future;
    } finally {
      deadline.cancel();
      retry.cancel();
      unawaited(watch.cancel());
    }
  }

  void answerPermission(String sessionId, String requestId, {required bool allow, String message = '', Map<String, dynamic>? updatedInput, bool rememberTool = false}) {
    _send({
      'type': 'chat.permission-response',
      'sessionId': sessionId,
      'requestId': requestId,
      'allow': allow,
      'message': message,
      // AskUserQuestion 等交互工具靠它回填选择结果(空值不带键)
      'updatedInput': ?updatedInput,
      // 本会话记住该工具:server 端 sessionAllowed 记名,同工具后续免弹
      if (rememberTool) 'rememberTool': true,
    });
  }

  void abort(String sessionId) {
    _send({'type': 'chat.abort', 'sessionId': sessionId});
  }

  /// 断开且不再自动重连。
  Future<void> close() async {
    _disposed = true;
    final probe = _probe;
    if (probe != null && !probe.isCompleted) probe.complete(false);
    _setState(ZSocketState.closed);
    _retry?.cancel();
    _ping?.cancel();
    await _sub?.cancel();
    await _channel?.close();
    _channel = null;
    if (!_events.isClosed) unawaited(_events.close());
  }

  void _checkDisposed() {
    if (_disposed) throw const ZSocketException('socket 已关闭');
  }
}

/// 真实通道:WebSocketChannel 包装。
class WSChannel implements ZChannel {
  WSChannel(WebSocketChannel channel) : _channel = channel {
    messages = _channel.stream
        .map((raw) => jsonDecode(raw as String) as Map<String, dynamic>)
        .asBroadcastStream();
  }

  final WebSocketChannel _channel;
  @override
  late final Stream<Map<String, dynamic>> messages;

  @override
  void send(Object? data) => _channel.sink.add(jsonEncode(data));

  @override
  Future<void> close() => _channel.sink.close();
}

Future<ZChannel> ioChannelFactory(Uri uri) async {
  return WSChannel(WebSocketChannel.connect(uri));
}
