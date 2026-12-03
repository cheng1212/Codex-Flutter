// codex-flutter-server REST 客户端(Bearer token)。HTTP 实现按平台条件导入。
// 保持纯 Dart(不 import flutter/*):tool/ 下的联调脚本直接 import 本文件。
import 'dart:async' show TimeoutException;
import 'http_default.dart';
import 'http_fn.dart';

export 'http_fn.dart' show HttpFn, ZApiException, ApiErrorKind, apiErrorMessage, RawBody;

/// 分组模型响应:groups 之外带引擎可用性元数据(OpenCode CLI 缺失/未登录时
/// available=false + error 说明;旧 Codex 响应没有这些字段,默认可用)。
class ModelGroupsResult {
  const ModelGroupsResult({
    required this.groups,
    this.engine = 'codex',
    this.available = true,
    this.error,
    this.version,
  });

  final List<Map<String, dynamic>> groups;
  final String engine;
  final bool available;
  final String? error;
  final String? version;
}

class ZApi {
  ZApi({required this.baseUrl, required this.token, HttpFn? http, this.onUnauthorized})
      : _http = http ?? platformHttp(baseUrl: baseUrl, token: token);

  final String baseUrl; // 形如 http://192.168.x.x:3005
  final String token;
  final HttpFn _http;

  /// 令牌失效回调(REST 401 时触发):宿主传「清凭据回登录页」。并发请求可能
  /// 触发多次,宿主侧须幂等。连接不上/5xx 不算令牌失效,不触发。
  final void Function()? onUnauthorized;

  Future<Object?> _call(String method, String path, Object? body, {Duration timeout = const Duration(seconds: 20)}) async {
    try {
      // 20s 超时:没有它,服务器挂起时 openSession 的 await 永不返回——
      // 行已被清空却等不到首屏,整页白屏卡死(「回到底部」药丸是残留态)。
      return await _http(method, path, body).timeout(timeout);
    } on TimeoutException {
      throw ZApiException('请求超时(${timeout.inSeconds}s)', kind: ApiErrorKind.network);
    } on ZApiException catch (e) {
      if (e.kind == ApiErrorKind.auth) onUnauthorized?.call();
      rethrow;
    } on Object catch (e) {
      throw ZApiException('$e');
    }
  }

  /// 平铺模型。Codex 走裸路径(兼容旧服务端);OpenCode 带 engine 查询。
  Future<List<String>> models({String engine = 'codex'}) async {
    final path = engine == 'codex' ? '/api/models' : '/api/models?engine=${Uri.encodeQueryComponent(engine)}';
    final res = await _call('GET', path, null);
    return [if (res is List) for (final m in res) '$m'];
  }

  /// 分组模型 + 可用性元数据:/api/models/grouped[?engine=opencode]
  /// → {groups:[{id,label,models:[{id,label,description?}]}], engine,
  ///    available, error?, version?}(Codex 旧形状只有 groups)。
  Future<ModelGroupsResult> modelGroupsInfo({String engine = 'codex'}) async {
    final path = engine == 'codex'
        ? '/api/models/grouped'
        : '/api/models/grouped?engine=${Uri.encodeQueryComponent(engine)}';
    final res = await _call('GET', path, null);
    if (engine == 'claude' && (res is! Map || res['engine'] != 'claude')) {
      return const ModelGroupsResult(groups: [], engine: 'claude', available: false,
          error: '服务器尚未启用 Claude Code，请先更新 Codex Flutter 服务端。');
    }
    if (engine == 'workbuddy' &&
        (res is! Map || res['engine'] != 'workbuddy' || res['available'] is! bool)) {
      return const ModelGroupsResult(groups: [], engine: 'workbuddy', available: false,
          error: '服务器尚未启用 WorkBuddy，请先更新或配置服务端。');
    }
    if (res is! Map) return ModelGroupsResult(groups: const [], engine: engine);
    final groups = res['groups'];
    final error = '${res['error'] ?? ''}'.trim();
    final version = '${res['version'] ?? ''}'.trim();
    return ModelGroupsResult(
      groups: [
        if (groups is List)
          for (final g in groups)
            if (g is Map) g.cast<String, dynamic>(),
      ],
      engine: '${res['engine'] ?? engine}',
      available: res['available'] is bool ? res['available'] as bool : true,
      error: error.isEmpty ? null : error,
      version: version.isEmpty ? null : version,
    );
  }

  /// 分组模型(只要 groups 的旧入口)。
  Future<List<Map<String, dynamic>>> modelGroups({String engine = 'codex'}) async =>
      (await modelGroupsInfo(engine: engine)).groups;

