// Web 桩:浏览器里没有本地文件路径可读,分块上传不支持(移动端才走这条路)。
Future<List<int>> readFileChunk(String path, int start, int end) async {
  throw UnsupportedError('分块上传不支持 Web 端');
}

/// 文件字节数(元数据,不读内容)。
Future<int> fileLength(String path) async {
  throw UnsupportedError('分块上传不支持 Web 端');
}
