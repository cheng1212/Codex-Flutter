import 'package:cloudcli_mobile/chat/chat_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ChatTimeline.loadHistory', () {
    test('把历史转成行，tool_result 并入对应工具卡', () {
      final t = ChatTimeline()
        ..loadHistory([
          {'kind': 'text', 'role': 'user', 'content': '跑测试', 'id': 'u1'},
          {'kind': 'thinking', 'content': '先看看目录', 'id': 'th'},
          {'kind': 'tool_use', 'toolName': 'Bash', 'toolInput': '{"command":"npm test"}', 'toolId': 'c1', 'id': 't1'},
          {'kind': 'tool_result', 'toolId': 'c1', 'content': '3 failed', 'isError': true},
          {'kind': 'text', 'role': 'assistant', 'content': '有 3 个失败', 'id': 'a1'},
        ]);
      expect(t.items.map((e) => e.runtimeType).toList(), [UserItem, ThinkingItem, ToolItem, AssistantItem]);
      final tool = t.items[2] as ToolItem;
      expect(tool.output, '3 failed');
      expect(tool.state, ToolState.failed);
      expect((tool.input as Map)['command'], 'npm test');
    });

    test('本机已送达的消息被历史认领，失败的保留在末尾', () {
      final t = ChatTimeline()
        ..addLocalUser('l1', '你好', const [], SendState.delivered)
        ..addLocalUser('l2', '没发出去', const [], SendState.failed);
      t.loadHistory([
        {'kind': 'text', 'role': 'user', 'content': '你好', 'id': 'u1'},
        {'kind': 'text', 'role': 'assistant', 'content': '你好！', 'id': 'a1'},
      ]);
      final users = t.items.whereType<UserItem>().toList();
      expect(users.length, 2);
      expect(users.first.local, isFalse);
      expect(users.last.id, 'l2');
      expect(users.last.state, SendState.failed);
    });

    test('空白的思考与正文不占行', () {
      final t = ChatTimeline()
        ..loadHistory([
          {'kind': 'thinking', 'content': '  '},
          {'kind': 'text', 'role': 'assistant', 'content': ''},
        ]);
      expect(t.items, isEmpty);
    });
  });

  group('实时事件', () {
    test('流式正文落定成一条助手消息，不与整段 text 重复', () {
      final t = ChatTimeline()
        ..appendDelta('Hello')
        ..appendDelta(' world');
      expect(t.streaming, 'Hello world');
      t.flushStreaming();
      expect(t.streaming, '');
      t.addLiveMessage({'kind': 'text', 'role': 'assistant', 'content': 'Hello world'});
      expect(t.items.whereType<AssistantItem>().length, 1);
    });

    test('同 toolId 的工具事件原地更新', () {
      final t = ChatTimeline()
        ..addLiveMessage({'kind': 'tool_use', 'toolName': 'TodoList', 'toolId': 'p', 'toolInput': {'items': []}, 'status': 'in_progress'})
        ..addLiveMessage({'kind': 'tool_use', 'toolName': 'TodoList', 'toolId': 'p', 'toolInput': {'items': []}, 'status': 'completed'});
      expect(t.items.length, 1);
      expect((t.items.single as ToolItem).state, ToolState.done);
    });

    test('命令退出码非 0 判为失败', () {
      final t = ChatTimeline()
        ..addLiveMessage({'kind': 'tool_use', 'toolName': 'Bash', 'toolId': 'b', 'toolInput': {'command': 'false'}, 'exitCode': 1, 'output': ''});
      final tool = t.items.single as ToolItem;
      expect(tool.state, ToolState.failed);
      expect(tool.exitCode, 1);
    });

    test('工具出现前先落定已输出的正文，保证顺序', () {
      final t = ChatTimeline()..appendDelta('我先看看');
      t.addLiveMessage({'kind': 'tool_use', 'toolName': 'Bash', 'toolId': 'x', 'toolInput': {'command': 'ls'}});
      expect(t.items.first, isA<AssistantItem>());
      expect(t.items.last, isA<ToolItem>());
    });

    test('服务端回显的用户消息不重复加行', () {
      final t = ChatTimeline()..addLocalUser('l', 'hi', const [], SendState.sending);
      t.addLiveMessage({'kind': 'text', 'role': 'user', 'content': 'hi'});
      expect(t.items.length, 1);
    });

    test('错误事件是可重试的提示', () {
      final t = ChatTimeline()..addLiveMessage({'kind': 'error', 'content': 'rate limited'});
      final n = t.items.single as NoticeItem;
      expect(n.retryable, isTrue);
      expect(n.neutral, isFalse);
    });
  });

  test('用户消息状态切换与挪到末尾', () {
    final t = ChatTimeline()
      ..addLocalUser('a', '1', const [], SendState.failed)
      ..addNotice('x');
    t.setUserState('a', SendState.sending);
    t.moveToEnd('a');
    expect(t.items.last.id, 'a');
    expect((t.items.last as UserItem).state, SendState.sending);
    expect((t.items.last as UserItem).error, isNull);
  });

  test('推理强度与权限模式文案', () {
    expect(effortLabel('xhigh'), '很高');
    expect(effortLabel('unknown'), 'unknown');
    expect(permissionModeOf('bypassPermissions').dangerous, isTrue);
    expect(permissionModeOf('nope').value, 'default');
  });
}
