// 应用大脑:REST + WS 组合层。页面只读这里的暴露状态,变更走方法。
import 'dart:async';
import 'dart:convert' show base64Encode, jsonDecode, jsonEncode;
import 'dart:math' show Random, min;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api.dart';
import '../chunk_reader.dart' show fileLength, readFileChunk;
import '../debug_log.dart';
import '../image_echo_map.dart';
import '../ws.dart';
import '../notify.dart';
import '../session_utils.dart' show engineLabel, engineOf, isCleartextBaseUrl, isCodex, kEngineCodex, normalizeEngine, normalizePermissionMode;
import 'reducer.dart';
import 'slices/chat_slice.dart';
import 'slices/models_slice.dart';
import 'slices/sessions_slice.dart';
import 'slices/queue_slice.dart';

export 'slices/queue_slice.dart' show QueuedMessage;

/// 打开会话时首屏拉多少条(也是按需加载每页的大小)。
/// 用户定的:100 条足够日常看,更旧的历史平时用不到 —— 滑到最旧端再按需拉。
const int kFirstPageSize = 100;

/// 单文件上传上限:1GB(分块续传 v1;服务端 init 同顶,超限报「单个文件最大 1GB」)。
/// 选文件时就地预检,不读字节,防大视频把内存顶爆后 OOM/ANR。
const int kMaxUploadBytes = 1024 * 1024 * 1024;

/// 分块大小 4MiB:服务端 init 拍板,1GB = 256 块;任何时刻内存只有一块。
const int kUploadChunkBytes = 4 * 1024 * 1024;

/// ≤5MB 走旧 POST /files 快路径(整包 base64 单次);>5MB 走分块续传。
const int kFastPathBytes = 5 * 1024 * 1024;

/// 单块重试退避(秒):每块最多 6 次,耗尽后暂停(不是失败),UI 给「继续」。
const List<int> kUploadRetryBackoffSec = [0, 1, 3, 5, 10, 20];

/// 上传任务状态机:pending → running → paused → done(ready) → failed → cancelled,
/// 另加 processing(服务端拼装/校验中)。ready = 服务端已落盘、模型可读。
enum UploadStatus { pending, running, paused, processing, ready, failed, cancelled }

/// 单个分块上传任务:uploadId + 已确认块持久化,App 被杀/重启后凭 status 恢复。
class UploadTask {
  UploadTask({
    required this.localId,
    required this.sessionId,
    required this.fileName,
    required this.localPath,
    required this.size,
    this.kind = 'file',
    this.mimeType,
    this.uploadId,
    this.chunkSize = kUploadChunkBytes,
    this.totalChunks = 0,
    Set<int>? have,
    this.status = UploadStatus.pending,
    this.error,
    this.serverPath,
    this.offline = false,
  }) : have = have ?? <int>{};

  final String localId;
  final String sessionId;
  final String fileName;
  final String localPath;
  final int size;
  final String kind;
  final String? mimeType;
  String? uploadId;
  int chunkSize;
  int totalChunks;
  Set<int> have;
  UploadStatus status;
  String? error;
  /// complete 后服务端落盘的绝对路径(发消息时引用它)。
  String? serverPath;
  /// 断网导致暂停:恢复联网后自动继续。
  bool offline;

  /// 仅内存态:循环内停发/取消标志(不持久化)。
  bool stopRequested = false;
  bool cancelRequested = false;

  /// 滑动窗口测速样本(最近 5 秒实测,不是全程平均)。
  final List<({DateTime at, int bytes})> _samples = [];

  bool get isDone => status == UploadStatus.ready;
  bool get isActive => status == UploadStatus.running || status == UploadStatus.processing || status == UploadStatus.pending;

  /// 服务端已确认字节数(have.length/totalChunks 口径,不是编码进度)。
  int get confirmedBytes {
    if (totalChunks <= 0) return have.isEmpty ? 0 : size;
    var bytes = 0;
    for (final i in have) {
      bytes += i == totalChunks - 1 ? size - i * chunkSize : chunkSize;
    }
    return bytes.clamp(0, size);
  }

  int get percent => size <= 0 ? 0 : (confirmedBytes * 100 / size).round().clamp(0, 100);

  /// 最近 5 秒滑动窗口速度(字节/秒);样本不足时按已传量/耗时估。
  double get speedBps {
    final now = DateTime.now();
    _samples.removeWhere((s) => now.difference(s.at).inSeconds > 5);
    if (_samples.length >= 2) {
      final first = _samples.first;
      final last = _samples.last;
      final dt = last.at.difference(first.at).inMilliseconds / 1000;
      if (dt > 0.2) return (last.bytes - first.bytes) / dt;
    }
    return 0;
  }

  /// 剩余秒数估算(速度为 0 时 null)。
  int? get etaSeconds {
    final sp = speedBps;
    if (sp <= 0) return null;
    return ((size - confirmedBytes) / sp).ceil();
  }

  /// 每确认一块记一个样本(供滑动窗口测速)。
  void noteConfirmed() {
    final now = DateTime.now();
    _samples.add((at: now, bytes: confirmedBytes));
    if (_samples.length > 20) _samples.removeAt(0);
  }

  String get statusLabel => switch (status) {
        UploadStatus.pending => '等待上传',
        UploadStatus.running => '上传中',
        UploadStatus.paused => offline ? '网络已断开 · 已传 ${UploadTask.formatBytes(confirmedBytes)} 已保存,恢复后自动继续' : '已暂停',
        UploadStatus.processing => '正在校验…',
        UploadStatus.ready => '已就绪',
        UploadStatus.failed => '上传失败',
        UploadStatus.cancelled => '已取消',
      };

  static String formatBytes(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)}GB';
    if (bytes >= 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(0)}KB';
    return '$bytes B';
  }

  static String formatSpeed(double bps) {
    if (bps >= 1024 * 1024) return '${(bps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    if (bps >= 1024) return '${(bps / 1024).toStringAsFixed(0)} KB/s';
    return '${bps.toStringAsFixed(0)} B/s';
  }

  static String formatEta(int? seconds) {
    if (seconds == null) return '';
    if (seconds < 60) return '剩余约 $seconds 秒';
    final m = seconds ~/ 60;
    if (m < 60) return '剩余约 $m 分钟';
    return '剩余约 ${m ~/ 60} 小时 ${m % 60} 分钟';
  }

  Map<String, dynamic> toJson() => {
        'localId': localId,
        'sessionId': sessionId,
        'fileName': fileName,
        'localPath': localPath,
        'size': size,
        'kind': kind,
        if (mimeType != null) 'mimeType': mimeType,
        if (uploadId != null) 'uploadId': uploadId,
        'chunkSize': chunkSize,
        'totalChunks': totalChunks,
        'have': have.toList(),
        'status': status.name,
        if (error != null) 'error': error,
        if (serverPath != null) 'serverPath': serverPath,
        'offline': offline,
      };

  factory UploadTask.fromJson(Map<String, dynamic> json) => UploadTask(
        localId: '${json['localId'] ?? ''}',
        sessionId: '${json['sessionId'] ?? ''}',
        fileName: '${json['fileName'] ?? 'file'}',
        localPath: '${json['localPath'] ?? ''}',
        size: (json['size'] as num?)?.toInt() ?? 0,
        kind: '${json['kind'] ?? 'file'}',
        mimeType: json['mimeType'] as String?,
        uploadId: json['uploadId'] as String?,
        chunkSize: (json['chunkSize'] as num?)?.toInt() ?? kUploadChunkBytes,
        totalChunks: (json['totalChunks'] as num?)?.toInt() ?? 0,
        have: {for (final i in (json['have'] as List? ?? const [])) (i as num).toInt()},
        status: UploadStatus.values.firstWhere(
            (v) => v.name == json['status'],
            orElse: () => UploadStatus.paused),
        error: json['error'] as String?,
        serverPath: json['serverPath'] as String?,
        offline: json['offline'] == true,
      );
}

class ZApp extends ChangeNotifier {
  ZApp({required this._api, required this._socket, this.onUnauthorized, this.maxUploadBytes = kMaxUploadBytes}) {
    _bind();
  }

  ZApi _api;
  ZSocket _socket;

  /// 令牌失效回调(main 传「清凭据回登录页」):REST 401 或 WS 明确 unauthorized
  /// 时由 ZApi/ZSocket 触发。透传给 relink 重建的连接对象。
  final void Function()? onUnauthorized;

  /// 上传上限(测试可调小);默认 [kMaxUploadBytes]。
  final int maxUploadBytes;
  StreamSubscription<Map<String, dynamic>>? _sub;
  Timer? _retry;
  bool _disposed = false;

  // 流式 delta 合帧缓冲:delta 按 chunk 频率(可到每秒几十条)到达,逐条 notify
  // 会让整页按 chunk 频率重建(推流卡顿根因)。缓冲 40ms 合成一条再归约;
  // 任何非 delta 事件先 flush(保顺序:终态 text 必须落在残余 delta 之后,不然丢字)。
  String _pendDeltaText = '';
  String _pendDeltaThinking = '';
  int? _pendDeltaSeq;
  Timer? _pendDeltaTimer;

  // 发送排队:会话 running 时发的消息先进队列(每会话独立),回复结束按「自动消化」
  // 开关决定要不要自动推下一条。纯 app 内存态,不持久化、不过 server。
  late final QueueSlice queue = QueueSlice(
    onChanged: notifyListeners,
    currentSessionId: () => currentSessionId,
  );

  /// openSession 后台补齐(首屏后的老消息拉取);_onEvent 顺手给它留 WS 底。
  _Backfill? _backfill;

  /// 打开会话的代际令牌:快速切换/重开时,旧打开流程的后续阶段全部作废。
  int _openToken = 0;

  /// 模型列表切片(T4 第二刀):状态在 slice,以下 getter 保持 UI 零改动。
  late final ModelsSlice modelsSlice = ModelsSlice(
    onChanged: notifyListeners,
    onError: (msg) => error = msg,
    fetchModels: (engine) => _api.models(engine: engine),
    fetchModelGroups: (engine) => _api.modelGroupsInfo(engine: engine),
  );
  List<String> get models => modelsSlice.models;
  List<Map<String, dynamic>> get modelGroups => modelsSlice.modelGroups;

