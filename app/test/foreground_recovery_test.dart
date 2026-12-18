import 'dart:async';

import 'package:codex_flutter/api.dart';
import 'package:codex_flutter/state/reducer.dart';
import 'package:codex_flutter/state/zapp.dart';
import 'package:codex_flutter/ws.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Channel implements ZChannel {
  _Channel({this.answersPings = false});
  final bool answersPings;
  final sent = <Map<String, dynamic>>[];
  final events = StreamController<Map<String, dynamic>>.broadcast();
  bool closed = false;

  @override
  Stream<Map<String, dynamic>> get messages => events.stream;

  @override
  void send(Object? data) {
    final message = Map<String, dynamic>.from(data as Map);
    sent.add(message);
    if (message['type'] == 'auth') {
      events.add({'kind': 'authenticated'});
    } else if (message['type'] == 'ping' && answersPings) {
      events.add({'kind': 'pong'});
    }
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await events.close();
  }
}

void main() {
  test('foreground probes healthy socket without restarting it', () async {
    final channel = _Channel(answersPings: true);
    var dials = 0;
    final socket = ZSocket(
      uri: Uri.parse('ws://localhost'),
      token: 'test',
      factory: (_) async {
        dials++;
        return channel;
      },
    );
    addTearDown(socket.close);
    await socket.connect();
    await socket.recoverOnForeground();
    expect(dials, 1);
    expect(channel.sent.map((m) => m['type']), ['auth', 'ping']);
    expect(socket.state, ZSocketState.open);
  });

  test(
    'a silent socket is replaced once, with its subscriptions restored',
    () async {
      final original = _Channel();
      final replacement = _Channel();
      var dials = 0;
      final socket = ZSocket(
        uri: Uri.parse('ws://localhost'),
        token: 'test',
        backoffBase: const Duration(minutes: 1),
        factory: (_) async => dials++ == 0 ? original : replacement,
      );
      addTearDown(socket.close);
      await socket.connect();
      socket.seedLastSeq('s1', 17);
      socket.subscribeSession('s1');
      final first = socket.recoverOnForeground(
        probeTimeout: const Duration(milliseconds: 3),
      );
      final second = socket.recoverOnForeground();
      expect(identical(first, second), isTrue);
      await Future.wait([first, second]);

      expect(original.closed, isTrue);
      expect(dials, 2);
      expect(socket.state, ZSocketState.open);
      expect(replacement.sent.last, {
        'type': 'chat.subscribe',
        'sessions': [
          {'sessionId': 's1', 'lastSeq': 17},
        ],
      });
    },
  );

  test(
    'foreground refresh keeps displayed chat and catches up from REST',
    () async {
      SharedPreferences.setMockInitialValues({});
      final channel = _Channel(answersPings: true);
      final socket = ZSocket(
        uri: Uri.parse('ws://localhost'),
        token: 'test',
        factory: (_) async => channel,
      );
      final resumedHistory = Completer<Object?>();
      var reads = 0;
      final app = ZApp(
        socket: socket,
        api: ZApi(
          baseUrl: 'http://localhost',
          token: 'test',
          http: (method, path, body) async {
            if (path.startsWith('/api/sessions/s1/messages')) {
              if (++reads == 1) return _history(1);
              return resumedHistory.future;
            }
            return <Object>[];
          },
        ),
      );
      addTearDown(app.dispose);
      await app.bootstrap();
      await app.openSession('s1');
      expect(app.chat.rows.whereType<TextRow>().single.content, 'message-1');
      final recovery = app.recoverOnForeground();
      await Future<void>.delayed(Duration.zero);
      expect(app.chat.rows.whereType<TextRow>().single.content, 'message-1');
      // The WebSocket may replay updates while the REST response is stale.
      channel.events.add({
        'kind': 'replay',
        'sessionId': 's1',
        'events': [
          {
            'kind': 'text',
            'role': 'assistant',
            'content': 'message-3',
            'sessionId': 's1',
            'seq': 3,
          },
        ],
      });
      await Future<void>.delayed(Duration.zero);
      resumedHistory.complete(_history(2));
      await recovery;
      expect(app.chat.rows.whereType<TextRow>().map((r) => r.content), [
        'message-1',
        'message-2',
        'message-3',
      ]);
      expect(socket.lastSeq('s1'), 3);
    },
  );
}

Map<String, dynamic> _history(int count) => {
  'total': count,
  'messages': [
    for (var seq = count; seq > 0; seq--)
      {
        'seq': seq,
        'meta': <String, dynamic>{
          'kind': 'text',
          'role': 'assistant',
          'content': 'message-$seq',
        },
      },
  ],
};
