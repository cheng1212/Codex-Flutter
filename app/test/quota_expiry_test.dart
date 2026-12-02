import 'package:flutter_test/flutter_test.dart';

import 'package:codex_flutter/ui/usage_page.dart';

void main() {
  group('quotaSnapshotExpired', () {
    final now = DateTime.utc(2026, 12, 2, 12, 0, 0);

    test('resetsAt 已过 -> 过期,不再显示旧百分比', () {
      expect(quotaSnapshotExpired('2026-12-02T11:59:59.000Z', now), isTrue);
      expect(quotaSnapshotExpired('2026-12-01T00:00:00.000Z', now), isTrue);
    });

    test('resetsAt 正好等于现在 -> 过期', () {
      expect(quotaSnapshotExpired('2026-12-02T12:00:00.000Z', now), isTrue);
    });

    test('resetsAt 还没到 -> 不过期,照常显示剩余', () {
      expect(quotaSnapshotExpired('2026-12-02T12:00:01.000Z', now), isFalse);
      expect(quotaSnapshotExpired('2026-12-09T12:00:00.000Z', now), isFalse);
    });

    test('resetsAt 缺失或不可解析 -> 不判过期', () {
      expect(quotaSnapshotExpired(null, now), isFalse);
      expect(quotaSnapshotExpired('', now), isFalse);
      expect(quotaSnapshotExpired('not-a-date', now), isFalse);
    });
  });
}
