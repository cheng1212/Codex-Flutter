import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';
import '../zcode_remote_link.dart';

typedef ZCodeRemoteOpener = Future<void> Function(Uri uri);

Future<void> openZCodeRemote(Uri uri) {
  return const MethodChannel('com.codexflutter.app/zcode_remote')
      .invokeMethod<void>('open', uri.toString());
}

/// The provider owns authentication, sessions and tools. This panel never sends
/// the pairing link to the CodeX Remote server or stores it in app preferences.
class ZCodeRemotePanel extends StatefulWidget {
  const ZCodeRemotePanel({super.key, this.openRemote = openZCodeRemote});

  final ZCodeRemoteOpener openRemote;

  @override
  State<ZCodeRemotePanel> createState() => _ZCodeRemotePanelState();
}

class _ZCodeRemotePanelState extends State<ZCodeRemotePanel> {
  final _link = TextEditingController();
  String? _error;
  bool _opening = false;

  Future<void> _open() async {
    if (_opening) return;
    final uri = parseZCodeRemoteLink(_link.text);
    if (uri == null) {
      setState(() => _error = '需要 zcode.z.ai 的完整远控链接。请从 ZCode 桌面端重新复制。');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _opening = true;
      _error = null;
    });
    try {
      await widget.openRemote(uri);
    } on PlatformException {
      if (mounted) setState(() => _error = '打不开远控页面。请检查手机是否安装了可用浏览器。');
    } on MissingPluginException {
      if (mounted) setState(() => _error = '这个版本不支持从应用打开远控页面。');
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  void dispose() {
    _link.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const ValueKey('zcode-remote-panel'),
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: ZT.surface,
            border: Border.all(color: ZT.edge),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: ZT.primaryTint,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(Icons.devices_rounded, color: ZT.primaryText),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('ZCode 远控',
                            style: TextStyle(color: ZT.ink, fontSize: 19, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 3),
                        Text('官方网页 · 连接你的桌面',
                            style: TextStyle(color: ZT.inkSoft, fontSize: 13)),
                      ],
                    ),
                  ),
                ]),
                const SizedBox(height: 16),
                Text('在桌面 ZCode 打开手机远控，复制链接粘贴到这里。首次使用，请在官方页面登录与桌面相同地区、相同账号。',
                    style: TextStyle(color: ZT.inkSoft, fontSize: 14, height: 1.55)),
                const SizedBox(height: 15),
                TextField(
                  key: const ValueKey('zcode-remote-link'),
                  controller: _link,
                  enabled: !_opening,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.go,
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  onSubmitted: (_) => _open(),
                  decoration: InputDecoration(
                    labelText: 'ZCode 远控链接',
                    hintText: 'https://zcode.z.ai/remote/v4?…',
                    errorText: _error,
                    errorMaxLines: 3,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 15),
                FilledButton.icon(
                  onPressed: _opening ? null : _open,
                  style: FilledButton.styleFrom(
                    backgroundColor: ZT.primary,
                    foregroundColor: ZT.onInk,
                    minimumSize: const Size.fromHeight(48),
                  ),
                  icon: const Icon(Icons.open_in_new_rounded, size: 19),
                  label: Text(_opening ? '正在打开…' : '打开官方远控'),
                ),
                const SizedBox(height: 10),
                Text('会话、模型和权限由 ZCode 管理，不混入其他三个引擎。桌面端须保持在线。',
                    style: TextStyle(color: ZT.inkSoft, fontSize: 12, height: 1.5)),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
