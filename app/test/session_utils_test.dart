import 'package:flutter_test/flutter_test.dart';
import 'package:codex_flutter/session_utils.dart';

Map<String, dynamic> session({
  String id = 's1',
  String title = '会话',
  bool running = false,
  String? lastStatus,
  String? lastPreview,
  String? project,
  List<String> tags = const [],
  bool pinned = false,
  bool archived = false,
  String model = 'glm-5.3-flash',
}) =>
    {
      'id': id,
      'title': title,
      'isRunning': running,
      'last_status': lastStatus,
      'last_preview': lastPreview,
      'project': project,
      'tags': tags,
      'is_pinned': pinned ? 1 : 0,
      'archived': archived ? 1 : 0,
      'model': model,
    };

void main() {
  group('statusBadgeOf', () {
    test('运行中优先于一切', () {
      expect(statusBadgeOf(session(running: true, lastStatus: 'error')), (label: '进行中', kind: 'running'));
    });
    test('lastStatus 映射 已完成/失败/已暂停', () {
      expect(statusBadgeOf(session(lastStatus: 'success')), (label: '已完成', kind: 'done'));
      expect(statusBadgeOf(session(lastStatus: 'error')), (label: '失败', kind: 'failed'));
      expect(statusBadgeOf(session(lastStatus: 'interrupted')), (label: '已暂停', kind: 'paused'));
      expect(statusBadgeOf(session(lastStatus: 'aborted')), (label: '已暂停', kind: 'paused'));
    });
    test('无 run 的会话显示 已结束', () {
      expect(statusBadgeOf(session()), (label: '已结束', kind: 'ended'));
    });
  });

  group('filterSessions', () {
    final list = [
      session(id: 'a', title: 'zcode flutter', lastPreview: '给我讲个故事', pinned: true, lastStatus: null, project: 'Flutter'),
      session(id: 'b', title: 'Claude flutter', lastPreview: '全部代码都已提交', lastStatus: 'success', project: 'Flutter'),
      session(id: 'c', title: 'API 调试', lastPreview: '这个接口返回的数据格式有问题', lastStatus: 'error', project: '后端'),
      session(id: 'd', title: '旧归档', archived: true),
    ];

    test('全部:隐藏归档', () {
      final r = filterSessions(list, filter: SessionFilter.all);
      expect(r.map((s) => s['id']), ['a', 'b', 'c']);
    });
    test('置顶:只留置顶且非归档', () {
      expect(filterSessions(list, filter: SessionFilter.pinned).map((s) => s['id']), ['a']);
    });
    test('归档:只留归档', () {
      expect(filterSessions(list, filter: SessionFilter.archived).map((s) => s['id']), ['d']);
    });
    test('项目:按 project 过滤', () {
      expect(filterSessions(list, filter: SessionFilter.project, project: 'Flutter').map((s) => s['id']), ['a', 'b']);
    });
    test('关键词:命中标题/预览/标签,大小写不敏感', () {
      expect(filterSessions(list, filter: SessionFilter.all, query: 'ZCODE').map((s) => s['id']), ['a']);
      expect(filterSessions(list, filter: SessionFilter.all, query: '接口返回').map((s) => s['id']), ['c']);
    });
  });

  group('tagsOf', () {
    test('JSON 字符串与 List 都能读', () {
      expect(tagsOf({'tags': '["Flutter","重要"]'}), ['Flutter', '重要']);
      expect(tagsOf({'tags': ['x']}), ['x']);
      expect(tagsOf({'tags': '[]'}), isEmpty);
      expect(tagsOf({}), isEmpty);
    });
  });

  group('cron 时间文案', () {
    final now = DateTime(2026, 9, 7, 12, 0, 0);
    test('未来触发:钟表时刻 + 倒计时', () {
      final iso = DateTime(2026, 9, 8, 9, 30).toIso8601String();
      expect(cronNextLabel(iso, now), '9月8日 09:30 · 21小时30分后');
    });
    test('已过点:只给钟表时刻(等待触发)', () {
      final iso = DateTime(2026, 9, 7, 8, 0).toIso8601String();
      expect(cronNextLabel(iso, now), '9月7日 08:00');
    });
    test('空或坏值:无排期', () {
      expect(cronNextLabel(null, now), '无排期');
      expect(cronNextLabel('xxx', now), '无排期');
    });
    test('循环任务给 7 天自动过期;一次性不给', () {
      final created = DateTime(2026, 9, 7, 12, 0).toIso8601String();
      expect(cronExpiryLabel(created, recurring: true), '9月14日 12:00 自动过期');
      expect(cronExpiryLabel(created, recurring: false), isNull);
      expect(cronExpiryLabel(null, recurring: true), isNull);
    });
  });

  group('chatPhase 相位判据', () {
    test('连接不在位一律断线,running 冻结也不能假显示', () {
      expect(chatPhase(running: true, hasPermission: true, socketOpen: false), 'reconnecting');
      expect(chatPhase(running: true, hasPermission: false, socketOpen: false), 'reconnecting');
    });
    test('连接在位:permission > running > idle', () {
      expect(chatPhase(running: true, hasPermission: true, socketOpen: true), 'permission');
      expect(chatPhase(running: true, hasPermission: false, socketOpen: true), 'running');
      expect(chatPhase(running: false, hasPermission: false, socketOpen: true), 'idle');
    });
  });

  group('filterSessions 未分类哨兵', () {
    test('kUncategorizedProject 只保留无项目归属的未归档会话', () {
      final rows = [
        {'id': 'a', 'project': '商城'},
        {'id': 'b', 'project': ''},
        {'id': 'c'},
        {'id': 'd', 'project': '', 'archived': 1},
      ];
      final out = filterSessions(rows,
          filter: SessionFilter.project, project: kUncategorizedProject);
      expect(out.map((s) => s['id']), ['b', 'c'], reason: '无 project 键也算未分类');
    });
  });

  group('joinProjectCwd', () {
    test('按服务器路径分隔符拼项目 cwd', () {
      expect(joinProjectCwd('C:\\Users\\x\\zcode-projects', '商城'), 'C:\\Users\\x\\zcode-projects\\商城');
      expect(joinProjectCwd('/home/x/zcode-projects', 'shop'), '/home/x/zcode-projects/shop');
      expect(joinProjectCwd('C:\\root\\', 'p'), 'C:\\root\\p');
    });
  });

  group('thinkingOptionsFor / effortsOf(Codex 推理强度)', () {
    final groups = <Map<String, dynamic>>[
      {
        'id': 'openai',
        'models': [
          {'id': 'gpt-5.6-sol', 'efforts': ['low', 'high', 'xhigh']},
          {'id': 'gpt-5.4-mini'},
        ],
      },
    ];
    test('服务端声明了 efforts 就按它出选项,中文标签', () {
      expect(effortsOf(groups, 'gpt-5.6-sol'), ['low', 'high', 'xhigh']);
      expect(thinkingOptionsFor('gpt-5.6-sol', efforts: effortsOf(groups, 'gpt-5.6-sol')),
          [('低', 'low'), ('高', 'high'), ('极高', 'xhigh')]);
    });
    test('没声明/找不到模型 → 退回 低/中/高/极高;未知取值原样显示', () {
      expect(effortsOf(groups, 'gpt-5.4-mini'), isNull);
      expect(effortsOf(groups, 'nope'), isNull);
      expect(thinkingOptionsFor('default'), [('低', 'low'), ('中', 'medium'), ('高', 'high'), ('极高', 'xhigh')]);
      expect(thinkingOptionsFor('x', efforts: ['weird']), [('weird', 'weird')]);
    });
  });

  group('权限模式(Codex 四档)', () {
    test('四个有效值原样;旧 acceptEdits/auto、空、未知 → default', () {
      for (final m in ['default', 'plan', 'dontAsk', 'bypassPermissions']) {
        expect(normalizePermissionMode(m), m);
      }
      expect(normalizePermissionMode('acceptEdits'), 'default');
      expect(normalizePermissionMode('auto'), 'default');
      expect(normalizePermissionMode(null), 'default');
      expect(normalizePermissionMode(''), 'default');
      expect(normalizePermissionMode('bogus'), 'default');
    });
    test('选项只有四个,标签走归一', () {
      expect(kPermissionModes.map((e) => e.$1).toList(), ['default', 'plan', 'dontAsk', 'bypassPermissions']);
      expect(permissionModeLabel('bypassPermissions'), '完全访问');
      expect(permissionModeLabel('acceptEdits'), '工作区沙箱');
      expect(permissionModeLabel('plan'), '计划模式');
    });
  });

  group('sortSessions(置顶优先)', () {
    Map<String, dynamic> row(String id, String updated, String created, {Object? pin}) => {
          'id': id,
          'updated_at': updated,
          'created_at': created,
          if (pin != null) (pin is bool ? 'isPinned' : 'is_pinned'): pin,
        };
    final list = [
      row('new', '2026-12-02T10:00:00Z', '2026-12-01T10:00:00Z'),
      row('pinned-old', '2026-11-20T10:00:00Z', '2026-11-01T10:00:00Z', pin: 1),
      row('mid', '2026-12-02T09:00:00Z', '2026-12-02T09:30:00Z'),
      row('pinned-bool', '2026-11-25T10:00:00Z', '2026-11-02T10:00:00Z', pin: true),
    ];

    test('最近更新:置顶在前(哪怕很久没更新),组内按 updated_at 倒序', () {
      final r = sortSessions(list, byCreated: false);
      expect(r.map((s) => s['id']), ['pinned-bool', 'pinned-old', 'new', 'mid']);
    });
    test('最近创建:置顶仍在前,组内按 created_at 倒序', () {
      final r = sortSessions(list, byCreated: true);
      expect(r.map((s) => s['id']), ['pinned-bool', 'pinned-old', 'mid', 'new']);
    });
    test('不改入参顺序', () {
      sortSessions(list, byCreated: false);
      expect(list.map((s) => s['id']), ['new', 'pinned-old', 'mid', 'pinned-bool']);
    });
  });
}
