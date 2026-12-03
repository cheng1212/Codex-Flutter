// 页面级 Widget 测试:真页面 + 假传输层(FakeHttp/FakeChannel),逐按钮 tap 断言。
// 覆盖:会话页(列表渲染/搜索/筛选chips/排序chip/批量入口-长按-全选-批量置顶-批量删除)
// 与登录页(显隐 token/连接回调)。审计矩阵阶段C产物。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:codex_flutter/api.dart';
import 'package:codex_flutter/state/zapp.dart';
import 'package:codex_flutter/ui/chat_page.dart';
import 'package:codex_flutter/ui/login_page.dart';
import 'package:codex_flutter/ui/sessions_page.dart';
import 'package:codex_flutter/ws.dart';

class FakeHttp {
  final calls = <({String method, String path, Object? body})>[];
  Object? Function(({String method, String path, Object? body}))? responder;

  HttpFn get fn => (method, path, body) async {
        final rec = (method: method, path: path, body: body);
        calls.add(rec);
        final r = responder?.call(rec);
        if (r is Exception) throw r;
        return r;
      };

  int count(String method, String pathPrefix) => calls
      .where((c) => c.method == method && c.path.startsWith(pathPrefix))
      .length;
}

class FakeChannel implements ZChannel {
  final _ctrl = StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<Map<String, dynamic>> get messages => _ctrl.stream;

  @override
  void send(Object? data) {
    final m = data! as Map;
    if (m['type'] == 'auth') _ctrl.add({'kind': 'authenticated'});
  }

  @override
  Future<void> close() async => _ctrl.close();
}

Map<String, dynamic> sessionRow(String id,
        {String title = '会话', bool pinned = false, bool archived = false, String? preview}) =>
    {
      'id': id,
      'title': title,
      'is_pinned': pinned ? 1 : 0,
      'archived': archived ? 1 : 0,
      'last_preview': ?preview,
      'updated_at': '2026-09-12T10:00:00Z',
    };

ZApp makeApp(FakeHttp http, FakeChannel channel, {Object? sessions}) {
  http.responder = (c) => switch (c.path) {
        '/api/models' => ['default'],
        '/api/models/grouped' => {
            'groups': [
              {'id': 'default', 'label': '默认', 'models': []},
            ],
          },
        '/api/sessions' => sessions ?? <Map>[],
        '/api/crons' => <Map>[],
        '/api/sessions/batch-delete' => {'deleted': ((c.body as Map)['ids'] as List).length, 'missing': <String>[]},
        _ => null,
      };
  final socket = ZSocket(
    uri: Uri.parse('ws://h:5190'),
    token: 'tk',
    backoffBase: const Duration(milliseconds: 5),
    factory: (_) async => channel,
  );
  return ZApp(api: ZApi(baseUrl: 'http://h:5190', token: 'tk', http: http.fn), socket: socket);
}

Widget host(Widget child) => MaterialApp(home: child);