  /// 按引擎取模型缓存(两份严格隔离,选择器只看自己引擎的那份)。
  List<String> modelsFor(String engine) => modelsSlice.of(engine).models;
  List<Map<String, dynamic>> modelGroupsFor(String engine) =>
      modelsSlice.of(engine).groups;
  bool modelsLoadedFor(String engine) => modelsSlice.of(engine).loaded;
  bool modelsAvailableFor(String engine) => modelsSlice.of(engine).available;
  String? modelsErrorFor(String engine) => modelsSlice.of(engine).error;

  /// OpenCode 懒加载入口:切 Tab / 打开它的会话 / 新建对话框时调。
  Future<void> ensureModels(String engine) => modelsSlice.ensureLoaded(engine);
  /// 会话列表切片(T4 第三刀):状态在 slice,以下 getter 保持 UI 零改动。
  late final SessionsSlice sessionsSlice = SessionsSlice(
    onChanged: notifyListeners,
    onError: (msg) => error = msg,
    fetchSessions: () => _api.sessions(),
  );
  List<Map<String, dynamic>> get sessions => sessionsSlice.sessions;

  /// 首次会话列表拉取完成(成败皆置):页面据此区分「加载中」与「真空空如也」
  bool get sessionsLoaded => sessionsSlice.sessionsLoaded;
  String? currentSessionId;
  ChatState chat = const ChatState();
  bool historyLoading = false;

  /// App 前后台状态(main 的观察者回写):后台才允许弹通知。默认前台。
  String appLifecycle = 'resumed';

  /// 最近一次操作错误(发送失败/历史拉取失败),UI 提示用。
  String? error;

  ZSocket get socket => _socket;

  /// 当前连接的服务器地址(换地址 relink 后跟随新连接)。
  String get baseUrl => _api.baseUrl;

  /// A-H4 明文连接判定:http://(或无 scheme 默认补 http)即明文。
  /// 缓解措施只有警告(登录页提示 + AppShell 横幅 + 聊天页「明文」徽标):
  /// 服务端目前没有 TLS,局域网内 Bearer/WS token 与全部会话内容仍可被
  /// 同网络设备嗅探;真修复需要服务端上 TLS(或 https 反代)后改用 https://,
  /// 在此之前不要把 http 地址暴露到公网/不可信网络。
  bool get cleartextConnection => isCleartextBaseUrl(_api.baseUrl);

  bool get linked => _socket.state == ZSocketState.open;
  String? get linkFailure => _socket.failure;
  bool get historyEmpty => !historyLoading && chat.rows.isEmpty;

  void clearError() {
    error = null;
    notifyListeners();
  }

  // ---------------------------------------------------------------- lifecycle

  /// 启动:连 WS + 拉模型/会话。WS 连不上时定时重试,REST 照拉(页面先有数据)。
  Future<void> bootstrap() async {
    _sub ??= _socket.events.listen(_onEvent);
    try {
      await _socket.connect();
    } on Object catch (e) {
      error = '连接失败: $e';
      _retry?.cancel();
      _retry = Timer(const Duration(seconds: 2), () {
        if (!_disposed) bootstrap();
      });
    }
    await modelsSlice.load();
    await sessionsSlice.load();
    await ImageEchoMap.load(); // 历史图片回显:服务端路径 → 本地副本映射
    await restoreUploads(); // 断点续传:App 重启后凭 status 恢复未完成任务
    notifyListeners();
  }

  Future<void>? _foregroundHistory;
  String? _foregroundHistorySession;

  Future<void> recoverOnForeground() async {
    if (_disposed) return;
    final socket = _socket;
    unawaited(refreshSessions());
    await socket.recoverOnForeground();
    if (!_disposed && identical(socket, _socket) && linked) {
      await _refreshCurrentAfterConnection();
    }
  }

  Future<void> _refreshCurrentAfterConnection() {
    final sid = currentSessionId;
    if (_disposed || sid == null) return Future<void>.value();
    if (_foregroundHistorySession == sid && _foregroundHistory != null) {
      return _foregroundHistory!;
    }
    if (historyLoading) return Future<void>.value();
    _foregroundHistorySession = sid;
    final next = openSession(sid);
    _foregroundHistory = next;
    return next.whenComplete(() {
      if (identical(_foregroundHistory, next)) {
        _foregroundHistory = null;
        _foregroundHistorySession = null;
      }
    });
  }

  /// 换地址/换 token:重建 api+socket,从头来。
  Future<void> relink(String baseUrl, String token) async {
    _retry?.cancel();
    await _sub?.cancel();
    _sub = null;
    ++_openToken;
    _foregroundHistory = null;
    _foregroundHistorySession = null;
    _backfill = null;
    historyLoading = false;
    final old = _socket;
    _api = ZApi(baseUrl: baseUrl, token: token, onUnauthorized: onUnauthorized);
    _socket = ZSocket(uri: wsUriOf(baseUrl), token: token, onUnauthorized: onUnauthorized);
    _unbind(old);
    currentSessionId = null;
    chat = const ChatState();
    error = null;
    modelsSlice.reset(); // 旧服务器的模型缓存不能串到新连接
    _bind();
    unawaited(bootstrap());
  }

  static Uri wsUriOf(String baseUrl) {
    final u = Uri.parse(baseUrl);
    return u.replace(scheme: u.scheme == 'https' ? 'wss' : 'ws');
  }

  void _bind() {
    var hasOpened = false;
    _lastWsState = null;
    _socket.onChanged = () {
      if (_socket.state != _lastWsState) {
        final was = _lastWsState;
        _lastWsState = _socket.state;
        ZLog.i('ws', 'state=${_socket.state}${_socket.failure == null ? '' : ' fail=${_socket.failure}'}');
        // 重连成功:断网暂停的上传自动继续(不断网的不动)
        if (was != ZSocketState.open && _socket.state == ZSocketState.open) {
          // 断线期间列表失效事件不会重播，重连后用服务端数据对齐。
          if (hasOpened) {
            sessionsSlice.scheduleDirtyReload(isAlive: () => !_disposed);
            unawaited(_refreshCurrentAfterConnection());
          }
          hasOpened = true;
          unawaited(_resumeOfflineUploads());
        }
      }
      notifyListeners();
    };
    _sub = _socket.events.listen(_onEvent);
  }

  ZSocketState? _lastWsState;
  Timer? _blankWatchdog;

  /// 白屏看门狗布防:回合在跑但 rows 为空才上 2s 定时器,持续存在则留证
  /// (「回复中列表全白」现场);无事发生不留挂起定时器(测试不炸 !timersPending)。
  void _armBlankWatchdog() {
    if (_blankWatchdog != null || _disposed) return;
    if (currentSessionId == null || !chat.running || chat.rows.isNotEmpty) return;
    _blankWatchdog = Timer(const Duration(seconds: 2), () {
      _blankWatchdog = null;
      if (_disposed) return;
      if (currentSessionId != null && chat.running && chat.rows.isEmpty) {
        ZLog.w('blank',
            'rows=0 while running! hl=$historyLoading ws=${_socket.state} lastSeq=${chat.lastSeq} backfill=${_backfill != null}',
            dedupeKey: 'blank-$currentSessionId');
        _armBlankWatchdog(); // 还白着:继续盯
      } else if (currentSessionId != null && chat.running && chat.rows.length > 50) {
        // 行数不少却看着空:多半是渲染/滚动位置问题(实测白屏时 rows 有 6617 条),
        // 记一条低频样本(60s 一次),下次能直接看出是"没数据"还是"画不出来"。
        ZLog.w('blank',
            'rows=${chat.rows.length} 但界面可能空白(渲染侧);ws=${_socket.state} lastSeq=${chat.lastSeq}',
            dedupeKey: 'blank-render');
      }
    });
  }

  void _unbind(ZSocket s) {
    s.onChanged = null;
    unawaited(s.close());
  }

  @override
  void dispose() {
    _disposed = true;
    // 登出/换登录后旧 token 不该继续传:停发并作废在途上传循环的代际,
    // 循环在下一个检查点退出且不再改状态(持久化里 running 的任务
    // 下次启动恢复为 paused,可断点续传)。
    for (final t in _uploads) {
      t.stopRequested = true;
      _runGen[t.localId] = (_runGen[t.localId] ?? 0) + 1;
    }
    _retry?.cancel();
    sessionsSlice.dispose();
    _pendDeltaTimer?.cancel();
    _blankWatchdog?.cancel();
    _sub?.cancel();
    _socket.onChanged = null;
    unawaited(_socket.close());
    super.dispose();
  }

  // ---------------------------------------------------------------- event 路由

  void _onEvent(Map<String, dynamic> ev) {
    final kind = '${ev['kind']}';
    if (kind == 'chat_send_ack') return; // consumed by the in-flight transport
    if (kind == 'authenticated') {
      error = null;
      notifyListeners();
      return;
    }
    if (kind == 'replay') {
      if (ev['sessionId'] == currentSessionId && ev['events'] is List) {
        final events = [
          for (final e in ev['events'] as List)
            if (e is Map) e.cast<String, dynamic>(),
        ];
        chat = applyReplay(chat, events);
        _backfill?.extra.addAll(events);
        notifyListeners();
      }
      return;
    }
    if (kind == 'session_created') {
      unawaited(sessionsSlice.load(silent: true));
      return;
    }
    if (kind == 'sessions_dirty') {
      // 任一会话开跑/跑完的服务端广播:250ms 防抖合并成一次 REST,列表徽章跟着活。
      // 控制事件,无 seq,不许进 reducer。
      sessionsSlice.scheduleDirtyReload(isAlive: () => !_disposed);
      return;
    }
    if (kind == 'context_compacted') {
      // 压缩边界(manual = 本端点按钮,auto = CLI 自己压的):解锁按钮并记下省了多少
      final sid = ev['sessionId'] as String?;
      compacting = false;
      if (sid != null && sid == currentSessionId) {
        lastCompact = (
          pre: (ev['preTokens'] as num?)?.toInt() ?? 0,
          post: (ev['postTokens'] as num?)?.toInt() ?? 0,
          trigger: '${ev['trigger'] ?? 'manual'}',
        );
      }
      notifyListeners();
      return;
    }
    if (kind == 'upstream_status') {
      // 上游中转代理的计时广播:同样是控制事件,只落到当前会话的瞬态相位上,
      // 供静默期骨架行显示"已转发上游"真状态;无 seq、不补发,断了就退回本地猜。
      final sid = ev['sessionId'] as String?;
      if (sid != null && sid == currentSessionId) {
        chat = setUpstreamPhase(chat, '${ev['phase'] ?? ''}');
        notifyListeners();
      }
      return;
    }
    final sid = ev['sessionId'] as String?;
    final decision = notifyDecision(
        lifecycleState: appLifecycle,
        kind: kind,
        forCurrentSession: sid == currentSessionId,
      );
      if (decision != null) Notify.show(decision, _notifyBody(kind, ev));
      if (sid == null || sid != currentSessionId) return;
    if (kind == 'stream_delta' || kind == 'thinking_delta') {
      _pendDelta(kind, ev);
      return; // 合帧:缓冲期满统一归约,不逐条 notify(整页重建跟 chunk 频率脱钩)
    }
    _flushDeltas(); // 非 delta 事件先冲掉在途 delta,保住顺序(终态 text 必须落在残余 delta 之后)
    chat = applyEvent(chat, ev);
    ZLog.i('ev', '$kind seq=${ev['seq']} rows=${chat.rows.length} lastSeq=${chat.lastSeq} running=${chat.running}');
    _backfill?.extra.add(ev); // 后台补齐窗口内的实时事件留底,换底重放不丢
    if (kind == 'complete') {
      unawaited(sessionsSlice.load(silent: true));
      _maybeAutoConsume(); // 回合落定:自动消化队首(开关开 + 队列非空才真的推)
    }
    _armBlankWatchdog();
    notifyListeners();
  }

