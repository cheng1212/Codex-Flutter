// 聊天页:reversed 列表 + 顶栏(搜索/模型/溢出菜单/任务) + 审批条 + 输入条。
// 布局参考 zremote chat_page(quick chips/选项弹层/SendOrStop),状态走 ZApp。
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File;

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:flutter/rendering.dart'
    show RenderAbstractViewport, RenderSliverMultiBoxAdaptor, ScrollDirection, SliverMultiBoxAdaptorParentData;
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mime/mime.dart';

import '../chat_scroll_anchor.dart';
import '../core/motion.dart';
import '../debug_log.dart';
import '../panel_utils.dart';
import '../session_utils.dart';
import '../state/reducer.dart';
import '../state/zapp.dart';
import '../theme.dart';
import 'tasks_sheet.dart';
import 'text_select_sheet.dart';
import 'toast.dart';
import '../ws.dart';
import 'row_actions.dart';
import 'rows.dart';


/// 单帧行数增长超过这个量,就认定是"换底/加载"而不是"逐条新增":不播入场动画。
/// 阈值取 30:正常流式/工具事件一次只加 1~3 行,远超 30 的跳变必是批量替换。
const int kMaxFreshRows = 30;

/// 入场动画水位推进。返回 [freshFrom](水位起点,只有它之前的行播动画)
/// 与推进后的 [watermark]。
///
/// 为什么要有这个函数:换底时 rows 会一次性暴涨(实测 500 → 6617),若还按旧水位算,
/// 几千行被当成"新行"同时建动画;流式每秒重建几十次 → 动画反复重启 → 整屏 opacity
/// 长期接近 0 = **白屏**(而且数据是好的,看门狗不报 rows=0,极难定位)。
/// 抽出纯函数便于回归。
({int freshFrom, int watermark}) advanceAnimWatermark({
  required int current,
  required int rowCount,
  required bool loading,
}) {
  var wm = current;
  if (loading && rowCount > wm) wm = rowCount; // 历史加载中:不播
  if (rowCount > wm + kMaxFreshRows) wm = rowCount; // 跳变(换底):不播
  final freshFrom = wm.clamp(0, rowCount);
  if (rowCount > wm) wm = rowCount;
  return (freshFrom: freshFrom, watermark: wm);
}

/// 选图上限:30 张(选图器里就设 maxAssets 30 的等价约束,第 31 张点不进去)。
const int kMaxStagedImages = 30;

/// 单次最多带文件数(沿用旧上限,防一次发太多把队列打爆)。
const int kMaxStagedFiles = 9;

/// 上传条自动收起延迟:全部就绪且消息已被消费后,先让「全部已就绪」
/// 停留一小会儿给用户确认,再自动收起,不用手动点 ×。
const Duration kUploadBarAutoHideDelay = Duration(milliseconds: 2500);

/// 上传条是否该自动收起:至少一个未取消任务、全部 ready,且每个任务
/// 的消息都已被消费([consumedIds] 含其 localId)。
/// 有失败/暂停/在途任务时恒为 false——那些必须留在条上给重试入口;
/// 已就绪但消息还没发出去(弹窗取消/发送失败)也不收,队列入口要留着。
bool shouldAutoHideUploadBar(Iterable<UploadTask> tasks, Set<String> consumedIds) {
  final live = tasks.where((t) => t.status != UploadStatus.cancelled).toList();
  return live.isNotEmpty &&
      live.every((t) => t.isDone && consumedIds.contains(t.localId));
}

/// isolate 压缩任务:原图路径 → 压缩后文件大小(字节);-1 = 解码/写盘失败,
/// -2 = 不用压(长边 ≤2048 或 GIF 动图,原图即发)。
/// 必须是顶层函数(compute 要求);解码+缩放+JPEG 编码是纯 CPU 活,主线程做会掉帧。
/// [args] = [原图路径, 输出路径]。
int _compressImageJob(List<String> args) {
  final src = args[0];
  final out = args[1];
  try {
    if (src.toLowerCase().endsWith('.gif')) return -2; // 动图不压,保动画
    final bytes = File(src).readAsBytesSync();
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return -1;
    if (decoded.width <= 2048 && decoded.height <= 2048) return -2;
    final resized = img.copyResize(decoded,
        width: decoded.width >= decoded.height ? 2048 : null,
        height: decoded.height > decoded.width ? 2048 : null);
    final jpg = img.encodeJpg(resized, quality: 80);
    File(out).writeAsBytesSync(jpg);
    return jpg.length;
  } on Object {
    return -1;
  }
}

/// 暂存图片(只存路径不存 bytes):选完先 staging,点发送才开始传。
/// 压缩开关默认开(长边 2048px、JPEG 80%,isolate 里压);原图发送实时重算总大小。
class _StagedImage {
  _StagedImage({required this.path, required this.size, required this.mimeType});
  final String path; // 手机本地原图路径
  final int size; // 原图字节数
  final String mimeType;
  String? compressedPath; // 压缩产物(开关开且已压好)
  int? compressedSize;
  bool compressing = false;

  String get fileName => path.split('/').last.split('\\').last;

  /// 当前开关下的发送路径与大小:开 = 压缩产物(没压好先按原图估),关 = 原图。
  String activePath(bool compress) =>
      (compress && compressedPath != null) ? compressedPath! : path;
  int activeSize(bool compress) =>
      (compress && compressedSize != null) ? compressedSize! : size;
}

class ChatPage extends StatefulWidget {
  final ZApp app;
  final String sessionId;

  const ChatPage({super.key, required this.app, required this.sessionId});

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _input = TextEditingController();
  /// 待发图片(staging:只存路径不存 bytes,点发送才开始传;上限 30 张)。
  final _pendingImages = ValueNotifier<List<_StagedImage>>(const []);

  /// 待发文件(staging:只存本地路径 + 大小,点发送才开始传;上限 9 个)。
  /// 发送时以文本路径随消息告诉 CLI(CLI 在本地可直接读),不走 base64。
  final _pendingFiles = ValueNotifier<List<({String name, String path, int size})>>(const []);

  /// 压缩开关:默认压缩发送(长边 2048px、JPEG 80%,isolate 里压);关 = 原图发送。
  bool _compressImages = true;

  /// 附件上传进行中(点发送后等全部就绪):防重复点发送把同一批发两遍。
  bool _sendingAttachments = false;

  /// 上传总进度条已收起(手动 × 或全部就绪+消息消费后自动收起;
  /// 新上传活动时复位显示)。
  bool _uploadBarHidden = false;

  /// 自动收起计时器:全部就绪且消息已消费后 2.5s 收起。
  /// 只排一次(流式 notify 高频到达,反复重排会永远收不掉);
  /// 新上传活动/手动收起/打开队列抽屉时取消。
  Timer? _uploadBarAutoHideTimer;

  /// 消息已被消费(发出/排队/打断发出)的就绪任务 localId 集合:
  /// 自动收起的门槛。进页面时就已就绪的陈旧任务(上次已发或恢复的)
  /// 也记进来,否则「全部已就绪」会永久挂着;新一轮带附件发送时清空重记。
  final Set<String> _consumedUploadIds = {};

  /// 上次观察到的各任务状态(按 localId):判「新上传活动」
  /// (新任务出现 / 失败暂停被继续)以复位显示,进度 notify 不算。
  final Map<String, UploadStatus> _prevUploadStatus = {};

  /// 上传队列抽屉打开中:抽屉里看队列时不自动收起底下的条,关掉再计时。
  bool _uploadQueueOpen = false;
  final ImagePicker _picker = ImagePicker();
  final ScrollController _listCtrl = ScrollController(); // 「回到底部」药丸
  bool _listAway = false; // 视口离开底部(>60px):显示「回到底部」药丸
  bool _dragging = false; // 用户手指拖动中(补偿跳过,防 jumpTo 杀手势)
  bool _compensateQueued = false; // 本帧已排过补偿(同帧多次 notify 只补一次)
  bool _animatingToBottom = false; // 回到底部动画进行中(此时禁止补偿,防互相打断)
  bool _thinkingExpanded = false; // 流式思考区:展开看全文(默认一行摘要)
  int _animatedUpTo = 0; // 行入场动画水位:已播过入场动画的行数(按行只播一次)
  bool _searching = false; // 聊天内搜索模式(读态:隐藏输入区,结果面板替代消息列表)
  String _searchQuery = '';
  final TextEditingController _searchCtrl = TextEditingController();
  bool _cronsOn = false; // 会话里有活跃定时任务时点亮
  bool _stopping = false; // 已点停止、在等 CLI 落定的窗口期(乐观反馈)
  Timer? _stopTimer; // 停止兜底:超时仍在跑就恢复停止键,允许再按
  String? _thinking; // 思考等级:low/medium/high/off;null = 模型默认(on)
  List<PlanStep>? _stickyPlan; // 计划弹层的粘性缓存:工具行被翻篇也不闪没
  bool _queueExpanded = false; // 排队面板折叠/展开(折叠只显示第一条)

  /// 多选批量复制:长按任意消息 → 菜单「多选」进入。
  /// 收集的是**行对象本身**(按 identical 判身份),不引额外 id —— 与
  /// chat_scroll_anchor.dart 判行身份的做法一致;行被换底重建时选中自然失效,
  /// 这正是我们要的语义(旧行已经不存在了)。
  bool _picking = false;
  final Set<ChatRow> _picked = <ChatRow>{};

  /// 任务中心:子代理 / 后台 / 定时 三 Tab(底部「任务」磁贴呼出)。
  Future<void> _openTasks() async {
    await showModalBottomSheet(
      context: context,
      backgroundColor: ZT.surface,
      isScrollControlled: true,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => TasksSheet(
        app: app,
        sessionId: widget.sessionId,
        rows: List<ToolRow>.from(chat.rows.whereType<ToolRow>()),
      ),
    );
    if (mounted) setState(() {});
  }