  Future<List<Map<String, dynamic>>> sessions() async {
    final res = await _call('GET', '/api/sessions', null);
    if (res is List) {
      return [for (final s in res) (s as Map).cast<String, dynamic>()];
    }
    return const [];
  }

  Future<Map<String, dynamic>> createSession({String? title, String? cwd, String? model, String? engine}) async {
    final res = await _call('POST', '/api/sessions', {
      'title': ?title,
      'cwd': ?cwd,
      'model': ?model,
      'engine': ?engine,
    });
    return (res as Map).cast<String, dynamic>();
  }

  Future<void> patchSession(String id, {String? title, bool? isPinned, String? model, String? permissionMode, bool? archived, List<String>? tags, String? cwd}) async {
    await _call('PATCH', '/api/sessions/$id', {
      'title': ?title,
      'isPinned': ?isPinned,
      'model': ?model,
      'permissionMode': ?permissionMode,
      'archived': ?archived,
      'tags': ?tags,
      'cwd': ?cwd,
    });
  }

  /// 复制会话:服务端拷贝消息与配置,fork_from 记源 CLI 会话(下一轮 send 时分叉)。
  Future<Map<String, dynamic>> forkSession(String id) async {
    final res = await _call('POST', '/api/sessions/$id/fork', null);
    return (res as Map).cast<String, dynamic>();
  }

  /// 定时任务列表(active,含 next_fire)。
  /// 定时任务列表;includePaused = 连暂停中的一起拿(管理面板要看全量)。
  Future<List<Map<String, dynamic>>> crons({String? sessionId, bool includePaused = false}) async {
    final q = <String>[
      if (sessionId != null) 'session=${Uri.encodeComponent(sessionId)}',
      if (includePaused) 'paused=1',
    ];
    final res = await _call('GET', '/api/crons${q.isEmpty ? '' : '?${q.join('&')}'}', null);
    final list = res is Map ? res['crons'] : null;
    if (list is List) return [for (final c in list) (c as Map).cast<String, dynamic>()];
    return const [];
  }

  /// 删除定时任务:Codex 的定时任务只由服务端调度,标记删除即生效。
  Future<void> deleteCron(String id) async {
    await _call('DELETE', '/api/crons/$id', null);
  }

  /// 启用/暂停定时任务(面板开关)。
  Future<void> setCronActive(String id, {required bool active}) async {
    await _call('PATCH', '/api/crons/$id', {'status': active ? 'active' : 'paused'});
  }

  /// 立即运行一次(不等 cron 到点)。会话在跑时 server 回 409,由调用方提示。
  Future<void> runCronNow(String id) async {
    await _call('POST', '/api/crons/$id/run', const <String, dynamic>{});
  }

  /// 重启任务:次数/上次结果清零,重新计时。
  Future<void> restartCron(String id) async {
    await _call('POST', '/api/crons/$id/restart', const <String, dynamic>{});
  }

  /// 执行历史(最近 30 条,倒序)。
  Future<List<Map<String, dynamic>>> cronRuns(String id) async {
    final res = await _call('GET', '/api/crons/$id/runs', null);
    final list = res is Map ? res['runs'] : null;
    if (list is List) return [for (final r in list) (r as Map).cast<String, dynamic>()];
    return const [];
  }

  /// 项目文件夹:总目录 + 其下项目名列表。
  Future<({String root, List<String> names})> projects() async {
    final res = await _call('GET', '/api/projects', null);
    if (res is! Map) return (root: '', names: const <String>[]);
    final list = res['projects'] as List? ?? const [];
    final names = [for (final p in list) if (p is Map) '${p['name']}'];
    return (root: '${res['root'] ?? ''}', names: names);
  }

  /// 新建项目文件夹,返回其 cwd;失败抛错(调用方提示)。
  Future<String> createProject(String name) async {
    final res = await _call('POST', '/api/projects', {'name': name});
    if (res is Map && res['cwd'] != null) return '${res['cwd']}';
    throw Exception('新建项目失败');
  }

  /// 项目重命名:文件夹改名,其下会话 cwd 同步迁移;失败抛错。
  Future<void> renameProject(String oldName, String newName) async {
    await _call('PATCH', '/api/projects/${Uri.encodeComponent(oldName)}', {'name': newName});
  }

  /// 删除项目:递归删文件夹并级联删其下全部会话;失败抛错。
  Future<void> deleteProject(String name) async {
    await _call('DELETE', '/api/projects/${Uri.encodeComponent(name)}', null);
  }

