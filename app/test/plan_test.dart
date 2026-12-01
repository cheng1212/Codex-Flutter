import 'package:flutter_test/flutter_test.dart';
import 'package:codex_flutter/state/reducer.dart';
import 'package:codex_flutter/ui/rows.dart';

ToolRow _tool(String name, Map<String, dynamic> input, {String? result}) => ToolRow(
      toolId: 't-$name-${input.hashCode}',
      toolName: name,
      toolInput: input,
      result: result == null ? null : ToolResult(content: result, isError: false),
    );

void main() {
  test('TaskCreate/TaskUpdate 增量折叠:建单、推进、完成,面板实时反映', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '搭代理模块'}, result: '{"id":"36"}'),
      _tool('TaskCreate', {'subject': '接模型条目'}, result: '{"id":"37"}'),
      _tool('TaskUpdate', {'taskId': '36', 'status': 'in_progress'}),
      _tool('TaskCreate', {'subject': '收尾构建'}, result: '{"id":"41"}'),
      _tool('TaskUpdate', {'taskId': '36', 'status': 'completed'}),
      _tool('TaskUpdate', {'taskId': '41', 'status': 'in_progress'}),
    ];
    final steps = derivePlanSteps(rows)!;
    expect(steps.length, 3);
    expect(steps[0].content, '搭代理模块');
    expect(steps[0].completed, isTrue); // TaskUpdate completed 覆盖创建时的 pending
    expect(steps[1].status, 'pending'); // 没动过:保持 pending
    expect(steps[2].inProgress, isTrue);
  });

  test('TaskCreate 结果解析不出 id → 按创建序占位,后续 TaskUpdate 按号对上', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '第一件事'}),
      _tool('TaskCreate', {'subject': '第二件事'}),
      _tool('TaskUpdate', {'taskId': '2', 'status': 'completed'}),
    ];
    final steps = derivePlanSteps(rows)!;
    expect(steps.length, 2);
    expect(steps[1].completed, isTrue);
    expect(steps[0].completed, isFalse);
    expect(steps[0].inProgress, isFalse);
  });

  test('TaskList 快照整体校正折叠状态', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '旧标题'}, result: '{"id":"1"}'),
      _tool('TaskCreate', {'subject': '同批第二件'}, result: '{"id":"2"}'),
      _tool('TaskList', {}),
    ];
    // 快照解析失败(非 JSON)→ 保留折叠
    expect(derivePlanSteps(rows)!.map((s) => s.content), ['旧标题', '同批第二件']);
    rows[2] = _tool('TaskList', {},
        result: '{"tasks":[{"id":"1","subject":"新标题","status":"completed"},{"id":"2","subject":"还在做","status":"in_progress"}]}');
    final corrected = derivePlanSteps(rows)!;
    expect(corrected.first.content, '新标题');
    expect(corrected.first.completed, isTrue);
    expect(corrected[1].inProgress, isTrue);
  });

  test('一组计划全部完成 → 整组收起(不显示已完成的旧计划)', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '改 bug 步骤一'}, result: '{"id":"1"}'),
      _tool('TaskCreate', {'subject': '改 bug 步骤二'}, result: '{"id":"2"}'),
      _tool('TaskUpdate', {'taskId': '1', 'status': 'completed'}),
      _tool('TaskUpdate', {'taskId': '2', 'status': 'completed'}),
    ];
    expect(derivePlanSteps(rows), isNull, reason: '整组收尾 = 这件事做完了,面板不该继续摆着');

    // 下一个工作建新计划 → 重新出现(且只有新计划)
    final next = <ChatRow>[
      ...rows,
      _tool('TaskCreate', {'subject': '新工作步骤一'}, result: '{"id":"9"}'),
    ];
    expect(derivePlanSteps(next)!.map((s) => s.content), ['新工作步骤一']);
  });

  test('组内有未完成项时,已完成的条目照常显示(看得见进度)', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '第一步'}, result: '{"id":"1"}'),
      _tool('TaskCreate', {'subject': '第二步'}, result: '{"id":"2"}'),
      _tool('TaskUpdate', {'taskId': '1', 'status': 'completed'}),
    ];
    final steps = derivePlanSteps(rows)!;
    expect(steps.map((s) => s.content), ['第一步', '第二步']);
    expect(steps[0].completed, isTrue);
    expect(steps[1].completed, isFalse);
  });

  test('换批清空:上一批全 completed 后再 TaskCreate → 只显示新一批', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '古早任务A'}, result: '{"id":"1"}'),
      _tool('TaskCreate', {'subject': '古早任务B'}, result: '{"id":"2"}'),
      _tool('TaskUpdate', {'taskId': '1', 'status': 'completed'}),
      _tool('TaskUpdate', {'taskId': '2', 'status': 'completed'}),
      // 新一轮计划开始
      _tool('TaskCreate', {'subject': '新任务一'}, result: '{"id":"10"}'),
      _tool('TaskCreate', {'subject': '新任务二'}, result: '{"id":"11"}'),
    ];
    final steps = derivePlanSteps(rows)!;
    expect(steps.map((s) => s.content).toList(), ['新任务一', '新任务二'],
        reason: '上一批已完成 → 不再显示古早计划,只留当前这批');
    expect(steps.every((s) => !s.completed), isTrue);
  });

  test('同批追加:还有没做完的,TaskCreate 不触发清空', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '任务一'}, result: '{"id":"1"}'),
      _tool('TaskCreate', {'subject': '任务二'}, result: '{"id":"2"}'),
      _tool('TaskUpdate', {'taskId': '1', 'status': 'completed'}),
      _tool('TaskCreate', {'subject': '任务三'}, result: '{"id":"3"}'), // 任务二还没做完 → 同批追加
    ];
    final steps = derivePlanSteps(rows)!;
    expect(steps.map((s) => s.content).toList(), ['任务一', '任务二', '任务三']);
  });

  test('滚动计划:单条完成后再补建一条,不清空(不是换批)', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '第一步'}, result: '{"id":"1"}'),
      _tool('TaskUpdate', {'taskId': '1', 'status': 'completed'}),
      _tool('TaskCreate', {'subject': '第二步'}, result: '{"id":"2"}'), // 只有一条且已完成:滚动计划
    ];
    final steps = derivePlanSteps(rows)!;
    expect(steps.map((s) => s.content).toList(), ['第一步', '第二步']);
  });

  test('TaskUpdate deleted → 从面板移除(不是显示成未勾选)', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '要留下的'}, result: '{"id":"1"}'),
      _tool('TaskCreate', {'subject': '垃圾测试条目'}, result: '{"id":"2"}'),
      _tool('TaskUpdate', {'taskId': '2', 'status': 'deleted'}),
    ];
    final steps = derivePlanSteps(rows)!;
    expect(steps.map((s) => s.content).toList(), ['要留下的'],
        reason: 'deleted 的任务必须消失,不能留着当未执行项');
  });

  test('全部删完 → 计划为空,面板收起', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '甲'}, result: '{"id":"1"}'),
      _tool('TaskCreate', {'subject': '乙'}, result: '{"id":"2"}'),
      _tool('TaskUpdate', {'taskId': '1', 'status': 'deleted'}),
      _tool('TaskUpdate', {'taskId': '2', 'status': 'deleted'}),
    ];
    expect(derivePlanSteps(rows), isNull);
  });

  test('TaskList 空快照 → 清空计划(面板收起)', () {
    final rows = <ChatRow>[
      _tool('TaskCreate', {'subject': '做完了的事'}, result: '{"id":"1"}'),
      _tool('TaskUpdate', {'taskId': '1', 'status': 'completed'}),
      _tool('TaskList', {}, result: '{"tasks":[]}'),
    ];
    expect(derivePlanSteps(rows), isNull, reason: '快照为空 = 当前没有计划,旧的不再显示');
  });

  test('没有任务工具 → 退回 TodoWrite 快照;两者皆无 → null', () {
    final todo = <ChatRow>[
      _tool('TodoWrite', {
        'todos': [
          {'content': '甲', 'status': 'completed'},
          {'content': '乙', 'status': 'in_progress'},
        ],
      }),
    ];
    final steps = derivePlanSteps(todo)!;
    expect(steps.length, 2);
    expect(steps[0].completed, isTrue);

    expect(derivePlanSteps(<ChatRow>[const TextRow('普通聊天')]), isNull);
  });
}
