import 'dart:async';

import 'package:codex_flutter/state/slices/sessions_slice.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('落后的会话列表响应不会覆盖更新状态', () async {
    final old = Completer<List<Map<String, dynamic>>>();
    final fresh = Completer<List<Map<String, dynamic>>>();
    var calls = 0;
    final slice = SessionsSlice(
      onChanged: () {},
      onError: (message) => fail(message),
      fetchSessions: () => (calls++ == 0 ? old : fresh).future,
    );
    addTearDown(slice.dispose);
    final slow = slice.load();
    final fast = slice.load(silent: true);
    fresh.complete([{'id': 's1', 'title': '新标题'}]);
    await fast;
    old.complete([{'id': 's1', 'title': '旧标题'}]);
    await slow;
    expect(slice.sessions.single['title'], '新标题');
  });
}