  /// 底部快捷条:模型 + 安全/用量/计划/任务/刷新 共 6 个等宽磁贴,放在输入条下方
  /// (用户要求恢复 UI 2.0 之前的位置;顶栏入口同时保留,两处都有)。
  /// 注意第 2 块曾贴错标签:图标 query_stats、文案曾是“思考”,实际打开用量弹层,
  /// 已改成“用量”;思考等级入口仍在模型弹层底部。
  Widget _quickBar(bool planOn, bool taskOn) {
    final tiles = <(IconData, String, String, Color?, bool, VoidCallback)>[
      (Icons.shield_rounded, '安全', '权限模式:${_modeLabel(_mode)}',
          _mode == 'default' ? null : ZT.lemon, false, _pickMode),
      (Icons.query_stats_rounded, '用量', '用量统计',
          chat.usage == null ? null : ZT.aqua, false, _openUsageSheet),
      (Icons.account_tree_rounded, '计划', '执行计划', planOn ? ZT.primary : null,
          false, _openPlanSheet),
      // 任务中心:子代理/后台/定时 三 Tab;任一有活动点亮紫色
      (
        Icons.checklist_rounded,
        '任务',
        _engine == kEngineOpencode ? '后台任务 · 定时任务' : '子代理 · 后台任务 · 定时任务',
        (taskOn || _cronsOn) ? ZT.grape : null,
        false,
        _openTasks,
      ),
      (Icons.refresh_rounded, '刷新', reloadTooltip(_engine), null,
          app.historyLoading, () async {
        final merged = await app.fullReload(widget.sessionId);
        if (mounted) showToast(context, reloadResultLabel(_engine, merged));
      }),
    ];
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 2),
      child: Row(
        children: [
          Expanded(
            child: _QuickTile(
              icon: Icons.bolt_rounded,
              label: _modelLabel(),
              tooltip: '模型:$_model',
              accent: _model == 'default' ? null : ZT.aqua,
              onTap: _pickModel,
            ),
          ),
          for (final (icon, label, tooltip, accent, busy, onTap) in tiles) ...[
            const SizedBox(width: 8),
            Expanded(
              child: _QuickTile(
                icon: icon,
                label: label,
                tooltip: tooltip,
                accent: accent,
                busy: busy,
                onTap: onTap,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 执行计划弹层:从消息流里的 PlanPanel 取最新步骤,粘性缓存防翻篇闪没。
  Future<void> _openPlanSheet() async {
    await showModalBottomSheet(
      context: context,
      backgroundColor: ZT.surface,
      isScrollControlled: true,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(ZT.radius)),
        side: BorderSide(color: ZT.edge),
      ),
      builder: (ctx) => AnimatedBuilder(
        animation: app,
        builder: (ctx, _) {
          final derived = derivePlanSteps(chat.rows);
          if (derived != null) _stickyPlan = derived;
          final steps = derived ?? _stickyPlan;
          return SafeArea(
            child: Container(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(context).size.height * 0.65),
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Icon(Icons.account_tree_rounded, size: 18, color: ZT.primary),
                      const SizedBox(width: 8),
                      const Text('执行计划',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                      const Spacer(),
                      if (steps != null)
                        Text('${steps.where((s) => s.completed).length}/${steps.length}',
                            style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: ZT.primary)),
                    ]),
                    const SizedBox(height: 12),
                    if (steps == null)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 18),
                        child: Text('还没有计划 —— 让它先用 update_plan 列个计划。',
                            style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                      )
                    else
                      Flexible(
                        child: ListView(shrinkWrap: true, children: [
                          for (final step in steps)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    SizedBox(
                                      width: 20,
                                      child: Icon(
                                        step.completed
                                            ? Icons.check_box_rounded
                                            : step.inProgress
                                                ? Icons.indeterminate_check_box_rounded
                                                : Icons.check_box_outline_blank_rounded,
                                        size: 16,
                                        color: step.completed
                                            ? ZT.primary
                                            : step.inProgress
                                                ? ZT.lemon
                                                : ZT.inkFaint,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        step.content,
                                        style: TextStyle(
                                          fontSize: 13,
                                          height: 1.4,
                                          color: step.completed ? ZT.inkFaint : ZT.ink,
                                          decoration: step.completed
                                              ? TextDecoration.lineThrough
                                              : null,
                                          fontWeight: step.inProgress
                                              ? FontWeight.w700
                                              : FontWeight.w400,
                                        ),
                                      ),
                                    ),
                                  ]),
                            ),
                        ]),
                      ),
                  ]),
            ),
          );
        },
      ),
    );
  }

  ZApp get app => widget.app;
  ChatState get chat => app.chat;

  @override
  void initState() {
    super.initState();
    app.addListener(_onApp);
    _anchorSample = null; // 新会话:锚行基线作废(内容整体更换)
    _followLocked = false;
    app.openSession(widget.sessionId);
    _ensureEngineModels();
    // 定时任务徽标进页面拉一次即可;放 build 里会随每帧重绘反复打接口
    app.crons(sessionId: widget.sessionId).then((list) {
      if (mounted && _cronsOn != list.isNotEmpty) setState(() => _cronsOn = list.isNotEmpty);
    });
    // 进页面时就已全部就绪的陈旧任务:短暂停留后自动收起,不永久挂着
    _syncUploadBar();
  }

  @override
  void dispose() {
    _stopTimer?.cancel();
    _uploadBarAutoHideTimer?.cancel();
    app.removeListener(_onApp);
    _input.dispose();
    _pendingImages.dispose();
    _pendingFiles.dispose();
    _listCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  bool _engineModelsRequested = false;

  /// OpenCode 会话进页懒拉它的模型(选择器/模型名要用);会话行还没到时
  /// 先不拉,等 _onApp 里行出现再补。只请求一次,失败由选择器打开时重试。
  void _ensureEngineModels() {
    if (_engineModelsRequested || _session == null) return;
    if (_engine != kEngineOpencode) return;
    _engineModelsRequested = true;
    unawaited(app.ensureModels(_engine));
  }

  void _onApp() {
    if (!mounted) return;
    _ensureEngineModels();
    _syncUploadBar();
    _queueAnchorCheck();
    setState(() {});
  }

  // ── 锚行滚动锚定(对齐 zremote,治「飘来飘去/一闪一闪」)──
  // 旧「内容总高度增量 + jumpTo 一步跳」方案已废,两大缺陷:
  // ① 方向性:历史端内容长高(图片解码/markdown 重排)时,屏幕内容没动、
  //    总高多了 G,按增量补会把用户往历史端推整个 G —— 「飘老远」的根因;
  // ② 观感:jumpTo 直接改 pixels,量到的高度和下一帧实际高度常不一致,
  //    每帧跳一次就是「一闪一闪」。
  // 新方案:以「视口顶可见历史行(行对象 + 视口内 y)」为锚,内容变化前后
  // 锚行 y 差就是该补的位移;身份变了(翻页/换底)重定基线一分不补 ——
  // 换底/翻页防误补由此天然涵盖,不再需要 _compensateRows 三套散装标记。
  // 纯函数(阈值/锁存/步进规划)在 ../chat_scroll_anchor.dart,可单测。

  /// 锚行基线:上次采样(行对象 + 视口内 y);null = 不可锚,重定基线。
  AnchorSample? _anchorSample;
  double _coalescedAnchorDelta = 0; // 帧末合并桶:同帧多触发源只补一次(闪的来源)
  bool _anchorFlushScheduled = false;
  bool _anchorAnimating = false; // 单飞锁:并发 animateTo 互抢目标值就是抖动
  Timer? _anchorAnimTimer;
  bool _followLocked = false; // 「在看历史」锁存:锁存期间内容增长只计未读,不拽人

  /// 内容变化后的锚行检查(post-frame:布局完成后才能量 y)。
  void _queueAnchorCheck() {
    if (_compensateQueued) return;
    _compensateQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _compensateQueued = false;
      if (!mounted || !_listCtrl.hasClients) return;
      _anchorAgainstGrowth();
    });
  }

  void _anchorAgainstGrowth() {
    final next = _sampleTopRow();
    if (next == null) return; // 锚不可用:基线保持原样,不补
    final delta = ViewportAnchor.compensate(prev: _anchorSample, next: next);
    _trackAnchorBaseline(); // 本次采样即新基线:下次变化的对比点
    if (delta == null) return;
    final pos = _listCtrl.position;
    final gap = pos.maxScrollExtent - pos.pixels; // 距最新端
    // 贴底且未锁存:在底部就该自然跟随(新行追加把人往下推是正确行为),锚定退场。
    // 锁存期间即使 gap 很小也必须补 —— 用户就是要停在原地看历史。
    if (gap <= AnchorThresholds.exitPx && !_followLocked) return;
    _queueAnchorGrowth(delta);
  }

  /// 从 [root] 向下找最近的 [RenderAbstractViewport]。
  ///
  /// 为什么不用 [RenderAbstractViewport.of]:`ScrollPosition.context` 的
  /// notificationContext 指向 Scrollable 自己的 RawGestureDetector,而它包在
  /// 视口**外面** —— 拿它向上找永远找不到(debug 断言 / release 抛 TypeError),
  /// 于是每次内容变化都炸一次、锚定形同虚设。向下的第一个视口才是要的那个。
  RenderAbstractViewport? _viewportUnder(RenderObject? root) {
    if (root == null) return null;
    if (root is RenderAbstractViewport) return root;
    RenderAbstractViewport? found;
    root.visitChildren((child) {
      found ??= _viewportUnder(child);
    });
    return found;
  }

  /// 采样视口顶(最旧端)第一条可见**历史行**。头部槽(计划面板/加载提示)
  /// 与流式区(列表外)不锚:头部槽身份不稳,锚它会引入抖动。
  /// 找不到可锚行返回 null,基线保持原样。
  AnchorSample? _sampleTopRow() {
    if (!mounted || !_listCtrl.hasClients) return null;
    final pos = _listCtrl.position;
    if (!pos.hasContentDimensions || !pos.hasPixels) return null;
    final viewport = _viewportUnder(pos.context.notificationContext?.findRenderObject());
    if (viewport == null) return null;
    RenderSliverMultiBoxAdaptor? sliver;
    viewport.visitChildren((child) {
      if (sliver == null && child is RenderSliverMultiBoxAdaptor) sliver = child;
    });
    final box0 = sliver;
    if (box0 == null) return null;
    RenderBox? topChild;
    var topY = double.infinity;
    box0.visitChildren((child) {
      final box = child as RenderBox;
      final y = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
      if (y < topY) {
        topY = y;
        topChild = box;
      }
    });
    final tc = topChild;
    if (tc == null || !tc.hasSize) return null;
    final idx = (tc.parentData as SliverMultiBoxAdaptorParentData).index;
    if (idx == null) return null;
    final rows = chat.rows;
    if (idx < 0 || idx >= rows.length) return null; // 计划面板/会话头槽:不锚
    return AnchorSample(rows[rows.length - 1 - idx], topY); // 行对象即身份(identical)
  }

  /// 滚动期间基线实时跟随:手势/惯性/程序化滚动引起的锚行 y 变化全部吞进
  /// 基线,绝不进补偿 —— 否则停稳后的第一帧会把整个滚动距离当「内容增量」
  /// 回放一遍,视口被拽回滚动前。
  void _trackAnchorBaseline() {
    final next = _sampleTopRow();
    if (next != null) _anchorSample = next;
  }

  /// 补偿量进帧末合并桶(同帧多触发源各算一次会跳两次)。
  void _queueAnchorGrowth(double growth) {
    if (growth <= 0) return;
    _coalescedAnchorDelta += growth;
    if (_anchorFlushScheduled) return;
    _anchorFlushScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _anchorFlushScheduled = false;
      final delta = _coalescedAnchorDelta;
      _coalescedAnchorDelta = 0;
      if (!mounted || _dragging || _animatingToBottom) return;
      // 贴底且未锁存:在底部自然跟随,不补
      final pos = _listCtrl.position;
      final gap = pos.maxScrollExtent - pos.pixels;
      if (gap <= AnchorThresholds.exitPx && !_followLocked) return;
      _applyAnchorGrowth(delta);
    });
  }

  /// 补偿落位:阈值过滤 + 单步上限 + 短动画(闪烁修复核心)+ 单飞锁。
  void _applyAnchorGrowth(double growth) {
    if (!_listCtrl.hasClients) return;
    final pos = _listCtrl.position;
    if (!pos.hasContentDimensions || !pos.hasPixels) return;
    if (pos.userScrollDirection != ScrollDirection.idle) return; // 惯性中不打断
    final step = AnchorMath.plan(growth);
    if (step.delta == 0 && step.leftover == 0) return;
    if (_anchorAnimating) {
      _coalescedAnchorDelta += growth; // 并进桶里,动画结束再走
      _scheduleAnchorFlush();
      return;
    }
    if (step.leftover > 0) {
      _coalescedAnchorDelta += step.leftover; // 超上限的欠账留给下一帧
      _scheduleAnchorFlush();
    }
    final target = (pos.pixels + step.delta).clamp(0.0, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() < AnchorMath.minStepPx) return;
    _anchorAnimating = true;
    _anchorAnimTimer?.cancel();
    _anchorAnimTimer = Timer(Duration(milliseconds: step.durationMs), () {
      _anchorAnimating = false;
      if (_coalescedAnchorDelta.abs() >= AnchorMath.minStepPx) _scheduleAnchorFlush();
    });
    pos.animateTo(target, duration: Duration(milliseconds: step.durationMs), curve: Curves.linear);
  }

  void _scheduleAnchorFlush() {
    if (_anchorFlushScheduled) return;
    _anchorFlushScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _anchorFlushScheduled = false;
      final delta = _coalescedAnchorDelta;
      _coalescedAnchorDelta = 0;
      if (!mounted || _dragging || _animatingToBottom) return;
      if (delta.abs() >= AnchorMath.minStepPx) _applyAnchorGrowth(delta);
    });
  }

  /// 回到底部:动画期间**禁止锁位补偿**。
  /// 补偿用的 jumpTo 会 goIdle 掉进行中的动画 —— 两者互相打断时动画永远到不了 0,
  /// 表现就是"点了回到底部卡住"(实测反馈;卡住只能重启)。
  Future<void> _toBottom() async {
    if (!_listCtrl.hasClients || _animatingToBottom) return;
    _followLocked = false; // 回到底部 = 解除「在看历史」锁存
    _anchorSample = null; // 锚行基线作废(视口内容已换)
    setState(() => _animatingToBottom = true);
    try {
      await _listCtrl.animateTo(0,
          duration: kDurPage, curve: kCurveOut);
    } on Object catch (e) {
      ZLog.w('scroll', 'animateTo 失败: $e', dedupeKey: 'toBottom');
    } finally {
      if (mounted) setState(() => _animatingToBottom = false);
    }
  }

  // ---------------------------------------------------------------- 会话信息

  Map<String, dynamic>? get _session {
    for (final s in app.sessions) {
      if ('${s['id']}' == widget.sessionId) return s;
    }
    return null;
  }

  String get _title {
    final s = _session;
    final t = s?['title'];
    return t == null || '$t'.isEmpty ? '会话' : '$t';
  }

  String get _model {
    final s = _session;
    final m = s?['model'];
    return m == null || '$m'.isEmpty ? 'default' : '$m';
  }

  String get _mode {
    final s = _session;
    // 旧版存下的 acceptEdits/auto 在 Codex 没有对应物,按 default 显示与发送
    return normalizePermissionMode(s?['permissionMode'] ?? s?['permission_mode']);
  }

  /// 本会话引擎:缺失/未知按 Codex(旧会话迁移口径)。
  String get _engine => engineOf(_session ?? const {});

  String _modeLabel(String mode) => permissionModeLabel(mode, engine: _engine);

  /// 思考等级是 Codex 推理强度;OpenCode 不广告 efforts,发送时不带。
  String? get _effectiveThinking => _engine == kEngineOpencode ? null : _thinking;

  // ---------------------------------------------------------------- 动作

  /// 发送:文本 + 待发附件。附件点发送才开始传(选图/选文件时不传):
  /// 先起跑全部上传(队列条实时显示进度),全部就绪后把服务端路径随消息发出,
  /// 失败/暂停的留在队列里给重试,不静默丢附件。
  Future<void> _send() async {
    if (_sendingAttachments) {
      showToast(context, '附件发送处理中,请稍候');
      return;
    }
    // A-H2:发送开始就捕获目标会话;后面每段等待(大文件确认/附件上传/
    // 排队打断弹窗)之后都复核,切了会话就中止发送、保留输入区内容,
    // 绝不把消息发进新会话。
    final sendSid = widget.sessionId;
    if (app.currentSessionId != sendSid) {
      showToast(context, '会话已切换,消息未发送,内容已保留');
      return;
    }
    final text = _input.text.trim();
    final stagedImages = List.of(_pendingImages.value);
    final stagedFiles = List.of(_pendingFiles.value);
    if (text.isEmpty && stagedImages.isEmpty && stagedFiles.isEmpty) return;
    // 空文字 + 有附件:补默认指令再发,绝不把空 prompt 交给 CLI(否则 CLI 读 stdin
    // 拿不到 prompt 就报错);两个发送分支共用同一份 effectiveText,用户气泡里
    // 显示的就是实际发出去的话。
    final effectiveText = text.isEmpty
        ? (stagedImages.isNotEmpty && stagedFiles.isNotEmpty
            ? '请查看我上传的图片和文件，并确认你能打开它们。'
            : stagedImages.isNotEmpty
                ? '请查看我上传的图片，并确认你能打开它们。'
                : '请查看我上传的文件，并确认你能打开它们。')
        : text;
    // >100MB 先确认:本机无移动数据探针,>100MB 一律先问一句(宁可多问,不断流量)。
    final totalBytes = stagedFiles.fold<int>(0, (a, f) => a + f.size) +
        stagedImages.fold<int>(0, (a, i) => a + i.activeSize(_compressImages));
    if (totalBytes > 100 * 1024 * 1024) {
      final go = await _confirmLargeUpload(totalBytes);
      if (!go || !mounted) return;
      if (app.currentSessionId != sendSid) {
        showToast(context, '会话已切换,消息未发送,内容已保留');
        return;
      }
    }
    _sendingAttachments = true;
    if (stagedImages.isNotEmpty || stagedFiles.isNotEmpty) {
      // 新一轮上传活动:复位显示、取消待收起计时、消费记录清空重记
      // (复用已就绪任务重发时,旧消费记录不能让它在新消息发出前就收起)。
      // 纯文本发送不是上传活动,不把已收起的条复活。
      _uploadBarAutoHideTimer?.cancel();
      _uploadBarAutoHideTimer = null;
      _consumedUploadIds.clear();
      if (_uploadBarHidden) setState(() => _uploadBarHidden = false);
    }
    try {
      final tasks = <UploadTask>[];
      // A-H3:起跑失败的附件逐个记名;只要有一个失败就整条消息不发,
      // 输入框与暂存区原样保留可重试——绝不静默丢掉失败附件把消息
      // 发出去,全部失败也不退化成纯文本/默认指令。
      final startFailures = <String>[];
      for (final f in stagedFiles) {
        try {
          tasks.add(await app.startUpload(f.path,
              fileName: f.name, kind: 'file', expectedSessionId: sendSid));
        } on Object {
          startFailures.add(f.name);
        }
      }
      for (final im in stagedImages) {
        try {
          tasks.add(await app.startUpload(im.activePath(_compressImages),
              fileName: im.fileName,
              kind: 'image',
              mimeType: im.mimeType,
              expectedSessionId: sendSid));
        } on Object {
          startFailures.add(im.fileName);
        }
      }
      final failureToast = attachmentStartFailureToast(startFailures);
      if (failureToast != null) {
        if (mounted) showToast(context, failureToast);
        return;
      }
      if (tasks.isEmpty) {
        // 没有附件:按纯文本走老路;空文字且无附件可发时直接返回,
        // 不把空 prompt 发给模型。(有附件但全部起跑失败已在上面中止。)
        if (effectiveText.isEmpty) return;
        _sendTextOnly(effectiveText,
            capturedText: text, sentImages: stagedImages, sentFiles: stagedFiles, sendSid: sendSid);
        return;
      }
      // 等全部就绪(中途失败/暂停也落定,不无限等)
      final allReady = await app.waitForUploadsReady(tasks);
      if (!mounted) return;
      if (app.currentSessionId != sendSid) {
        // A-H2:上传等待期间切了会话——附件已传到原会话(没传错),
        // 但消息不发、输入区保留,回原会话可直接重发(任务会复用)。
        showToast(context, '会话已切换,消息未发送,内容已保留');
        return;
      }
      if (!allReady) {
        showToast(context, '有文件还没传完,去上传队列里继续或重试');
        return;
      }
      final filePaths = [for (final t in tasks) if (t.kind == 'file') t.serverPath ?? ''];
      filePaths.removeWhere((p) => p.isEmpty);
      // 服务端路径与本地回显路径同序成对(本地路径 = 实际上传的那份,
      // 即暂存图的 activePath):WS 发服务端路径,气泡读本地副本。
      final imagePairs = [
        for (final t in tasks)
          if (t.kind == 'image' && (t.serverPath ?? '').isNotEmpty) (server: t.serverPath!, local: t.localPath),
      ];
      final imagePaths = [for (final pair in imagePairs) pair.server];
      final echoImages = [for (final pair in imagePairs) pair.local];
      final readyCount = filePaths.length + imagePaths.length;
      if (chat.running) {
        // 正在回复:与纯文本一致,弹排队/打断二选一(附件已传完,路径随消息走)
        final consumed = await _showRunConflictDialog(effectiveText, filePaths, imagePaths,
            echoImages: echoImages, capturedText: text, sentImages: stagedImages, sentFiles: stagedFiles, sendSid: sendSid);
        if (consumed) {
          _noteUploadMessageConsumed();
          app.noteUploadsReady(readyCount);
        }
        return;
      }
      final ok = app.sendChat(effectiveText,
          model: _model, permissionMode: _mode, thinking: _effectiveThinking, filePaths: filePaths, imagePaths: imagePaths, echoImages: echoImages, expectedSessionId: sendSid);
      if (ok) {
        _clearSentComposer(sentText: text, sentImages: stagedImages, sentFiles: stagedFiles);
        _noteUploadMessageConsumed();
        app.noteUploadsReady(readyCount);
        // 不弹“发送成功”:消息出现在列表里本身就是确认,不用再浮一层。
      } else {
        showToast(context, '发送失败:原文已留在输入框');
      }
    } finally {
      _sendingAttachments = false;
    }
  }

  /// 纯文本发送(无附件时 _send 的快路):正在回复则弹排队/打断二选一。
  void _sendTextOnly(String text,
      {required String capturedText,
      List<_StagedImage> sentImages = const [],
      List<({String name, String path, int size})> sentFiles = const [],
      required String sendSid}) {
    if (app.currentSessionId != sendSid) {
      showToast(context, '会话已切换,消息未发送,内容已保留');
      return;
    }
    if (chat.running) {
      _showRunConflictDialog(text, const [], const [],
          capturedText: capturedText, sentImages: sentImages, sentFiles: sentFiles, sendSid: sendSid);
      return;
    }
    _stopping = false;
    final ok = app.sendChat(text,
        model: _model, permissionMode: _mode, thinking: _effectiveThinking, expectedSessionId: sendSid);
    if (ok) {
      _clearSentComposer(sentText: capturedText, sentImages: sentImages, sentFiles: sentFiles);
    } else {
      showToast(context,
          app.currentSessionId != sendSid ? '会话已切换,消息未发送,内容已保留' : '发送失败:原文已留在输入框');
    }
  }

  /// >100MB 确认弹层:可能走移动数据,先问一句再开始传。
  Future<bool> _confirmLargeUpload(int totalBytes) async {
    final size = UploadTask.formatBytes(totalBytes);
    final go = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) => zDialog(
        title: '文件较大',
        icon: Icons.warning_amber_rounded,
        content: Text(
          '这次要上传 $size,可能使用移动数据,是否继续?',
          style: TextStyle(fontSize: 13.5, height: 1.5, color: ZT.inkSoft),
        ),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(dialogContext, false)),
          dialogAction('继续上传', primary: true, onPressed: () => Navigator.pop(dialogContext, true)),
        ],
      ),
    );
    return go == true;
  }

  /// 只清掉已发出的那部分:上传等待期间用户新打的字/新选的附件保留。
  /// 文本:当前输入与发送时捕获一致才清,改过就整段保留。
  /// 附件:按身份(图片)/值(文件)逐个移除已发的,新加的留下。
  void _clearSentComposer(
      {required String sentText,
      List<_StagedImage> sentImages = const [],
      List<({String name, String path, int size})> sentFiles = const []}) {
    if (_input.text.trim() == sentText) _input.clear();
    if (sentImages.isNotEmpty) {
      _pendingImages.value = remainingAfterSent(_pendingImages.value, sentImages, identical);
    }
    if (sentFiles.isNotEmpty) {
      _pendingFiles.value = remainingAfterSent(_pendingFiles.value, sentFiles, (a, b) => a == b);
    }
    HapticFeedback.lightImpact();
    // 输入区真空了才收键盘;还有新内容就别打断用户继续打字
    if (_input.text.isEmpty && _pendingImages.value.isEmpty && _pendingFiles.value.isEmpty) {
      FocusScope.of(context).unfocus();
    }
  }

  /// 正在回复时点发送:中央弹窗二选一——排队(等回复结束自动推)或立即发送(打断当前)。
  /// 附件已在 _send 里传完(路径字段随消息进队),这里只处理文本与路径字段。
  /// 返回消息是否已被消费(排队/发出);取消或重复入队返回 false,输入区原样保留。
  Future<bool> _showRunConflictDialog(String text, List<String> filePaths, List<String> imagePaths,
      {List<String> echoImages = const [],
      required String capturedText,
      List<_StagedImage> sentImages = const [],
      List<({String name, String path, int size})> sentFiles = const [],
      required String sendSid}) async {
    final choice = await showDialog<String>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) => zDialog(
        title: '会话正在回复',
        icon: Icons.hourglass_top_rounded,
        content: Text(
          '这条消息要排队等回复结束,还是打断当前回复立即发送?',
          style: TextStyle(fontSize: 13.5, height: 1.5, color: ZT.inkSoft),
        ),
        actions: [
          dialogAction('排队', onPressed: () => Navigator.pop(dialogContext, 'queue')),
          dialogAction('立即发送', primary: true, onPressed: () => Navigator.pop(dialogContext, 'now')),
        ],
      ),
    );
    if (!mounted || choice == null) return false;
    // A-H2:弹窗等待期间切了会话就中止,排队/打断都不落到新会话
    if (app.currentSessionId != sendSid) {
      showToast(context, '会话已切换,消息未发送,内容已保留');
      return false;
    }
    if (choice == 'queue') {
      final r = app.enqueue(text,
          filePaths: filePaths, imagePaths: imagePaths, echoImages: echoImages, expectedSessionId: sendSid);
      if (r == 'duplicate') {
        showToast(context, '队列里已有相同消息,没有重复加入');
        return false;
      }
      if (r == 'session-changed') {
        showToast(context, '会话已切换,消息未发送,内容已保留');
        return false;
      }
      _clearSentComposer(sentText: capturedText, sentImages: sentImages, sentFiles: sentFiles);
      showToast(context, '已排队,回复结束后自动发送');
      return true;
    } else if (choice == 'now') {
      // 打断是异步的(等回合落定再发):只在真的发出后才清空,失败留文。
      // A-H2:interruptAndSend 内部再复核会话,等待期间切走返回 false。
      final ok = await app.interruptAndSend(text,
          model: _model, permissionMode: _mode, thinking: _effectiveThinking, filePaths: filePaths, imagePaths: imagePaths, echoImages: echoImages, expectedSessionId: sendSid);
      if (!mounted) return false;
      if (ok) {
        _clearSentComposer(sentText: capturedText, sentImages: sentImages, sentFiles: sentFiles);
        showToast(context, '正在打断当前回复…');
        return true;
      } else {
        showToast(context,
            app.currentSessionId != sendSid ? '会话已切换,消息未发送,内容已保留' : '发送失败:原文已留在输入框');
        return false;
      }
    }
    return false;
  }

  /// 附件入口弹层:拍照 / 相册 / 文件 三选一(点选即执行)。
  /// 顶部常驻限制小字:图片最多 30 张 · 单个文件最大 1GB。
  Future<void> _showAttachSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: ZT.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          sheetHandle(),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 10, 6),
            child: Row(children: [
              Icon(Icons.attach_file_rounded, size: 18, color: ZT.primary),
              const SizedBox(width: 8),
              const Text('添加附件', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const Spacer(),
              IconButton(
                tooltip: '关闭',
                icon: const Icon(Icons.close_rounded, size: 20),
                onPressed: () => Navigator.pop(sheetContext),
              ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text('图片最多 30 张 · 单个文件最大 1GB',
                  style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.photo_camera_outlined),
            title: const Text('拍照', style: TextStyle(fontSize: 14)),
            onTap: () {
              Navigator.pop(sheetContext);
              _pickImagesFromGallery(camera: true);
            },
          ),
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('从相册选择图片', style: TextStyle(fontSize: 14)),
            onTap: () {
              Navigator.pop(sheetContext);
              _pickImagesFromGallery();
            },
          ),
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: const Text('上传文件(PDF/文档/任意)', style: TextStyle(fontSize: 14)),
            onTap: () {
              Navigator.pop(sheetContext);
              _pickAndUploadFiles();
            },
          ),
        ]),
      ),
    );
  }

  /// 文件选择(file_picker)→ 暂存待发(点发送才开始传)。
  /// 大小预检(lengthSync 元数据优先):超限不读字节,人话报错并给替换入口(重新选)。
  Future<void> _pickAndUploadFiles() async {
    if (_pendingFiles.value.length >= kMaxStagedFiles) {
      if (mounted) showToast(context, '一次最多 $kMaxStagedFiles 个文件');
      return;
    }
    // 12.x: pickFiles 返回 List<PlatformFile>(非 null);逐个转 XFile
    final result = await FilePicker.pickFiles();
    if (result.isEmpty) return;
    var added = 0;
    for (final pf in result.take(kMaxStagedFiles - _pendingFiles.value.length)) {
      final knownLen = pf.lengthSync();
      final size = knownLen ?? await pf.xFile.length();
      if (size > kMaxUploadBytes) {
        if (mounted) showToast(context, '${pf.name} 是 ${UploadTask.formatBytes(size)},单个文件最大 1GB');
        continue;
      }
      final next = [..._pendingFiles.value, (name: pf.name, path: pf.xFile.path, size: size)];
      _pendingFiles.value = next;
      added++;
    }
    if (added > 0) unawaited(HapticFeedback.lightImpact()); // 选文件成功轻震
    if (mounted && added == 0 && result.isNotEmpty) {
      showToast(context, '没有可添加的文件');
    }
  }

  /// 相册选图(支持多选)→ 暂存路径(点发送才开始传,走 REST 分块上传,不走 WS data URI)。
  /// 上限 30 张:选图器里即卡 maxAssets 语义(剩余张数),第 31 张点不进去并提示。
  Future<void> _pickImagesFromGallery({bool camera = false}) async {
    final remaining = kMaxStagedImages - _pendingImages.value.length;
    if (remaining <= 0) {
      if (mounted) showToast(context, '最多选 $kMaxStagedImages 张');
      return;
    }
    try {
      final picked = camera
          ? await (_picker.pickImage(source: ImageSource.camera))
              .then((f) => f == null ? <XFile>[] : <XFile>[f])
          : await _picker.pickMultiImage(limit: remaining);
      if (picked.isEmpty) return;
      final staged = <_StagedImage>[];
      for (final p in picked) {
        final size = await p.length();
        staged.add(_StagedImage(
            path: p.path, size: size, mimeType: lookupMimeType(p.path) ?? 'image/jpeg'));
      }
      _pendingImages.value = [..._pendingImages.value, ...staged];
      unawaited(HapticFeedback.lightImpact()); // 选图成功轻震
      // 默认压缩:后台逐张压(长边 2048/JPEG 80),压好即更新总大小;失败留原图
      if (_compressImages) {
        for (final im in staged) {
          unawaited(_compressStaged(im));
        }
      }
    } on Object catch (e) {
      if (mounted) showToast(context, '选图失败: $e');
    }
  }

  /// 暂存图后台压缩(isolate):产物写系统临时目录,不动原图。
  Future<void> _compressStaged(_StagedImage im) async {
    if (im.compressing || im.compressedPath != null) return;
    im.compressing = true;
    try {
      final out = '${Directory.systemTemp.path}/codex-compressed-${DateTime.now().microsecondsSinceEpoch}-${im.fileName.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')}.jpg';
      final size = await compute(_compressImageJob, [im.path, out]);
      if (size > 0) {
        im.compressedPath = out;
        im.compressedSize = size;
        if (mounted) {
          _pendingImages.value = [..._pendingImages.value]; // 触发总大小重算
        }
      }
      // -1 失败/-2 不用压:都留原图,不报错打扰用户
    } on Object {
      // 压缩失败留原图
    } finally {
      im.compressing = false;
    }
  }

  /// 压缩开关切换:开 → 没压过的暂存图后台补压;关 → 立即按原图重算总大小。
  void _setCompressImages(bool on) {
    if (_compressImages == on) return;
    setState(() => _compressImages = on);
    if (on) {
      for (final im in _pendingImages.value) {
        unawaited(_compressStaged(im));
      }
    }
  }

  /// 模型选择弹层:选模型(分组)→ 思考等级(随模型动态变档位)→ 完成。
  Future<void> _pickModel() async {
    final current = _model;
    final engine = _engine;
    // 本引擎分组还没拉到/不可用就现拉一次(只拉自己的,绝不串台)
    if (app.modelGroupsFor(engine).isEmpty || !app.modelsAvailableFor(engine)) {
      try {
        await app.apiGroups(engine: engine);
      } on Object {
        // 拉不到就退回已有缓存/空态,弹层里如实显示原因
      }
    }
    if (!mounted) return;
    final sheetHeight = MediaQuery.of(context).size.height * 0.75;
    final picked = await showModalBottomSheet<(String, String?)>(
      context: context,
      backgroundColor: ZT.surface,
      isScrollControlled: true,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => SafeArea(
        child: Container(
          constraints: BoxConstraints(maxHeight: sheetHeight),
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
          child: Column(children: [
            sheetHandle(),
            Expanded(
              child: _ModelThinkingSheet(
                groups: app.modelGroupsFor(engine),
                currentModel: current,
                currentThinking: _effectiveThinking,
                engine: engine,
                error: app.modelsAvailableFor(engine)
                    ? null
                    : app.modelsErrorFor(engine),
              ),
            ),
          ]),
        ),
      ),
    );
    if (picked == null) return;
    final (model, thinking) = picked;
    if (model != current) await app.patchSession(widget.sessionId, model: model);
    if (!mounted) return;
    setState(() => _thinking = thinking);
  }

  Future<void> _pickMode() async {
    final modes = permissionModesFor(_engine);
    final current = _mode;
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: ZT.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => SafeArea(
        child: Container(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            sheetHandle(),
            Row(children: [
              Icon(Icons.shield_rounded, size: 18, color: ZT.lemon),
              SizedBox(width: 8),
              Text('权限模式 · ${engineLabel(_engine)}',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const Spacer(),
              IconButton(
                tooltip: '关闭',
                icon: const Icon(Icons.close_rounded, size: 20),
                onPressed: () => Navigator.pop(ctx),
              ),
            ]),
            const SizedBox(height: 10),
            for (final (value, label, desc) in modes)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: _OptionRow(
                  name: value == current ? '$label(当前)' : label,
                  desc: desc,
                  selected: value == current,
                  accent: ZT.lemon,
                  onTap: () => Navigator.pop(ctx, value),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
    if (picked == null || picked == current) return;
    await app.patchSession(widget.sessionId, permissionMode: picked);
    // 跨会话记忆:下个新建会话自动沿用,不用每次重选「完全访问」
    await app.rememberPermissionMode(picked);
  }

  // ---------------------------------------------------------------- 顶栏

  /// 标题旁的状态点颜色:断连红 / 待审批黄 / 运行中主色 / 空闲青。
  Color _statusDotColor() {
    if (app.socket.state != ZSocketState.open) return ZT.rose;
    if (chat.pendingPermission != null) return ZT.lemon;
    if (chat.running) return ZT.primary;
    return ZT.aqua;
  }

  /// 溢出菜单(原底部快捷条的其余磁贴都收进这里):权限模式首项,带当前模式小字。
  Widget _overflowMenu() {
    return PopupMenuButton<String>(
      tooltip: '更多',
      icon: const Icon(Icons.more_vert_rounded, size: 22),
      onSelected: (v) => unawaited(_onOverflowAction(v)),
      itemBuilder: (ctx) => [
        PopupMenuItem<String>(
          value: 'mode',
          height: 56,
          child: Row(children: [
            Icon(Icons.shield_rounded, size: 20,
                color: _mode == 'default' ? ZT.inkSoft : ZT.lemon),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('权限模式',
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: ZT.ink)),
                    Text(_modeLabel(_mode), style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                  ]),
            ),
          ]),
        ),
        _overflowItem('refresh', Icons.refresh_rounded,
            _engine == kEngineOpencode ? '刷新会话记录' : '刷新(全量重载)'),
        _overflowItem('export', Icons.ios_share_rounded, '导出会话'),
        if (_engine != kEngineOpencode)
          _overflowItem('compress', Icons.compress_rounded, '压缩上下文'),
        _overflowItem('settings', Icons.settings_outlined, '会话设置'),
        _overflowItem('usage', Icons.query_stats_rounded, '用量信息'),
      ],
    );
  }

  PopupMenuItem<String> _overflowItem(String value, IconData icon, String label) {
    return PopupMenuItem<String>(
      value: value,
      child: Row(children: [
        Icon(icon, size: 20, color: ZT.inkSoft),
        const SizedBox(width: 10),
        Text(label, style: TextStyle(fontSize: 14, color: ZT.ink)),
      ]),
    );
  }

  Future<void> _onOverflowAction(String value) async {
    switch (value) {
      case 'mode':
        await _pickMode();
      case 'refresh':
        await _fullReload();
      case 'export':
        await _exportSession();
      case 'compress':
        await _confirmCompact();
      case 'settings':
        await _openSessionSettings();
      case 'usage':
        await _openUsageSheet();
    }
  }

  /// 全量重载:Codex 从转录补回;OpenCode 只重载服务器记录(文案随引擎)。
  Future<void> _fullReload() async {
    final merged = await app.fullReload(widget.sessionId);
    if (!mounted) return;
    showToast(context, reloadResultLabel(_engine, merged));
  }

  /// 任务图标:有子代理/后台/定时活动时右上角亮紫点(原底部快捷条「任务」磁贴)。
  Widget _tasksButton(bool active) {
    return Stack(children: [
      IconButton(
        tooltip: '任务',
        icon: const Icon(Icons.checklist_rounded, size: 22),
        onPressed: _openTasks,
      ),
      if (active)
        Positioned(
          right: 9,
          top: 9,
          child: Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: ZT.grape,
              shape: BoxShape.circle,
              border: Border.all(color: ZT.surface, width: 1.5),
            ),
          ),
        ),
    ]);
  }

  /// 导出会话 markdown:全文可滚动查看 + 一键复制(与会话页导出同口径)。
  Future<void> _exportSession() async {
    final id = widget.sessionId;
    final title = _title;
    await showModalBottomSheet(
      context: context,
      backgroundColor: ZT.surface,
      isScrollControlled: true,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => SafeArea(
        child: FutureBuilder<({String filename, String markdown})?>(
          future: app.exportSession(id),
          builder: (ctx, snap) {
            final out = snap.data;
            return Container(
              constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.65),
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                sheetHandle(),
                Row(children: [
                  Icon(Icons.ios_share_rounded, size: 18, color: ZT.aqua),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('导出 · $title',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                  ),
                  if (out != null)
                    IconButton(
                      tooltip: '复制全文',
                      icon: const Icon(Icons.content_copy_rounded, size: 20),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: out.markdown));
                        showToast(ctx, '已复制到剪贴板');
                      },
                    ),
                  IconButton(
                    tooltip: '关闭',
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ]),
                const SizedBox(height: 8),
                Flexible(
                  child: out == null
                      ? Text('导出失败,请稍后再试。', style: TextStyle(fontSize: 12.5, color: ZT.inkSoft))
                      : SingleChildScrollView(
                          child: SelectableText(out.markdown,
                              style: TextStyle(fontSize: 12.5, height: 1.5, color: ZT.ink)),
                        ),
                ),
              ]),
            );
          },
        ),
      ),
    );
  }

  /// 会话设置:改名 + 只读信息(模型/权限模式/工作目录)。
  Future<void> _openSessionSettings() async {
    final s = _session;
    final ctrl = TextEditingController(text: _title == '会话' ? '' : _title);
    await showModalBottomSheet(
      context: context,
      backgroundColor: ZT.surface,
      isScrollControlled: true,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
              18, 14, 18, 18 + MediaQuery.of(ctx).viewInsets.bottom),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            sheetHandle(),
            Row(children: [
              Icon(Icons.settings_outlined, size: 18, color: ZT.primary),
              const SizedBox(width: 8),
              const Text('会话设置', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const Spacer(),
              IconButton(
                tooltip: '关闭',
                icon: const Icon(Icons.close_rounded, size: 20),
                onPressed: () => Navigator.pop(ctx),
              ),
            ]),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              style: TextStyle(fontSize: 14, color: ZT.ink),
              decoration: InputDecoration(
                labelText: '会话名称',
                hintText: '给会话起个名字',
                border: const OutlineInputBorder(),
                focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: ZT.primary, width: 1.4)),
              ),
            ),
            const SizedBox(height: 12),
            _infoRow('引擎', engineLabel(_engine)),
            _infoRow('模型', _modelLabel()),
            _infoRow('权限模式', _modeLabel(_mode)),
            _infoRow('工作目录', '${s?['cwd'] ?? '—'}'),
            const SizedBox(height: 14),
            BigButton(
              label: '保存',
              icon: Icons.check_rounded,
              onPressed: () async {
                final t = ctrl.text.trim();
                if (t.isNotEmpty && t != _title) {
                  try {
                    await app.patchSession(widget.sessionId, title: t);
                  } on Object catch (e) {
                    if (mounted) showToast(context, '重命名失败: $e');
                    return;
                  }
                }
                if (ctx.mounted) Navigator.pop(ctx);
              },
            ),
          ]),
        ),
      ),
    );
    ctrl.dispose();
  }

  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(children: [
        SizedBox(
          width: 76,
          child: Text(label, style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
        ),
        Expanded(
          child: Text(value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ZT.ink)),
        ),
      ]),
    );
  }

  /// 用量面板:最近一轮走 WS 实时状态,累计/上下文快照/构成走 REST 聚合。
  Future<void> _openUsageSheet() async {
    final summaryFuture = app.sessionUsage(widget.sessionId); // 打开时拉一次,不随重建刷
    await showModalBottomSheet(
      context: context,
      backgroundColor: ZT.surface,
      isScrollControlled: true,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => SafeArea(
        child: AnimatedBuilder(
          animation: app,
          builder: (ctx, _) {
            final u = chat.usage;
            return FutureBuilder<Map<String, dynamic>?>(
              future: summaryFuture,
              builder: (ctx, snap) {
                final agg = snap.data;
                final totals = (agg?['totals'] as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{};
                final last = (agg?['last'] as Map?)?.cast<String, dynamic>();
                final composition = (agg?['composition'] as List?) ?? const [];
                final tools = (agg?['tools'] as List?) ?? const [];
                final runs = (agg?['runs'] as num?)?.toInt() ?? 0;
                // 上下文占用:实时(message_start)优先 → 上一轮落库的真实值 →
                // REST 里最近一次快照。口径是"最近一次 API 请求的 prompt 大小",
                // 不是整轮累计,所以不会出现 >100% 的越界值。
                final liveCtx = chat.effectiveContextTokens;
                final ctxTokens = liveCtx > 0
                    ? liveCtx
                    : ((last?['contextTokens'] as num?)?.toInt() ?? 0);
                final ctxWindow = (u?.contextWindow ?? 0) > 0
                    ? u!.contextWindow
                    : ((last?['contextWindow'] as num?)?.toInt() ?? 0);
                final hitRate = (u != null && liveCtx > 0) ? u.cacheHitRate : null;
                final totalBytes = composition.fold<int>(
                    0, (s, c) => s + (((c as Map)['bytes'] as num?) ?? 0).toInt());
                return Container(
                  constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(ctx).size.height * 0.65),
                  padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
                  child: SingleChildScrollView(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                      sheetHandle(),
                      Row(children: [
                        Icon(Icons.query_stats_rounded, size: 18, color: ZT.aqua),
                        const SizedBox(width: 8),
                        Text('用量信息',
                            style: TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w700, color: ZT.ink)),
                        const Spacer(),
                        IconButton(
                          tooltip: '关闭',
                          icon: const Icon(Icons.close_rounded, size: 20),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ]),
                      const SizedBox(height: 12),
                      // —— 上下文:大环形窗口占用 + 三项指标(参考稿布局)——
                      _usageSection('用量统计', [
                        Row(children: [
                          _usageRing(ctxTokens, ctxWindow),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(children: [
                              _statLine(Icons.layers_rounded, ZT.aqua, '上下文',
                                  ctxWindow > 0
                                      ? '${_fmtTokens(ctxTokens)} / ${_fmtTokens(ctxWindow)}'
                                      : _fmtTokens(ctxTokens)),
                              _statLine(Icons.bolt_rounded, ZT.lemon, '缓存命中率',
                                  hitRate != null ? '${(hitRate * 100).toStringAsFixed(1)}%' : '—'),
                              // Codex 不回报单轮输出上限(恒 0):没有就不占一行
                              if ((u?.maxOutputTokens ?? 0) > 0)
                                _statLine(Icons.upload_rounded, ZT.grape, '单轮输出上限', _fmtTokens(u!.maxOutputTokens)),
                            ]),
                          ),
                        ]),
                        if (ctxTokens == 0)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text('还没有用量数据;发一条消息跑完一轮后这里会有完整统计。',
                                style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                          ),
                        if (app.lastCompact != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                                '上次压缩 ${_fmtTokens(app.lastCompact!.pre)} → '
                                '${_fmtTokens(app.lastCompact!.post)}'
                                '(${app.lastCompact!.trigger == 'auto' ? '自动' : '手动'})',
                                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: ZT.aqua)),
                          ),
                      ]),
                      // —— 最近一轮(WS 实时)——
                      if (u != null)
                        _usageSection('最近一轮详情', [
                          _statGrid([
                            (Icons.login_rounded, ZT.aqua, '输入', _fmtTokens(u.inputTokens),
                                // Codex 只回报缓存命中(cached_input_tokens),没有缓存写
                                '缓存读 ${_fmtTokens(u.cacheReadInputTokens)}'),
                            (Icons.logout_rounded, ZT.aqua, '输出', _fmtTokens(u.outputTokens), null),
                            (Icons.repeat_rounded, ZT.grape, '轮次',
                                u.numTurns > 0 ? '${u.numTurns}' : '—', null),
                            (Icons.timer_outlined, ZT.lemon, '耗时',
                                u.durationMs >= 1000
                                    ? '${(u.durationMs / 1000).toStringAsFixed(1)}s'
                                    : '${u.durationMs}ms',
                                null),
                            // Codex 不回报费用(恒 0),不显示费用格,只看 token
                          ]),
                        ]),
                      // —— 累计(REST 聚合)——
                      if (runs > 0)
                        _usageSection('累计统计($runs 轮)', [
                          _statGrid([
                            (Icons.login_rounded, ZT.aqua, '输入合计',
                                _fmtTokens((totals['inputTokens'] as num?)?.toInt() ?? 0),
                                '缓存读 ${_fmtTokens((totals['cacheReadInputTokens'] as num?)?.toInt() ?? 0)}'),
                            (Icons.logout_rounded, ZT.aqua, '输出合计',
                                _fmtTokens((totals['outputTokens'] as num?)?.toInt() ?? 0), null),
                            (Icons.timer_outlined, ZT.lemon, '耗时合计',
                                '${(((totals['durationMs'] as num?)?.toInt() ?? 0) / 1000).toStringAsFixed(0)}s',
                                null),
                          ]),
                        ]),
                      // —— 构成:哪类消息占了多少(按字符量估算)——
                      if (composition.isNotEmpty)
                        _usageSection('消息构成(按字符量估算)', [
                          for (final c in composition)
                            if (c is Map)
                              _usageBar(
                                '${_kindLabel['${c['kind']}'] ?? c['kind']} ×${c['count']}',
                                totalBytes > 0
                                    ? '${((((c['bytes'] as num?) ?? 0).toInt()) / totalBytes * 100).toStringAsFixed(1)}%'
                                    : '0%',
                                totalBytes > 0
                                    ? ((((c['bytes'] as num?) ?? 0).toInt()) / totalBytes)
                                        .clamp(0.0, 1.0)
                                    : null,
                              ),
                        ]),
                      // —— 工具使用明细:一行一枚小chip ——
                      if (tools.isNotEmpty)
                        _usageSection('工具使用明细(共 ${tools.length} 项)', [
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final t in tools)
                                if (t is Map)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 4),
                                    decoration: ShapeDecoration(
                                      color: ZT.surface,
                                      shape: StadiumBorder(
                                          side: BorderSide(width: 1.1, color: ZT.edge)),
                                    ),
                                    child: Text('${t['toolName']} ×${t['count']}',
                                        style: TextStyle(
                                            fontSize: 12, color: ZT.inkSoft,
                                            fontFamily: ZT.mono)),
                                  ),
                            ],
                          ),
                        ]),
                      // —— 压缩上下文:Codex 专属(/compact),OpenCode 不显示 ——
                      if (_engine != kEngineOpencode)
                      _usageSection('压缩上下文', [
                        Text('压缩会把前面的对话总结成摘要,腾出空间继续干活。摘要会替代原文进入后续上下文,细节可能丢失。',
                            style: TextStyle(fontSize: 12, height: 1.5, color: ZT.inkSoft)),
                        const SizedBox(height: 8),
                        _compactButton(),
                      ]),
                    ]),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }

  static const Map<String, String> _kindLabel = {
    'user': '用户消息',
    'text': '回复文本',
    'thinking': '思考',
    'tool_use': '工具调用',
    'tool_result': '工具结果',
    'error': '错误',
  };

  String _fmtTokens(int n) => fmtTokens(n); // 按量级自适应单位(K/M/G),规则见 session_utils.fmtTokens

  /// 手动压缩上下文:确认 → 发 /compact → 按钮转圈 → 收到压缩边界后回执。
  /// 反馈分三段(点击/进行中/完成),不让人对着一个没动静的按钮猜。
  Widget _compactButton() {
    final busy = app.compacting;
    return GestureDetector(
      onTap: busy ? null : () => _confirmCompact(),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: ShapeDecoration(
          color: busy ? ZT.line : ZT.primary,
          shape: StadiumBorder(
              side: BorderSide(width: 1.4, color: busy ? ZT.edge : ZT.primary)),
          shadows: busy ? null : ZT.hard(dx: 2, dy: 2),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (busy)
            SizedBox(
              width: 12, height: 12,
              child: CircularProgressIndicator(strokeWidth: 1.8, color: ZT.inkSoft),
            )
          else
            Icon(Icons.compress_rounded, size: 13, color: ZT.onInk),
          const SizedBox(width: 5),
          Text(busy ? '压缩中…' : '压缩上下文',
              style: TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w600,
                  color: busy ? ZT.inkSoft : ZT.onInk)),
        ]),
      ),
    );
  }

  Future<void> _confirmCompact() async {
    final ctx = chat.effectiveContextTokens;
    final win = chat.usage?.contextWindow ?? 0;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx2) => zDialog(
        title: '压缩上下文',
        icon: Icons.compress_rounded,
        content: Text(
          win > 0 && ctx > 0
              ? '当前占用约 ${_fmtTokens(ctx)} / ${_fmtTokens(win)}。\n\n'
                  '压缩会把前面的对话总结成摘要,腾出空间继续干活。摘要会替代原文进入后续上下文,细节可能丢失。'
              : '压缩会把前面的对话总结成摘要,腾出空间继续干活。\n\n摘要会替代原文进入后续上下文,细节可能丢失。',
          style: TextStyle(fontSize: 13.5, height: 1.5, color: ZT.inkSoft),
        ),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(ctx2, false)),
          dialogAction('开始压缩', primary: true, onPressed: () => Navigator.pop(ctx2, true)),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final before = app.lastCompact;
    await app.compactContext();
    if (!mounted) return;
    showToast(context, app.error != null ? app.error! : '正在压缩上下文,完成后会提示…');
    // 压缩是异步的(CLI 要跑一会儿):轮询等结果,拿到就回执
    unawaited(_awaitCompact(before));
  }

  /// 等压缩结果(最多 60 秒),完成时给百分比式回执。
  Future<void> _awaitCompact(Object? before) async {
    for (var i = 0; i < 120; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!mounted) return;
      if (!app.compacting) {
        final c = app.lastCompact;
        if (c != null && !identical(c, before)) {
          final saved = c.pre - c.post;
          showToast(context,
              '上下文已压缩:${_fmtTokens(c.pre)} → ${_fmtTokens(c.post)}'
              '${saved > 0 ? '(省下 ${_fmtTokens(saved)})' : ''}');
        }
        return;
      }
    }
  }

  /// 大环形窗口占用:中间百分比,超 85% 变红提醒该压缩了。
  /// 上下文**不可能超过窗口**,所以 >100% 一定是旧口径(整轮累计)的历史数据 ——
  /// 这时显示「待更新」而不是 965% 这种吓人又无意义的数字,跑完新一轮自动变准。
  Widget _usageRing(int ctxTokens, int ctxWindow) {
    final rawFrac = ctxWindow > 0 ? ctxTokens / ctxWindow : 0.0;
    final stale = rawFrac > 1.0;
    final frac = rawFrac.clamp(0.0, 1.0);
    final pct = rawFrac * 100;
    final color = stale
        ? ZT.inkFaint
        : (frac > 0.85 ? ZT.rose : (frac > 0.6 ? ZT.lemon : ZT.aqua));
    return SizedBox(
      width: 96,
      height: 96,
      child: Stack(alignment: Alignment.center, children: [
        SizedBox(
          width: 96,
          height: 96,
          child: CircularProgressIndicator(
            value: stale ? 0 : frac,
            strokeWidth: 9,
            strokeCap: StrokeCap.round,
            backgroundColor: ZT.edge,
            valueColor: AlwaysStoppedAnimation(color),
          ),
        ),
        Column(mainAxisSize: MainAxisSize.min, children: [
          Text(
              stale
                  ? '待更新'
                  : (ctxTokens > 0 ? '${pct.toStringAsFixed(pct >= 100 ? 0 : 1)}%' : '—'),
              style: TextStyle(
                  fontSize: stale ? 12 : 17,
                  fontWeight: FontWeight.w700,
                  color: stale ? ZT.inkFaint : ZT.ink)),
          Text(stale ? '跑一轮后变准' : '窗口占用',
              style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
        ]),
      ]),
    );
  }

  /// 指标行(图标 + 标签 + 值),用在环图右侧。
  Widget _statLine(IconData icon, Color color, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(children: [
        Icon(icon, size: 13, color: color),
        const SizedBox(width: 6),
        Text(label, style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
        const Spacer(),
        Text(value,
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: ZT.ink)),
      ]),
    );
  }

  /// 指标网格:每行 2 个,小卡片(参考稿的网格观感,但适配窄屏)。
  Widget _statGrid(List<(IconData, Color, String, String, String?)> items) {
    final rows = <Widget>[];
    for (var i = 0; i < items.length; i += 2) {
      final a = items[i];
      final b = i + 1 < items.length ? items[i + 1] : null;
      rows.add(Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: _statTile(a)),
          const SizedBox(width: 6),
          Expanded(child: b == null ? const SizedBox.shrink() : _statTile(b)),
        ]),
      ));
    }
    return Column(children: rows);
  }

  Widget _statTile((IconData, Color, String, String, String?) t) {
    final (icon, color, label, value, sub) = t;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
      decoration: ShapeDecoration(
        color: ZT.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(width: 1.1, color: ZT.edge),
        ),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(icon, size: 11, color: color),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
        ]),
        const SizedBox(height: 2),
        Text(value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ZT.ink)),
        if (sub != null)
          Text(sub,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
      ]),
    );
  }

  Widget _usageSection(String title, List<Widget> rows) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
        Text(title,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        ...rows,
      ]),
    );
  }

  /// 带占比条的行(上下文占用、构成比例)。
  Widget _usageBar(String label, String value, double? fraction) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Text(label, style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
          const Spacer(),
          Text(value,
              style: TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w600, color: ZT.aqua)),
        ]),
        if (fraction != null) ...[
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: LinearProgressIndicator(
              value: fraction,
              minHeight: 4,
              backgroundColor: ZT.edge,
              valueColor: AlwaysStoppedAnimation(
                  fraction > 0.85 ? ZT.rose : ZT.aqua),
            ),
          ),
        ],
      ]),
    );
  }

  // ---------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    // 任务徽标一次算好:子代理/后台/定时任一有活动,顶栏任务图标亮紫点。
    final subsOn = deriveSubagents(chat.rows).isNotEmpty;
    final bgOn = deriveBackgrounds(chat.rows).isNotEmpty;
    final taskOn = subsOn || bgOn || _cronsOn;
    final planOn = derivePlanSteps(chat.rows) != null;
    return Scaffold(
      backgroundColor: ZT.bg,
      appBar: _picking
          ? _pickingAppBar()
          : AppBar(
              // 标题左置:会话名 + 状态点(运行/待审批/断连一眼可辨)。
              title: Row(children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2)),
                      Text('${engineLabel(_engine)} · ${_modelLabel()}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: ZT.inkFaint)),
                    ],
                  ),
                ),
                // Token 总量只在会话列表卡片上显示(用户要求聊天页不显示,避免标题拥挤)
                const SizedBox(width: 8),
                PulseDot(color: _statusDotColor(), animate: chat.running, size: 8),
                // A-H4 持久明文指示:http 连接时聊天页常驻「明文」徽标
                if (app.cleartextConnection) ...[
                  const SizedBox(width: 6),
                  Tooltip(
                    message: kCleartextWarning,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: ShapeDecoration(
                        color: ZStatus.of(ZStatusState.failed, dark: ZT.isDark).bg,
                        shape: StadiumBorder(
                            side: BorderSide(
                                width: 1, color: ZT.rose.withValues(alpha: 0.4))),
                      ),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.lock_open_rounded, size: 11, color: ZT.roseText),
                        const SizedBox(width: 3),
                        Text('明文',
                            style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: ZT.roseText)),
                      ]),
                    ),
                  ),
                ],
              ]),
              actions: [
                IconButton(
                  tooltip: _searching ? '退出搜索' : '搜索聊天记录',
                  icon: Icon(_searching ? Icons.close_rounded : Icons.search_rounded, size: 22),
                  onPressed: () {
                    if (_searching) {
                      _exitSearch();
                    } else {
                      setState(() => _searching = true);
                    }
                  },
                ),
                // 模型名文字按钮:点开模型弹层(原底部快捷条「模型」磁贴上移)。
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 112),
                  child: TextButton(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: _pickModel,
                    child: Text(_modelLabel(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w700, color: ZT.primaryText)),
                  ),
                ),
                _overflowMenu(),
                _tasksButton(taskOn),
              ],
            ),
      body: SafeArea(
        child: Column(children: [
          if (app.socket.state == ZSocketState.reconnecting) _reconnectStrip(),
          if (app.error != null) _errorStrip(),
          const Divider(height: 1),
          if (_searching) ...[
            _searchBar(),
            Expanded(child: _searchResults()),
          ] else ...[
          Expanded(
            child: NotificationListener<ScrollNotification>(
              onNotification: (n) {
                if (n is ScrollStartNotification && n.dragDetails != null) {
                  _dragging = true;
                } else if (n is ScrollEndNotification) {
                  _dragging = false;
                }
                if (!_listCtrl.hasClients) return false;
                // 锚行基线实时跟随滚动(手势/惯性/程序化引起的 y 变化全部吞进
                // 基线,不进补偿 —— 否则停稳后第一帧会把滚动距离回放一遍)
                _trackAnchorBaseline();
                // FollowLock 意图锁存:主动滚离(>exitPx)上锁,滚回 ≤releasePx 解锁
                final gap = _listCtrl.position.maxScrollExtent - _listCtrl.offset;
                if (FollowLock.shouldLock(
                    atBottomGap: gap,
                    locked: _followLocked,
                    maxScrollExtent: _listCtrl.position.maxScrollExtent)) {
                  _followLocked = true;
                } else if (_followLocked &&
                    FollowLock.shouldRelease(
                        atBottomGap: gap, maxScrollExtent: _listCtrl.position.maxScrollExtent)) {
                  _followLocked = false;
                }
                final away = _listCtrl.offset > 60;
                if (away != _listAway) setState(() => _listAway = away);
                // 滑到最旧端附近:按需拉更旧的一页(打开会话只拉了最新 100 条)。
                // reverse 列表 maxScrollExtent 就是"最旧端"。
                final pos = _listCtrl.position;
                if (chat.hasMoreOlder &&
                    !app.loadingOlder &&
                    pos.maxScrollExtent > 0 &&
                    pos.pixels > pos.maxScrollExtent - 400) {
                  unawaited(app.loadOlder());
                }
                return false;
              },
              child: Stack(children: [
                _list(),
                if (_listAway)
                  Positioned(
                    right: 16,
                    bottom: 12,
                    child: Material(
                      color: ZT.surface,
                      borderRadius: BorderRadius.circular(99),
                      elevation: 3,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(99),
                        onTap: () => _toBottom(), // 动画期间会禁用锁位补偿,防互相打断卡住
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                          child: Row(mainAxisSize: MainAxisSize.min, children: [
                            Icon(Icons.arrow_downward_rounded, size: 14, color: ZT.primaryText),
                            const SizedBox(width: 4),
                            Text('回到底部',
                                style: TextStyle(
                                    fontSize: 12, fontWeight: FontWeight.w700, color: ZT.primaryText)),
                          ]),
                        ),
                      ),
                    ),
                  ),
              ]),
            ),
          ),
          ],
          if (chat.rows.isEmpty && !app.historyLoading && !_searching && !chat.running)
            Padding(
              padding: const EdgeInsets.only(top: 48),
              child: Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.waving_hand_rounded, size: 30, color: ZT.inkFaint),
                  const SizedBox(height: 12),
                  Text('发第一条消息,开始这个会话',
                      style: TextStyle(fontSize: 13, color: ZT.inkFaint)),
                ]),
              ),
            ),
          if (!_searching && _showStreamingPanel) _streamingArea(compact: _listAway)!,
          // 底部顺序:排队条 → 审批卡(独立条,紧贴输入框上方) → 输入框沉底。
          if (!_searching && !_picking) _queueBar(),
          if (!_searching && chat.pendingPermission != null)
            PermissionCard(
              req: chat.pendingPermission!,
              onAnswer: (allow, message, updatedInput, [rememberTool = false]) {
                HapticFeedback.lightImpact();
                app.answerPermission(
                  chat.pendingPermission!.requestId,
                  allow: allow,
                  message: message,
                  updatedInput: updatedInput,
                  rememberTool: rememberTool,
                );
              },
            ),
          if (!_searching && !_picking) _uploadBar(),
          if (!_searching && !_picking) _composer(),
          // 底部快捷条在输入条下方(用户要求恢复 UI 2.0 之前的位置)。
          if (!_searching && !_picking) _quickBar(planOn, taskOn),
          if (!_searching && _picking) _batchBar(),
        ]),
      ),
    );
  }

  Widget _reconnectStrip() {
    return Material(
      color: ZT.lemon,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Row(children: [
          PulseDot(color: ZT.rose, animate: true, size: 7),
          const SizedBox(width: 8),
          Text('连接不稳(${app.linkFailure ?? '重连中'})……事件会自动补齐',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: ZT.onInk)),
        ]),
      ),
    );
  }

  Widget _errorStrip() {
    return Material(
      color: ZT.rose.withValues(alpha: 0.16),
      child: InkWell(
        onTap: app.clearError,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          child: Row(children: [
            Icon(Icons.error_outline_rounded, size: 14, color: ZT.rose),
            const SizedBox(width: 8),
            Expanded(
              child: Text('${app.error}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w700, color: ZT.rose)),
            ),
            Icon(Icons.close_rounded, size: 14, color: ZT.rose),
          ]),
        ),
      ),
    );
  }

  /// 当前模型的展示名:分组里的 label 优先,没有就退回 id。
  String _modelLabel() {
    final id = _model;
    if (id == 'default') return '默认模型';
    for (final g in app.modelGroupsFor(_engine)) {
      for (final m in (g['models'] as List? ?? const [])) {
        if (m is Map && '${m['id']}' == id) return '${m['label'] ?? id}';
      }
    }
    return id;
  }

  // ------------------------------------------------- 行级长按菜单 / 多选

  /// 行级手势层:长按弹动作菜单;多选态下点行 = 勾选。
  IconData _actionIcon(RowAction a) => switch (a) {
        RowAction.copyAll => Icons.content_copy_rounded,
        RowAction.copyPlain => Icons.subject_rounded,
        RowAction.selectText => Icons.text_fields_rounded,
        RowAction.quote => Icons.format_quote_rounded,
        RowAction.multiSelect => Icons.checklist_rounded,
        RowAction.copyToolInput => Icons.data_object_rounded,
        RowAction.copyToolOutput => Icons.output_rounded,
      };

  ///
  /// 包在**列表层**而不是各行 widget 内部:一处覆盖全部行类型(用户/助手/思考/
  /// 工具/报错),而且长按气泡留白也算数 —— 原来只有精确长按在文字上才有反应
  /// (SelectableText 的原生选字菜单),长按留白、图片消息、卡片空白处一律没反应,
  /// 用户的体感就是「长按没反应」。行内文字已一并改为不可选中(见 rows.dart
  /// MarkdownBody.selectable 的说明),长按手势才能完整归这里。
  Widget _wrapRow(ChatRow data, Widget row) {
    if (_picking) {
      final on = _picked.contains(data);
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _togglePick(data),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.only(top: 11, right: 8),
            child: Icon(
              on ? Icons.check_circle_rounded : Icons.circle_outlined,
              size: 17,
              color: on ? ZT.primary : ZT.inkFaint,
            ),
          ),
          Expanded(child: row),
        ]),
      );
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // 用按下的**全局坐标**定位菜单,不做 RenderBox 换算:行在 reverse 列表里被
      // 回收/复用,拿 box 反而容易算歪。
      onLongPressStart: (d) => _openRowMenu(data, d.globalPosition),
      child: row,
    );
  }

  /// 长按浮出动作菜单(微信式:贴着按下的位置,越界由 showMenu 自己收敛)。
  /// 长按动作栏:Telegram 式底部弹层(全宽大按钮,手指友好,不遮内容不越界)。
  /// 旧 showMenu 浮窗小菜单贴按压点弹出,下半屏翻转遮挡、菜单项小难点 —— 已弃。
  Future<void> _openRowMenu(ChatRow data, Offset at) async {
    final items = rowMenuFor(data);
    final action = await showModalBottomSheet<RowAction>(
      context: context,
      backgroundColor: ZT.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (_) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          sheetHandle(),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 10, 6),
            child: Row(children: [
              Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: ShapeDecoration(
                    color: ZT.surfaceHi,
                    shape: StadiumBorder(side: ZT.inkSide(w: 1)),
                  ),
                  child: Text(rowRoleLabel(data),
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: ZT.inkSoft))),
              const SizedBox(width: 8),
              Expanded(
                  child: Text(data is ToolRow ? data.toolName : '消息操作',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12.5,
                          color: ZT.inkFaint,
                          fontFamily: ZT.mono))),
              IconButton(
                tooltip: '关闭',
                icon: const Icon(Icons.close_rounded, size: 20),
                onPressed: () => Navigator.pop(context),
              ),
            ]),
          ),
          const Divider(height: 1),
          for (final item in items)
            ListTile(
              leading: Icon(_actionIcon(item.action), size: 20, color: ZT.primary),
              title: Text(item.label,
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600)),
              dense: true,
              onTap: () => Navigator.pop(context, item.action),
            ),
        ]),
      ),
    );
    if (action == null || !mounted) return;
    await _runRowAction(data, action);
  }

  Future<void> _runRowAction(ChatRow data, RowAction action) async {
    switch (action) {
      case RowAction.selectText:
        await showTextSelectSheet(
          context,
          title: rowRoleLabel(data),
          text: selectableTextFor(data),
        );
      case RowAction.quote:
        if (chat.running) {
          showToast(context, '当前回合运行中,结束后再引用发送');
          return;
        }
        if (!app.sendChat(
            '【引用 ${rowRoleLabel(data)} 的消息】\n${rowCopyText(data)}\n\n请基于以上内容继续',
            expectedSessionId: widget.sessionId)) {
          showToast(context, '会话已切换,消息未发送');
        }
      case RowAction.multiSelect:
        _enterPicking(data);
      case RowAction.copyAll:
      case RowAction.copyPlain:
      case RowAction.copyToolInput:
      case RowAction.copyToolOutput:
        final text = copyPayloadFor(data, action) ?? '';
        if (text.trim().isEmpty) {
          showToast(context, '这条没有可复制的文字');
          return;
        }
        await _copyText(text);
    }
  }

  Future<void> _copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    await HapticFeedback.selectionClick();
    if (mounted) showToast(context, '已复制');
  }

  void _enterPicking(ChatRow first) => setState(() {
        _picking = true;
        _picked
          ..clear()
          ..add(first);
      });

  void _exitPicking() => setState(() {
        _picking = false;
        _picked.clear();
      });

  void _togglePick(ChatRow row) => setState(() {
        if (!_picked.remove(row)) _picked.add(row);
      });

  void _pickAll() => setState(() {
        final all = chat.rows.toSet();
        if (all.isNotEmpty && _picked.containsAll(all)) {
          _picked.clear();
        } else {
          _picked
            ..clear()
            ..addAll(all);
        }
      });

  /// 复制已选:按**时间正序**(聊天顺序,不是勾选顺序)拼接,带角色前缀。
  Future<void> _copyPicked() async {
    final ordered = chat.rows.where(_picked.contains).toList();
    if (ordered.isEmpty) {
      showToast(context, '还没选消息');
      return;
    }
    await _copyText(composeSelection(ordered));
    if (mounted) _exitPicking();
  }

  /// 多选态的顶部条(替换普通标题):对齐会话页 _pickingAppBar 的既有做法。
  AppBar _pickingAppBar() {
    final all = chat.rows;
    final allPicked = all.isNotEmpty && _picked.length >= all.length;
    return AppBar(
      leading: IconButton(
        tooltip: '退出多选',
        icon: const Icon(Icons.close_rounded, size: 22),
        onPressed: _exitPicking,
      ),
      title: Text('已选 ${_picked.length} / ${all.length}',
          style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: ZT.ink)),
      actions: [
        IconButton(
          tooltip: allPicked ? '取消全选' : '全选',
          icon: Icon(allPicked ? Icons.deselect_rounded : Icons.select_all_rounded,
              size: 21),
          onPressed: _pickAll,
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  /// 多选态的底部条:替换输入区(批量选择时不该还能打字/发消息)。
  Widget _batchBar() {
    final enabled = _picked.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
      child: Opacity(
        opacity: enabled ? 1 : 0.45,
        child: InkWell(
          borderRadius: BorderRadius.circular(ZT.radius),
          onTap: enabled ? _copyPicked : null,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 11),
            decoration: ShapeDecoration(
              color: ZT.primary,
              shape: StadiumBorder(
                  side: BorderSide(width: 1.4, color: ZT.primaryText)),
              shadows: enabled ? ZT.hard(dx: 2, dy: 2) : null,
            ),
            child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.content_copy_rounded, size: 15, color: ZT.onInk),
                  const SizedBox(width: 6),
                  Text('复制已选 ${_picked.length} 条',
                      style: TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w600, color: ZT.onInk)),
                ]),
          ),
        ),
      ),
    );
  }

  /// reversed 列表:index 0 = 最新,贴着输入框。
  Widget _list() {
    final rows = chat.rows;
    // itemCount = rows + 1(计划面板) + 1(会话头/加载);流式区已移出列表成为独立面板
    // (reverse 列表锚点钉底,流式区在列表内长高会把历史内容顶走=「滚来滚去」的根因)
    final plan = derivePlanSteps(rows);
    final planIdx = rows.length;
    final headIdx = rows.length + 1;
    // 行入场动画水位:只有"逐条增长"才播 180ms 淡入。
    // ⚠️ 换底/加载时 rows 会一次性暴涨(实测 500 → 6617):按旧水位算,几千行被当成
    // "新行"同时建动画,而流式每秒重建几十次 → 动画反复重启,整屏 opacity 长期接近 0
    // = 白屏(用户实测;日志里 rows 正常增长、无异常,所以不是数据问题)。
    // 单次增长超过 kMaxFreshRows 就认定是换底/加载:水位直接对齐,一行都不播。
    // 停止盲区复位:回合一旦落定(complete/error/abort 任一到达),乐观的"停止中"
    // 必须清掉。原来只在发送新消息时复位 —— 于是回合自然结束后再开新一轮,
    // 按钮一上来就是「停止中…」转圈且禁用(onTap 为 null),按不动(实测"停不掉")。
    if (_stopping && !chat.running) _stopping = false;
    final anim = advanceAnimWatermark(
        current: _animatedUpTo, rowCount: rows.length, loading: app.historyLoading);
    final freshFrom = anim.freshFrom;
    _animatedUpTo = anim.watermark;

    return ListView.builder(
      reverse: true,
      controller: _listCtrl,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      itemCount: rows.length + 2,
      itemBuilder: (context, i) {
        if (i < rows.length) {
          final data = rows[rows.length - 1 - i];
          final row = _wrapRow(data, buildChatRow(data));
          // reverse 列表 i 越小越新:新增行(未过水位)播 fade+slide 180ms 入场
          if (i < rows.length - freshFrom) {
            return TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: 1),
              duration: kDurNormal,
              curve: Curves.easeOutCubic,
              builder: (context, t, child) => Opacity(
                opacity: t,
                child: Transform.translate(offset: Offset(0, 4 * (1 - t)), child: child),
              ),
              child: row,
            );
          }
          return row;
        }
        if (i == planIdx) {
          return plan == null
              ? const SizedBox.shrink()
              : PlanPanel(steps: plan);
        }
        if (i == headIdx) {
          // 最旧端:显示"加载更早"状态(打开会话只拉了最新 100 条,更旧的按需取)
          final olderHint = app.loadingOlder
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 2, color: ZT.primary)),
                    const SizedBox(width: 8),
                    Text('正在加载更早的消息…',
                        style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                  ]),
                )
              : chat.hasMoreOlder
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Center(
                        child: Text('滑到顶会自动加载更早的消息',
                            style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                      ),
                    )
                  : const SizedBox.shrink();
          return Column(children: [
            olderHint,
            if (app.historyLoading)
              Padding(
                padding: const EdgeInsets.all(14),
                child: Center(
                    child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: ZT.primary))),
              )
            else
              _sessionHeader(),
          ]);
        }
        return const SizedBox.shrink();
      },
    );
  }

  Widget _searchBar() {
    final hits = searchChatRows(chat.rows, _searchQuery);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Row(children: [
        Expanded(
          child: TextField(
            controller: _searchCtrl,
            autofocus: true,
            onChanged: (v) => setState(() => _searchQuery = v),
            style: const TextStyle(fontSize: 13.5),
            decoration: const InputDecoration(
              hintText: '在聊天记录中搜索…',
              prefixIcon: Icon(Icons.search_rounded, size: 20),
              isDense: true,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text('${hits.length} 处',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ZT.inkSoft)),
        IconButton(
          tooltip: '退出搜索',
          icon: const Icon(Icons.close_rounded, size: 20),
          onPressed: _exitSearch,
        ),
      ]),
    );
  }

  void _exitSearch() {
    _searchCtrl.clear();
    setState(() {
      _searching = false;
      _searchQuery = '';
    });
  }

  Widget _searchResults() {
    final hits = searchChatRows(chat.rows, _searchQuery);
    if (hits.isEmpty) {
      return Center(
        child: Text(_searchQuery.trim().isEmpty ? '输入关键词搜索聊天记录' : '没有匹配的消息',
            style: TextStyle(fontSize: 12.5, color: ZT.inkFaint)),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
      itemCount: hits.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, i) {
        final h = hits[i];
        return HardCard(
          padding: const EdgeInsets.all(11),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: ShapeDecoration(
                  color: ZT.surfaceHi,
                  shape: StadiumBorder(side: ZT.inkSide(w: 1)),
                ),
                child: Text(h.roleLabel,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ZT.inkSoft)),
              ),
              const Spacer(),
              InkWell(
                onTap: () {
                  Clipboard.setData(ClipboardData(text: h.content));
                  showToast(context, '已复制');
                },
                child: Icon(Icons.copy_rounded, size: 15, color: ZT.inkSoft),
              ),
            ]),
            const SizedBox(height: 6),
            Text(h.content,
                maxLines: 6,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, height: 1.4, color: ZT.ink)),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: () {
                  if (chat.running) {
                    showToast(context, '当前回合运行中,结束后再引用发送');
                    return;
                  }
                  if (app.sendChat('【引用 ${h.roleLabel} 的消息】\n${h.content}\n\n请基于以上内容继续',
                      expectedSessionId: widget.sessionId)) {
                    _exitSearch();
                  } else {
                    showToast(context, '会话已切换,消息未发送');
                  }
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: ShapeDecoration(
                    color: ZT.primaryTint,
                    shape: StadiumBorder(side: BorderSide(width: 1.2, color: ZT.primary)),
                  ),
                  child: Text('引用发送',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ZT.primaryText)),
                ),
              ),
            ),
          ]),
        );
      },
    );
  }

  /// 是否显示流式面板:有流式内容,或已发送且全部工具已收尾(静默骨架行)。
  bool get _showStreamingPanel {
    final hasStream =
        (chat.streamingText?.isNotEmpty ?? false) ||
        (chat.streamingThinking?.isNotEmpty ?? false);
    if (hasStream || chat.pendingPermission != null) return true;
    return chat.running;
  }

  /// 流式面板(独立于消息列表):只在有内容或骨架行时占位,返回 null = 不显示。
  /// 列表里不再放流式区——reverse 列表锚点钉底,流式区在列表内长高会把历史
  /// 内容顶走(「滚来滚去」根因);搬出来后长高吃自己的固定空间,列表纹丝不动。
  ///
  /// 紧凑态([compact],用户滚离底部看历史时):面板收成一行「正在回复/深度思考中」
  /// 细条。展开态面板每长一截就把列表视口压扁一截,历史内容跟着挪——读历史期间
  /// 收成定高细条,列表几乎纹丝不动;回到底部恢复全文。
  Widget? _streamingArea({bool compact = false}) {
    final thinking = chat.streamingThinking;
    final text = chat.streamingText;
    final hasContent = (thinking != null && thinking.isNotEmpty) || (text != null && text.isNotEmpty);
    if (!hasContent) {
      // 静默期骨架行:已送达、模型还没开口的那段真空期。只在回合真的在跑时出现——
      // 空闲会话进窗口、回复已完成(turn_complete 后流式区清空)都不得显示,
      // 否则就是"一进来就计时/回完话还在计时"。等审批(卡片已亮)或工具在跑(卡片自带走秒)时不重复喊。
      final quiet = chat.running &&
          chat.pendingPermission == null &&
          chat.rows.whereType<ToolRow>().every((r) => r.result != null);
      return quiet
          ? Padding(
              padding: const EdgeInsets.only(top: 10),
              child: _SilenceHint(model: _modelLabel(), upstreamPhase: chat.upstreamPhase, upstreamAt: chat.upstreamAt))
          : const SizedBox.shrink();
    }
    if (compact) {
      final busy = thinking != null && thinking.isNotEmpty;
      return Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 2),
        child: Row(children: [
          PulseDot(color: busy ? ZT.grape : ZT.primary, animate: true, size: 6),
          const SizedBox(width: 6),
          Text(busy ? '深度思考中……(回到底部看全文)' : '正在回复……(回到底部看全文)',
              style: TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w600,
                  color: busy ? ZT.grapeText : ZT.primaryText)),
        ]),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (text != null && text.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8, right: 10),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                PulseDot(color: ZT.primary, animate: true, size: 6),
                const SizedBox(width: 6),
                Text('正在回复',
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: ZT.primaryText,
                        letterSpacing: 0.5)),
              ]),
              const SizedBox(height: 3),
              // 边吐字边渲染 Markdown(200ms 节流 + 未闭合围栏补闭合),
              // 与落定后的 AssistantBlock 同一渲染管线,落定瞬间不再跳变。
              // 限高 + 内部滚动(reverse:锚定最新):流式面板只当一行「正在回复」
              // 进度条用(用户裁定 2026-09-14:1/10 屏,对齐 zremote 面板封顶标准),
              // 长输出内部滚动跟尾,绝不挤压历史阅读区。
              ConstrainedBox(
                constraints: BoxConstraints(
                    maxHeight: MediaQuery.of(context).size.height * 0.10),
                child: SingleChildScrollView(
                  reverse: true,
                  child: MemoMarkdown(
                    text: text,
                    streaming: true,
                    baseStyle: TextStyle(fontSize: 14, height: 1.5, color: ZT.ink),
                  ),
                ),
              ),
            ]),
          ),
        if (thinking != null && thinking.isNotEmpty)
          // 流式思考:默认一行摘要,点开看全文(限高 30% 屏 + 内部滚动,
          // 不把聊天区挤没)。用户要求"深度思考要能展开"。
          Container(
            margin: const EdgeInsets.only(top: 8, right: 24),
            decoration: BoxDecoration(
              color: ZT.surface,
              borderRadius: BorderRadius.circular(ZT.radius),
              border: Border.all(width: 1.2, color: ZT.grape.withValues(alpha: ZT.palette.neoShadow ? 1 : 0.5)),
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(ZT.radius),
                onTap: () => setState(() => _thinkingExpanded = !_thinkingExpanded),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      PulseDot(color: ZT.grape, animate: true, size: 6),
                      const SizedBox(width: 6),
                      Text('深度思考中',
                          style: TextStyle(
                              fontSize: 12, fontWeight: FontWeight.w600, color: ZT.grape)),
                      const Spacer(),
                      if (!_thinkingExpanded)
                        Flexible(
                          child: Text(thinking,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12, color: ZT.inkFaint, fontStyle: FontStyle.italic)),
                        ),
                      const SizedBox(width: 4),
                      Icon(_thinkingExpanded ? Icons.expand_less : Icons.expand_more,
                          size: 15, color: ZT.inkFaint),
                    ]),
                    if (_thinkingExpanded)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                              maxHeight: MediaQuery.of(context).size.height * 0.3),
                          child: SingleChildScrollView(
                            reverse: true, // 思考是持续追加的:锚定最新一行
                            child: SelectableText(thinking,
                                style: TextStyle(
                                    fontSize: 12, height: 1.45,
                                    color: ZT.inkSoft, fontStyle: FontStyle.italic)),
                          ),
                        ),
                      ),
                  ]),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 发送排队面板:会话 running 时发的消息在这里排队,回复结束可自动消化(开关)。
  /// 每条只留「修改」「删除」两个文字按钮;置顶/打断立即发送收进长按菜单。
  /// 柠檬底配墨字(白字对比不够)。
  Widget _queueBar() {
    final sid = widget.sessionId;
    final q = app.queueOf(sid);
    if (q.isEmpty) return const SizedBox.shrink();
    final auto = app.autoConsumeOf(sid);
    final shown = _queueExpanded ? q : q.take(1).toList();
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: ZT.lemon,
        border: Border(
          top: BorderSide(color: ZT.line, width: 1.1),
          bottom: BorderSide(color: ZT.line, width: 1.1),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(12, 2, 6, 2),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _queueExpanded = !_queueExpanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.low_priority_rounded, size: 14, color: ZT.inkSoft),
                const SizedBox(width: 6),
                Text('排队中 ${q.length} 条',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ZT.inkSoft)),
                Icon(_queueExpanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                    size: 16, color: ZT.inkSoft),
              ]),
            ),
          ),
          const Spacer(),
          Text('自动消化', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: ZT.inkFaint)),
          SizedBox(
            height: 30,
            child: Switch(
              value: auto,
              activeThumbColor: ZT.primary,
              onChanged: (v) => app.setAutoConsume(sid, on: v),
            ),
          ),
        ]),
        for (var i = 0; i < shown.length; i++)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onLongPress: () => _queueItemMenu(sid, i),
            child: Row(children: [
              Expanded(
                child: Text(
                  shown[i].text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, height: 1.35, color: ZT.ink),
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => _editQueuedDialog(sid, i, shown[i]),
                child: Text('修改',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: ZT.ink)),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => app.removeQueued(sid, i),
                child: Text('删除',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: ZT.rose)),
              ),
              IconButton(
                tooltip: '更多操作(置顶/打断发送)',
                icon: Icon(Icons.more_vert_rounded, size: 18, color: ZT.inkSoft),
                onPressed: () => _queueItemMenu(sid, i),
              ),
            ]),
          ),
        if (!_queueExpanded && q.length > 1)
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _queueExpanded = true),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
              child: Text('… 还有 ${q.length - 1} 条,点开展开',
                  style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
            ),
          ),
      ]),
    );
  }

  /// 排队条长按菜单:置顶 / 打断并立即发送(不常用,不占常驻按钮位)。
  Future<void> _queueItemMenu(String sid, int index) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: ZT.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          sheetHandle(),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 10, 6),
            child: Row(children: [
              Icon(Icons.low_priority_rounded, size: 18, color: ZT.primary),
              const SizedBox(width: 8),
              const Text('排队消息', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const Spacer(),
              IconButton(
                tooltip: '关闭',
                icon: const Icon(Icons.close_rounded, size: 20),
                onPressed: () => Navigator.pop(ctx),
              ),
            ]),
          ),
          ListTile(
            leading: Icon(Icons.push_pin_outlined, size: 20, color: ZT.inkSoft),
            title: Text('置顶',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: ZT.ink)),
            onTap: () => Navigator.pop(ctx, 'pin'),
          ),
          ListTile(
            leading: Icon(Icons.bolt_rounded, size: 20, color: ZT.primary),
            title: Text('打断并立即发送',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: ZT.ink)),
            onTap: () => Navigator.pop(ctx, 'now'),
          ),
        ]),
      ),
    );
    if (action == null || !mounted) return;
    final q = app.queueOf(sid);
    if (index >= q.length) return;
    if (action == 'pin') {
      app.promoteQueued(sid, index);
    } else if (action == 'now') {
      unawaited(app.sendQueuedNow(sid, index,
          model: _model, permissionMode: _mode, thinking: _thinking));
      showToast(context, '正在打断当前回复…');
    }
  }

  /// 编辑排队文案:改成与队内其他条重复时拒绝并提示。
  Future<void> _editQueuedDialog(String sid, int index, QueuedMessage m) async {
    final ctrl = TextEditingController(text: m.text);
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => zDialog(
        title: '修改排队消息',
        icon: Icons.edit_outlined,
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLines: 4,
          minLines: 1,
          style: TextStyle(fontSize: 13.5, color: ZT.ink),
          decoration: InputDecoration(
            hintText: '修改要发送的内容',
            border: const OutlineInputBorder(),
            focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: ZT.primary, width: 1.4)),
          ),
        ),
        actions: [
          dialogAction('取消', onPressed: () => Navigator.pop(dialogContext, false)),
          dialogAction('保存', primary: true, onPressed: () => Navigator.pop(dialogContext, true)),
        ],
      ),
    );
    if (saved != true || !mounted) return;
    final text = ctrl.text.trim();
    if (text.isEmpty) {
      showToast(context, '内容为空,没有修改');
      return;
    }
    if (!app.editQueued(sid, index, text)) {
      showToast(context, '队列里已有相同消息,修改未生效');
    }
  }

  Widget _sessionHeader() {
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 4),
      child: Column(children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: ShapeDecoration(
            color: ZT.bg,
            shape: StadiumBorder(side: ZT.inkSide(w: 1.1, color: ZT.line)),
          ),
          child: Text(
            '${engineLabel(_engine)} · ${_modelLabel()} · ${_modeLabel(_mode)}',
            style: TextStyle(
                fontSize: 12, fontWeight: FontWeight.w700, color: ZT.inkFaint),
          ),
        ),
      ]),
    );
  }

  // ---------------------------------------------------------------- composer

  /// data URI 预览:88px 缩略图条,点选某张 -> 全屏预览,左右滑看上一张/下一张。

  /// 输入区:一个大圆角卡片(Muse / ChatGPT 式)——已选图片/文件排在卡片
  /// 内部上方,下方一行是 + 附件、输入框、圆形发送键。没有整宽大按钮、
  /// 没有计数徽章行;计数/总大小/压缩开关收成缩略图下一行小字。
  Widget _composer() {
    return Container(
      decoration: BoxDecoration(
        color: ZT.bg,
        border: Border(top: BorderSide(width: 1.2, color: ZT.edge)),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      child: Container(
        decoration: BoxDecoration(
          color: ZT.surface,
          borderRadius: BorderRadius.circular(ZT.radiusDrawer),
          border: Border.all(color: ZT.edge, width: 1.2),
          boxShadow: ZT.softShadow,
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          // 已选附件区(卡片内部上方):图片大缩略图 + 文件卡片 + 一行小字
          ValueListenableBuilder<List<({String name, String path, int size})>>(
            valueListenable: _pendingFiles,
            builder: (context, files, _) =>
                ValueListenableBuilder<List<_StagedImage>>(
              valueListenable: _pendingImages,
              builder: (context, images, _) {
                if (files.isEmpty && images.isEmpty) {
                  return const SizedBox.shrink();
                }
                final total = files.fold<int>(0, (a, f) => a + f.size) +
                    images.fold<int>(
                        0, (a, i) => a + i.activeSize(_compressImages));
                final preparing = images.where((i) => i.compressing).length;
                final dpr = MediaQuery.devicePixelRatioOf(context);
                return Padding(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 已选图片:96px 大缩略图横向滚动,点开全屏预览,
                      // 长按拖动排序,右上角深色圆底 × 移除
                      if (images.isNotEmpty)
                        SizedBox(
                          height: 96,
                          child: ReorderableListView.builder(
                            scrollDirection: Axis.horizontal,
                            itemCount: images.length,
                            onReorderItem: (oldIndex, newIndex) {
                              final next = [...images];
                              final moved = next.removeAt(oldIndex);
                              next.insert(newIndex, moved);
                              _pendingImages.value = next;
                            },
                            itemBuilder: (context, i) =>
                                ReorderableDragStartListener(
                              key: ValueKey(images[i].path),
                              index: i,
                              child: Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: Stack(children: [
                                  GestureDetector(
                                    onTap: () => showChatImageViewer(context,
                                        [for (final im in images) im.path],
                                        initialIndex: i),
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(16),
                                      child: chatImageThumb(images[i].path,
                                          size: 96,
                                          cacheWidth: (96 * dpr).round()),
                                    ),
                                  ),
                                  Positioned(
                                    top: 6,
                                    right: 6,
                                    child: GestureDetector(
                                      onTap: () {
                                        final next = [...images]
                                          ..removeAt(i);
                                        _pendingImages.value = next;
                                      },
                                      child: Container(
                                        width: 24,
                                        height: 24,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          color: ZT.ink
                                              .withValues(alpha: 0.65),
                                          shape: BoxShape.circle,
                                        ),
                                        child: Icon(Icons.close_rounded,
                                            size: 15, color: ZT.onInk),
                                      ),
                                    ),
                                  ),
                                ]),
                              ),
                            ),
                          ),
                        ),
                      if (images.isNotEmpty && files.isNotEmpty)
                        const SizedBox(height: 8),
                      // 已选文件:图标 + 名字 + 大小 + ×,横向滚动
                      if (files.isNotEmpty)
                        SizedBox(
                          height: 40,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: files.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(width: 8),
                            itemBuilder: (context, i) => Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 6),
                              decoration: ShapeDecoration(
                                color: ZT.surfaceSoft,
                                shape: StadiumBorder(
                                    side: ZT.inkSide(w: 1)),
                              ),
                              child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.insert_drive_file_rounded,
                                        size: 15, color: ZT.aqua),
                                    const SizedBox(width: 6),
                                    ConstrainedBox(
                                      constraints: const BoxConstraints(
                                          maxWidth: 160),
                                      child: Text(
                                          '${files[i].name} · ${UploadTask.formatBytes(files[i].size)}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w700,
                                              color: ZT.ink)),
                                    ),
                                    const SizedBox(width: 6),
                                    GestureDetector(
                                      onTap: () {
                                        final next = [...files]
                                          ..removeAt(i);
                                        _pendingFiles.value = next;
                                      },
                                      child: Icon(Icons.close_rounded,
                                          size: 14, color: ZT.inkSoft),
                                    ),
                                  ]),
                            ),
                          ),
                        ),
                      // 一行小字:计数/总大小/压缩准备提示 + 紧凑压缩开关。
                      // 图片还在后台压缩时也能点发送,未压好的用原图。
                      Row(children: [
                        Expanded(
                          child: Text(
                            [
                              if (images.isNotEmpty)
                                '${images.length}/$kMaxStagedImages',
                              if (files.isNotEmpty) '${files.length} 个文件',
                              '共 ${UploadTask.formatBytes(total)}',
                              if (preparing > 0)
                                '正在准备 $preparing 张图片…',
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                TextStyle(fontSize: 11.5, color: ZT.inkFaint),
                          ),
                        ),
                        if (images.isNotEmpty) ...[
                          Text(_compressImages ? '压缩 · 长边 2048' : '原图',
                              style: TextStyle(
                                  fontSize: 11.5, color: ZT.inkFaint)),
                          Switch(
                            value: _compressImages,
                            onChanged: _setCompressImages,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                          ),
                        ],
                      ]),
                    ],
                  ),
                );
              },
            ),
          ),
          // 卡片内部下方一行:+ 附件 / 无边框输入框 / 圆形发送键
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 2, 6, 6),
            child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              IconButton(
                tooltip: '添加附件(图片/拍照/文件)',
                onPressed: _showAttachSheet,
                padding: EdgeInsets.zero,
                constraints:
                    const BoxConstraints(minWidth: 40, minHeight: 40),
                icon: Icon(Icons.add_rounded, size: 26, color: ZT.inkSoft),
              ),
              Expanded(
                child: TextField(
                  controller: _input,
                  minLines: 1,
                  maxLines: 5,
                  textInputAction: TextInputAction.newline,
                  style: TextStyle(
                      fontSize: 16, fontFamily: ZT.sans, color: ZT.ink),
                  decoration: InputDecoration(
                    hintText: '让它干活…',
                    hintStyle: TextStyle(
                        fontSize: 16,
                        fontFamily: ZT.sans,
                        color: ZT.inkFaint),
                    filled: false,
                    isDense: true,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 4, vertical: 10),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              // 逐字刷新:不依赖页面重建;再叠一层监听已选附件——只选图
              // 不输字时,单靠 _input 不会重建按钮,发送键会一直灰着。
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _input,
                builder: (context, value, _) =>
                    ValueListenableBuilder<List<_StagedImage>>(
                  valueListenable: _pendingImages,
                  builder: (context, images, _) => ValueListenableBuilder<
                      List<({String name, String path, int size})>>(
                    valueListenable: _pendingFiles,
                    builder: (context, files, _) => _SendOrStop(
                      // 断线时 running 可能是冻结的假象(complete 到不了):
                      // 只认"在线且在跑"
                      canStop: chat.running &&
                          app.socket.state == ZSocketState.open,
                      stopping: _stopping && chat.running,
                      hasText: value.text.trim().isNotEmpty ||
                          images.isNotEmpty ||
                          files.isNotEmpty,
                      onSend: _send,
                      onStop: () {
                        HapticFeedback.mediumImpact();
                        if (!app.abort()) {
                          // 停止指令没发出去:不进「停止中」假状态,给原因
                          showToast(context, app.error ?? '停止失败,请稍后再按');
                          return;
                        }
                        setState(
                            () => _stopping = true); // 乐观反馈,不等 CLI 掐断流
                        // 兜底:超时仍在跑就恢复停止键,允许再按
                        _stopTimer?.cancel();
                        _stopTimer = Timer(const Duration(seconds: 10), () {
                          if (mounted && _stopping) {
                            setState(() => _stopping = false);
                          }
                        });
                      },
                    ),
                  ),
                ),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
  // ---------------------------------------------------------------- 上传队列

  /// 消息已被消费(发出/排队/打断发出)时登记:当前全部就绪任务记为
  /// 已消费,随后 [_syncUploadBar] 排自动收起。发送失败/弹窗取消不走这里,
  /// 条留着给重试与队列入口。
  void _noteUploadMessageConsumed() {
    for (final t in app.uploadsOf(widget.sessionId)) {
      if (t.isDone) _consumedUploadIds.add(t.localId);
    }
    _syncUploadBar();
  }

  /// 上传条显隐同步(app notify / 进页面 / 消息消费 / 抽屉关闭时调):
  /// - 新上传活动(新任务出现、失败/暂停被继续)→ 复位显示、取消待收起;
  /// - 全部就绪且消息已消费 → 排一次 2.5s 后自动收起(到时复核,
  ///   期间出现失败/暂停/新任务就不收);
  /// - 其余情况(在途/失败/暂停/未消费)不排计时,条保持可见。
  /// 进页面时首次见到就已就绪的任务按陈旧任务记为已消费
  /// (它的消息不在本页输入区里),免得「全部已就绪」永久挂着。
  void _syncUploadBar() {
    final tasks = app
        .uploadsOf(widget.sessionId)
        .where((t) => t.status != UploadStatus.cancelled)
        .toList();
    var newActivity = false;
    for (final t in tasks) {
      final prev = _prevUploadStatus[t.localId];
      if (prev == null) {
        if (t.isDone) {
          if (!_sendingAttachments) _consumedUploadIds.add(t.localId);
        } else {
          newActivity = true;
        }
      } else if (t.isActive &&
          prev != UploadStatus.pending &&
          prev != UploadStatus.running &&
          prev != UploadStatus.processing) {
        newActivity = true; // 失败/暂停被继续或重试
      }
      _prevUploadStatus[t.localId] = t.status;
    }
    final liveIds = tasks.map((t) => t.localId).toSet();
    _prevUploadStatus.removeWhere((id, _) => !liveIds.contains(id));
    if (newActivity) {
      _uploadBarHidden = false;
      _uploadBarAutoHideTimer?.cancel();
      _uploadBarAutoHideTimer = null;
    }
    if (!_uploadBarHidden &&
        !_uploadQueueOpen &&
        shouldAutoHideUploadBar(tasks, _consumedUploadIds)) {
      // ??= 只排一次:流式回复的 notify 高频到达,反复重排永远收不掉
      _uploadBarAutoHideTimer ??= Timer(kUploadBarAutoHideDelay, () {
        _uploadBarAutoHideTimer = null;
        if (!mounted || _uploadQueueOpen) return;
        // 到时复核:期间有新任务/失败/暂停出现就不收
        if (shouldAutoHideUploadBar(
            app.uploadsOf(widget.sessionId), _consumedUploadIds)) {
          setState(() => _uploadBarHidden = true);
        }
      });
    } else if (!shouldAutoHideUploadBar(tasks, _consumedUploadIds)) {
      _uploadBarAutoHideTimer?.cancel();
      _uploadBarAutoHideTimer = null;
    }
  }

  /// 发送后输入框上方的总进度条(字节加权,不是按文件个数):
  /// 「正在上传 2/3 · 312MB/1.02GB · 2.4 MB/s」,点它展开队列抽屉。
  /// 全部就绪时显示「全部已就绪」,消息消费后短暂停留自动收起;
  /// × 只收起本条(≠取消,上传继续后台跑)。
  Widget _uploadBar() {
    final tasks = app.uploadsOf(widget.sessionId);
    if (tasks.isEmpty || _uploadBarHidden) return const SizedBox.shrink();
    final sum = app.uploadSummary(widget.sessionId);
    final allDone = app.uploadsAllDone(widget.sessionId);
    final progress = sum.totalBytes <= 0 ? 0.0 : (sum.doneBytes / sum.totalBytes).clamp(0.0, 1.0);
    final label = allDone
        ? '全部已就绪'
        : '正在上传 ${sum.doneFiles}/${sum.totalFiles} · ${UploadTask.formatBytes(sum.doneBytes)}/${UploadTask.formatBytes(sum.totalBytes)} · ${UploadTask.formatSpeed(sum.speedBps)}';
    return GestureDetector(
      onTap: _openUploadQueue,
      child: Container(
        decoration: BoxDecoration(
          color: ZT.surface,
          border: Border(top: BorderSide(width: 1.2, color: ZT.edge)),
        ),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            Icon(allDone ? Icons.check_circle_rounded : Icons.cloud_upload_rounded,
                size: 16, color: allDone ? ZT.aqua : ZT.primary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: ZT.ink)),
            ),
            GestureDetector(
              onTap: () {
                _uploadBarAutoHideTimer?.cancel();
                _uploadBarAutoHideTimer = null;
                setState(() => _uploadBarHidden = true);
              },
              child: Icon(Icons.close_rounded, size: 16, color: ZT.inkSoft),
            ),
          ]),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: progress,
            minHeight: 4,
            backgroundColor: ZT.edge,
            valueColor: AlwaysStoppedAnimation<Color>(allDone ? ZT.aqua : ZT.primary),
          ),
        ]),
      ),
    );
  }

  /// 队列抽屉(75% 高):头 + 全部暂停/全部取消 + 关闭 ×(关闭≠取消)。
  /// 每行:缩略图/文件图标 + 名 + 大小 + 文字状态 + 进度条 + 速度/ETA +
  /// 按状态只给一组动作(上传中 暂停/取消,已暂停 继续/取消,失败 重试/移除,
  /// 已完成 ✓已就绪/移除);失败行旁边就有重试和原因,不只弹 toast。
  Future<void> _openUploadQueue() async {
    // 看队列期间暂停自动收起计时,关掉抽屉再重新计时
    _uploadQueueOpen = true;
    _uploadBarAutoHideTimer?.cancel();
    _uploadBarAutoHideTimer = null;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: ZT.surface,
      isScrollControlled: true,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: ZT.edge, width: 1),
      ),
      builder: (sheetContext) => AnimatedBuilder(
        animation: app,
        builder: (context, _) {
          final tasks = app.uploadsOf(widget.sessionId);
          final sum = app.uploadSummary(widget.sessionId);
          final allDone = app.uploadsAllDone(widget.sessionId);
          final progress = sum.totalBytes <= 0 ? 0.0 : (sum.doneBytes / sum.totalBytes).clamp(0.0, 1.0);
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(context).size.height * 0.75,
              child: Column(children: [
                sheetHandle(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 8, 10, 6),
                  child: Row(children: [
                    Icon(Icons.cloud_upload_rounded, size: 18, color: ZT.primary),
                    const SizedBox(width: 8),
                    Text(allDone ? '全部已就绪' : '上传队列',
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                    const SizedBox(width: 8),
                    Text('${UploadTask.formatBytes(sum.doneBytes)}/${UploadTask.formatBytes(sum.totalBytes)}',
                        style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
                    const Spacer(),
                    TextButton(
                      onPressed: tasks.isEmpty ? null : () => unawaited(app.pauseAllUploads(widget.sessionId)),
                      child: const Text('全部暂停', style: TextStyle(fontSize: 13)),
                    ),
                    TextButton(
                      onPressed: tasks.isEmpty ? null : () => unawaited(app.cancelAllUploads(widget.sessionId)),
                      child: const Text('全部取消', style: TextStyle(fontSize: 13)),
                    ),
                    IconButton(
                      tooltip: '关闭(上传继续后台跑)',
                      icon: const Icon(Icons.close_rounded, size: 20),
                      onPressed: () => Navigator.pop(sheetContext),
                    ),
                  ]),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  child: LinearProgressIndicator(
                    value: progress,
                    minHeight: 4,
                    backgroundColor: ZT.edge,
                    valueColor: AlwaysStoppedAnimation<Color>(allDone ? ZT.aqua : ZT.primary),
                  ),
                ),
                const SizedBox(height: 6),
                Expanded(
                  child: tasks.isEmpty
                      ? Center(
                          child: Text('暂无上传任务',
                              style: TextStyle(fontSize: 13, color: ZT.inkFaint)),
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                          itemCount: tasks.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 8),
                          itemBuilder: (context, i) => _uploadRow(tasks[i]),
                        ),
                ),
              ]),
            ),
          );
        },
      ),
    );
    _uploadQueueOpen = false;
    if (mounted) _syncUploadBar();
  }

  Widget _uploadRow(UploadTask task) {
    final progress = task.size <= 0 ? 0.0 : (task.confirmedBytes / task.size).clamp(0.0, 1.0);
    final speedText = task.status == UploadStatus.running
        ? '${UploadTask.formatSpeed(task.speedBps)}${task.etaSeconds != null ? ' · ${UploadTask.formatEta(task.etaSeconds)}' : ''}'
        : '';
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: ShapeDecoration(
        color: ZT.bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: ZT.inkSide(w: 1.1, color: ZT.edge),
        ),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: task.kind == 'image'
              ? chatImageThumb(task.localPath, size: 40)
              : Container(
                  width: 40,
                  height: 40,
                  color: ZT.surface,
                  alignment: Alignment.center,
                  child: Icon(Icons.insert_drive_file_rounded, size: 20, color: ZT.aqua),
                ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                child: Text(task.fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ZT.ink)),
              ),
              const SizedBox(width: 6),
              Text(UploadTask.formatBytes(task.size),
                  style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
            ]),
            const SizedBox(height: 2),
            Text(
              task.status == UploadStatus.failed && (task.error?.isNotEmpty ?? false)
                  ? '${task.statusLabel} · ${task.error}'
                  : task.status == UploadStatus.paused && (task.error?.isNotEmpty ?? false)
                      ? '${task.statusLabel} · ${task.error}'
                      : task.statusLabel,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: 12,
                  color: task.status == UploadStatus.failed ? ZT.grape : ZT.inkSoft,
                  height: 1.4),
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(
              value: progress,
              minHeight: 4,
              backgroundColor: ZT.edge,
              valueColor: AlwaysStoppedAnimation<Color>(
                  task.isDone ? ZT.aqua : ZT.primary),
            ),
            if (speedText.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(speedText, style: TextStyle(fontSize: 11.5, color: ZT.inkFaint)),
            ],
          ]),
        ),
        const SizedBox(width: 8),
        _uploadRowActions(task),
      ]),
    );
  }

  /// 按状态只给一组动作(失败行重试就在行内,不只弹 toast)。
  Widget _uploadRowActions(UploadTask task) {
    Widget btn(String label, VoidCallback onTap, {bool primary = false}) {
      return TextButton(
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: onTap,
        child: Text(label,
            style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: primary ? ZT.primary : ZT.inkSoft)),
      );
    }

    return switch (task.status) {
      UploadStatus.running || UploadStatus.processing => Column(mainAxisSize: MainAxisSize.min, children: [
          btn('暂停', () => unawaited(app.pauseUpload(task))),
          btn('取消', () => unawaited(app.cancelUpload(task))),
        ]),
      UploadStatus.paused => Column(mainAxisSize: MainAxisSize.min, children: [
          btn('继续', () => unawaited(app.resumeUpload(task)), primary: true),
          btn('取消', () => unawaited(app.cancelUpload(task))),
        ]),
      UploadStatus.failed => Column(mainAxisSize: MainAxisSize.min, children: [
          btn('重试', () => unawaited(app.resumeUpload(task)), primary: true),
          btn('移除', () => unawaited(app.removeUpload(task))),
        ]),
      UploadStatus.ready => Column(mainAxisSize: MainAxisSize.min, children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.check_rounded, size: 14, color: ZT.aqua),
            const SizedBox(width: 2),
            Text('已就绪', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: ZT.aqua)),
          ]),
          btn('移除', () => unawaited(app.removeUpload(task))),
        ]),
      UploadStatus.pending => Column(mainAxisSize: MainAxisSize.min, children: [
          btn('取消', () => unawaited(app.cancelUpload(task))),
        ]),
      UploadStatus.cancelled => Column(mainAxisSize: MainAxisSize.min, children: [
          btn('移除', () => unawaited(app.removeUpload(task))),
        ]),
    };
  }
}

