import 'package:flutter_test/flutter_test.dart';
import 'package:codex_flutter/ui/chat_page.dart';

void main() {
  test('空闲时固定显示发送键', () {
    expect(composerButtonsOf(running: false, linked: true), ComposerButtons.send);
  });

  test('在线运行时，固定输入主操作为排队，停止键独立于输入', () {
    expect(composerButtonsOf(running: true, linked: true), ComposerButtons.queue);
  });

  test('断线遗留的运行状态不显示排队模式', () {
    expect(composerButtonsOf(running: true, linked: false), ComposerButtons.send);
  });

  group('remainingAfterSent:只清已发附件,等待期间新加的保留', () {
    test('移除已发项,保留新加项', () {
      expect(remainingAfterSent(['a', 'b', 'c'], ['a', 'b'], (x, y) => x == y), ['c']);
    });
    test('重复项只移除已发的个数', () {
      expect(remainingAfterSent(['a', 'a'], ['a'], (x, y) => x == y), ['a']);
    });
    test('已发项不在列表里不报错', () {
      expect(remainingAfterSent(['x'], ['y'], (x, y) => x == y), ['x']);
    });
    test('按身份匹配:同值不同对象不误删', () {
      final sent = Object();
      final other = Object();
      expect(remainingAfterSent([sent, other], [sent], identical), [other]);
    });
  });
}