  /// 全局用量聚合:?range=7d|30d|all;形状认不出返回 null。
  Future<Map<String, dynamic>?> usageStats(String range) async {
    final res = await _call('GET', '/api/usage?range=$range', null);
    return res is Map ? res.cast<String, dynamic>() : null;
  }

  /// 剩余额度快照(5 小时/7 天窗口,服务端读 rollout rate_limits);认不出返回 null。
  Future<Map<String, dynamic>?> rateLimits() async {
    final res = await _call('GET', '/api/rate-limits', null);
    return res is Map ? res.cast<String, dynamic>() : null;
  }

  /// 完整重载:server 从磁盘 CLI 转录补回丢失事件(幂等),返回 {ok, merged}。
  Future<int> reloadSession(String id) async {
    final res = await _call('POST', '/api/sessions/$id/reload', null);
    final map = res is Map ? res.cast<String, dynamic>() : const <String, dynamic>{};
    return (map['merged'] as num?)?.toInt() ?? 0;
  }

  /// 导出会话为 markdown:服务端拼好,返回 {filename, markdown}。
  Future<({String filename, String markdown})> exportSession(String id) async {
    final res = await _call('GET', '/api/sessions/$id/export', null);
    final map = res is Map ? res.cast<String, dynamic>() : const <String, dynamic>{};
    return (filename: '${map['filename'] ?? '会话.md'}', markdown: '${map['markdown'] ?? ''}');
  }

  /// 后台任务(server 统一登记:Bash 旧行为 + SDK task_*;行含状态/时长/summary/输出尾)。
  Future<List<Map<String, dynamic>>> backgrounds(String id) async {
    final res = await _call('GET', '/api/sessions/$id/backgrounds', null);
    if (res is! Map) return const <Map<String, dynamic>>[];
    final list = res['backgrounds'] as List? ?? const [];
    return [for (final b in list) if (b is Map) b.cast<String, dynamic>()];
  }

  /// 子代理列表(磁盘转录 + meta 元数据):agentId/类型/描述/深度等。
  Future<List<Map<String, dynamic>>> subagents(String id) async {
    final res = await _call('GET', '/api/sessions/$id/subagents', null);
    if (res is! Map) return const <Map<String, dynamic>>[];
    final list = res['subagents'] as List? ?? const [];
    return [for (final b in list) if (b is Map) b.cast<String, dynamic>()];
  }

  /// 子代理转录(只读):按转录行序还原的消息事件。
  Future<List<Map<String, dynamic>>> subagentMessages(String id, String agentId) async {
    final res = await _call('GET', '/api/sessions/$id/subagents/$agentId/messages', null);
    if (res is! Map) return const <Map<String, dynamic>>[];
    final list = res['messages'] as List? ?? const [];
    return [for (final b in list) if (b is Map) b.cast<String, dynamic>()];
  }

  Future<void> deleteSession(String id) async {
    await _call('DELETE', '/api/sessions/$id', null);
  }

  /// 上传文件到当前会话:[dataB64] 为 base64 编码好的完整文件(编码由上层丢
  /// isolate 分片做,本文件保持纯 Dart 不碰 compute),server 解码存 cwd/uploads/。
  /// 返回电脑上的绝对路径。
  /// 单独 120s 超时:50MB 文件的 base64 约 67MB,慢速 Wi-Fi 下 20s 通用超时必撞,
  /// 且上层重试会把同一文件再发两遍。服务端没有"按名查已落盘文件"的接口,
  /// 重试前无法做廉价去重检查,只能靠放宽超时减少重试触发。
  Future<String> uploadFile(String sessionId, String fileName, {required String dataB64}) async {
    final res = await _call('POST', '/api/sessions/$sessionId/files',
        {'fileName': fileName, 'dataB64': dataB64},
        timeout: const Duration(seconds: 120));
    if (res is Map && res['path'] != null) return '${res['path']}';
    throw ZApiException('上传响应缺少 path');
  }

  // ---------------------------------------------------------------- 分块上传 v1
  // init/status/complete/cancel 走默认 20s;单块 60s(只针对单块无数据流动)。
  // 块体经 RawBody 走原始二进制通道,不走 JSON-only 的 _call 编码。