// ---------------------------------------------------------------- widgets

/// 二级模型选择器:一级供应商列表,点供应商展开该组的模型列表。
/// 模型 + 思考等级 一体选择弹层:思考档位(Codex 推理强度)随选中模型动态变化
/// (取服务端该模型声明的 efforts),「完成」一次性带回两者。
/// 再点一次已选中的档位 = 回到「默认」(不注入,模型自己的行为)。
class _ModelThinkingSheet extends StatefulWidget {
  final List<Map<String, dynamic>> groups;
  final String currentModel;
  final String? currentThinking;

  /// 本会话引擎:OpenCode 没有思考等级选择器(efforts 不广告),只选模型。
  final String engine;

  /// 引擎不可用时服务端给的原因(CLI 缺失/未登录),弹层顶部如实显示。
  final String? error;

  const _ModelThinkingSheet({
    required this.groups,
    required this.currentModel,
    this.currentThinking,
    this.engine = kEngineCodex,
    this.error,
  });

  @override
  State<_ModelThinkingSheet> createState() => _ModelThinkingSheetState();
}

class _ModelThinkingSheetState extends State<_ModelThinkingSheet> {
  late String _model;
  String? _thinking;

  @override
  void initState() {
    super.initState();
    _model = widget.currentModel;
    _thinking = widget.currentThinking;
  }

