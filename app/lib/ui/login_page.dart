// 登录页:填服务器地址 + 访问令牌。布局参考 pair 页:链接输入 + 状态条。
import 'package:flutter/material.dart';

import '../session_utils.dart' show isCleartextBaseUrl, kCleartextWarning;
import '../theme.dart';

class LoginPage extends StatefulWidget {
  final String? initialBaseUrl;
  final String? initialToken;
  final void Function(String baseUrl, String token) onDone;

  /// 连不上时留在本页显示的具体错误(上层探连失败回传)。
  final String? error;

  /// true = 上层正在探连:按钮禁用转提示,防止重复点。
  final bool busy;

  const LoginPage({
    super.key,
    this.initialBaseUrl,
    this.initialToken,
    required this.onDone,
    this.error,
    this.busy = false,
  });

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  // 默认地址为空:占位提示给示例,不再写死家里局域网 IP;令牌不硬编码进安装包
  // (服务器首启已是随机令牌,预填只回填上次成功登录存下来的值)。
  late final _base = TextEditingController(text: widget.initialBaseUrl ?? '');
  late final _token = TextEditingController(text: widget.initialToken);
  bool _hideToken = true;
  String? _localError;

  @override
  void initState() {
    super.initState();
    // A-H4:地址一变就重算明文警告(输入/回填都触发)
    _base.addListener(_onBaseChanged);
  }

  void _onBaseChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _base.removeListener(_onBaseChanged);
    _base.dispose();
    _token.dispose();
    super.dispose();
  }

  void _go() {
    if (widget.busy) return;
    var base = _base.text.trim();
    final token = _token.text.trim();
    // 地址规范化:少打 http:// 不该连不上;格式错了当场说,别让人对着一排黄条猜
    if (base.isNotEmpty && !base.contains('://')) base = 'http://$base';
    final uri = Uri.tryParse(base);
    if (uri == null || uri.host.isEmpty || token.isEmpty) {
      setState(() => _localError = '地址格式应形如 192.168.1.5:3005,令牌不能为空');
      return;
    }
    _base.text = base; // 回填规范化结果
    FocusScope.of(context).unfocus();
    setState(() => _localError = null);
    widget.onDone(base, token);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: ZT.bg,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 品牌区居中:56px logo + 32px 标题 + 13px 副标题
                Center(
                  child: Container(
                    width: 56,
                    height: 56,
                    alignment: Alignment.center,
                    decoration: ShapeDecoration(
                      color: ZT.primary,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                    child: const Icon(Icons.terminal_rounded,
                        size: 30, color: Colors.white),
                  ),
                ),
                const SizedBox(height: 16),
                const Text('Codex 终端',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 25,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -1.5)),
                const SizedBox(height: 8),
                Text('连上你电脑上的 Codex',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, color: ZT.inkSoft)),
                const SizedBox(height: 24),
                TextField(
                  controller: _base,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '服务器地址',
                    hintText: '例如 192.168.1.5:3005',
                    prefixIcon: Icon(Icons.dns_rounded, size: 19),
                  ),
                  style: TextStyle(fontFamily: ZT.mono, fontSize: 13.5),
                ),
                // A-H4 明文警告:无 scheme 默认补 http://(见 _go),局域网
                // 流程照常可用,但必须让用户明确知道未加密。真修复是
                // 服务端 TLS/https 反代,警告只是缓解。
                if (isCleartextBaseUrl(_base.text)) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: ShapeDecoration(
                      color: ZStatus.of(ZStatusState.failed, dark: ZT.isDark).bg,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(ZT.radius),
                        side: ZT.inkSide(w: 1, color: ZT.rose.withValues(alpha: 0.4)),
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.lock_open_rounded, size: 16, color: ZT.roseText),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(kCleartextWarning,
                              style: TextStyle(
                                  fontSize: 12, color: ZT.roseText, height: 1.5)),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                TextField(
                  controller: _token,
                  obscureText: _hideToken,
                  autocorrect: false,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _go(), // 填完键盘确认直接连
                  decoration: InputDecoration(
                    labelText: '访问令牌',
                    prefixIcon: const Icon(Icons.key_rounded, size: 19),
                    suffixIcon: IconButton(
                      icon: Icon(
                          _hideToken
                              ? Icons.visibility_off_rounded
                              : Icons.visibility_rounded,
                          size: 19),
                      onPressed: () => setState(() => _hideToken = !_hideToken),
                    ),
                  ),
                  style: TextStyle(fontFamily: ZT.mono, fontSize: 13.5),
                ),
                const SizedBox(height: 12),
                Text('服务器地址见 codex-flutter server 启动日志(电脑局域网 IP:3005),令牌在电脑上的 ~/.codex-flutter-server/config.json。',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: ZT.inkFaint, height: 1.6)),
                const SizedBox(height: 12),
                BigButton(
                  label: widget.busy ? '连接中…' : '连接',
                  icon: widget.busy ? Icons.hourglass_top_rounded : Icons.bolt_rounded,
                  onPressed: widget.busy ? null : _go,
                  expand: true,
                ),
                if (_localError != null || widget.error != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: ShapeDecoration(
                      color: ZStatus.of(ZStatusState.failed, dark: ZT.isDark).bg,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(ZT.radius),
                        side: ZT.inkSide(w: 1, color: ZT.rose.withValues(alpha: 0.4)),
                      ),
                    ),
                    child: Text('${_localError ?? widget.error}',
                        style: TextStyle(
                            fontSize: 12, color: ZT.roseText, fontFamily: ZT.mono)),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