  /// init:201 {uploadId, chunkSize, totalChunks, have, expiresAt}。
  Future<Map<String, dynamic>> uploadInit(String sessionId,
      {required String fileName, required int size, String? sha256, String kind = 'file', String? mimeType}) async {
    final res = await _call('POST', '/api/sessions/$sessionId/uploads', {
      'fileName': fileName,
      'size': size,
      'sha256': ?sha256,
      'kind': kind,
      'mimeType': ?mimeType,
    });
    if (res is Map) return res.cast<String, dynamic>();
    throw ZApiException('init 响应异常');
  }

  /// status:200 {uploadId, fileName, size, chunkSize, totalChunks, have, status, path?}。
  /// have 以服务端磁盘落盘块为准,是断点续传的唯一依据。
  Future<Map<String, dynamic>> uploadStatus(String sessionId, String uploadId) async {
    final res = await _call('GET', '/api/sessions/$sessionId/uploads/$uploadId', null);
    if (res is Map) return res.cast<String, dynamic>();
    throw ZApiException('status 响应异常');
  }

  /// list:该会话的上传列表(供附件列表/恢复)。
  Future<List<Map<String, dynamic>>> uploadList(String sessionId) async {
    final res = await _call('GET', '/api/sessions/$sessionId/uploads', null);
    final list = res is Map ? res['uploads'] : null;
    if (list is List) return [for (final u in list) (u as Map).cast<String, dynamic>()];
    return const [];
  }

  /// 发一块:PUT octet-stream → 200 {index, received, have}。
  Future<Map<String, dynamic>> uploadChunk(String sessionId, String uploadId, int index, List<int> bytes) async {
    final res = await _call('PUT', '/api/sessions/$sessionId/uploads/$uploadId/chunks/$index',
        RawBody(bytes),
        timeout: const Duration(seconds: 60));
    if (res is Map) return res.cast<String, dynamic>();
    throw ZApiException('chunk 响应异常');
  }

  /// complete:200 {ok, path, fileName, size};缺块 409、sha 不符 422(抛错带状态)。
  Future<Map<String, dynamic>> uploadComplete(String sessionId, String uploadId, {String? sha256}) async {
    final res = await _call('POST', '/api/sessions/$sessionId/uploads/$uploadId/complete', {
      'sha256': ?sha256,
    });
    if (res is Map) return res.cast<String, dynamic>();
    throw ZApiException('complete 响应异常');
  }

  /// cancel:DELETE,幂等(不存在也 200)。
  Future<void> uploadCancel(String sessionId, String uploadId) async {
    await _call('DELETE', '/api/sessions/$sessionId/uploads/$uploadId', null);
  }

  /// 批量删除:一次请求;幂等,已删过的 id 记入 missing 不报错。
  Future<({int deleted, List<String> missing})> deleteSessions(List<String> ids) async {
    final res = await _call('POST', '/api/sessions/batch-delete', {'ids': ids});
    final map = res is Map ? res : const {};
    return (
      deleted: (map['deleted'] as num?)?.toInt() ?? 0,
      missing: [if (map['missing'] is List) for (final m in map['missing'] as List) '$m'],
    );
  }

  /// 会话用量聚合:累计 token/缓存/费用 + 最近一轮上下文占用 + 消息构成。
  Future<Map<String, dynamic>?> sessionUsage(String id) async {
    final res = await _call('GET', '/api/sessions/$id/usage', null);
    return res is Map ? res.cast<String, dynamic>() : null;
  }

  /// 让服务器自我重启(server 拉起新实例后退出,约 5~10 秒恢复)。
  /// server 先回 202 再动手,所以本调用能正常拿到响应;之后 WS 会断,靠自动重连恢复。
  Future<void> restartServer() async {
    await _call('POST', '/api/server/restart', const <String, dynamic>{});
  }

  /// 历史消息:{messages:[…], total};行内 meta 是完整出站事件(含 seq)。
  /// beforeSeq 给"比该 seq 更旧的一页"——分页期间新消息插入(更高 seq)时,
  /// offset 窗口会整体上移丢一截;按 seq 锚点翻页则免疫漂移。
  Future<({List<Map<String, dynamic>> messages, int total})> messages(String id, {int limit = 500, int offset = 0, int? beforeSeq}) async {
    final q = beforeSeq != null
        ? 'limit=$limit&beforeSeq=$beforeSeq'
        : 'limit=$limit&offset=$offset';
    final res = await _call('GET', '/api/sessions/$id/messages?$q', null);
    if (res is! Map) return (messages: const <Map<String, dynamic>>[], total: 0);
    final list = (res['messages'] as List? ?? const []);
    return (
      messages: [for (final m in list) (m as Map).cast<String, dynamic>()],
      total: (res['total'] as num?)?.toInt() ?? 0,
    );
  }
}
