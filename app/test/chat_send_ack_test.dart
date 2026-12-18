import 'dart:async';

import 'package:codex_flutter/api.dart';
import 'package:codex_flutter/state/zapp.dart';
import 'package:codex_flutter/ui/chat_page.dart';
import 'package:codex_flutter/ws.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _AckChannel implements ZChannel {
  _AckChannel(this.capable);
  final bool capable;
  final _events = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final attempts = <Map<String, dynamic>>[];

  @override
  Stream<Map<String, dynamic>> get messages => _events.stream;

  @override
  void send(Object? data) {
    final message = data! as Map<String, dynamic>;
    switch (message['type']) {
      case 'auth':
        _events.add({
          'kind': 'authenticated',
          if (capable) 'chatSendAck': true,
        });
      case 'chat.send':
        attempts.add(message);
    }
  }

  void ack(String id, {bool accepted = true, String? content}) {
    _events.add({
      'kind': 'chat_send_ack',
      'sessionId': 's1',
      'clientMessageId': id,
      'accepted': accepted,
      'content': ?content,
    });
  }

  @override
  Future<void> close() async => _events.close();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> settleSocket(WidgetTester tester) async {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }

  ZApp appFor(_AckChannel channel) => ZApp(
    api: ZApi(
      baseUrl: 'http://example.test:3005',
      token: 'test',
      http: (method, path, body) async => switch (path) {
        '/api/models' => ['default'],
        '/api/sessions' => <Map>[],
        _ => {'messages': <Map>[], 'total': 0},
      },
    ),
    socket: ZSocket(
      uri: Uri.parse('ws://example.test:3005'),
      token: 'test',
      factory: (_) async => channel,
    ),
  );

  testWidgets('发送框等对应的服务器确认；重试使用同一编号', (tester) async {
    final channel = _AckChannel(true);
    final app = appFor(channel);
    await tester.runAsync(app.bootstrap);
    await tester.pumpWidget(
      MaterialApp(
        home: ChatPage(app: app, sessionId: 's1'),
      ),
    );
    await tester.pumpAndSettle();
    final composer = find.byType(EditableText);
    await tester.enterText(composer, '弱网草稿');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(tester.widget<EditableText>(composer).controller.text, '弱网草稿');
    final original = channel.attempts.single;
    final id = original['clientMessageId'] as String;
    channel.ack('other-message');
    await tester.pump(const Duration(seconds: 2));
    expect(channel.attempts, hasLength(2));
    expect(channel.attempts.last, original);
    expect(tester.widget<EditableText>(composer).controller.text, '弱网草稿');
    channel.ack(id);
    await settleSocket(tester);
    expect(tester.widget<EditableText>(composer).controller.text, isEmpty);
    await tester.pumpWidget(const SizedBox());
    app.dispose();
    await tester.pumpAndSettle();
  });

  testWidgets('离开再打开会话可确认原消息；不清除新草稿', (tester) async {
    final channel = _AckChannel(true);
    final app = appFor(channel);
    await tester.runAsync(app.bootstrap);
    Widget page() => MaterialApp(
      home: ChatPage(app: app, sessionId: 's1'),
    );
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    final composer = find.byType(EditableText);
    await tester.enterText(composer, '上一条');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    final original = channel.attempts.single;
    await tester.pump(const Duration(seconds: 13));
    await settleSocket(tester);
    expect(app.hasUnconfirmedChat('s1'), isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await tester.enterText(composer, '新的草稿');
    await tester.tap(find.text('重试确认'));
    await tester.pump();
    expect(channel.attempts.last, original);
    channel.ack(original['clientMessageId'] as String);
    await settleSocket(tester);
    expect(app.hasUnconfirmedChat('s1'), isFalse);
    expect(tester.widget<EditableText>(composer).controller.text, '新的草稿');
    await tester.pumpWidget(const SizedBox());
    app.dispose();
    await tester.pumpAndSettle();
  });

  testWidgets('队列超时不丢项；确认原编号时只移除原项', (tester) async {
    final channel = _AckChannel(true);
    final app = appFor(channel);
    await tester.runAsync(app.bootstrap);
    await app.openSession('s1');
    expect(app.enqueue('第一项'), 'queued');
    await tester.pump(const Duration(milliseconds: 400));
    final original = channel.attempts.single;
    await tester.pump(const Duration(seconds: 13));
    await settleSocket(tester);
    expect(app.queue.queueCount('s1'), 1);
    expect(app.hasUnconfirmedChat('s1'), isTrue);
    expect(app.enqueue('第二项'), 'queued');
    final confirm = app.retryUnconfirmedChat('s1');
    expect(channel.attempts.last, original);
    channel.ack(original['clientMessageId'] as String);
    await settleSocket(tester);
    expect(await confirm, isTrue);
    expect(app.queue.queueOf('s1').single.text, '第二项');
    app.dispose();
    await tester.pump(const Duration(milliseconds: 400));
  });

  test('旧服务器继续用原协议而非盲目重复发', () async {
    final channel = _AckChannel(false);
    final app = appFor(channel);
    await app.bootstrap();
    await app.openSession('s1');
    expect(await app.sendChatConfirmed('旧协议'), isTrue);
    expect(channel.attempts.single.containsKey('clientMessageId'), isFalse);
    app.dispose();
  });
}