  @override
  Widget build(BuildContext context) {
    final isOc = widget.engine == kEngineOpencode;
    final options = thinkingOptionsFor(_model, efforts: effortsOf(widget.groups, _model));
    // 换了模型后原档位不在新选项里 → 回落默认
    final selected = options.any((o) => o.$2 == _thinking) ? _thinking : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.error != null) ...[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: ZStatus.of(ZStatusState.failed, dark: ZT.isDark).bg,
              borderRadius: BorderRadius.circular(ZT.radius),
              border: Border.all(width: 1, color: ZT.rose.withValues(alpha: 0.35)),
            ),
            child: Text(widget.error!,
                style: TextStyle(fontSize: 12, height: 1.45, color: ZT.roseText)),
          ),
          const SizedBox(height: 10),
        ],
        Expanded(
          child: _ModelGroupPicker(
            groups: widget.groups,
            current: _model,
            engine: widget.engine,
            onPick: (m) => setState(() {
              _model = m;
              if (!thinkingOptionsFor(m, efforts: effortsOf(widget.groups, m)).any((o) => o.$2 == _thinking)) _thinking = null;
            }),
          ),
        ),
        // 思考等级 = Codex 推理强度;OpenCode 不显示、不发送。
        if (!isOc) ...[
        const SizedBox(height: 10),
        Row(children: [
          Icon(Icons.psychology_alt_rounded, size: 15, color: ZT.grape),
          const SizedBox(width: 6),
          const Text('思考等级', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
          const SizedBox(width: 6),
          Text(selected == null ? '· 默认' : '',
              style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
        ]),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final (label, value) in options) _thinkingPill(label, value, selected == value),
          ],
        ),
        ],
        const SizedBox(height: 12),
        BigButton(
          label: '完成',
          icon: Icons.check_rounded,
          onPressed: () =>
              Navigator.pop(context, (_model, isOc ? null : _thinking)),
        ),
      ],
    );
  }

  Widget _thinkingPill(String label, String value, bool selected) {
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: () => setState(() => _thinking = _thinking == value ? null : value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: ShapeDecoration(
          color: selected ? ZT.primaryTint : ZT.bg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(999),
            side: ZT.inkSide(w: selected ? 1.5 : 1.2, color: selected ? ZT.primary : ZT.edge),
          ),
        ),
        child: Text(label,
            style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: selected ? ZT.primary : ZT.inkSoft)),
      ),
    );
  }
}