  // ---------------------------------------------------------------- delta 合帧

  void _pendDelta(String kind, Map<String, dynamic> ev) {
    final content = ev['content'] as String? ?? '';
    final seq = ev['seq'] as int?;
    if (seq != null) _pendDeltaSeq = seq; // 只记最大序号:合帧后中间号无意义
    if (kind == 'stream_delta') {
      _pendDeltaText += content;
    } else {
      _pendDeltaThinking += content;
    }
    _pendDeltaTimer ??= Timer(const Duration(milliseconds: 40), _flushDeltas);
  }

  /// 把缓冲的 delta 合成一条归约进 chat(有残余才 notify)。
  void _flushDeltas() {
    _pendDeltaTimer?.cancel();
    _pendDeltaTimer = null;
    if (_pendDeltaText.isEmpty && _pendDeltaThinking.isEmpty) return;
    final text = _pendDeltaText;
    final thinking = _pendDeltaThinking;
    final seq = _pendDeltaSeq;
    _pendDeltaText = '';
    _pendDeltaThinking = '';
    _pendDeltaSeq = null;
    ZLog.i('delta', 'flush text+${text.length} think+${thinking.length} seq=$seq');
    var changed = false;
    if (thinking.isNotEmpty) {
      chat = applyEvent(chat, {'kind': 'thinking_delta', 'content': thinking, 'seq': ?seq});
      changed = true;
    }
    if (text.isNotEmpty) {
      chat = applyEvent(chat, {'kind': 'stream_delta', 'content': text, 'seq': ?seq});
      changed = true;
    }
    if (changed) {
      _armBlankWatchdog();
      notifyListeners();
    }
  }

  /// 丢弃在途 delta(切会话):旧会话的瞬时流式尾巴不该落进新会话。
  void _dropDeltas() {
    _pendDeltaTimer?.cancel();
    _pendDeltaTimer = null;
    _pendDeltaText = '';
    _pendDeltaThinking = '';
    _pendDeltaSeq = null;
  }

  // ---------------------------------------------------------------- 会话

  /// 选择器打开时的兜底重拉,成功后刷新状态。
  Future<List<Map<String, dynamic>>> apiGroups({String engine = 'codex'}) =>
      modelsSlice.reloadGroups(engine: engine);

  /// 手动刷新:把成败**报给调用方**(页面据此给可见反馈——转圈/条数/失败原因)。
  Future<({bool ok, int count, String? error})> refreshSessions() async {
    final before = error;
    await sessionsSlice.load();
    notifyListeners();
    final failed = error != null && error != before;
    return (ok: !failed, count: sessions.length, error: failed ? error : null);
  }

  /// 打开(或重开刷新)会话:首屏只等最新一页立即上屏,老消息后台补齐后整体换底。
  /// 全量拉完才渲染是"进去转圈好久"的根源:大会话十几页串行拉完才画第一帧。
  Future<void> openSession(String id) async {
    // 同会话刷新时保留待审批卡片:审批请求不落库,REST 重建不出来;
    // 丢了卡片没人能批,服务端 runtime 会一直等(INTERACTIVE 工具无超时)→ 会话卡死。
    final switching = currentSessionId != id;
    final keepLive = !switching;
    currentSessionId = id;
    if (switching) {
      chat = const ChatState(); // 切会话:先清,等首屏
    } else {
      // 同会话刷新:旧内容原地保留(stale-while-revalidate)。先清空再拉的话,
      // 网络一抖(实测:WS 掉线与 REST 超时同秒发生)拉取失败 = 列表全白,即
      // 「回复中突然卡住/白屏」的根因;保留旧内容最坏也就是旧数据+一条错误提示。
    }
    historyLoading = true;
    error = null;
    if (switching) {
      _dropDeltas(); // 旧会话的在途流式尾巴不跟进新会话
    } else {
      _flushDeltas(); // 同会话恢复不能丢掉尚未合帧的片段
    }
    final token = ++_openToken;
    _backfill = null;
    final bf = _Backfill(id);
    _backfill = bf; // 先挂缓冲再拉取:补齐窗口内到达的 WS 事件留底,换底重放不丢
    ZLog.i('open', 'openSession $id (token=$token, switching=$switching)');
    notifyListeners();
    try {
      // 首屏失败自动重试一次:主线程被大会话占满时,HTTP 响应回调会被排到队尾
      // 而误判超时 —— 不该因此直接落到"空态白屏",等 600ms 主线程喘过来再试。
      Future<({List<Map<String, dynamic>> messages, int total})> fetchFirst() async {
        try {
          return await _api.messages(id, limit: kFirstPageSize, offset: 0);
        } on Object catch (e) {
          ZLog.w('open', '首屏失败,600ms 后重试: $e', dedupeKey: 'first-retry-$id');
          await Future<void>.delayed(const Duration(milliseconds: 600));
          return await _api.messages(id, limit: kFirstPageSize, offset: 0);
        }
      }

      final first = await fetchFirst();
      if (token != _openToken) return;
      ZLog.i('open', 'first page rows=${first.messages.length} total=${first.total}');
      final page = ChatSlice.histEvents(first);
      final headEvents = page.events;
      final maxSeq = page.maxSeq;
      // 首屏即并入留底的实时事件:REST 读取发生在落库/回显之前时,窗口内到达的
      // 回显消息只存在于 bf.extra——不并进来就会被下面这行 `chat = st` 整体覆盖,
      // 且之后无人补回(去重指针已被抬高,订阅补发不重发 ≤N)。
      var st = ChatSlice.replay([...headEvents, ...bf.extra], maxSeq);
      if (keepLive) {
        final live = chat;
        st = copyChat(ChatSlice.keepLiveState(st, live),
            pendingPermission: live.pendingPermission,
            clearPermission: live.pendingPermission == null);
        if (live.running) {
          st = copyChat(st,
              streamingText: live.streamingText,
              streamingThinking: live.streamingThinking,
              upstreamPhase: live.upstreamPhase);
        }
      }
      // 记住"最旧到哪"与"还有没有更旧的":用户滑到最旧端时按需再拉(见 loadOlder)。
      // 打开会话**只拉最新 kFirstPageSize 条**——按用户要求,更旧的历史平时用不到;
      // 早先的"后台一口气翻十几页"正是大会话白屏的成因(主线程被解析占满→请求超时)。
      st = copyChat(st,
          oldestSeq: ChatSlice.minSeqOf(headEvents) ?? 0,
          hasMoreOlder: first.total > first.messages.length);
      _backfill = null; // 首屏已并入 extra,不需要留底了
      chat = st;
      historyLoading = false;
      _armBlankWatchdog();
      notifyListeners();
      // 行号才是权威锚:meta 里的 seq 是服务器事件流编号,可能来自旧进程的
      // 天文数字(与 DB 行号分家),照抄会把去重指针毒化 → 新事件全被丢弃。
      _socket.seedLastSeq(id, maxSeq > st.lastSeq ? maxSeq : st.lastSeq);
      _socket.subscribeSession(id);
    } on Object catch (e) {
      if (token != _openToken) return;
      _backfill = null;
      historyLoading = false;
      error = '$e';
      // 同会话刷新失败:旧内容仍在(不再白屏);切换失败:留在空态+错误条
      ZLog.e('open', 'openSession $id 失败: $e(${switching ? '新会话,留空态' : '旧内容原地保留'})');
      notifyListeners();
    }
  }

  /// 是否正在加载更旧的一页(UI 显示"加载更早的消息…")。
  bool loadingOlder = false;

  /// 按需加载更旧的一页:用户滑到最旧端时调。
  ///
  /// 打开会话只拉最新 [kFirstPageSize] 条,更旧的历史平时用不到(用户要求);
  /// 早先"后台一口气翻十几页"正是大会话白屏的成因。
  /// 用 [ChatState.oldestSeq] 作锚点(比它更旧的一页),免疫新消息插入导致的漂移。
  Future<void> loadOlder() async {
    final sid = currentSessionId;
    if (sid == null || loadingOlder || !chat.hasMoreOlder || chat.oldestSeq <= 0) return;
    final token = _openToken;
    loadingOlder = true;
    notifyListeners();
    try {
      final hist = await _api.messages(sid, limit: kFirstPageSize, beforeSeq: chat.oldestSeq);
      if (token != _openToken || currentSessionId != sid) return;
      final older = ChatSlice.histEvents(hist).events;
      if (older.isEmpty) {
        chat = copyChat(chat, hasMoreOlder: false);
        return;
      }
      // ⚠️ 必须按 seq 升序归约:server 返回的是**倒序**(ORDER BY seq DESC),而
      // applyEvent 的去重是"seq ≤ lastSeq 即丢弃" —— 倒序灌进去只有第一条能活,
      // 其余全被当重复扔掉(实测:一页 100 条只接上 1 条)。
      older.sort((a, b) => ((a['seq'] as num?) ?? 0).compareTo((b['seq'] as num?) ?? 0));
      // 把这批更旧的事件归约成行(独立缓冲,不动现有 state),再整体接到最前面。
      final sink = <ChatRow>[];
      var tmp = const ChatState();
      for (final e in older) {
        tmp = applyEvent(tmp, e, sink: sink);
      }
      final minSeq = ChatSlice.minSeqOf(older) ?? chat.oldestSeq;
      chat = copyChat(chat,
          rows: [...sink, ...chat.rows],
          oldestSeq: minSeq,
          hasMoreOlder: hist.messages.length >= kFirstPageSize);
      ZLog.i('open', 'loadOlder +${sink.length} 条(最旧 seq=$minSeq,还有更旧=${chat.hasMoreOlder})');
    } on Object catch (e) {
      if (token != _openToken) return;
      error = '加载更早的消息失败:$e';
      ZLog.w('open', 'loadOlder 失败: $e', dedupeKey: 'load-older-$sid');
    } finally {
      loadingOlder = false;
      notifyListeners();
    }
  }