void main() {
  late FakeHttp http;
  late FakeChannel channel;

  setUp(() {
    http = FakeHttp();
    channel = FakeChannel();
  });

  group('SessionsPage', () {
    testWidgets('ZCode 入口不切换服务端引擎，返回时保留搜索',
        (tester) async {
      final app = makeApp(http, channel, sessions: [
        sessionRow('s1', title: '修bug'),
        sessionRow('s2', title: '写文档'),
      ]);
      await tester.runAsync(() => app.bootstrap());
      final engineChanges = <String>[];
      await tester.pumpWidget(host(SessionsPage(
        app: app,
        onLogout: () {},
        onEngineChanged: engineChanges.add,
      )));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.enterText(
          find.widgetWithText(TextField, '搜索会话、项目或任务…'), 'bug');
      await tester.pump();
      await tester.tap(find.text('ZCode'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('zcode-remote-panel')), findsOneWidget);
      expect(find.text('新建会话'), findsNothing);
      expect(find.text('修bug'), findsNothing);
      expect(engineChanges, isEmpty);
      await tester.ensureVisible(find.text('Codex'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Codex'));
      await tester.pumpAndSettle();
      expect(find.text('修bug'), findsOneWidget);
      expect(find.text('写文档'), findsNothing);
      expect(engineChanges, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('列表渲染:两条会话标题上屏', (tester) async {
      final app = makeApp(http, channel, sessions: [
        sessionRow('s1', title: '修bug'),
        sessionRow('s2', title: '写文档'),
      ]);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('修bug'), findsOneWidget);
      expect(find.text('写文档'), findsOneWidget);
    });

    testWidgets('搜索框输入即过滤', (tester) async {
      final app = makeApp(http, channel, sessions: [
        sessionRow('s1', title: '修bug'),
        sessionRow('s2', title: '写文档'),
      ]);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.enterText(find.widgetWithText(TextField, '搜索会话、项目或任务…'), 'bug');
      await tester.pump();
      expect(find.text('修bug'), findsOneWidget);
      expect(find.text('写文档'), findsNothing);
    });

    testWidgets('筛选 chip:点「置顶」只剩置顶会话', (tester) async {
      final app = makeApp(http, channel, sessions: [
        sessionRow('s1', title: '置顶的', pinned: true),
        sessionRow('s2', title: '普通的'),
      ]);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('置顶'));
      await tester.pump();
      expect(find.text('置顶的'), findsOneWidget);
      expect(find.text('普通的'), findsNothing);
    });

    testWidgets('批量管理:入口→长按选中→全选→批量置顶发 PATCH', (tester) async {
      final app = makeApp(http, channel, sessions: [
        sessionRow('s1', title: '会话一'),
        sessionRow('s2', title: '会话二'),
      ]);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      // 长按卡片进入批量模式并选中该卡
      await tester.longPress(find.text('会话一'));
      await tester.pump();
      expect(find.text('已选 1 / 2'), findsOneWidget);

      // 点另一张卡 → 2/2
      await tester.tap(find.text('会话二'));
      await tester.pump();
      expect(find.text('已选 2 / 2'), findsOneWidget);

      // 全选按钮 → 已全选,再点取消全选 → 0,再点全选恢复
      await tester.tap(find.byIcon(Icons.deselect_rounded));
      await tester.pump();
      expect(find.text('已选 0 / 2'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.select_all_rounded));
      await tester.pump();
      expect(find.text('已选 2 / 2'), findsOneWidget);

      // 批量置顶 → 每个 id 一个 PATCH(逐个 patch,server 无批量 patch 端点)
      await tester.tap(find.text('置顶'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(http.count('PATCH', '/api/sessions/'), 2);
      expect(find.text('已更新 2 个会话'), findsOneWidget);
    });

    testWidgets('批量删除:确认弹窗→单请求 batch-delete', (tester) async {
      final app = makeApp(http, channel, sessions: [
        sessionRow('s1', title: '删我'),
        sessionRow('s2', title: '留我'),
      ]);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      await tester.longPress(find.text('删我'));
      await tester.pump();
      await tester.tap(find.text('删除'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('删除 1 个会话'), findsOneWidget);

      http.calls.clear();
      await tester.tap(find.widgetWithText(TextButton, '删除').last);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      final batch = http.calls
          .where((c) => c.path == '/api/sessions/batch-delete')
          .toList();
      expect(batch, isNotEmpty, reason: '应走单请求批量端点');
      expect((batch.single.body as Map)['ids'], ['s1']);
      expect(find.text('已删除 1 个会话'), findsOneWidget);
    });

    testWidgets('退出批量:X 关闭并清空选择,卡片恢复正常点击', (tester) async {
      final app = makeApp(http, channel, sessions: [sessionRow('s1', title: '卡片')]);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.longPress(find.text('卡片'));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pump();
      expect(find.textContaining('已选'), findsNothing);
    });

    testWidgets('AppBar 标题点击打开项目切换弹层', (tester) async {
      final app = makeApp(http, channel, sessions: [sessionRow('s1', title: '卡片')]);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('全部会话'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('切换项目'), findsOneWidget);
    });
  });

  group('LoginPage', () {
    testWidgets('输入地址与 token 后点连接,回调带出两值', (tester) async {
      String? gotBase;
      String? gotToken;
      await tester.pumpWidget(host(LoginPage(
        initialBaseUrl: 'http://192.168.1.9:5190',
        initialToken: 'abc',
        onDone: (b, t) {
          gotBase = b;
          gotToken = t;
        },
      )));
      final tokenField = tester.widget<EditableText>(find.byType(EditableText).at(1));
      expect(tokenField.obscureText, isTrue, reason: 'token 默认密文');
      await tester.enterText(find.byType(TextField).at(1), 'xyz');
      await tester.tap(find.byType(IconButton).first); // 显隐切换
      await tester.pump();
      expect(
          tester.widget<EditableText>(find.byType(EditableText).at(1)).obscureText,
          isFalse,
          reason: '点显隐后明文');
      expect(find.text('xyz'), findsOneWidget);
      await tester.tap(find.text('连接'));
      await tester.pump();
      expect(gotToken, 'xyz');
      expect(gotBase, isNotNull);
    });

    testWidgets('A-H4:http 地址显示明文警告,https 不显示', (tester) async {
      await tester.pumpWidget(host(LoginPage(
        initialBaseUrl: 'http://192.168.1.9:5190',
        initialToken: 'abc',
        onDone: (_, _) {},
      )));
      await tester.pump();
      expect(find.textContaining('明文连接'), findsOneWidget);
      expect(find.textContaining('未加密'), findsOneWidget);

      await tester.enterText(
          find.byType(TextField).at(0), 'https://example.com:5190');
      await tester.pump();
      expect(find.textContaining('明文连接'), findsNothing,
          reason: 'https 是加密连接,不警告');

      await tester.enterText(find.byType(TextField).at(0), '192.168.1.9:5190');
      await tester.pump();
      expect(find.textContaining('明文连接'), findsOneWidget,
          reason: '无 scheme 默认补 http,同样要警告');
    });
  });

  // 长按复制:聊天的复制入口全在长按菜单里(行内文字已改为不可选中),
  // 所以这里逐项打「长按 → 菜单 → 落剪贴板」的端到端路径。
  group('ChatPage 长按复制与多选', () {
    /// 历史行:{seq, meta: 完整出站事件},口径见 ChatSlice.rowEvent。
    Map<String, dynamic> histRow(int seq, Map<String, dynamic> ev) =>
        {'seq': seq, 'meta': ev};

    /// 在 makeApp 的 responder 上挂一层会话历史:其余接口沿用原 responder。
    ZApp makeChatApp(FakeHttp http, FakeChannel channel, List<Map<String, dynamic>> hist) {
      final app = makeApp(http, channel);
      final base = http.responder!;
      http.responder = (c) => c.path.startsWith('/api/sessions/s1/messages')
          ? {'messages': hist, 'total': hist.length}
          : base(c);
      return app;
    }

    /// 拦 SystemChannels.platform:剪贴板与触觉反馈都走这条通道。
    List<String> captureClipboard(WidgetTester tester) {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add(((call.arguments as Map)['text'] ?? '') as String);
          }
          return null;
        },
      );
      return copied;
    }

    Future<void> bootChat(WidgetTester tester, ZApp app) async {
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(ChatPage(app: app, sessionId: 's1')));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
    }

    testWidgets('长按用户消息弹菜单,点「复制」写入剪贴板', (tester) async {
      final http = FakeHttp();
      final channel = FakeChannel();
      final app = makeChatApp(http, channel, [
        histRow(1, {'kind': 'text', 'role': 'user', 'content': '你好呀'}),
      ]);
      final copied = captureClipboard(tester);
      await bootChat(tester, app);

      expect(find.text('你好呀'), findsOneWidget);
      await tester.longPress(find.text('你好呀'));
      await tester.pumpAndSettle();

      // 菜单该有的项都在(用户消息没有「复制为纯文本」)
      expect(find.text('复制'), findsOneWidget);
      expect(find.text('选择文字'), findsOneWidget);
      expect(find.text('引用发送'), findsOneWidget);
      expect(find.text('多选'), findsOneWidget);

      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      expect(copied, ['你好呀']);
    });

    testWidgets('助手消息:复制为纯文本剥掉 markdown 标记', (tester) async {
      final http = FakeHttp();
      final channel = FakeChannel();
      final app = makeChatApp(http, channel, [
        histRow(1, {'kind': 'text', 'role': 'assistant', 'content': '# 标题\n**重点**'}),
      ]);
      final copied = captureClipboard(tester);
      await bootChat(tester, app);

      await tester.longPress(find.text('标题'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制为纯文本'));
      await tester.pumpAndSettle();
      expect(copied, ['标题\n重点']);
    });

    testWidgets('报错行也能长按复制(原来连复制入口都没有)', (tester) async {
      final http = FakeHttp();
      final channel = FakeChannel();
      final app = makeChatApp(http, channel, [
        histRow(1, {'kind': 'error', 'content': '上游模型响应异常'}),
      ]);
      final copied = captureClipboard(tester);
      await bootChat(tester, app);

      await tester.longPress(find.text('上游模型响应异常'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      expect(copied, ['上游模型响应异常']);
    });

    testWidgets('多选:长按进入→全选→批量复制带角色前缀', (tester) async {
      final http = FakeHttp();
      final channel = FakeChannel();
      final app = makeChatApp(http, channel, [
        histRow(1, {'kind': 'text', 'role': 'user', 'content': '你好呀'}),
        histRow(2, {'kind': 'text', 'role': 'assistant', 'content': '**收到**'}),
      ]);
      final copied = captureClipboard(tester);
      await bootChat(tester, app);

      await tester.longPress(find.text('你好呀'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('多选'));
      await tester.pumpAndSettle();

      // 进入时已选中被长按的那条,输入区被批量条替换
      expect(find.text('已选 1 / 2'), findsOneWidget);
      expect(find.text('复制已选 1 条'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.select_all_rounded));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 / 2'), findsOneWidget);

      await tester.tap(find.text('复制已选 2 条'));
      await tester.pumpAndSettle();
      // 按时间正序拼接;助手内容走纯文本口径
      expect(copied.single, '【我】你好呀\n\n【助手】收到');
      // 复制完自动退出多选
      expect(find.text('已选 2 / 2'), findsNothing);
    });

    testWidgets('多选:点 X 退出并清空选择', (tester) async {
      final http = FakeHttp();
      final channel = FakeChannel();
      final app = makeChatApp(http, channel, [
        histRow(1, {'kind': 'text', 'role': 'user', 'content': '你好呀'}),
      ]);
      await bootChat(tester, app);

      await tester.longPress(find.text('你好呀'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('多选'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 / 1'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 / 1'), findsNothing);

      // 退出后长按仍然弹菜单(不是残留的多选态)
      await tester.longPress(find.text('你好呀'));
      await tester.pumpAndSettle();
      expect(find.text('引用发送'), findsOneWidget);
    });

    testWidgets('「选择文字」打开二级页,里面是可选中文本 + 复制全部', (tester) async {
      final http = FakeHttp();
      final channel = FakeChannel();
      final app = makeChatApp(http, channel, [
        histRow(1, {'kind': 'text', 'role': 'assistant', 'content': '**要点**'}),
      ]);
      final copied = captureClipboard(tester);
      await bootChat(tester, app);

      await tester.longPress(find.text('要点'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('选择文字'));
      await tester.pumpAndSettle();

      expect(find.text('长按文字拖选,或点右上角复制全部'), findsOneWidget);
      expect(find.byType(SelectableText), findsOneWidget);
      await tester.tap(find.text('复制全部'));
      await tester.pumpAndSettle();
      expect(copied, ['要点']); // 纯文本口径,不带 **
    });

    // 上传条自动收起:进页面时已全部就绪的陈旧任务(恢复/上次已发)
    // 短暂停留后自动收起,不用手动点 ×;有失败/暂停则一直留着给重试。
    Map<String, dynamic> seededUpload(String id, String status) => {
          'localId': id,
          'sessionId': 's1',
          'fileName': '$id.bin',
          'localPath': '/tmp/$id.bin',
          'size': 1024,
          'kind': 'file',
          'chunkSize': 4 * 1024 * 1024,
          'totalChunks': 1,
          'have': status == 'ready' ? [0] : <int>[],
          'status': status,
          if (status == 'ready') 'serverPath': '/tmp/uploads/$id.bin',
          'offline': false,
        };

    testWidgets('上传条:全部已就绪短暂停留后自动收起', (tester) async {
      SharedPreferences.setMockInitialValues({
        'zcode.uploadTasks.v1': jsonEncode([seededUpload('up_a', 'ready')]),
      });
      final http = FakeHttp();
      final channel = FakeChannel();
      final app = makeChatApp(http, channel, const []);
      await bootChat(tester, app);

      expect(find.text('全部已就绪'), findsOneWidget);
      await tester.pump(kUploadBarAutoHideDelay + const Duration(milliseconds: 100));
      expect(find.text('全部已就绪'), findsNothing,
          reason: '就绪后应自动收起,不永久挂着等手动 ×');
    });

    for (final status in ['failed', 'paused']) {
      testWidgets('上传条:有 $status 任务不自动收起', (tester) async {
        SharedPreferences.setMockInitialValues({
          'zcode.uploadTasks.v1': jsonEncode([
            seededUpload('up_a', 'ready'),
            seededUpload('up_b', status),
          ]),
        });
        final http = FakeHttp();
        final channel = FakeChannel();
        final app = makeChatApp(http, channel, const []);
        await bootChat(tester, app);

        expect(find.textContaining('正在上传'), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        expect(find.textContaining('正在上传'), findsOneWidget,
            reason: '$status 任务必须保持可见给重试入口');
      });
    }
  });
}