class _ModelGroupPicker extends StatefulWidget {
  final List<Map<String, dynamic>> groups;
  final String current;
  final void Function(String modelId) onPick;
  final String engine;

  const _ModelGroupPicker({
    required this.groups,
    required this.current,
    required this.onPick,
    this.engine = kEngineCodex,
  });

  @override
  State<_ModelGroupPicker> createState() => _ModelGroupPickerState();
}

class _ModelGroupPickerState extends State<_ModelGroupPicker> {
  Map<String, dynamic>? _openGroup; // null = 显示一级供应商列表

  @override
  Widget build(BuildContext context) {
    if (_openGroup != null) return _level2(_openGroup!);
    return _level1();
  }

  Widget _header(String title, {VoidCallback? onBack}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(children: [
        if (onBack != null)
          GestureDetector(
            onTap: onBack,
            child: Padding(
              padding: EdgeInsets.only(right: 8),
              child: Icon(Icons.arrow_back_rounded, size: 20, color: ZT.inkSoft),
            ),
          ),
        Icon(Icons.dns_rounded, size: 18, color: ZT.primary),
        const SizedBox(width: 8),
        Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        const Spacer(),
        // 关闭 X:取消选择(只靠滑动关闭/点「完成」不够直观)。
        IconButton(
          tooltip: '关闭',
          icon: const Icon(Icons.close_rounded, size: 20),
          onPressed: () => Navigator.pop(context),
        ),
      ]),
    );
  }

  /// 一级:供应商(默认 / OpenAI 官方 / codex-routes.json 里的自定义路由供应商…)。
  Widget _level1() {
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      _header('选择供应商 · ${engineLabel(widget.engine)}'),
      Flexible(
        child: widget.groups.isEmpty
            ? Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Text(
                    widget.engine == kEngineOpencode
                        ? 'OpenCode 模型列表为空(请确认服务器电脑已安装并登录 OpenCode CLI)'
                        : '模型列表为空(后端 /api/models/grouped 没拉到)',
                    style: TextStyle(fontSize: 12.5, color: ZT.inkFaint)),
              )
            : ListView(shrinkWrap: true, children: [
                for (final g in widget.groups)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: _GroupRow(
                      group: g,
                      containsCurrent: _groupHasCurrent(g),
                      onTap: () => setState(() => _openGroup = g),
                    ),
                  ),
              ]),
      ),
    ]);
  }

  /// 二级:该供应商下的模型。
  Widget _level2(Map<String, dynamic> g) {
    final models = (g['models'] as List? ?? const [])
        .whereType<Map>()
        .map((m) => m.cast<String, dynamic>())
        .toList();
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      _header('${g['label'] ?? g['id']}', onBack: () => setState(() => _openGroup = null)),
      Flexible(
        child: ListView(shrinkWrap: true, children: [
          for (final m in models)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: _OptionRow(
                name: '${m['label'] ?? m['id']}',
                desc: '${m['description'] ?? ''}'.trim().isEmpty
                    ? null
                    : '${m['description']}',
                selected: '${m['id']}' == widget.current,
                accent: ZT.primary,
                onTap: () => widget.onPick('${m['id']}'),
              ),
            ),
        ]),
      ),
    ]);
  }

  bool _groupHasCurrent(Map<String, dynamic> g) {
    final models = (g['models'] as List? ?? const []).whereType<Map>();
    return models.any((m) => '${m['id']}' == widget.current);
  }
}