  /// 消息页(rows)→ 出站事件列表 + 最大 seq。
  /// 新建会话,建完刷新列表,返回会话行。
  /// 权限模式跨会话记忆:server 端新会话一律 default(工作区沙箱),不记的话
  /// 每开一个新会话都得重选一遍「完全访问」等模式。
  Future<Map<String, dynamic>> createSession({String? title, String? cwd, String? model, String engine = 'codex'}) async {
    final e = normalizeEngine(engine);
    final s = await _api.createSession(title: title, cwd: cwd, model: model, engine: e);
    s['engine'] ??= e; // 旧服务端不回 engine 时按创建意图回填,聊天页身份不串
    final last = await _readLastMode(e);
    if (last != null && last != 'default') {
      final id = s['id'];
      if (id is String) {
        try {
          await _api.patchSession(id, permissionMode: last);
          s['permissionMode'] = last; // 回填,聊天页 _mode 立即正确
        } on Object {
          // 沿用失败不挡建会话:会话还在,模式回 default 可手动再选
        }
      }
    }
    await sessionsSlice.load();
    notifyListeners();
    return s;
  }

  /// 上次使用的权限模式(SharedPreferences 持久化);新建会话自动沿用。
  static const _kLastMode = 'zcode.lastPermissionMode';

  String _modeKey(String engine) => normalizeEngine(engine) == kEngineCodex
      ? _kLastMode : '$_kLastMode.${normalizeEngine(engine)}';

