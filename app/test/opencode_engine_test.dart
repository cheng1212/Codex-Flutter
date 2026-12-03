// OpenCode 第二引擎(App 半):Tab 过滤 / 新建会话引擎 / 按引擎模型缓存 /
// 选择器与安全标签。服务端契约:session.engine 缺失=codex;
// GET /api/models[/grouped]?engine=opencode,grouped 带 available/error。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:codex_flutter/api.dart';
import 'package:codex_flutter/session_utils.dart';
import 'package:codex_flutter/state/zapp.dart';
import 'package:codex_flutter/theme.dart';
import 'package:codex_flutter/ui/app_shell.dart';
import 'package:codex_flutter/ui/chat_page.dart';
import 'package:codex_flutter/ui/sessions_page.dart';
import 'package:codex_flutter/ui/usage_page.dart';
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

  int countPath(String path) => calls.where((c) => c.path == path).length;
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

Map<String, dynamic> row(
  String id,
  String title, {
  String? engine,
  bool pinned = false,
  bool archived = false,
  String? project,
  String? model,
}) => {
  'id': id,
  'title': title,
  'engine': ?engine,
  'is_pinned': pinned ? 1 : 0,
  'archived': archived ? 1 : 0,
  'project': ?project,
  'model': ?model,
  'updated_at': '2026-12-03T10:00:00Z',
};

/// 双引擎假服务端:Codex 与 OpenCode 模型完全不同,串台一眼可见。
ZApp makeApp(
  FakeHttp http,
  FakeChannel channel, {
  List<Map<String, dynamic>> sessions = const [],
  bool ocAvailable = true,
}) {
  final sessionList = [...sessions];
  http.responder = (c) {
    if (c.method == 'POST' && c.path == '/api/sessions') {
      final body = c.body as Map;
      final created = <String, dynamic>{
        'id': 'new1',
        'title': body['title'] ?? '新会话',
        'engine': body['engine'],
        'model': body['model'],
        'updated_at': '2026-12-03T10:00:00Z',
      };
      sessionList.insert(0, created); // 真服务端建完列表里就有这行
      return created;
    }
    return switch (c.path) {
      '/api/models' => ['default', 'gpt-x'],
      '/api/models?engine=opencode' =>
        ocAvailable ? ['default', 'anthropic/claude-sonnet'] : <String>[],
      '/api/models/grouped' => {
        'groups': [
          {
            'id': 'openai',
            'label': 'OpenAI',
            'models': [
              {
                'id': 'gpt-x',
                'label': 'GPT X',
                'efforts': ['low', 'high'],
              },
            ],
          },
        ],
      },
      '/api/models/grouped?engine=opencode' =>
        ocAvailable
            ? {
                'groups': [
                  {
                    'id': 'anthropic',
                    'label': 'Anthropic',
                    'models': [
                      {
                        'id': 'anthropic/claude-sonnet',
                        'label': 'Claude Sonnet',
                        'description': '均衡型模型',
                      },
                    ],
                  },
                ],
                'engine': 'opencode',
                'available': true,
                'version': '1.0.0',
              }
            : {
                'groups': <Map>[],
                'engine': 'opencode',
                'available': false,
                'error': '未找到 OpenCode CLI,请先在服务器电脑安装并登录',
              },
      '/api/sessions' => sessionList,
      '/api/crons' => {'crons': <Map>[]},
      '/api/projects' => {'root': '/tmp/projects', 'projects': <Map>[]},
      '/api/rate-limits' => {
        'planType': 'plus',
        'windows': [
          {'windowMinutes': 300, 'remainingPercent': 80},
        ],
      },
      _ =>
        c.path.contains('/messages') ? {'messages': <Map>[], 'total': 0} : null,
    };
  };
  final socket = ZSocket(
    uri: Uri.parse('ws://h:5190'),
    token: 'tk',
    backoffBase: const Duration(milliseconds: 5),
    factory: (_) async => channel,
  );
  return ZApp(
    api: ZApi(baseUrl: 'http://h:5190', token: 'tk', http: http.fn),
    socket: socket,
  );
}