/// 一级供应商行:组名 + 模型数 + 右箭头;当前模型在该组时高亮。
class _GroupRow extends StatelessWidget {
  final Map<String, dynamic> group;
  final bool containsCurrent;
  final VoidCallback onTap;

  const _GroupRow({required this.group, required this.containsCurrent, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final count = (group['models'] as List? ?? const []).length;
    final accent = containsCurrent ? ZT.primary : ZT.ink;
    return Material(
      color: Colors.transparent,
      child: Ink(
        decoration: ShapeDecoration(
          color: containsCurrent ? ZT.primary.withValues(alpha: 0.08) : ZT.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(ZT.radius),
            side: ZT.inkSide(w: containsCurrent ? 1.5 : 1.2, color: containsCurrent ? ZT.primary : ZT.edge),
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(ZT.radius),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            child: Row(children: [
              Expanded(
                child: Text('${group['label'] ?? group['id']}',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: accent)),
              ),
              Text('$count 个模型',
                  style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right_rounded, size: 18, color: ZT.inkFaint),
            ]),
          ),
        ),
      ),
    );
  }
}

/// 选项行:整行等宽,选中打勾。
class _OptionRow extends StatelessWidget {
  final String name;
  final String? desc;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  const _OptionRow({
    required this.name,
    this.desc,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: Ink(
        decoration: ShapeDecoration(
          color: selected ? accent.withValues(alpha: 0.12) : ZT.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(ZT.radius),
            side: ZT.inkSide(w: selected ? 1.5 : 1.2, color: selected ? accent : ZT.edge),
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(ZT.radius),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(name,
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          fontFamily: ZT.mono,
                          color: selected ? accent : ZT.ink)),
                  if (desc != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(desc!,
                          style: TextStyle(
                              fontSize: 12, color: ZT.inkFaint)),
                    ),
                ]),
              ),
              if (selected) Icon(Icons.check_rounded, size: 16, color: accent),
            ]),
          ),
        ),
      ),
    );
  }
}

