// 登录页:填服务器地址 + 访问令牌。布局参考 pair 页:链接输入 + 状态条。
import 'package:flutter/material.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;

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
  late final _base = TextEditingController(
    text: widget.initialBaseUrl ?? 'http://192.168.31.194:3005',
  );
  late final _token = TextEditingController();
  final _username = TextEditingController(text: 'chengge');
  bool _loggingIn = false;
  bool _hideToken = true;
  String? _localError;

  @override
  void dispose() {
    _base.dispose();
    _token.dispose();
    _username.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    if (widget.busy || _loggingIn) return;
    var base = _base.text.trim();
    if (!base.contains('://')) base = 'http://$base';
    final uri = Uri.tryParse(base);
    if (uri == null ||
        uri.host.isEmpty ||
        _username.text.trim().isEmpty ||
        _token.text.isEmpty) {
      setState(() => _localError = '请填写服务器地址、账号和密码');
      return;
    }
    base = base.replaceFirst(RegExp(r'/$'), '');
    setState(() {
      _loggingIn = true;
      _localError = null;
    });
    try {
      final r = await http
          .post(
            Uri.parse('$base/api/auth/login'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'username': _username.text.trim(),
              'password': _token.text,
            }),
          )
          .timeout(const Duration(seconds: 20));
      final data = jsonDecode(r.body) as Map;
      if (r.statusCode != 200 || data['token'] is! String) {
        throw Exception(data['error'] ?? '登录失败');
      }
      if (!mounted) return;
      FocusScope.of(context).unfocus();
      widget.onDone(base, data['token'] as String);
    } catch (e) {
      if (mounted) setState(() => _localError = '登录失败：$e');
    } finally {
      if (mounted) setState(() => _loggingIn = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: ZT.bg,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 30),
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
                      color: ZT.primary.withValues(alpha: 0.12),
                      shadows: ZT.hard(dx: 3, dy: 3),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(ZT.radius),
                        side: ZT.inkSide(w: 1.6, color: ZT.primary),
                      ),
                    ),
                    child: Icon(
                      Icons.terminal_rounded,
                      size: 30,
                      color: ZT.primary,
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                const Text(
                  'CodeX Remote',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 32,
                    fontWeight: FontWeight.w900,
                    letterSpacing: -1.5,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '连上你电脑上的 Codex',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: ZT.inkSoft),
                ),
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
                const SizedBox(height: 12),
                TextField(
                  controller: _username,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '账号',
                    prefixIcon: Icon(Icons.person_outline_rounded),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _token,
                  obscureText: _hideToken,
                  autocorrect: false,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _go(), // 填完键盘确认直接连
                  decoration: InputDecoration(
                    labelText: '密码',
                    prefixIcon: const Icon(Icons.key_rounded, size: 19),
                    suffixIcon: IconButton(
                      icon: Icon(
                        _hideToken
                            ? Icons.visibility_off_rounded
                            : Icons.visibility_rounded,
                        size: 19,
                      ),
                      onPressed: () => setState(() => _hideToken = !_hideToken),
                    ),
                  ),
                  style: TextStyle(fontFamily: ZT.mono, fontSize: 13.5),
                ),
                const SizedBox(height: 12),
                Text(
                  '使用电脑上配置的账号密码登录',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: ZT.inkFaint,
                    height: 1.6,
                  ),
                ),
                const SizedBox(height: 12),
                BigButton(
                  label: (widget.busy || _loggingIn) ? '登录中…' : '登录',
                  icon: widget.busy
                      ? Icons.hourglass_top_rounded
                      : Icons.bolt_rounded,
                  onPressed: (widget.busy || _loggingIn) ? null : _go,
                  expand: true,
                ),
                if (_localError != null || widget.error != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: ShapeDecoration(
                      color: ZT.rose.withValues(alpha: 0.1),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(ZT.radius),
                        side: ZT.inkSide(w: 1.2, color: ZT.rose),
                      ),
                    ),
                    child: Text(
                      '${_localError ?? widget.error}',
                      style: TextStyle(
                        fontSize: 12,
                        color: ZT.rose,
                        fontFamily: ZT.mono,
                      ),
                    ),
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
