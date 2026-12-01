// 分块上传的文件读取 seam:按平台条件导入(io 走 dart:io,web 走桩)。
export 'chunk_reader_io.dart' if (dart.library.js_interop) 'chunk_reader_stub.dart';