/// 权限请求卡:显示工具与输入,允许/拒绝(可附留言);非交互工具另给「本会话总是允许」。
/// AskUserQuestion 是「模型问用户」,不是「用户授权模型」——同一骨架但语义分流:
/// 标题去工具名、选项 description 常显、单选圆多选方、按钮「跳过」。
/// 公开为 PermissionCard 以便单测覆盖两种语义分支。
class PermissionCard extends StatefulWidget {
  final PermissionReq req;

  /// rememberTool = 用户勾了「本会话总是允许」:server 端记名,同工具后续免弹。
  final void Function(bool allow, String message, Map<String, dynamic>? updatedInput, [bool rememberTool]) onAnswer;

  const PermissionCard({super.key, required this.req, required this.onAnswer});

  @override
  State<PermissionCard> createState() => _PermissionCardState();
}

class _PermissionCardState extends State<PermissionCard> {
  final _message = TextEditingController();
  String? _pretty;
  bool _remember = false; // 本会话总是允许:勾上后点「允许」即记名,同工具后续免弹。
  // AskUserQuestion 的选择:问题文本 → 已选 option label 集合
  final _picked = <String, Set<String>>{};

  @override
  void dispose() {
    _message.dispose();
    super.dispose();
  }

  String get _prettyInput {
    if (_pretty != null) return _pretty!;
    try {
      _pretty = widget.req.input.isEmpty
          ? ''
          : const JsonEncoder.withIndent('  ').convert(widget.req.input);
    } on Object {
      _pretty = '${widget.req.input}';
    }
    return _pretty!;
  }

