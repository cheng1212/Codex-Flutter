// 冒烟测试：用假数据把四个主页面和聊天页在浅色、深色下各渲染一遍，
// 确认没有布局溢出或运行时异常。不连服务器。
import 'package:cloudcli_mobile/chat/chat_page.dart';
import 'package:cloudcli_mobile/chat/chat_state.dart';
import 'package:cloudcli_mobile/cloud_client.dart';
import 'package:cloudcli_mobile/main.dart';
import 'package:cloudcli_mobile/palette.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

CloudClient fakeClient() {
  final c = CloudClient()
    ..token = 't'
    ..connected = true
    ..currentSession = 's1'
    ..projects = [
      {'projectId': 'p1', 'displayName': 'codex-flutter', 'path': '/home/me/codex-flutter'},
      {'projectId': 'p2', 'displayName': 'app-mobile', 'path': '/home/me/app-mobile'},
    ]
    ..sessions = [
      {'sessionId': 's1', 'provider': 'codex', 'projectId': 'p1', 'projectDisplayName': 'codex-flutter', 'sessionTitle': '重构登录模块并补充测试', 'lastActivity': DateTime.now().toIso8601String(), 'isPinned': true},
      {'sessionId': 's2', 'provider': 'codex', 'projectId': 'p2', 'projectDisplayName': 'app-mobile', 'sessionTitle': '修复列表滚动卡顿问题', 'lastActivity': DateTime.now().toIso8601String()},
      {'sessionId': 's3', 'provider': 'codex', 'projectId': 'p2', 'projectDisplayName': 'app-mobile', 'sessionTitle': '修复构建报错（Android）一个特别特别长的标题用来测试截断', 'lastActivity': '2026-11-20T09:00:00Z'},
    ]
    ..overview = {
      's1': {'total': 12400, 'status': 'completed', 'preview': '已拆分 AuthService 并补充 6 个单元测试'},
      's2': {'total': 8700, 'status': 'completed', 'preview': '已提交改动，修改了 3 个文件。'},
      's3': {'total': 3300, 'status': 'failed', 'preview': '构建失败，依赖版本不兼容。'},
    }
    ..tokenBudget = {'used': 136000, 'total': 200000};
  c.timeline.loadHistory([
    {'kind': 'text', 'role': 'user', 'content': '请重构登录模块，拆分为更清晰的服务层，并补充单元测试。', 'id': 'u1', 'timestamp': '2026-12-02T02:20:00Z'},
    {'kind': 'thinking', 'content': '先看现有登录逻辑，再拆分为服务层。', 'id': 'th'},
    {'kind': 'tool_use', 'toolName': 'update_plan', 'toolInput': {'items': [{'text': '分析现有登录逻辑', 'completed': true}, {'text': '拆分为服务层（AuthService）', 'completed': false}, {'text': '补充单元测试', 'completed': false}]}, 'toolId': 'plan', 'id': 'tp'},
    {'kind': 'tool_use', 'toolName': 'Bash', 'toolInput': {'command': 'flutter test test/auth/login_test.dart'}, 'toolId': 'c1', 'id': 't1'},
    {'kind': 'tool_result', 'toolId': 'c1', 'content': 'All tests passed!'},
    {'kind': 'tool_use', 'toolName': 'FileChanges', 'toolInput': {'changes': [{'kind': 'update', 'path': 'lib/auth/auth_service.dart'}, {'kind': 'add', 'path': 'test/auth/login_test.dart'}]}, 'toolId': 'c2', 'id': 't2'},
    {'kind': 'tool_result', 'toolId': 'c2', 'content': '+ final a = 1;\n+ final b = 2;\n- old();'},
    {'kind': 'text', 'role': 'assistant', 'content': '好的，**已完成**重构：\n\n- 新增 `AuthService`\n- 补充单元测试\n\n```dart\nfinal res = await _authService.login();\n```', 'id': 'a1'},
    {'kind': 'status', 'text': 'turn_usage', 'tokenBudget': {'inputTokens': 4300, 'cachedTokens': 1100, 'outputTokens': 4800, 'durationMs': 18600}, 'id': 'us'},
  ]);
  c.permissions = [
    {'requestId': 'r1', 'toolName': 'Bash', 'input': {'command': 'rm -rf build/'}},
  ];
  return c;
}

Future<void> pumpApp(WidgetTester tester, Widget home, AppPalette p) async {
  pal = p;
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: buildTheme(p), home: home));
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final p in [lightPalette, darkPalette]) {
    final name = p.isDark ? '深色' : '浅色';

    testWidgets('$name：首页四栏都能渲染', (tester) async {
      final c = fakeClient();
      await pumpApp(tester, HomePage(c), p);
      expect(find.text('重构登录模块并补充测试'), findsOneWidget);
      for (final tab in ['项目', '用量', '我的', '会话']) {
        await tester.tap(find.text(tab).last);
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('$name：聊天页渲染消息、工具卡、用量行和审批卡', (tester) async {
      final c = fakeClient();
      await pumpApp(tester, ChatPage(c), p);
      expect(find.text('需要权限审批'), findsOneWidget);
      expect(find.textContaining('用量：'), findsOneWidget);
      expect(find.text('68%'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  test('UsageItem 从 turn_usage 解析，输入不含缓存', () {
    final item = itemFromMessage({
      'kind': 'status',
      'text': 'turn_usage',
      'tokenBudget': {'inputTokens': 4300, 'cachedTokens': 1100, 'outputTokens': 4800, 'durationMs': 18600},
    }, fallbackId: 'x') as UsageItem;
    expect(item.input, 3200);
    expect(item.cached, 1100);
    expect(item.output, 4800);
    expect(item.durationMs, 18600);
  });
}
