// 图片回显映射:服务端已落盘路径 → 本机本地副本路径。
// 历史消息 meta 只存服务端 imagePaths,手机上读不到那个路径;发送时把
// 本地副本路径记下来,历史气泡渲染前先经这里换回本地路径。
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' show min;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class ImageEchoMap {
  ImageEchoMap._();

  static const _key = 'zcode.imageEchoMap';
  static const maxEntries = 200;

  /// 插入序即新旧序:LinkedHashMap 头部最旧,超上限从头部淘汰。
  static final LinkedHashMap<String, String> _map = LinkedHashMap();
  static Future<void>? _loading;
  static bool _loaded = false;

  /// 服务端路径 → 本地副本路径;没记过(别的设备发的图等)原样返回,
  /// 渲染侧读不到文件时走既有占位,不报错。
  static String resolve(String path) => _map[path] ?? path;

  /// 启动时加载持久化映射(bootstrap 调用);重复调用只加载一次。
  static Future<void> load() {
    if (_loaded) return Future.value();
    return _loading ??= _load();
  }

  static Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_key);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final entries = <MapEntry<String, String>>[
            for (final e in decoded.entries)
              if (e.key is String &&
                  e.value is String &&
                  (e.key as String).isNotEmpty &&
                  (e.value as String).isNotEmpty)
                MapEntry(e.key as String, e.value as String),
          ];
          _map
            ..clear()
            ..addEntries(
              entries.skip(
                entries.length > maxEntries ? entries.length - maxEntries : 0,
              ),
            );
        }
      }
    } on Object {
      // 读不到就当没有映射:历史图退回占位,不挡启动
    } finally {
      _loaded = true;
      _loading = null;
    }
  }

  /// 发送成功后记下 serverPath → localPath(两列表同序一一对应)。
  /// 已有条目刷新到最新;超 [maxEntries] 删最旧的。
  static Future<void> rememberPairs(
    List<String> serverPaths,
    List<String> localPaths,
  ) async {
    final n = min(serverPaths.length, localPaths.length);
    if (n <= 0) return;
    await load(); // 先把旧映射读进来,免得覆盖掉历史条目
    var changed = false;
    for (var i = 0; i < n; i++) {
      final server = serverPaths[i];
      final local = localPaths[i];
      if (server.isEmpty || local.isEmpty || server == local) continue;
      _map.remove(server);
      _map[server] = local;
      changed = true;
    }
    if (!changed) return;
    while (_map.length > maxEntries) {
      _map.remove(_map.keys.first);
    }
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_key, jsonEncode(_map));
    } on Object {
      // 持久化失败只影响重启后的历史回显,内存映射本次仍有效
    }
  }

  @visibleForTesting
  static void debugReset([Map<String, String> initial = const {}]) {
    _map
      ..clear()
      ..addAll(initial);
    _loaded = false;
    _loading = null;
  }

  @visibleForTesting
  static Map<String, String> get debugSnapshot => Map.unmodifiable(_map);
}