  // ------------------------------------------------------ AskUserQuestion

  bool get _isAsk => widget.req.toolName == 'AskUserQuestion';

  List<Map<String, dynamic>> get _questions {
    if (!_isAsk) return const [];
    final qs = widget.req.input['questions'];
    if (qs is! List) return const [];
    return [for (final q in qs) if (q is Map) q.cast<String, dynamic>()];
  }

  bool get _askReady {
    if (_questions.isEmpty) return false;
    for (final q in _questions) {
      final picked = _picked['${q['question'] ?? ''}'];
      if (picked == null || picked.isEmpty) return false;
    }
    return true;
  }

  /// 应答载荷:原 input + answers(问题 → 逗号连接的选项;多选也这么回)。
  Map<String, dynamic> get _askAnswers {
    final answers = <String, dynamic>{};
    for (final q in _questions) {
      final question = '${q['question'] ?? ''}';
      answers[question] = (_picked[question] ?? const <String>{}).join(', ');
    }
    return {...widget.req.input, 'answers': answers};
  }

  List<Widget> _questionWidgets(Map<String, dynamic> q) {
    final question = '${q['question'] ?? ''}';
    final header = '${q['header'] ?? ''}'.trim();
    final options = (q['options'] as List?) ?? const [];
    final multi = q['multiSelect'] == true;
    final picked = _picked.putIfAbsent(question, () => <String>{});
    return [
      Padding(
        padding: const EdgeInsets.only(top: 9),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (header.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(right: 7, top: 1),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: ZT.primaryTint,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(header,
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ZT.primaryText)),
            ),
          Expanded(
            child: Text(question,
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, height: 1.35)),
          ),
          // 单选/多选必须一眼可辨:否则用户点第二个静默清掉第一个,会当成 bug。
          Padding(
            padding: const EdgeInsets.only(left: 6, top: 1),
            child: Text(multi ? '可多选' : '单选',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: ZT.inkFaint)),
          ),
        ]),
      ),
      // 选项整行可点:label 一行,description 直接铺在下行常显。
      // 原来把 description 塞 tooltip —— 手机没有 hover,等于没给用户看。
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Column(
          children: [
            for (final o in options)
              if (o is Map)
                _askOption(
                  label: '${o['label'] ?? ''}',
                  description: '${o['description'] ?? ''}'.trim(),
                  selected: picked.contains('${o['label'] ?? ''}'),
                  multi: multi,
                  onTap: () => setState(() {
                    final label = '${o['label'] ?? ''}';
                    if (multi) {
                      picked.contains(label) ? picked.remove(label) : picked.add(label);
                    } else {
                      picked
                        ..clear()
                        ..add(label);
                    }
                  }),
                ),
          ],
        ),
      ),
    ];
  }

  /// 单个选项:左侧单选圆点 / 多选方框,右侧 label + description。
  Widget _askOption({
    required String label,
    required String description,
    required bool selected,
    required bool multi,
    required VoidCallback onTap,
  }) {
    final accent = ZT.primary;
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Material(
        color: selected ? accent.withValues(alpha: 0.10) : ZT.surfaceHi,
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(9),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                width: selected ? 1.6 : 1.0,
                color: selected ? accent : ZT.line,
              ),
            ),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: _marker(selected: selected, multi: multi, accent: accent),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(label,
                      style: TextStyle(
                          fontSize: 12.5,
                          height: 1.3,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w700,
                          color: ZT.ink)),
                  if (description.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(description,
                          style: TextStyle(fontSize: 12, height: 1.35, color: ZT.inkSoft)),
                    ),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  /// 单选=圆形(选中实心点),多选=方形(选中打勾)。形状本身就是语义。
  Widget _marker({required bool selected, required bool multi, required Color accent}) {
    if (multi) {
      return Container(
        width: 16,
        height: 16,
        decoration: BoxDecoration(
          color: selected ? accent : Colors.transparent,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(width: 1.4, color: selected ? accent : ZT.inkFaint),
        ),
        child: selected ? Icon(Icons.check_rounded, size: 12, color: ZT.onInk) : null,
      );
    }
    return Container(
      width: 16,
      height: 16,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(width: 1.4, color: selected ? accent : ZT.inkFaint),
      ),
      alignment: Alignment.center,
      child: selected
          ? Container(width: 8, height: 8, decoration: BoxDecoration(shape: BoxShape.circle, color: accent))
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final questions = _questions;
    final isAsk = _isAsk && questions.isNotEmpty;
    // 正文区:问询卡是题目列表,审批卡是 JSON 输入 + 留言框。标题和按钮固定在
    // 卡片两头,只有正文滚动 —— 题量再多「跳过/提交回答」也永远可达。
    final body = <Widget>[
      if (isAsk)
        for (final q in questions) ..._questionWidgets(q)
      else ...[
        if (_prettyInput.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 130),
              child: SingleChildScrollView(
                child: SelectableText(_prettyInput,
                    style: TextStyle(
                        fontSize: 12, height: 1.45, fontFamily: ZT.mono, color: ZT.inkSoft)),
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: TextField(
            controller: _message,
            style: const TextStyle(fontSize: 12.5),
            decoration: const InputDecoration(
                isDense: true, hintText: '给它的留言(可空)'),
          ),
        ),
      ],
    ];
    return Container(
      decoration: BoxDecoration(
        color: ZT.surface,
        // 问询卡用主色(是"问你话"),审批卡用琥珀(是"要你授权") —— 颜色分流语义。
        // 独立条:整圈描边,固定在输入框上方,不随消息流滚动。
        border: Border.all(width: 1.2, color: isAsk ? ZT.primary : ZT.lemon),
      ),
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
      // 高度封顶 + 正文滚动:本卡挂在聊天页 Column 里不可滚,3 问 × 4 选项曾把
      // 整屏撑爆 —— 按钮和输入栏全被顶出屏外,跳过/提交都够不着,会话像死机。
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.62),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(children: [
              Icon(isAsk ? Icons.help_outline_rounded : Icons.verified_user_rounded,
                  size: 15, color: isAsk ? ZT.primary : ZT.lemon),
              const SizedBox(width: 7),
              Expanded(
                child: isAsk
                    // 问询卡是「模型在问你」,标题就是它要问的事 —— 别再把内部工具名
                    // AskUserQuestion 摆在标题位,那不是用户需要知道的信息。
                    ? Text(questions.length > 1 ? '需要你确认 ${questions.length} 个问题' : '需要你确认',
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))
                    : Text('权限请求 · ${widget.req.toolName}',
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: ShapeDecoration(
                  color: ZT.lemon,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                child: Text('待确认',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ZT.ink)),
              ),
            ]),
            Flexible(
              child: SingleChildScrollView(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: body),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 9),
              child: Row(children: [
                Expanded(
                  child: isAsk
                      // 问询卡上是「模型问你」,不是「申请授权」。原「拒绝」语义错位
                      // (像在批权限);改成「跳过」——它是"这题我不答",而非否决。
                      ? BigButton(
                          label: '跳过',
                          color: ZT.surfaceHi,
                          textColor: ZT.inkSoft,
                          onPressed: () => widget.onAnswer(false, _message.text.trim(), null),
                        )
                      : BigButton(
                          label: '拒绝',
                          color: ZT.rose,
                          textColor: ZT.onInk,
                          onPressed: () => widget.onAnswer(false, _message.text.trim(), null),
                        ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: isAsk
                      ? BigButton(
                          label: _askReady ? '提交回答' : '请先选择',
                          onPressed: _askReady ? () => widget.onAnswer(true, '', _askAnswers) : null,
                        )
                      : BigButton(
                          label: '允许',
                          onPressed: () => widget.onAnswer(
                              true, _message.text.trim(), null, _remember),
                        ),
                ),
              ]),
            ),
            // 审批疲劳的解法:连续干活时同一工具不用一遍遍点。Ask 卡不适用(每次问题不同)。
            // 勾选框只记意向,真正生效在点「允许」时随 rememberTool 一起回传。
            if (!isAsk)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(children: [
                  SizedBox(
                    width: 24,
                    height: 24,
                    child: Checkbox(
                      value: _remember,
                      activeColor: ZT.lemon,
                      checkColor: ZT.ink,
                      side: BorderSide(color: ZT.inkFaint, width: 1.2),
                      onChanged: (v) => setState(() => _remember = v ?? false),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _remember = !_remember),
                      child: Text('本会话总是允许 ${widget.req.toolName}',
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                    ),
                  ),
                ]),
              ),
          ],
        ),
      ),
    );
  }
}

/// 静默期骨架行:已送达、模型还没开口。优先用上游中转代理的真实相位
/// ("已转发上游 · 等首包"),没有(非中转模型/旧 server)退回「正在思考」本地猜;
/// 秒数在跳就不像死机;超 5s/15s 分级解释。迟迟无首包不用客户端瞎猜——服务端
/// 看门狗会中断回合并落一条错误,错误行出现瞬间 running 变 false,本行自然消失。
class _SilenceHint extends StatefulWidget {
  final String model;
  final String? upstreamPhase; // 'request'/'first_byte'/null
  final DateTime? upstreamAt; // 相位事件的本地到达时刻
  const _SilenceHint({required this.model, this.upstreamPhase, this.upstreamAt});

  @override
  State<_SilenceHint> createState() => _SilenceHintState();
}

class _SilenceHintState extends State<_SilenceHint> {
  late final _start = DateTime.now();
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final sec = now.difference(_start).inSeconds;
    final phase = widget.upstreamPhase;
    // 有真实相位就从事件到达时刻起秒,没有就从骨架行挂上时刻起秒
    final anchor = widget.upstreamAt ?? _start;
    final phaseSec = now.difference(anchor).inSeconds.clamp(0, 999);
    final String label;
    if (phase == 'request') {
      label = '${widget.model} 已转发上游 · 等首包 ${phaseSec}s';
    } else if (phase == 'first_byte') {
      label = '${widget.model} 上游已回包 · 等首个字 ${phaseSec}s';
    } else {
      label = '${widget.model} 正在思考 ${sec}s';
    }
    // 等得越久,话说得越多:5s 提示可能慢,15s 明说上游没回音、兜底是什么。
    final long = (phase == 'request' ? phaseSec : sec);
    final hint = long >= 15
        ? '· 仍无首包,上游可能拥堵;持续无响应会被自动中断并报错'
        : long >= 5
            ? '· 冷启动或慢路由会慢一些'
            : '';
    return Row(children: [
      PulseDot(color: ZT.primary, animate: true, size: 6),
      const SizedBox(width: 6),
      Expanded(
        child: Text('$label $hint',
            style: TextStyle(fontSize: 12, color: ZT.inkSoft, fontFamily: ZT.sans)),
      ),
    ]);
  }
}

/// 发送 / 停止按钮:按下沉进辉光里,松手弹回。
class _SendOrStop extends StatefulWidget {
  final bool canStop;
  final bool hasText;
  final VoidCallback onSend;
  final VoidCallback onStop;

  /// 已点停止、正在等 CLI 落定的窗口期:按钮转圈防重复点,给即时反馈
  final bool stopping;

  const _SendOrStop({
    required this.canStop,
    required this.hasText,
    required this.onSend,
    required this.onStop,
    this.stopping = false,
  });

  @override
  State<_SendOrStop> createState() => _SendOrStopState();
}

/// 输入区右侧按钮形态(纯函数,便于测试)。
enum ComposerButtons {
  /// 空闲:只有发送键
  send,

  /// 回合进行中且输入框为空:只有停止键(保持干净)
  stop,

  /// 回合进行中且输入框有内容(文字/图片/附件):发送 + 停止双键
  sendAndStop,
}

/// 判定规则:
/// - [canStop] = 在线且在跑(断线时 running 可能是冻结假象,不认);
/// - 运行中只要有输入就给发送键——否则用户打了字/选了图却没有入口发出去
///   (原来运行中整个按钮被停止键取代,排队/插话功能等于摸不到)。
/// 从当前暂存列表里移除已发出的项(每个已发项只移除一个匹配),其余保留。
/// 发送等待期间新加的附件不在 [sent] 里,不会被误删。
List<T> remainingAfterSent<T>(List<T> current, List<T> sent, bool Function(T, T) same) {
  final remaining = List<T>.of(current);
  for (final item in sent) {
    final idx = remaining.indexWhere((e) => same(e, item));
    if (idx >= 0) remaining.removeAt(idx);
  }
  return remaining;
}

/// A-H3 附件起跑失败提示:有失败返回整条中止发送的 toast 文案(点名
/// 失败附件、说明消息未发且附件保留),无失败返回 null 放行发送。
/// 全部失败也走这里,不退化成纯文本/默认指令。
String? attachmentStartFailureToast(List<String> failedNames) {
  if (failedNames.isEmpty) return null;
  return '附件「${failedNames.join('、')}」没能开始上传,消息未发送,附件已保留,可重试';
}

ComposerButtons composerButtonsOf({required bool canStop, required bool hasText}) {
  if (!canStop) return ComposerButtons.send;
  return hasText ? ComposerButtons.sendAndStop : ComposerButtons.stop;
}

class _SendOrStopState extends State<_SendOrStop> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    switch (composerButtonsOf(canStop: widget.canStop, hasText: widget.hasText)) {
      case ComposerButtons.stop:
        return _stopButton();
      case ComposerButtons.sendAndStop:
        return Row(mainAxisSize: MainAxisSize.min, children: [
          _sendButton(enabled: true),
          const SizedBox(width: 7),
          _stopButton(),
        ]);
      case ComposerButtons.send:
        return _sendButton(enabled: widget.hasText);
    }
  }

  /// 停止键(带乐观反馈:点下瞬间转「停止中」,不等 CLI 掐断流再转回)
  Widget _stopButton() {
    final stopping = widget.stopping;
    return GestureDetector(
      onTapDown: (_) => setState(() => _pressed = true),
      onTapUp: (_) => setState(() => _pressed = false),
      onTapCancel: () => setState(() => _pressed = false),
      onTap: stopping ? null : widget.onStop,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 90),
        width: 40,
        height: 40,
        transform: Matrix4.diagonal3Values(
            _pressed ? 0.92 : 1, _pressed ? 0.92 : 1, 1),
        transformAlignment: Alignment.center,
        decoration: BoxDecoration(
          color: ZT.rose,
          shape: BoxShape.circle,
        ),
        child: stopping
            ? SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2.2, color: ZT.onInk),
              )
            : Icon(Icons.stop_rounded, color: ZT.onInk, size: 20),
      ),
    );
  }

  Widget _sendButton({required bool enabled}) {
    return GestureDetector(
      onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
      onTapUp: (_) => setState(() => _pressed = false),
      onTapCancel: () => setState(() => _pressed = false),
      onTap: enabled ? widget.onSend : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 90),
        width: 40,
        height: 40,
        transform: Matrix4.diagonal3Values(
            enabled && _pressed ? 0.92 : 1, enabled && _pressed ? 0.92 : 1, 1),
        transformAlignment: Alignment.center,
        decoration: BoxDecoration(
          color: enabled ? ZT.primary : ZT.line,
          shape: BoxShape.circle,
        ),
        // 圆形上箭头发送键:有内容实心高亮,无内容灰色不可点。品牌底 +
        // 对比安全的图标色(鲜橘底配墨字,深底配白字)。
        child: Icon(Icons.arrow_upward_rounded,
            color: enabled
                ? (ZT.palette.neoShadow ? ZT.ink : ZT.onInk)
                : ZT.inkFaint,
            size: 22),
      ),
    );
  }
}

/// 底部快捷条磁贴:图标 + 一行文案,等宽排列(恢复 UI 2.0 之前的位置)。
class _QuickTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final String tooltip;
  final Color? accent;

  /// true = 用小转圈代替图标(如刷新历史拉取中)。
  final bool busy;
  final VoidCallback onTap;

  const _QuickTile({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.accent,
    this.busy = false,
  });

  @override
  Widget build(BuildContext context) {
    final c = accent ?? ZT.inkSoft;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        child: Ink(
          height: 54,
          decoration: ShapeDecoration(
            color: ZT.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(ZT.radius),
              side: ZT.inkSide(w: 1),
            ),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(ZT.radius),
            onTap: onTap,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                busy
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: c),
                      )
                    : Icon(icon, size: 20, color: c),
                const SizedBox(height: 3),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 3),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: ZT.inkSoft),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}


