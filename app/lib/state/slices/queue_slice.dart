// 发送排队状态切片(优化方案 T4 试点):从 ZApp 拆出的第一个领域切片。
// 纯状态 + 领域规则;跨域依赖由 ZApp 注入,依赖方向:slice 不可反向引用 ZApp。
// - [onChanged]:数据变化后由 ZApp 传入 notifyListeners(UI 仍只监听 ZApp,零改动)
// - [currentSessionId]:当前会话读取器(enqueue 落到哪个会话)
// QueuedMessage 在本文件定义,zapp.dart 转出保持下游 import 不变。

import 'package:flutter/foundation.dart';

/// 排队中的消息(会话 running 时发的、等上一轮结束后再推的消息)。
/// 附件携带方式(定案):排队消息带 filePaths/imagePaths 字段,不把路径写进文本;
/// 派发时才把 filePaths 以「附件:」清单拼进正文(沿用既有文件引用语义),
/// imagePaths 走 WS chat.send 的 imagePaths 字段(不走 data URI)。
/// 入队时上传必须已完成(只存服务端已落盘路径),未传完的先不入队。
@immutable
class QueuedMessage {
  const QueuedMessage({required this.id, required this.text, this.images = const [], this.filePaths = const [], this.imagePaths = const [], this.echoImages = const []});
  final String id;
  final String text;
  final List<String> images;
  /// 服务端已落盘的文件路径(派发时拼进正文)。
  final List<String> filePaths;
  /// 服务端已落盘的图片路径(派发时走 WS imagePaths)。
  final List<String> imagePaths;

  /// 本地回显路径(与 [imagePaths] 同序):派发建乐观行时读本地副本,
  /// 不进 WS 载荷。队列纯内存态,不持久化。
  final List<String> echoImages;
}

class QueueSlice {
  QueueSlice({required this.onChanged, required this.currentSessionId});

  final void Function() onChanged;
  final String? Function() currentSessionId;

  final Map<String, List<QueuedMessage>> _queues = {};
  final Set<String> _autoConsumeOff = {}; // 默认开;关掉的会话记在这里
  int _queuedSeq = 0;

  List<QueuedMessage> queueOf(String sid) => _queues[sid] ?? const [];

  int queueCount(String sid) => _queues[sid]?.length ?? 0;

  bool autoConsumeOf(String sid) => !_autoConsumeOff.contains(sid);

  void setAutoConsume(String sid, {required bool on}) {
    if (on) {
      _autoConsumeOff.remove(sid);
    } else {
      _autoConsumeOff.add(sid);
    }
    onChanged();
  }

  /// 入队。返回 'queued' 成功 / 'duplicate' 文本与附件都相同 /
  /// 'session-changed'([expectedSessionId] 与当前会话不一致,A-H2 拒绝
  /// 进错会话的队列)。
  String enqueue(String text, {List<String> images = const [], List<String> filePaths = const [], List<String> imagePaths = const [], List<String> echoImages = const [], String? expectedSessionId}) {
    final sid = currentSessionId();
    if (expectedSessionId != null && expectedSessionId != sid) return 'session-changed';
    if (sid == null) return 'session-changed';
    final norm = text.trim();
    final q = _queues.putIfAbsent(sid, () => <QueuedMessage>[]);
    for (final m in q) {
      if (m.text.trim() == norm &&
          _sameItems(m.images, images) &&
          _sameItems(m.filePaths, filePaths) &&
          _sameItems(m.imagePaths, imagePaths)) {
        return 'duplicate';
      }
    }
    q.add(QueuedMessage(
      id: 'q${DateTime.now().microsecondsSinceEpoch}_${_queuedSeq++}',
      text: text,
      images: List<String>.of(images),
      filePaths: List<String>.of(filePaths),
      imagePaths: List<String>.of(imagePaths),
      echoImages: List<String>.of(echoImages),
    ));
    onChanged();
    return 'queued';
  }

  bool _sameItems(List<String> first, List<String> second) {
    if (first.length != second.length) return false;
    for (var i = 0; i < first.length; i++) {
      if (first[i] != second[i]) return false;
    }
    return true;
  }

  /// 置顶:把第 [index] 条提到队首(下一次优先推它)。
  void promoteQueued(String sid, int index) {
    final q = _queues[sid];
    if (q == null || index <= 0 || index >= q.length) return;
    q.insert(0, q.removeAt(index));
    onChanged();
  }

  void removeQueued(String sid, int index) {
    final q = _queues[sid];
    if (q == null || index < 0 || index >= q.length) return;
    q.removeAt(index);
    if (q.isEmpty) _queues.remove(sid);
    onChanged();
  }

  /// 修改排队文案;返回 false = 改成了与队内其他条重复,未生效。
  bool editQueued(String sid, int index, String text) {
    final q = _queues[sid];
    if (q == null || index < 0 || index >= q.length) return true;
    final norm = text.trim();
    for (var i = 0; i < q.length; i++) {
      if (i != index && q[i].text.trim() == norm) return false;
    }
    final old = q[index];
    q[index] = QueuedMessage(id: old.id, text: text, images: old.images, filePaths: old.filePaths, imagePaths: old.imagePaths, echoImages: old.echoImages);
    onChanged();
    return true;
  }

  /// 取出第 [index] 条(立即发送/自动消化共用的底层);队列空则清 key。
  /// 越界返回 null。
  QueuedMessage? takeQueued(String sid, int index) {
    final q = _queues[sid];
    if (q == null || index < 0 || index >= q.length) return null;
    final m = q.removeAt(index);
    if (q.isEmpty) _queues.remove(sid);
    return m;
  }

  /// 发送失败/条件不满足:塞回队首不丢。
  void requeueFirst(String sid, QueuedMessage m) {
    _queues.putIfAbsent(sid, () => <QueuedMessage>[]).insert(0, m);
  }

  /// 会话删除:排队消息一并丢弃。
  void discardQueues(String sid) {
    _queues.remove(sid);
    onChanged();
  }
}