  /// 模式选择器确认后调用:记住选择,下个新会话自动应用。
  /// prefs 不可用(测试环境/插件异常)时静默放弃,只影响记忆不影响功能。
  Future<void> rememberPermissionMode(String mode, {String engine = kEngineCodex}) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_modeKey(engine), mode);
    } on Object {
      // 放弃记忆
    }
  }

  Future<String?> _readLastMode(String engine) async {
    try {
      final p = await SharedPreferences.getInstance();
      final m = p.getString(_modeKey(engine));
      // 旧版记下的 acceptEdits/auto 归一成 default(= 不沿用)
      return m == null ? null : normalizePermissionMode(m);
    } on Object {
      return null; // 没存过/读不到:新会话维持 server 默认
    }
  }

  Future<void> deleteSession(String id) async {
    await _api.deleteSession(id);
    if (currentSessionId == id) {
      currentSessionId = null;
      chat = const ChatState();
    }
    queue.discardQueues(id); // 会话没了,排队消息一并丢弃
    await sessionsSlice.load();
    notifyListeners();
  }

  /// 批量删除:一次请求;当前打开中的会话被删则清空聊天态。返回 {deleted, missing}。
  Future<({int deleted, List<String> missing})> deleteSessions(List<String> ids) async {
    if (ids.isEmpty) return (deleted: 0, missing: const <String>[]);
    final r = await _api.deleteSessions(ids);
    if (currentSessionId != null && ids.contains(currentSessionId)) {
      currentSessionId = null;
      chat = const ChatState();
    }
    for (final id in ids) {
      queue.discardQueues(id); // 会话没了,排队消息一并丢弃
    }
    await sessionsSlice.load();
    notifyListeners();
    return r;
  }

  /// 会话用量聚合(累计 token/缓存 + 上下文占用 + 构成);拉不到返回 null。
  Future<Map<String, dynamic>?> sessionUsage(String id) async {
    try {
      return await _api.sessionUsage(id);
    } on Object {
      return null;
    }
  }

  /// 让服务器自我重启:server 先回 202 再拉起新实例并退出,之后连接会断几秒,
  /// 由既有 WS 自动重连恢复。抛错 = 压根没送出去(如旧版 server 无此接口)。
  Future<void> restartServer() => _api.restartServer();

  // ---------------------------------------------------------------- 上下文压缩

  /// 压缩中(UI 按钮转圈用);完成/超时/失败都会复位。
  bool compacting = false;

  /// 最近一次压缩结果(pre → post tokens),供 UI 显示"省了多少"。
  ({int pre, int post, String trigger})? lastCompact;

  /// 手动压缩上下文:发 CLI 的 `/compact` 指令,压缩完成由 context_compacted 事件回报。
  /// 回合进行中不让压(CLI 那一刻在处理别的),先提示等这一轮结束。
  Future<void> compactContext() async {
    final sid = currentSessionId;
    if (sid == null || compacting) return;
    // /compact 是 Codex 的指令;OpenCode 会话发过去只会变成一条普通消息。
    final row = sessions.where((s) => '${s['id']}' == sid).firstOrNull;
    if (row != null && !isCodex(engineOf(row))) {
      error = '${engineLabel(engineOf(row))} 会话不支持此处的 Codex 压缩命令';
      notifyListeners();
      return;
    }
    if (chat.running) {
      error = '正在回复中,等这一轮结束再压缩上下文';
      notifyListeners();
      return;
    }
    compacting = true;
    notifyListeners();
    try {
      _socket.sendChat(sid, '/compact');
    } on Object catch (e) {
      compacting = false;
      error = '压缩请求没发出去:$e';
      notifyListeners();
      return;
    }
    // 兜底:CLI 不认这个命令时不会有 compact_boundary,别让按钮永远转圈
    Timer(const Duration(seconds: 60), () {
      if (_disposed || !compacting) return;
      compacting = false;
      error = '压缩没有回应,可能未能完成压缩';
      notifyListeners();
    });
  }

  Future<void> patchSession(String id, {String? title, bool? isPinned, String? model, String? permissionMode, bool? archived, List<String>? tags, String? cwd}) async {
    await _api.patchSession(id, title: title, isPinned: isPinned, model: model, permissionMode: permissionMode, archived: archived, tags: tags, cwd: cwd);
    await sessionsSlice.load();
    notifyListeners();
  }

  /// 复制会话(fork):服务端拷贝消息与配置;完成后刷新列表,返回新会话行。
  Future<Map<String, dynamic>> forkSession(String id) async {
    final row = await _api.forkSession(id);
    await sessionsSlice.load();
    notifyListeners();
    return row;
  }

  /// 完整重载:先让 server 从 CLI 磁盘转录补回丢失事件,再重建会话(含分页全量)。
  /// 返回补回条数;失败返回 -1(仍会走 openSession 重建)。
  Future<int> fullReload(String id) async {
    var merged = -1;
    try {
      merged = await _api.reloadSession(id);
    } on Object {
      merged = -1;
    }
    await openSession(id);
    return merged;
  }

  /// 定时任务列表;失败返回空。
  Future<List<Map<String, dynamic>>> crons({String? sessionId, bool includePaused = false}) async {
    try {
      return await _api.crons(sessionId: sessionId, includePaused: includePaused);
    } on Object {
      return const [];
    }
  }

  /// 启用/暂停定时任务(面板开关)。抛错给调用方提示,不静默。
  Future<void> setCronActive(String id, {required bool active}) => _api.setCronActive(id, active: active);

  /// 立即运行一次(会话在跑时 server 回 409 → 抛错,由面板提示原因)。
  Future<void> runCronNow(String id) => _api.runCronNow(id);

  Future<void> restartCron(String id) => _api.restartCron(id);

  Future<List<Map<String, dynamic>>> cronRuns(String id) => _api.cronRuns(id);

  /// 后台任务(server 统一登记视图);失败返回空。
  Future<List<Map<String, dynamic>>> backgrounds(String sessionId) async {
    try {
      return await _api.backgrounds(sessionId);
    } on Object {
      return const [];
    }
  }

  /// 子代理列表(磁盘转录元数据);失败返回空。
  Future<List<Map<String, dynamic>>> subagents(String sessionId) async {
    try {
      return await _api.subagents(sessionId);
    } on Object {
      return const [];
    }
  }

  /// 子代理转录消息(只读);失败返回空。
  Future<List<Map<String, dynamic>>> subagentMessages(String sessionId, String agentId) async {
    try {
      return await _api.subagentMessages(sessionId, agentId);
    } on Object {
      return const [];
    }
  }

  /// 项目文件夹(总目录 + 名字列表);失败给空。
  Future<({String root, List<String> names})> projects() async {
    try {
      return await _api.projects();
    } on Object {
      return (root: '', names: const <String>[]);
    }
  }

  /// 新建项目文件夹,返回其 cwd;失败抛错(对话框提示)。
  Future<String> createProject(String name) => _api.createProject(name);

  // ---- 用量总览(/api/usage) ----
  Map<String, dynamic>? usageStats; // 原始快照,页面经 parseUsageStats 解析
  bool usageStatsLoading = false;
  bool usageStatsError = false; // 拉取失败(区别于「暂无数据」的真空态)
  String usageStatsRange = '7d';

  /// 拉全局用量;失败置 null(页面空态),下次刷新再试。
  Future<void> loadUsageStats({String range = '7d'}) async {
    usageStatsLoading = true;
    usageStatsError = false;
    usageStatsRange = range;
    notifyListeners();
    try {
      usageStats = await _api.usageStats(range);
    } on Object {
      usageStats = null;
      usageStatsError = true;
    }
    usageStatsLoading = false;
    notifyListeners();
  }

  // ---- 剩余额度(/api/rate-limits,rollout rate_limits 快照) ----
  Map<String, dynamic>? rateLimits; // 原始快照 {planType, updatedAt, windows:[...]}
  bool rateLimitsLoading = false;

  /// 拉剩余额度;失败保留旧值(没有旧值就是空态),不打扰用量页其余部分。
  Future<void> loadRateLimits() async {
    rateLimitsLoading = true;
    notifyListeners();
    try {
      rateLimits = await _api.rateLimits() ?? rateLimits;
    } on Object {
      // 旧服务端没有这个接口/断线:保留旧值,页面按空态如实显示
    }
    rateLimitsLoading = false;
    notifyListeners();
  }

  // ---------------------------------------------------------------- 分块上传 v1

  static const _kUploadTasks = 'zcode.uploadTasks.v1';

  /// 当前会话的全部上传任务(UI 队列抽屉的数据源;notifyListeners 驱动重建)。
  final List<UploadTask> _uploads = [];
  List<UploadTask> get uploadTasks => List.unmodifiable(_uploads);
  List<UploadTask> uploadsOf(String sid) => _uploads.where((t) => t.sessionId == sid).toList();

  /// 字节加权总进度(不是按文件个数):(已传文件数, 总文件数, 已传字节, 总字节, 速度)。
  ({int doneFiles, int totalFiles, int doneBytes, int totalBytes, double speedBps}) uploadSummary(String sid) {
    final tasks = uploadsOf(sid).where((t) => t.status != UploadStatus.cancelled).toList();
    var doneBytes = 0;
    var totalBytes = 0;
    var speed = 0.0;
    var doneFiles = 0;
    for (final t in tasks) {
      totalBytes += t.size;
      doneBytes += t.confirmedBytes;
      speed += t.speedBps;
      if (t.isDone) doneFiles++;
    }
    return (doneFiles: doneFiles, totalFiles: tasks.length, doneBytes: doneBytes, totalBytes: totalBytes, speedBps: speed);
  }

  /// 全部完成(且至少一个):队列抽屉头变「全部已就绪」。
  bool uploadsAllDone(String sid) {
    final tasks = uploadsOf(sid).where((t) => t.status != UploadStatus.cancelled).toList();
    return tasks.isNotEmpty && tasks.every((t) => t.isDone);
  }

  /// 在途上传的终态 future(按 localId):startUpload 只负责起跑,调用方
  /// 用 waitForUploadsReady 或 uploadFile 等终态。
  /// A-H6 单循环保证:同一任务同一时刻至多一个 runner 在跑——_runs 里有
  /// 在途 future 时 resume 只排队等它落定后再起新循环,绝不并发起第二个。
  final Map<String, Future<UploadTask>> _runs = {};

  /// 已排队等旧 runner 落定后自动续跑的任务(resumeUpload 链式续跑防重)。
  final Set<String> _resumeQueued = {};

  /// runner 代际令牌(按 localId):每次新起循环递增;旧循环在每个 await
  /// 检查点核对代际,过期即退出且不改状态/不 complete。cancel/dispose
  /// 也递增作废在途循环。
  final Map<String, int> _runGen = {};

  /// 分块上传并发门槽位(localId → sessionId):只有真正占到槽位的任务
  /// 才计入并发数。A-H1:等位的任务状态是 pending、不占槽——旧实现把
  /// 等位任务也标 running 并计数,≥5 个大文件时等位者互相等对方,
  /// 谁都进不了门,waitForUploadsReady 只能等 30 分钟超时。
  final Map<String, String> _chunkedSlots = {};

  /// 每会话分块并发上限(与服务端 init 的 409 同口径)。
  static const int _kChunkedConcurrency = 2;

  bool _isCurrentRun(UploadTask task, int gen) => _runGen[task.localId] == gen;

  /// 起一个新 runner 并登记为该任务唯一的在途 future。
  /// 调用方须保证当前没有在途 runner(或已排队等它落定)。
  Future<UploadTask> _launchRun(UploadTask task) {
    final gen = (_runGen[task.localId] ?? 0) + 1;
    _runGen[task.localId] = gen;
    final run = (task.size <= kFastPathBytes && task.uploadId == null)
        ? _runFastPath(task, gen)
        : _runChunked(task, gen);
    _runs[task.localId] = run;
    unawaited(run.whenComplete(() {
      // 只清自己登记的那条:链式续跑已把 _runs 换成新 future 时不动它
      if (identical(_runs[task.localId], run)) _runs.remove(task.localId);
    }));
    return run;
  }

  /// 起跑一个上传(不 await 终态):建任务 → 入队 → 后台跑,立即返回任务供 UI 跟踪。
  /// 并发起跑多个文件时用它(逐个 await uploadFile 会串行)。
  /// [expectedSessionId] 给定时(A-H2):当前会话已不是它就抛错,附件绝不
  /// 起跑到切走后的新会话里。
  Future<UploadTask> startUpload(String filePath,
      {String? fileName, String kind = 'file', String? mimeType, String? expectedSessionId}) async {
    final sid = currentSessionId;
    if (sid == null) throw Exception('未打开会话');
    if (expectedSessionId != null && expectedSessionId != sid) {
      throw Exception('会话已切换,附件未开始上传');
    }
    final name = fileName ?? filePath.split('/').last.split('\\').last;
    final existing = _uploads.where((t) => t.sessionId == sid && t.localPath == filePath && t.status != UploadStatus.cancelled).firstOrNull;
    if (existing != null) {
      if (existing.status == UploadStatus.paused || existing.status == UploadStatus.failed) {
        unawaited(resumeUpload(existing));
      }
      return existing;
    }
    final size = await fileLength(filePath);
    if (size > maxUploadBytes) {
      throw Exception('$name 是 ${(size / (1024 * 1024 * 1024)).toStringAsFixed(2)}GB,单个文件最大 1GB');
    }
    if (size <= 0) throw Exception('$name 是空文件');
    final task = UploadTask(
      localId: 'up_${DateTime.now().microsecondsSinceEpoch}_${_uploads.length}',
      sessionId: sid,
      fileName: name,
      localPath: filePath,
      size: size,
      kind: kind,
      mimeType: mimeType,
    );
    _uploads.add(task);
    await _persistUploads();
    notifyListeners();
    unawaited(_launchRun(task)); // 后台跑;终态经 _runs/waitForUploadsReady 等
    return task;
  }

  /// 上传入口(新):入参改为文件路径,流式按块读,任何时刻内存只有一块(4MiB)。
  /// ≤5MB 走旧 POST /files 快路径;>5MB 走分块续传(init → status 断点 → 顺序发块 → complete)。
  /// await 它等终态(ready/failed/paused/cancelled);只起跑不等终态用 startUpload。
  /// 超限直接拒(不读不发)。同一文件重复调起复用已有任务(不断点重传)。
  Future<UploadTask> uploadFile(String filePath,
      {String? fileName, String kind = 'file', String? mimeType}) async {
    final task = await startUpload(filePath, fileName: fileName, kind: kind, mimeType: mimeType);
    return _runs[task.localId] ?? task;
  }

  /// ≤5MB 快路径:整文件读一次(≤5MB 安全)+ 旧 /files 单次上传。
  /// A-H6:快路径也查 stopRequested——请求发出前暂停就真的不发;
  /// 请求已在途时无法撤回,落定后停在 paused(serverPath 已记下,
  /// resume 直接置 ready,不重复上传)。
  Future<UploadTask> _runFastPath(UploadTask task, int gen) async {
    if (task.stopRequested) {
      task.status = UploadStatus.paused;
      await _persistUploads();
      notifyListeners();
      return task;
    }
    task.status = UploadStatus.running;
    task.error = null;
    notifyListeners();
    try {
      final bytes = await readFileChunk(task.localPath, 0, task.size);
      if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
        return task; // 已被取消/作废:不发请求,不改状态
      }
      if (task.stopRequested) {
        task.status = UploadStatus.paused;
        await _persistUploads();
        notifyListeners();
        return task;
      }
      final path = await _api.uploadFile(task.sessionId, task.fileName, dataB64: base64Encode(bytes));
      task.have = {0};
      task.totalChunks = 1;
      task.serverPath = path;
      if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
        return task;
      }
      // 在途期间被暂停:文件其实已落盘,但尊重暂停停在 paused,
      // resume 时凭 serverPath 直接 ready(见 resumeUpload)。
      task.status = task.stopRequested ? UploadStatus.paused : UploadStatus.ready;
      if (task.stopRequested) task.error = '已暂停,点继续接着传';
    } on Object catch (e) {
      if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
        return task;
      }
      if (_isNetworkError(e)) {
        task.offline = true;
        task.status = UploadStatus.paused;
        task.error = '网络已断开,已传部分已保存,恢复后自动继续';
      } else {
        task.status = UploadStatus.failed;
        task.error = _humanUploadError(e);
      }
    }
    await _persistUploads();
    notifyListeners();
    return task;
  }

  /// 分块续传主循环:resume 时先 status 查 have,只发缺失块。
  /// 注意:不再无条件清 stopRequested/cancelRequested——暂停后排队续跑的
  /// 新循环若清掉标志,会把用户刚按的暂停/取消吞掉;清标志只由
  /// resumeUpload(用户明确点继续)做。
  Future<UploadTask> _runChunked(UploadTask task, int gen) async {
    task.offline = false;
    task.error = null;
    // A-H1 并发门:等位时状态 pending 且不占槽,只有占到槽位的任务
    // 计入并发数;等位者再多也不会互相等死。等位时可暂停/取消。
    task.status = UploadStatus.pending;
    notifyListeners();
    while (true) {
      if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
        return task;
      }
      if (task.stopRequested) {
        task.status = UploadStatus.paused;
        await _persistUploads();
        notifyListeners();
        return task;
      }
      final active =
          _chunkedSlots.values.where((sid) => sid == task.sessionId).length;
      if (active < _kChunkedConcurrency) {
        _chunkedSlots[task.localId] = task.sessionId; // 占槽:从此刻起计入并发
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    try {
      return await _runChunkedBody(task, gen);
    } finally {
      _chunkedSlots.remove(task.localId); // 落定即让位,等位者进门
    }
  }

  /// 占到并发槽位后的分块主体:init → status 断点 → 顺序发块 → complete。
  /// 每个 await 后核对代际/取消/暂停,过期循环不改状态、不 complete。
  Future<UploadTask> _runChunkedBody(UploadTask task, int gen) async {
    task.status = UploadStatus.running;
    notifyListeners();
    // 大文件(>100MB)开始时发系统通知(前台也弹:用户可能切到别处)
    if (task.size > 100 * 1024 * 1024) {
      Notify.show('开始上传大文件', '${task.fileName}(${UploadTask.formatBytes(task.size)}),后台继续传', sessionId: task.sessionId);
    }
    try {
      if (task.uploadId == null) {
        final init = await _api.uploadInit(task.sessionId,
            fileName: task.fileName, size: task.size, kind: task.kind, mimeType: task.mimeType);
        task.uploadId = init['uploadId'] as String?;
        task.chunkSize = (init['chunkSize'] as num?)?.toInt() ?? kUploadChunkBytes;
        task.totalChunks = (init['totalChunks'] as num?)?.toInt() ?? 0;
        if (task.uploadId == null || task.totalChunks <= 0) throw Exception('上传初始化失败');
      }
      if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
        return task;
      }
      final st = await _api.uploadStatus(task.sessionId, task.uploadId!);
      final have = st['have'];
      if (have is List) task.have = {for (final i in have) (i as num).toInt()};
      task.chunkSize = (st['chunkSize'] as num?)?.toInt() ?? task.chunkSize;
      task.totalChunks = (st['totalChunks'] as num?)?.toInt() ?? task.totalChunks;
      await _persistUploads();
      for (var i = 0; i < task.totalChunks; i++) {
        if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
          return task; // 已取消/过期:循环收尾不碰状态
        }
        if (task.stopRequested) {
          task.status = UploadStatus.paused;
          await _persistUploads();
          notifyListeners();
          return task;
        }
        if (task.have.contains(i)) continue; // 断点:已确认的块不重发
        final start = i * task.chunkSize;
        final end = min(start + task.chunkSize, task.size);
        final bytes = await readFileChunk(task.localPath, start, end);
        if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
          return task;
        }
        if (task.stopRequested) {
          task.status = UploadStatus.paused;
          await _persistUploads();
          notifyListeners();
          return task;
        }
        final sent = await _sendChunkWithRetry(task, gen, i, bytes);
        if (!sent) {
          // 耗尽/失败:状态已在 _sendChunkWithRetry 里落好;
          // 暂停:在这里落 paused(它只负责停发,不落状态)。
          if (_isCurrentRun(task, gen) &&
              !task.cancelRequested &&
              _uploads.contains(task) &&
              task.stopRequested &&
              task.status == UploadStatus.running) {
            task.status = UploadStatus.paused;
            await _persistUploads();
            notifyListeners();
          }
          return task;
        }
        if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
          return task;
        }
        if (task.stopRequested) {
          task.status = UploadStatus.paused;
          await _persistUploads();
          notifyListeners();
          return task;
        }
      }
      if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
        return task;
      }
      if (task.stopRequested) {
        // 块已全传完但被暂停:不 complete,停在 paused;resume 后
        // status 查 have 全齐,直接进 complete。
        task.status = UploadStatus.paused;
        await _persistUploads();
        notifyListeners();
        return task;
      }
      task.status = UploadStatus.processing; // 服务端拼装/校验中
      notifyListeners();
      final done = await _api.uploadComplete(task.sessionId, task.uploadId!);
      task.serverPath = done['path'] as String?;
      if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
        return task;
      }
      // complete 在途期间被暂停:服务端已落盘,停在 paused,
      // resume 凭 serverPath 直接 ready,不重复 complete。
      task.status = task.stopRequested ? UploadStatus.paused : UploadStatus.ready;
      if (task.stopRequested) task.error = '已暂停,点继续接着传';
      if (task.status == UploadStatus.ready && task.size > 100 * 1024 * 1024) {
        Notify.show('上传完成', '${task.fileName} 已就绪,模型现在可以读取了', sessionId: task.sessionId);
      }
    } on Object catch (e) {
      if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
        return task;
      }
      if (_isNetworkError(e)) {
        task.offline = true;
        task.status = UploadStatus.paused;
        task.error = '网络已断开,已传部分已保存,恢复后自动继续';
      } else {
        task.status = UploadStatus.failed;
        task.error = _humanUploadError(e);
      }
    }
    await _persistUploads();
    notifyListeners();
    return task;
  }

  /// 发一块,指数退避重试:耗尽后暂停(不是失败),UI 给「继续」;不可重试错直接失败。
  /// 返回 false 的原因:暂停/取消/代际过期(状态由调用方或 pause 落),
  /// 或失败/耗尽(状态已在本函数落好)。
  Future<bool> _sendChunkWithRetry(UploadTask task, int gen, int index, List<int> bytes) async {
    for (var attempt = 0; attempt < kUploadRetryBackoffSec.length; attempt++) {
      if (!_isCurrentRun(task, gen) || task.cancelRequested || task.stopRequested) return false;
      if (attempt > 0) {
        await Future<void>.delayed(Duration(seconds: kUploadRetryBackoffSec[attempt]));
        if (!_isCurrentRun(task, gen) || task.cancelRequested || task.stopRequested) return false;
      }
      try {
        final r = await _api.uploadChunk(task.sessionId, task.uploadId!, index, bytes);
        final have = r['have'];
        if (have is List) {
          task.have = {for (final i in have) (i as num).toInt()};
        } else {
          task.have.add(index);
        }
        task.noteConfirmed();
        await _persistUploads();
        notifyListeners();
        return true;
      } on Object catch (e) {
        if (!_isCurrentRun(task, gen) || task.cancelRequested || !_uploads.contains(task)) {
          return false; // 过期/取消的循环不落状态
        }
        if (!_isRetryableUploadError(e)) {
          task.status = UploadStatus.failed;
          task.error = _humanUploadError(e);
          await _persistUploads();
          notifyListeners();
          return false;
        }
        if (attempt == kUploadRetryBackoffSec.length - 1) {
          if (_isNetworkError(e)) {
            task.offline = true;
            task.status = UploadStatus.paused;
            task.error = '网络已断开,已传部分已保存,恢复后自动继续';
          } else {
            task.status = UploadStatus.paused;
            task.error = '网络不稳定,已暂停,点继续接着传';
          }
          await _persistUploads();
          notifyListeners();
          return false;
        }
        // 退避后重试同一块
      }
    }
    return false;
  }

  /// 暂停:停发块(在途块发完即停),状态落盘,点继续可恢复。
  /// pending(等并发门)也要置 stopRequested,否则等位循环看不见暂停。
  Future<void> pauseUpload(UploadTask task) async {
    if (task.status == UploadStatus.running ||
        task.status == UploadStatus.processing ||
        task.status == UploadStatus.pending) {
      task.stopRequested = true;
      task.status = UploadStatus.paused;
      task.error = '已暂停,点继续接着传';
    }
    await _persistUploads();
    notifyListeners();
  }

  /// 继续:status 查 have 后只发缺失块(断点续传)。
  /// A-H6 单循环:旧 runner 还在途(暂停后在途块没落定)时绝不并发起
  /// 第二个循环——清掉 stopRequested 让旧循环自己接着跑;若旧循环
  /// 已经决定停下,则排队等它落定后再起新循环。两种情况都只有一个
  /// 循环在发块、至多一次 complete。
  Future<UploadTask> resumeUpload(UploadTask task) async {
    if (task.status != UploadStatus.paused && task.status != UploadStatus.failed) return task;
    task.offline = false;
    task.error = null;
    task.stopRequested = false;
    if (task.serverPath != null) {
      // 暂停前其实已落盘(快路径/complete 在途时按的暂停):直接就绪,
      // 不重复上传、不重复 complete。
      task.status = UploadStatus.ready;
      await _persistUploads();
      notifyListeners();
      return task;
    }
    final live = _runs[task.localId];
    if (live == null) return _launchRun(task);
    // 旧 runner 在途:先把状态翻回 running(它可能正接着跑);
    // 若它已决定停下,落定后由链式续跑起新循环。
    task.status = UploadStatus.running;
    notifyListeners();
    if (_resumeQueued.contains(task.localId)) return live;
    _resumeQueued.add(task.localId);
    Future<UploadTask> chain() async {
      _resumeQueued.remove(task.localId);
      // 落定后复查:期间又被暂停/取消/已就绪就不起新循环
      if (task.stopRequested ||
          task.cancelRequested ||
          !_uploads.contains(task) ||
          task.status == UploadStatus.ready) {
        if (task.stopRequested && task.status == UploadStatus.running) {
          task.status = UploadStatus.paused;
          await _persistUploads();
          notifyListeners();
        }
        return task;
      }
      if (task.serverPath != null) {
        task.status = UploadStatus.ready;
        await _persistUploads();
        notifyListeners();
        return task;
      }
      // 旧 runner 已落定(链式续跑只在它完成后执行,仍是单循环):
      // 没就绪就起新循环接着传——包括它因暂停落定、而 resume 已把
      // 状态翻回 running 的情况(只看 paused/failed 会漏掉这一种,
      // 状态卡在 running 却没人跑)。ready 已在上面挡掉,不重复 complete。
      return _launchRun(task);
    }

    final chained = live.then((_) => chain(), onError: (Object _) => chain());
    _runs[task.localId] = chained;
    return chained;
  }

  /// 取消:调 DELETE + 删本地任务记录(幂等,服务端不存在也成功)。
  Future<void> cancelUpload(UploadTask task) async {
    task.cancelRequested = true;
    task.stopRequested = true;
    // 作废在途循环代际:它在下一个检查点退出,不改状态、不 complete
    _runGen[task.localId] = (_runGen[task.localId] ?? 0) + 1;
    if (task.uploadId != null) {
      try {
        await _api.uploadCancel(task.sessionId, task.uploadId!);
      } on Object {
        // 取消本身幂等:DELETE 失败也不挡本地清理
      }
    }
    _uploads.remove(task);
    await _persistUploads();
    notifyListeners();
  }

  /// 移除任务行(已完成/失败的清理入口;不调服务端,不断已落盘文件)。
  Future<void> removeUpload(UploadTask task) async {
    _uploads.remove(task);
    await _persistUploads();
    notifyListeners();
  }

  /// 全部暂停 / 全部取消(队列抽屉头)。
  Future<void> pauseAllUploads(String sid) async {
    for (final t in uploadsOf(sid)) {
      if (t.status == UploadStatus.running ||
          t.status == UploadStatus.processing ||
          t.status == UploadStatus.pending) {
        t.stopRequested = true;
        t.status = UploadStatus.paused;
        t.error = '已暂停,点继续接着传';
      }
    }
    await _persistUploads();
    notifyListeners();
  }

  Future<void> cancelAllUploads(String sid) async {
    final tasks = uploadsOf(sid);
    for (final t in tasks) {
      await cancelUpload(t);
    }
  }

  /// 等一批任务终态(ready/failed/cancelled/paused 皆算落定):发送流程用。
  /// 返回 true = 全部 ready;false = 有失败/暂停/取消(调用方看任务行给重试)。
  Future<bool> waitForUploadsReady(List<UploadTask> tasks, {Duration timeout = const Duration(minutes: 30)}) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final states = tasks.map((t) => t.status).toList();
      final settled = states.every((s) => s == UploadStatus.ready || s == UploadStatus.failed || s == UploadStatus.cancelled || s == UploadStatus.paused);
      if (settled) return states.every((s) => s == UploadStatus.ready);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return false;
  }

  /// 全部就绪后在消息流里插系统行:「N 个文件已就绪,模型现在可以读取了」。
  void noteUploadsReady(int count) {
    if (currentSessionId == null || count <= 0) return;
    chat = appendSystemLine(chat, '$count 个文件已就绪,模型现在可以读取了');
    notifyListeners();
  }

  // ---- 上传任务持久化(SharedPreferences):uploadId + have 落盘,
  // App 被杀/重启后凭 status 恢复,队列行显示「上次传到 X%,点继续接着传」。
  Future<void> _persistUploads() async {
    try {
      final p = await SharedPreferences.getInstance();
      final list = _uploads.where((t) => t.status != UploadStatus.cancelled).map((t) => t.toJson()).toList();
      await p.setString(_kUploadTasks, jsonEncode(list));
    } on Object {
      // 持久化失败不挡上传本身
    }
  }

  /// 启动恢复:running/processing 的任务回到 paused(断点可续,不自动偷跑)。
  Future<void> restoreUploads() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_kUploadTasks);
      if (raw == null || raw.isEmpty) return;
      final list = jsonDecode(raw) as List;
      _uploads.clear();
      for (final item in list) {
        if (item is! Map) continue;
        final task = UploadTask.fromJson(item.cast<String, dynamic>());
        // pending = 上次还在等并发门就被杀了:同样回落 paused,否则没人跑它
        if (task.status == UploadStatus.running ||
            task.status == UploadStatus.processing ||
            task.status == UploadStatus.pending) {
          task.status = UploadStatus.paused;
          task.error = '上次传到 ${task.percent}%,点继续接着传';
        }
        _uploads.add(task);
      }
      notifyListeners();
    } on Object {
      // 读不到就当没有
    }
  }

  /// 网络恢复:断网暂停的任务自动继续(不断网的不动)。
  Future<void> _resumeOfflineUploads() async {
    for (final t in List.of(_uploads)) {
      if (t.offline && t.status == UploadStatus.paused && t.sessionId == currentSessionId) {
        unawaited(resumeUpload(t));
      }
    }
  }

  static bool _isNetworkError(Object e) {
    if (e is ZApiException) return e.kind == ApiErrorKind.network;
    final m = '$e';
    return m.contains('超时') || m.contains('网络') || m.contains('连不上') || m.contains('没有响应') || m.contains('SocketException') || m.contains('Connection');
  }

  static bool _isRetryableUploadError(Object e) {
    if (e is ZApiException) {
      if (e.kind == ApiErrorKind.network) return true;
      final s = e.status;
      // 5xx/429/408 可重试;4xx(参数/缺块/校验)重试也没用
      return s == null || s >= 500 || s == 429 || s == 408;
    }
    return _isNetworkError(e);
  }

  /// 服务端错误 → 人话:不只写「上传失败」。
  static String _humanUploadError(Object e) {
    if (e is ZApiException) {
      final m = e.message;
      if (e.status == 507) return '电脑磁盘空间不足,先清理后再上传';
      if (e.status == 409) return m.isEmpty ? '该文件已有上传在进行' : m;
      if (e.status == 422) return '文件校验失败,请重新上传';
      if (e.status == 413) return '文件超过服务端上限';
      if (m.contains('1GB')) return m;
      return m.isEmpty ? '上传失败,请重试' : m;
    }
    final m = '$e';
    if (m.contains('1GB')) return m;
    return '上传失败,请重试';
  }

  /// 项目重命名:文件夹改名 + 其下会话 cwd 迁移;失败抛错(对话框提示)。
  Future<void> renameProject(String oldName, String newName) => _api.renameProject(oldName, newName);

  /// 删除项目:递归删文件夹 + 级联删其下会话;失败抛错(对话框提示)。
  Future<void> deleteProject(String name) => _api.deleteProject(name);

  /// 删除定时任务。**不吞异常**:原来这里静默,面板里"删除失败"的提示永远不会弹
  /// (调用方写了 try/catch 却永远等不到异常),用户点了没反应还以为删掉了。
  /// 定时任务由服务端调度器管,标记删除即生效。
  Future<void> deleteCron(String id) => _api.deleteCron(id);

  /// 导出会话 markdown;失败返回 null(调用方提示即可)。
  Future<({String filename, String markdown})?> exportSession(String id) async {
    try {
      return await _api.exportSession(id);
    } on Object {
      return null;
    }
  }

  String _notifyBody(String kind, Map<String, dynamic> ev) {
    if (kind == 'error') {
      final c = '${ev['content'] ?? ''}';
      return c.length > 60 ? c.substring(0, 60) : c;
    }
    return '有任务在后台结束了';
  }

  // ---------------------------------------------------------------- 对话动作

  final _chatSendRandom = Random.secure();
  final _awaitingChatAcks = <String>{};
  final _unconfirmedChat = <String, ({
    ZSocket socket,
    String key,
    String? queuedId,
    Future<({bool accepted, String? content})?> Function() transmit,
  })>{};

  bool hasUnconfirmedChat(String sid) =>
      _unconfirmedChat[sid]?.socket == _socket;

  bool isConfirmingChat(String sid) => _awaitingChatAcks.contains(sid);

  /// Confirm the frozen wire payload even if the original composer is gone.
  Future<bool> retryUnconfirmedChat(String sid, {void Function()? onUncertain}) {
    if (sid != currentSessionId || !hasUnconfirmedChat(sid)) {
      return Future.value(false);
    }
    return _confirmChatReceipt(sid, onUncertain: onUncertain);
  }

  /// Keep an uncertain submission bound to the same ID and wire payload.
  /// A different draft cannot replace it until its receipt is resolved.
  Future<bool> sendChatConfirmed(
    String content, {
    String? model,
    String? permissionMode,
    String? thinking,
    List<String> images = const [],
    List<String> imagePaths = const [],
    List<String> filePaths = const [],
    List<String> echoImages = const [],
    String? expectedSessionId,
    void Function()? onUncertain,
    String? queuedId,
  }) async {
    final sid = expectedSessionId ?? currentSessionId;
    if (sid == null || sid != currentSessionId || _disposed) return false;
    final socket = _socket;
    var pending = _unconfirmedChat[sid];
    if (pending != null && pending.socket != socket) {
      _unconfirmedChat.remove(sid);
      pending = null;
    }
    if (pending == null && !socket.supportsChatSendAck) {
      return sendChat(content, model: model, permissionMode: permissionMode,
          thinking: thinking, images: images, imagePaths: imagePaths,
          filePaths: filePaths, echoImages: echoImages, expectedSessionId: sid);
    }
    if (images.isNotEmpty && imagePaths.isNotEmpty) {
      throw ArgumentError('images 与 imagePaths 不能同时发送');
    }
    final text = _formatChatText(content, filePaths);
    if (text.isEmpty && images.isEmpty && imagePaths.isEmpty) return false;
    final key = jsonEncode([text, images, imagePaths]);
    if (pending != null && pending.key != key) {
      error = '上一条消息尚未确认，请先重试原消息';
      notifyListeners();
      return false;
    }
    if (pending == null) {
      final id = List.generate(16, (_) =>
          _chatSendRandom.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      final frozenImages = List.of(images);
      final frozenPaths = List.of(imagePaths);
      _unconfirmedChat[sid] = (socket: socket, key: key, queuedId: queuedId,
          transmit: () => socket.sendChatWithAck(sid, text, id, model: model,
              permissionMode: permissionMode, thinking: thinking,
              images: frozenImages, imagePaths: frozenPaths));
      // Register local thumbnail paths before the server echo can arrive.
      unawaited(ImageEchoMap.rememberPairs(imagePaths, echoImages));
    }
    return _confirmChatReceipt(sid, onUncertain: onUncertain);
  }

  Future<bool> _confirmChatReceipt(String sid, {void Function()? onUncertain}) async {
    final pending = _unconfirmedChat[sid];
    if (_disposed || pending == null || pending.socket != _socket ||
        !_awaitingChatAcks.add(sid)) {
      return false;
    }
    bool accepted = false;
    try {
      error = null;
      notifyListeners();
      final receipt = await pending.transmit();
      if (_disposed || pending.socket != _socket) return false;
      if (receipt == null) {
        onUncertain?.call();
        if (currentSessionId == sid) {
          error = '暂未收到服务器确认，重试不会重复启动任务';
          notifyListeners();
        }
        return false;
      }
      _unconfirmedChat.remove(sid);
      accepted = receipt.accepted;
      if (accepted && pending.queuedId != null) {
        // An uncertain queue attempt may have returned to the queue. An
        // explicit retry confirms that same item, so it must not run again.
        final index = queue.queueOf(sid).indexWhere((m) => m.id == pending.queuedId);
        if (index >= 0) queue.removeQueued(sid, index);
      }
      if (!accepted && currentSessionId == sid) {
        error = receipt.content ?? '服务器未接受消息';
      }
      return accepted;
    } finally {
      _awaitingChatAcks.remove(sid);
      if (!_disposed) {
        notifyListeners();
        if (accepted && currentSessionId == sid) _maybeAutoConsume();
      }
    }
  }

  static String _formatChatText(String content, List<String> filePaths) {
    final text = content.trim();
    if (filePaths.isEmpty) return text;
    final refs = filePaths.map((p) => '- $p').join('\n');
    return text.isEmpty ? '我上传了附件,路径如下:\n$refs\n请处理' : '$text\n\n附件:\n$refs';
  }

  /// Legacy transport fallback: local optimistic row, rolled back on failure.
  /// 发消息:本地乐观行(pending),WS 发出;发不出去就回滚。
  /// images = data URI 列表(≤4 张兼容路径);imagePaths = 已落盘图片的服务端路径
  /// (REST 分块上传产物,走 WS imagePaths 字段);filePaths = 已落盘文件路径,
  /// 派发时以「附件:」清单拼进正文(沿用既有文件引用语义,队列里只存字段)。
  /// images 与 imagePaths 不同时发(同一批图只走一条路)。空文本 + 有图可发。
  /// echoImages = 与 imagePaths 同序的手机本地副本路径,仅供乐观行回显,
  /// 不进 WS 载荷;发送成功后记入 ImageEchoMap 供历史气泡回显。
  /// 返回 false = 没发出去(连接断开),调用方可把原文回填输入框。
  /// [expectedSessionId] 给定时(A-H2):发送开始时捕获的会话与当前会话
  /// 不一致就拒绝发送——附件上传/打断等待期间切了会话,消息绝不能
  /// 落进新会话;调用方据 false 保留输入框内容并提示。
  bool sendChat(String content, {String? model, String? permissionMode, String? thinking, List<String> images = const [], List<String> imagePaths = const [], List<String> filePaths = const [], List<String> echoImages = const [], String? expectedSessionId}) {
    final sid = currentSessionId;
    if (expectedSessionId != null && expectedSessionId != sid) {
      error = '会话已切换,消息未发送';
      notifyListeners();
      return false;
    }
    if (images.isNotEmpty && imagePaths.isNotEmpty) {
      throw ArgumentError('images 与 imagePaths 不能同时发送');
    }
    final text = _formatChatText(content, filePaths);
    final imageCount = images.isNotEmpty ? images.length : imagePaths.length;
    if (sid == null || (text.isEmpty && imageCount == 0)) return false;
    // 本地回显:优先本地副本 echoImages(imagePaths 是服务端路径,手机上
    // 读不到,直塞气泡只会灰占位);没给 echoImages 的调用方退回 imagePaths,
    // 渲染侧再经 ImageEchoMap 映射。data URI 沿用老路。
    chat = applyLocalUser(chat, text.isEmpty ? '[图片] ×$imageCount' : text,
        images: images.isNotEmpty ? images : (echoImages.isNotEmpty ? echoImages : imagePaths));
    notifyListeners();
    try {
      _socket.sendChat(sid, text, model: model, permissionMode: permissionMode, thinking: thinking, images: images, imagePaths: imagePaths);
      // 历史回显映射:服务端路径 → 本地副本,落盘后重启也能显示真图
      unawaited(ImageEchoMap.rememberPairs(imagePaths, echoImages));
      return true;
    } on Object {
      chat = rollbackLocalUser(chat);
      error = '发送失败: 连接断开,等重连后再试';
      notifyListeners();
      return false;
    }
  }

  void answerPermission(String requestId, {required bool allow, String message = '', Map<String, dynamic>? updatedInput, bool rememberTool = false}) {
    final sid = currentSessionId;
    if (sid == null) return;
    chat = applyPermissionAnswer(chat);
    notifyListeners();
    try {
      _socket.answerPermission(sid, requestId, allow: allow, message: message, updatedInput: updatedInput, rememberTool: rememberTool);
    } on Object {
      // 断线发不出去:面板已收起;服务器侧 10 分钟超时自动 deny,
      // 或重连后 subscribed.pending 把审批卡带回来重批。
      error = '审批发送失败: 连接断开';
      notifyListeners();
    }
  }

  /// 返回停止指令是否真的发出去;失败时 error 带原因,页面据此恢复停止键。
  /// [sessionId] 给定时只打断那个会话(A-H2:打断发送等待期间切了会话,
  /// 不能把新会话的回合误打断);不给则打断当前会话(停止键)。
  bool abort({String? sessionId}) {
    final sid = sessionId ?? currentSessionId;
    if (sid == null) {
      // 原来这里静默 return:用户点了没反应也查不到原因
      error = '停止失败:当前没有打开的会话';
      notifyListeners();
      return false;
    }
    try {
      _socket.abort(sid);
      return true;
    } on Object {
      error = '停止失败:连接未就绪(正在自动重连),请稍后再按';
      notifyListeners();
      return false;
    }
  }

  // ---------------------------------------------------------------- 发送排队

  // 队列领域规则已迁入 QueueSlice(T4 试点);以下为兼容委托,UI 零改动。
  List<QueuedMessage> queueOf(String sid) => queue.queueOf(sid);

  int queueCount(String sid) => queue.queueCount(sid);

  bool autoConsumeOf(String sid) => queue.autoConsumeOf(sid);

  void setAutoConsume(String sid, {required bool on}) => queue.setAutoConsume(sid, on: on);

  /// 入队;返回 'queued' / 'duplicate' / 'session-changed'。
  /// 弹窗或上传期间前一轮可能已结束；此时也应驱动已开启的自动发送。
  String enqueue(String text,
      {List<String> images = const [],
      List<String> filePaths = const [],
      List<String> imagePaths = const [],
      List<String> echoImages = const [],
      String? expectedSessionId}) {
    final result = queue.enqueue(text,
        images: images, filePaths: filePaths, imagePaths: imagePaths,
        echoImages: echoImages, expectedSessionId: expectedSessionId);
    if (result == 'queued') _maybeAutoConsume();
    return result;
  }

  void promoteQueued(String sid, int index) => queue.promoteQueued(sid, index);

  void removeQueued(String sid, int index) => queue.removeQueued(sid, index);

  bool editQueued(String sid, int index, String text) => queue.editQueued(sid, index, text);

  /// 从队列取出第 [index] 条立即发送:打断当前回合,等落定(强裁兜底最长几秒)
  /// 后推出去;发送失败则塞回队首不丢。
  Future<bool> sendQueuedNow(String sid, int index,
      {String? model, String? permissionMode, String? thinking}) async {
    final m = queue.takeQueued(sid, index);
    if (m == null) return false;
    notifyListeners();
    final ok = await interruptAndSend(m.text,
        model: model, permissionMode: permissionMode, thinking: thinking, images: m.images, imagePaths: m.imagePaths, filePaths: m.filePaths, echoImages: m.echoImages, expectedSessionId: sid, queuedId: m.id);
    if (_disposed) return ok;
    if (!ok) {
      // A-H2:等待期间切走会话导致没发出去,也要塞回原会话队首不丢
      // (旧实现只在仍停留在原会话时塞回,切走就静默丢消息)。
      queue.requeueFirst(sid, m);
      notifyListeners();
    }
    return ok;
  }

  final Set<String> _interruptingSessions = {};
  final Set<String> _autoDrainScheduled = {};

  /// 打断当前回合，确认结束后才能发送；未能打断、等待超时或切走时保留稿件。
  Future<bool> interruptAndSend(String content,
      {String? model, String? permissionMode, String? thinking, List<String> images = const [], List<String> imagePaths = const [], List<String> filePaths = const [], List<String> echoImages = const [], String? expectedSessionId, void Function()? onUncertain, String? queuedId}) async {
    final sid = expectedSessionId ?? currentSessionId;
    if (sid == null || currentSessionId != sid) {
      error = '会话已切换,消息未发送';
      notifyListeners();
      return false;
    }
    Future<bool> send() => sendChatConfirmed(content, model: model,
        permissionMode: permissionMode, thinking: thinking, images: images,
        imagePaths: imagePaths, filePaths: filePaths, echoImages: echoImages,
        expectedSessionId: sid, onUncertain: onUncertain, queuedId: queuedId);
    // A previous attempt may already be running. Never interrupt it to get
    // confirmation for the same submission.
    if (_unconfirmedChat[sid]?.socket == _socket) return send();
    if (!_interruptingSessions.add(sid)) return false;
    try {
      if (chat.running && !abort(sessionId: sid)) return false;
      final deadline = DateTime.now().add(const Duration(seconds: 12));
      while (currentSessionId == sid && chat.running &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
        if (_disposed) return false;
      }
      if (currentSessionId != sid || chat.running) {
        error = currentSessionId != sid ? '会话已切换,消息未发送' : '停止尚未完成,消息未发送';
        notifyListeners();
        return false;
      }
      return await send();
    } finally {
      _interruptingSessions.remove(sid);
      if (!_disposed && currentSessionId == sid) _maybeAutoConsume();
    }
  }

  /// 完成事件和“刚选排队”都可触发；定时器触发时才取队首，以维持顺序
  /// 并允许用户在等待期间修改/删除，且不会抢跑「打断并发送」的稿件。
  void _maybeAutoConsume() {
    final sid = currentSessionId;
    if (sid == null || chat.running || chat.pendingPermission != null ||
        _interruptingSessions.contains(sid) || _awaitingChatAcks.contains(sid) ||
        _unconfirmedChat[sid]?.socket == _socket || queue.queueCount(sid) == 0 ||
        !queue.autoConsumeOf(sid) || !_autoDrainScheduled.add(sid)) {
      return;
    }
    Timer(const Duration(milliseconds: 400), () async {
      _autoDrainScheduled.remove(sid);
      if (_disposed || currentSessionId != sid || chat.running ||
          chat.pendingPermission != null || _interruptingSessions.contains(sid) ||
          _awaitingChatAcks.contains(sid) || _unconfirmedChat[sid]?.socket == _socket ||
          !queue.autoConsumeOf(sid)) {
        return;
      }
      final m = queue.takeQueued(sid, 0);
      if (m == null) return;
      final ok = await sendChatConfirmed(m.text, images: m.images, imagePaths: m.imagePaths,
          filePaths: m.filePaths, echoImages: m.echoImages, expectedSessionId: sid,
          queuedId: m.id);
      if (_disposed) return;
      if (!ok) {
        queue.requeueFirst(sid, m); // 没确认(如断线):不丢
        notifyListeners();
      } else {
        _maybeAutoConsume();
      }
    });
  }
}

/// openSession 后台补齐的暂存:老页面事件 + 补齐窗口内到达的 WS 事件,
/// 拉齐后合并整体重放换底。重开会话/切会话时整个实例被丢弃(代际令牌兜底)。
class _Backfill {
  final String id;
  final List<Map<String, dynamic>> older = [];
  final List<Map<String, dynamic>> extra = [];
  _Backfill(this.id);
}
