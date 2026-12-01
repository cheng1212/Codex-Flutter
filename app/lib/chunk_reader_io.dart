// 原生平台实现:File.openRead(start, end) 按块流式读,任何时刻内存只有一块。
import 'dart:io' show File;

/// 读 [path] 上 [start, end) 字节(不读整文件)。
Future<List<int>> readFileChunk(String path, int start, int end) async {
  final out = <int>[];
  await for (final chunk in File(path).openRead(start, end)) {
    out.addAll(chunk);
  }
  return out;
}

/// 文件字节数(元数据,不读内容)。
Future<int> fileLength(String path) => File(path).length();
