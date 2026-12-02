import 'package:flutter_test/flutter_test.dart';
import 'package:codex_flutter/state/zapp.dart';
import 'package:codex_flutter/ui/chat_page.dart';

// 上传条自动收起判定:全部就绪 + 消息已消费才收;
// 失败/暂停/在途/未消费必须留着(重试与队列入口)。
void main() {
  UploadTask task(String id, UploadStatus status) => UploadTask(
    localId: id,
    sessionId: 's1',
    fileName: '$id.bin',
    localPath: '/tmp/$id.bin',
    size: 1024,
    status: status,
  );

  group('shouldAutoHideUploadBar', () {
    test('全部就绪且消息已消费 → 自动收起', () {
      final tasks = [
        task('a', UploadStatus.ready),
        task('b', UploadStatus.ready),
      ];
      expect(shouldAutoHideUploadBar(tasks, {'a', 'b'}), isTrue);
    });

    test('已就绪但消息未消费(弹窗取消/发送失败)→ 不收', () {
      final tasks = [task('a', UploadStatus.ready)];
      expect(shouldAutoHideUploadBar(tasks, <String>{}), isFalse);
      // 只消费了其中一个也不收
      final two = [
        task('a', UploadStatus.ready),
        task('b', UploadStatus.ready),
      ];
      expect(shouldAutoHideUploadBar(two, {'a'}), isFalse);
    });

    test('有失败/暂停任务 → 不收(留重试入口),哪怕其余已消费', () {
      for (final status in [UploadStatus.failed, UploadStatus.paused]) {
        final tasks = [task('a', UploadStatus.ready), task('b', status)];
        expect(
          shouldAutoHideUploadBar(tasks, {'a', 'b'}),
          isFalse,
          reason: '$status 必须保持可见',
        );
      }
    });

    test('有在途任务(pending/running/processing)→ 不收', () {
      for (final status in [
        UploadStatus.pending,
        UploadStatus.running,
        UploadStatus.processing,
      ]) {
        final tasks = [task('a', UploadStatus.ready), task('b', status)];
        expect(
          shouldAutoHideUploadBar(tasks, {'a', 'b'}),
          isFalse,
          reason: '$status 还没传完',
        );
      }
    });

    test('无任务 → 不收(条本身已不显示);已取消任务不挡收起', () {
      expect(shouldAutoHideUploadBar(const [], <String>{}), isFalse);
      expect(
        shouldAutoHideUploadBar([task('a', UploadStatus.cancelled)], {'a'}),
        isFalse,
      );
      expect(
        shouldAutoHideUploadBar(
          [task('a', UploadStatus.ready), task('b', UploadStatus.cancelled)],
          {'a'},
        ),
        isTrue,
      );
    });

    test('消费后移除部分就绪任务,剩余仍可收起', () {
      final tasks = [task('a', UploadStatus.ready)];
      expect(shouldAutoHideUploadBar(tasks, {'a', 'b'}), isTrue);
    });
  });

  test('自动收起延迟在 2~3 秒内(先给用户看清「全部已就绪」)', () {
    expect(
      kUploadBarAutoHideDelay.inMilliseconds,
      inInclusiveRange(2000, 3000),
    );
  });
}
