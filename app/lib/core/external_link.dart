// 外部链接打开:Android 原生通道优先用 Chrome(com.android.chrome),
// 没装 Chrome 时回退系统默认浏览器/选择器。
import 'package:flutter/services.dart';

const MethodChannel _browserChannel = MethodChannel('codex_flutter/browser');

/// 打开外部链接;测试可替换成假实现,不碰平台通道。
Future<bool> Function(String url) openExternalUrl = openExternalUrlViaPlatform;

Future<bool> openExternalUrlViaPlatform(String url) async {
  final target = url.trim();
  if (target.isEmpty) return false;
  try {
    final ok = await _browserChannel.invokeMethod<bool>('openUrl', {'url': target});
    return ok ?? false;
  } on MissingPluginException {
    return false;
  } on PlatformException {
    return false;
  }
}
