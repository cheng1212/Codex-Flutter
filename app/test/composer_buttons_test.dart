import 'package:flutter_test/flutter_test.dart';
import 'package:codex_flutter/ui/chat_page.dart';

// 输入区右侧按钮形态:回归高发区(出过"打一个字按钮就变/运行中发不出消息")。
void main() {
  test('空闲:只有发送键(有无输入都不影响形态,由发送键自己灰/亮)', () {
    expect(composerButtonsOf(canStop: false, hasText: false), ComposerButtons.send);
    expect(composerButtonsOf(canStop: false, hasText: true), ComposerButtons.send);
  });

  test('运行中 + 输入框为空:只有停止键', () {
    expect(composerButtonsOf(canStop: true, hasText: false), ComposerButtons.stop);
  });

  test('运行中 + 有输入(文字/图片/附件):发送 + 停止双键,插话有入口', () {
    expect(composerButtonsOf(canStop: true, hasText: true), ComposerButtons.sendAndStop);
  });

  test('断线(running 冻结假象)不算运行中:仍给发送键', () {
    // canStop 已由调用方按「在线且在跑」算好;断线时传 false → 不该出停止键
    expect(composerButtonsOf(canStop: false, hasText: true), ComposerButtons.send);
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