Widget host(Widget child) => MaterialApp(home: child);

Future<void> pumpTwice(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  late FakeHttp http;
  late FakeChannel channel;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    http = FakeHttp();
    channel = FakeChannel();
  });

  group('引擎归一与筛选(纯函数)', () {
    test('engine 缺失/未知 = Codex,opencode 原样', () {
      expect(engineOf({}), kEngineCodex);
      expect(engineOf({'engine': null}), kEngineCodex);
      expect(engineOf({'engine': 'bogus'}), kEngineCodex);
      expect(engineOf({'engine': 'opencode'}), kEngineOpencode);
      expect(engineLabel('opencode'), 'OpenCode');
      expect(engineLabel(null), 'Codex');
    });

    test('filterSessions:引擎与置顶/归档/项目/搜索叠加', () {
      final rows = [
        row('c1', '修 bug', pinned: true, project: '商城'),
        row('o1', '修 bug', engine: 'opencode', pinned: true, project: '商城'),
        row('o2', '写文档', engine: 'opencode', archived: true),
        row('c2', '写文档', project: '商城'),
      ];
      List<String> ids(List<Map<String, dynamic>> r) => [
        for (final s in r) '${s['id']}',
      ];
      expect(
        ids(
          filterSessions(
            rows,
            filter: SessionFilter.all,
            engine: kEngineOpencode,
          ),
        ),
        ['o1'],
      );
      expect(
        ids(
          filterSessions(
            rows,
            filter: SessionFilter.pinned,
            engine: kEngineCodex,
          ),
        ),
        ['c1'],
      );
      expect(
        ids(
          filterSessions(
            rows,
            filter: SessionFilter.archived,
            engine: kEngineOpencode,
          ),
        ),
        ['o2'],
      );
      expect(
        ids(
          filterSessions(
            rows,
            filter: SessionFilter.project,
            project: '商城',
            engine: kEngineOpencode,
          ),
        ),
        ['o1'],
      );
      expect(
        ids(
          filterSessions(
            rows,
            filter: SessionFilter.all,
            query: 'opencode',
            engine: kEngineOpencode,
          ),
        ),
        ['o1'],
        reason: '搜索也能按引擎名命中',
      );
      expect(ids(filterSessions(rows, filter: SessionFilter.all)), [
        'c1',
        'o1',
        'c2',
      ], reason: '不给 engine 时保持旧行为(只滤归档)');
    });

    test('OpenCode 权限标签如实:ask 拒绝 / plan agent / deny 仍生效', () {
      final modes = permissionModesFor(kEngineOpencode);
      expect(modes.map((e) => e.$1), [
        'default',
        'plan',
        'dontAsk',
        'bypassPermissions',
      ]);
      expect(permissionModeLabel('default', engine: kEngineOpencode), '默认权限');
      expect(
        permissionModeLabel('bypassPermissions', engine: kEngineOpencode),
        '自动批准',
      );
      expect(
        permissionModeLabel('bypassPermissions'),
        '完全访问',
        reason: 'Codex 标签不变',
      );
      final desc = {for (final m in modes) m.$1: m.$3};
      expect(desc['default'], contains('ask'));
      expect(desc['default'], contains('拒绝'));
      expect(desc['dontAsk'], contains('拒绝'));
      expect(desc['plan'], contains('plan agent'));
      expect(desc['bypassPermissions'], contains('deny'));
      expect(
        desc.values.join(),
        isNot(contains('沙箱')),
        reason: 'OpenCode 不能借用 Codex 沙箱说法',
      );
    });

    test('刷新文案随引擎:OpenCode 不提 Codex 转录', () {
      expect(reloadTooltip(kEngineOpencode), isNot(contains('Codex')));
      expect(reloadResultLabel(kEngineOpencode, 0), '已刷新会话记录');
      expect(reloadResultLabel(kEngineCodex, 0), contains('Codex 转录'));
      expect(reloadResultLabel(kEngineCodex, 3), contains('补回 3 条'));
    });
  });

  group('API 引擎参数', () {
    test('models/grouped 带 engine 查询,grouped 元数据解析;Codex 裸路径', () async {
      final fake = FakeHttp();
      final api = ZApi(baseUrl: 'http://h:5190', token: 'tk', http: fake.fn);
      fake.responder = (c) => switch (c.path) {
        '/api/models?engine=opencode' => ['anthropic/claude-sonnet'],
        '/api/models/grouped?engine=opencode' => {
          'groups': [
            {'id': 'anthropic', 'label': 'Anthropic', 'models': <Map>[]},
          ],
          'engine': 'opencode',
          'available': false,
          'error': '未登录',
          'version': '1.2.3',
        },
        '/api/models' => ['default'],
        '/api/models/grouped' => {'groups': <Map>[]},
        _ => null,
      };
      expect(await api.models(engine: 'opencode'), ['anthropic/claude-sonnet']);
      final info = await api.modelGroupsInfo(engine: 'opencode');
      expect(info.available, isFalse);
      expect(info.error, '未登录');
      expect(info.version, '1.2.3');
      expect(info.groups.single['id'], 'anthropic');
      expect(await api.models(), ['default']);
      final codexInfo = await api.modelGroupsInfo();
      expect(codexInfo.available, isTrue, reason: '旧形状无 available 默认可用');
      expect(fake.calls.map((c) => c.path), [
        '/api/models?engine=opencode',
        '/api/models/grouped?engine=opencode',
        '/api/models',
        '/api/models/grouped',
      ]);
    });

    test('createSession 带 engine', () async {
      final fake = FakeHttp();
      final api = ZApi(baseUrl: 'http://h:5190', token: 'tk', http: fake.fn);
      fake.responder = (c) => {'id': 'n1', 'engine': (c.body as Map)['engine']};
      final created = await api.createSession(engine: 'opencode', model: 'a/b');
      expect(created['engine'], 'opencode');
      expect(fake.calls.single.body, {'model': 'a/b', 'engine': 'opencode'});
    });
  });

  group('按引擎模型缓存', () {
    test('启动只拉 Codex;OpenCode 懒拉且两份不串台', () async {
      final app = makeApp(http, channel);
      await app.bootstrap();
      expect(app.models, ['default', 'gpt-x']);
      expect(app.modelsFor(kEngineOpencode), isEmpty);
      expect(
        http.calls.where((c) => c.path.contains('opencode')),
        isEmpty,
        reason: '启动不打扰 OpenCode',
      );

      await app.ensureModels(kEngineOpencode);
      expect(app.modelsFor(kEngineOpencode), [
        'default',
        'anthropic/claude-sonnet',
      ]);
      expect(app.modelGroupsFor(kEngineOpencode).single['id'], 'anthropic');
      expect(app.models, ['default', 'gpt-x'], reason: 'Codex 缓存不动');
      expect(app.modelGroups.single['id'], 'openai');

      final ocCalls = http.countPath('/api/models/grouped?engine=opencode');
      await app.ensureModels(kEngineOpencode);
      expect(
        http.countPath('/api/models/grouped?engine=opencode'),
        ocCalls,
        reason: '可用时 ensure 不重复拉',
      );
      await app.apiGroups(); // Codex 重拉
      expect(
        app.modelGroupsFor(kEngineOpencode).single['id'],
        'anthropic',
        reason: 'Codex 重拉不冲 OpenCode 缓存',
      );
    });

    test('OpenCode 不可用:原因进缓存,不污染全局 error;ensure 会重试', () async {
      final app = makeApp(http, channel, ocAvailable: false);
      await app.bootstrap();
      await app.ensureModels(kEngineOpencode);
      expect(app.modelsAvailableFor(kEngineOpencode), isFalse);
      expect(app.modelsErrorFor(kEngineOpencode), contains('未找到 OpenCode CLI'));
      expect(app.error, isNull);
      expect(app.modelsAvailableFor(kEngineCodex), isTrue);
      final before = http.countPath('/api/models/grouped?engine=opencode');
      await app.ensureModels(kEngineOpencode);
      expect(
        http.countPath('/api/models/grouped?engine=opencode'),
        before + 1,
        reason: '不可用时切回 Tab 重试(可能刚装好 CLI)',
      );
    });
  });

  group('SessionsPage 引擎 Tab', () {
    testWidgets('Tab 过滤与搜索/置顶/归档叠加,卡片带引擎标识', (tester) async {
      final app = makeApp(
        http,
        channel,
        sessions: [
          row('c1', 'Codex 会话', pinned: true),
          row('o1', 'OpenCode 会话', engine: 'opencode', pinned: true),
          row('o2', '归档的 OC', engine: 'opencode', archived: true),
        ],
      );
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await pumpTwice(tester);
      expect(find.text('Codex 会话'), findsOneWidget);
      expect(find.text('OpenCode 会话'), findsNothing);

      await tester.tap(find.text('OpenCode'));
      await pumpTwice(tester);
      expect(find.text('OpenCode 会话'), findsOneWidget);
      expect(find.text('Codex 会话'), findsNothing);
      expect(find.text('归档的 OC'), findsNothing);

      // 搜索叠加
      await tester.enterText(
        find.widgetWithText(TextField, '搜索会话、项目或任务…'),
        '不存在',
      );
      await tester.pump();
      expect(find.text('OpenCode 会话'), findsNothing);
      await tester.enterText(
        find.widgetWithText(TextField, '搜索会话、项目或任务…'),
        'OpenCode 会',
      );
      await tester.pump();
      expect(find.text('OpenCode 会话'), findsOneWidget);

      // 置顶叠加(先清搜索)
      await tester.enterText(find.widgetWithText(TextField, '搜索会话、项目或任务…'), '');
      await tester.pump();
      await tester.tap(find.text('置顶'));
      await tester.pump();
      expect(find.text('OpenCode 会话'), findsOneWidget);
      expect(find.text('Codex 会话'), findsNothing);

      // 归档叠加
      await tester.tap(find.text('归档'));
      await tester.pump();
      expect(find.text('归档的 OC'), findsOneWidget);
      expect(find.text('OpenCode 会话'), findsNothing);
    });

    testWidgets('从 OpenCode Tab 新建:只列 OC 模型,创建带 engine', (tester) async {
      final app = makeApp(http, channel);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await pumpTwice(tester);
      await tester.tap(find.text('OpenCode'));
      await pumpTwice(tester);
      await tester.tap(find.text('新建会话'));
      await pumpTwice(tester);
      expect(find.text('新 OpenCode 会话'), findsOneWidget);

      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await pumpTwice(tester);
      expect(find.text('Claude Sonnet'), findsWidgets);
      expect(find.text('GPT X'), findsNothing, reason: '不串 Codex 模型');
      await tester.tap(find.text('Claude Sonnet').last);
      await pumpTwice(tester);
      await tester.tap(find.text('开始'));
      await pumpTwice(tester);

      final post = http.calls
          .where((c) => c.method == 'POST' && c.path == '/api/sessions')
          .single;
      expect((post.body as Map)['engine'], 'opencode');
      expect((post.body as Map)['model'], 'anthropic/claude-sonnet');
      // 已进入新会话聊天页,副标题带引擎身份
      expect(find.textContaining('OpenCode ·'), findsWidgets);
    });

    testWidgets('OpenCode 不可用:Tab 横条 + 对话框报错且开始禁用', (tester) async {
      final app = makeApp(http, channel, ocAvailable: false);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(SessionsPage(app: app, onLogout: () {})));
      await pumpTwice(tester);
      await tester.tap(find.text('OpenCode'));
      await pumpTwice(tester);
      expect(find.textContaining('未找到 OpenCode CLI'), findsOneWidget);

      await tester.tap(find.text('新建会话'));
      await pumpTwice(tester);
      expect(find.text('新 OpenCode 会话'), findsOneWidget);
      expect(find.textContaining('未找到 OpenCode CLI'), findsWidgets);
      final start = tester.widget<BigButton>(
        find.ancestor(of: find.text('开始'), matching: find.byType(BigButton)),
      );
      expect(start.onPressed, isNull);
    });
  });

  group('AppShell 项目 tab', () {
    testWidgets('项目计数只含当前引擎,点项目带引擎进会话页', (tester) async {
      final app = makeApp(
        http,
        channel,
        sessions: [
          row('c1', 'Codex 商城', project: '商城'),
          row('c2', 'Codex 商城二', project: '商城'),
          row('o1', 'OC 商城', engine: 'opencode', project: '商城'),
          row('o2', 'OC 博客', engine: 'opencode', project: '博客'),
        ],
      );
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(AppShell(app: app, onLogout: () {})));
      await pumpTwice(tester);
      // 先在会话页切到 OpenCode
      await tester.tap(find.text('OpenCode'));
      await pumpTwice(tester);
      await tester.tap(find.text('项目').last);
      await pumpTwice(tester);
      expect(
        find.text('1 个 OpenCode 会话'),
        findsNWidgets(2),
        reason: '商城/博客各 1 个 OC 会话,不含 Codex 的 2 个',
      );
      expect(find.text('2 个 Codex 会话'), findsNothing);
      await tester.tap(find.text('商城'));
      await pumpTwice(tester);
      expect(find.text('OC 商城'), findsOneWidget);
      expect(find.text('Codex 商城'), findsNothing);
      expect(find.text('OC 博客'), findsNothing);
    });
  });

  group('ChatPage 引擎适配', () {
    testWidgets('模型选择器只列 OpenCode 模型且无思考等级;安全标签如实', (tester) async {
      final app = makeApp(
        http,
        channel,
        sessions: [
          row(
            'o1',
            'OC 聊天',
            engine: 'opencode',
            model: 'anthropic/claude-sonnet',
          ),
        ],
      );
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(host(ChatPage(app: app, sessionId: 'o1')));
      await pumpTwice(tester);
      expect(
        find.text('OpenCode · Claude Sonnet'),
        findsOneWidget,
        reason: '聊天页副标题带引擎 + 本引擎模型名',
      );

      await tester.tap(find.text('Claude Sonnet').first);
      await pumpTwice(tester);
      expect(find.text('选择供应商 · OpenCode'), findsOneWidget);
      expect(find.text('Anthropic'), findsOneWidget);
      expect(find.text('OpenAI'), findsNothing);
      expect(find.text('思考等级'), findsNothing);
      await tester.tap(find.text('Anthropic'));
      await pumpTwice(tester);
      expect(find.text('均衡型模型'), findsOneWidget, reason: '模型 description 显示');
      await tester.tap(find.byIcon(Icons.close_rounded).first);
      await pumpTwice(tester);

      await tester.tap(find.text('权限'));
      await pumpTwice(tester);
      expect(find.text('权限模式 · OpenCode'), findsOneWidget);
      expect(find.textContaining('自动批准'), findsWidgets);
      expect(find.textContaining('deny'), findsOneWidget);
      expect(find.textContaining('工作区沙箱'), findsNothing);
    });

    testWidgets('用量页:OpenCode 无额度卡且不拉 rate-limits;Codex 有', (tester) async {
      final app = makeApp(http, channel);
      await tester.runAsync(() => app.bootstrap());
      await tester.pumpWidget(
        host(UsagePage(app: app, engine: kEngineOpencode)),
      );
      await pumpTwice(tester);
      expect(find.text('Codex 剩余额度'), findsNothing);
      expect(http.countPath('/api/rate-limits'), 0);

      await tester.pumpWidget(host(UsagePage(app: app)));
      await pumpTwice(tester);
      expect(find.text('Codex 剩余额度'), findsOneWidget);
      expect(http.countPath('/api/rate-limits'), greaterThan(0));
    });
  });
}
