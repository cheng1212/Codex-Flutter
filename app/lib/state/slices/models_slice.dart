// 模型列表状态切片(优化方案 T4 第二刀):从 ZApp 拆出的领域切片。
// 纯状态 + 拉取规则;跨域依赖由 ZApp 注入,依赖方向:slice 不可反向引用 ZApp。
// - [onChanged]:数据变化后由 ZApp 传入 notifyListeners(UI 仍只监听 ZApp,零改动)
// - [onError]:Codex 拉取失败写 ZApp.error(聊天页顶部错误条数据源);
//   OpenCode 懒加载失败只记在自己的缓存里,不污染全局错误条。
// - [fetchModels]/[fetchModelGroups]:REST 拉取器(ZApp._api 包装),按引擎取。
//
// 双引擎缓存严格隔离:Codex 启动时拉,OpenCode 切到它的 Tab / 打开它的
// 会话 / 新建对话框时才懒拉;任一引擎重拉都不动另一个的缓存,选择器
// 永远只看自己引擎的那份,不会串台。

import '../../api.dart' show ModelGroupsResult;
import '../../session_utils.dart'
    show kEngineCodex, kEngines, normalizeEngine;

/// 单个引擎的模型缓存。
class EngineModels {
  List<String> models = const [];
  List<Map<String, dynamic>> groups = const [];

  /// 至少成功拉过一次(成败分开看:[available]/[error] 记最近一次结果)。
  bool loaded = false;
  bool loading = false;

  /// 服务端报告的可用性(OpenCode CLI 缺失/未登录时 false);Codex 恒 true。
  bool available = true;
  String? error;
  String? version;
}

class ModelsSlice {
  ModelsSlice({
    required this.onChanged,
    required this.onError,
    required this.fetchModels,
    required this.fetchModelGroups,
  });

  final void Function() onChanged;
  final void Function(String message) onError;
  final Future<List<String>> Function(String engine) fetchModels;
  final Future<ModelGroupsResult> Function(String engine) fetchModelGroups;

  final Map<String, EngineModels> _byEngine = {
    for (final engine in kEngines) engine: EngineModels(),
  };

  EngineModels of(String engine) => _byEngine[normalizeEngine(engine)]!;

  // Codex 旧入口(ZApp getter 与既有 UI 零改动)。
  List<String> get models => of(kEngineCodex).models;
  List<Map<String, dynamic>> get modelGroups => of(kEngineCodex).groups;

  /// 换服务器(relink)时清掉两份缓存:旧服务器的模型不能串到新连接上。
  void reset() {
    for (final engine in kEngines) {
      _byEngine[engine] = EngineModels();
    }
  }

  /// 启动/刷新:只拉 Codex(保持原语义);OpenCode 不在启动时打扰服务端。
  Future<void> load() => loadEngine(kEngineCodex);

  /// 拉某引擎的平铺 + 分组模型并写入它自己的缓存。
  /// 失败不抛:Codex 写全局 error(原语义),OpenCode 只记缓存 error +
  /// available=false,供 Tab 空态/新建对话框如实显示。
  Future<void> loadEngine(String engine) async {
    final e = normalizeEngine(engine);
    final cache = of(e);
    cache.loading = true;
    // 平铺与分组分开容错:OpenCode 不可用时平铺可能先抛错,但分组响应里
    // 才有服务端给的可读原因,不能因为前者失败就丢掉后者。
    Object? failure;
    try {
      cache.models = await fetchModels(e);
    } on Object catch (err) {
      failure = err;
    }
    try {
      final info = await fetchModelGroups(e);
      cache.groups = info.groups;
      cache.available = info.available;
      cache.error = info.error;
      cache.version = info.version;
      if (!info.available) cache.models = const [];
      if (cache.models.isEmpty && info.available) {
        // 平铺接口没给到时从分组派生,新建对话框的下拉不至于只剩「默认」。
        cache.models = [
          for (final g in cache.groups)
            for (final m in (g['models'] as List? ?? const []))
              if (m is Map && '${m['id'] ?? ''}'.isNotEmpty) '${m['id']}',
        ];
      }
    } on Object catch (err) {
      failure ??= err;
      cache.available = false;
      cache.error = '$err';
    }
    cache.loaded = true;
    cache.loading = false;
    if (failure != null && e == kEngineCodex) onError('$failure');
    onChanged();
  }

  /// 懒加载:没拉过才拉;已拉过但不可用时也重试一次(用户可能刚在电脑上
  /// 装好/登录 OpenCode,切回 Tab 就该看到新状态,不用重启 App)。
  Future<void> ensureLoaded(String engine) async {
    final cache = of(engine);
    if (cache.loading) return;
    if (cache.loaded && cache.available) return;
    await loadEngine(engine);
  }

  /// 选择器打开时的兜底重拉(只重拉分组),成功后刷新该引擎缓存。
  /// 拉取失败照旧抛给调用方(选择器退回已有缓存/空态)。
  Future<List<Map<String, dynamic>>> reloadGroups({
    String engine = kEngineCodex,
  }) async {
    final cache = of(engine);
    try {
      final info = await fetchModelGroups(normalizeEngine(engine));
      cache.groups = info.groups;
      cache.available = info.available;
      cache.error = info.error;
      cache.version = info.version;
      cache.loaded = true;
      onChanged();
      return cache.groups;
    } on Object catch (err) {
      // 失败也记进缓存:选择器/对话框能显示原因,而不是只剩空列表。
      cache.loaded = true;
      cache.available = false;
      cache.error = '$err';
      onChanged();
      rethrow;
    }
  }
}
