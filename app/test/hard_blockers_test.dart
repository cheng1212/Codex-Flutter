// 全面审核报告-2026-12-03 App 硬拦 A-H1..A-H6 回归测试。
// A-H1 上传并发门死锁 / A-H2 消息发错会话 / A-H3 附件起跑失败静默丢弃 /
// A-H4 明文连接警告判定 / A-H5 令牌失效误杀新登录 / A-H6 上传暂停双循环。
import 'dart:async';
import 'dart:io' show Directory, File;

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:codex_flutter/api.dart';
import 'package:codex_flutter/auth_expiry_guard.dart';
import 'package:codex_flutter/image_echo_map.dart';
import 'package:codex_flutter/session_utils.dart';
import 'package:codex_flutter/state/zapp.dart';
import 'package:codex_flutter/ui/chat_page.dart' show attachmentStartFailureToast;
import 'package:codex_flutter/ws.dart';

// ---------------------------------------------------------------- 假件

class FakeHttp {
  final calls = <({String method, String path, Object? body})>[];
  Object? Function(({String method, String path, Object? body}))? responder;

  HttpFn get fn => (method, path, body) async {
        final rec = (method: method, path: path, body: body);
        calls.add(rec);
        final r = responder?.call(rec);
        if (r is Exception) throw r;
        return r;
      };
}

class FakeChannel implements ZChannel {
  final sent = <Map>[];
  final _ctrl = StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<Map<String, dynamic>> get messages => _ctrl.stream;

  @override
  void send(Object? data) {
    final m = data! as Map;
    sent.add(m);
    if (m['type'] == 'auth') _ctrl.add({'kind': 'authenticated'});
  }

  void serverPush(Map<String, dynamic> m) => _ctrl.add(m);

  @override
  Future<void> close() async => _ctrl.close();
}

/// 假上传服务端:init/status/chunk/complete + 快路径 /files。
/// 记录每块 PUT 与 complete 次数,供双循环/死锁断言。
class FakeUploadServer {
  int _seq = 0;
  int inits = 0;
  int completes = 0;
  int fastUploads = 0;
  final chunkPuts = <String>[]; // 'uploadId/index'
  final _have = <String, Set<int>>{};
  final _total = <String, int>{};
  int _inFlightChunks = 0;
  int maxInFlightChunks = 0;

  /// 每块人为延迟(测并发上限);gate 非空时块 PUT 先等它放行。
  Duration chunkDelay = Duration.zero;
  Completer<void>? chunkGate;
  Completer<void>? fastGate;

  static const chunkSize = 4 * 1024 * 1024;

  Object? handle(({String method, String path, Object? body}) c) {
    final path = c.path;
    if (c.method == 'POST' && path.endsWith('/files')) {
      fastUploads++;
      return () async {
        if (fastGate != null) await fastGate!.future;
        return {'path': '/computer/pf/fast.bin'};
      }();
    }
    if (c.method == 'POST' && path.endsWith('/uploads')) {
      inits++;
      final id = 'u${++_seq}';
      final size = (c.body as Map)['size'] as int;
      final total = (size + chunkSize - 1) ~/ chunkSize;
      _have[id] = {};
      _total[id] = total;
      return {'uploadId': id, 'chunkSize': chunkSize, 'totalChunks': total, 'have': []};
    }
    final m = RegExp(r'/uploads/(u\d+)(?:/chunks/(\d+)|/(complete))?$').firstMatch(path);
    if (m == null) return null;
    final id = m.group(1)!;
    if (c.method == 'GET') {
      return {
        'uploadId': id,
        'chunkSize': chunkSize,
        'totalChunks': _total[id],
        'have': _have[id]!.toList()..sort(),
        'status': 'uploading',
      };
    }
    if (c.method == 'PUT' && m.group(2) != null) {
      final idx = int.parse(m.group(2)!);
      chunkPuts.add('$id/$idx');
      _inFlightChunks++;
      if (_inFlightChunks > maxInFlightChunks) maxInFlightChunks = _inFlightChunks;
      return () async {
        try {
          if (chunkGate != null) await chunkGate!.future;
          if (chunkDelay > Duration.zero) await Future<void>.delayed(chunkDelay);
          _have[id]!.add(idx);
          return {'index': idx, 'have': _have[id]!.toList()..sort()};
        } finally {
          _inFlightChunks--;
        }
      }();
    }
    if (c.method == 'POST' && m.group(3) == 'complete') {
      completes++;
      return {'ok': true, 'path': '/computer/pf/$id.bin'};
    }
    if (c.method == 'DELETE') return {'ok': true};
    return null;
  }
}

Future<void> pump([Duration d = const Duration(milliseconds: 2)]) => Future.delayed(d);

Future<void> until(bool Function() cond, {String reason = ''}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) fail('等待条件超时: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late FakeHttp http;
  late FakeChannel channel;
  late FakeUploadServer server;
  late ZApp app;
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ImageEchoMap.debugReset();
    http = FakeHttp();
    server = FakeUploadServer();
    dir = Directory.systemTemp.createTempSync('hard-blockers-');
    final socket = ZSocket(
      uri: Uri.parse('ws://h:5190'),
      token: 'tk',
      backoffBase: const Duration(milliseconds: 5),
      factory: (_) async => channel = FakeChannel(),
    );
    app = ZApp(api: ZApi(baseUrl: 'http://h:5190', token: 'tk', http: http.fn), socket: socket);
    http.responder = (c) =>
        server.handle(c) ??
        switch (c.path) {
          '/api/models' => ['default'],
          '/api/sessions' => <Map>[],
          _ => {'messages': <Map>[], 'total': 0},
        };
  });

  tearDown(() {
    app.dispose();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<void> openEmpty([String sid = 's1']) async {
    await app.bootstrap();
    await app.openSession(sid);
    http.calls.clear();
  }

  Future<File> makeFile(String name, int size) async {
    final f = File('${dir.path}/$name');
    await f.writeAsBytes(List<int>.filled(size, 7));
    return f;
  }

  // ---------------------------------------------------------------- A-H1

  test('A-H1:5 个大文件同时上传不死锁,全部就绪且并发不超过 2', () async {
    await openEmpty();
    server.chunkDelay = const Duration(milliseconds: 30);
    final tasks = <UploadTask>[];
    for (var i = 0; i < 5; i++) {
      final f = await makeFile('big$i.bin', 5 * 1024 * 1024 + 1); // >5MB 走分块,2 块
      tasks.add(await app.startUpload(f.path));
    }
    final allReady =
        await app.waitForUploadsReady(tasks, timeout: const Duration(seconds: 15));
    expect(allReady, isTrue, reason: '等位任务不占并发槽,5 个大文件不应互相等死');
    expect(tasks.every((t) => t.status == UploadStatus.ready), isTrue);
    expect(server.completes, 5);
    expect(server.chunkPuts.length, 10);
    expect(server.chunkPuts.toSet().length, 10, reason: '每块只发一次');
    expect(server.maxInFlightChunks, lessThanOrEqualTo(2),
        reason: '每会话分块并发上限 2');
  });

  // ---------------------------------------------------------------- A-H6

  test('A-H6:暂停后立刻继续不产生双循环,complete 只调一次', () async {
    await openEmpty();
    server.chunkGate = Completer<void>();
    final f = await makeFile('big.bin', 5 * 1024 * 1024 + 1);
    final task = await app.startUpload(f.path);
    await until(() => server.chunkPuts.length == 1, reason: '第一块在途');
    await app.pauseUpload(task);
    final resumed = app.resumeUpload(task); // 在途块未落定就继续
    server.chunkGate!.complete();
    final done = await resumed.timeout(const Duration(seconds: 10));
    expect(done.status, UploadStatus.ready);
    expect(server.completes, 1, reason: '不重复 complete');
    expect(server.chunkPuts, ['u1/0', 'u1/1'], reason: '每块只发一次,无双循环');
  });

  test('A-H6:暂停落定后继续,断点续传且 complete 只调一次', () async {
    await openEmpty();
    server.chunkGate = Completer<void>();
    final f = await makeFile('big.bin', 5 * 1024 * 1024 + 1);
    final task = await app.startUpload(f.path);
    await until(() => server.chunkPuts.length == 1, reason: '第一块在途');
    await app.pauseUpload(task);
    server.chunkGate!.complete();
    await pump(const Duration(milliseconds: 400)); // 等旧循环落定 paused
    expect(task.status, UploadStatus.paused);
    final done = await app.resumeUpload(task).timeout(const Duration(seconds: 10));
    expect(done.status, UploadStatus.ready);
    expect(server.completes, 1);
    expect(server.chunkPuts, ['u1/0', 'u1/1'], reason: '已确认块不重发');
  });

  test('A-H6:重复点继续不产生双循环', () async {
    await openEmpty();
    server.chunkGate = Completer<void>();
    final f = await makeFile('big.bin', 5 * 1024 * 1024 + 1);
    final task = await app.startUpload(f.path);
    await until(() => server.chunkPuts.length == 1, reason: '第一块在途');
    await app.pauseUpload(task);
    final first = app.resumeUpload(task);
    unawaited(app.resumeUpload(task)); // 第二次继续应被单循环保证挡下
    server.chunkGate!.complete();
    final done = await first.timeout(const Duration(seconds: 10));
    expect(done.status, UploadStatus.ready);
    expect(server.completes, 1);
    expect(server.chunkPuts.toSet().length, server.chunkPuts.length);
  });

  test('A-H6:快路径暂停真的停住,继续不重复上传', () async {
    await openEmpty();
    server.fastGate = Completer<void>();
    final f = await makeFile('small.bin', 100); // ≤5MB 快路径
    final task = await app.startUpload(f.path);
    await until(() => server.fastUploads == 1, reason: '快路径请求在途');
    await app.pauseUpload(task);
    server.fastGate!.complete();
    await pump(const Duration(milliseconds: 300));
    expect(task.status, UploadStatus.paused,
        reason: '快路径也要查 stopRequested,不能暂停照样跑完置 ready');
    final done = await app.resumeUpload(task).timeout(const Duration(seconds: 10));
    expect(done.status, UploadStatus.ready);
    expect(server.fastUploads, 1, reason: '已落盘不重复上传');
  });

  test('A-H6/A-H1:等并发门的任务可暂停,暂停后不进门不 init', () async {
    await openEmpty();
    server.chunkGate = Completer<void>();
    final tasks = <UploadTask>[];
    for (var i = 0; i < 3; i++) {
      final f = await makeFile('big$i.bin', 5 * 1024 * 1024 + 1);
      tasks.add(await app.startUpload(f.path));
    }
    await until(() => tasks[2].status == UploadStatus.pending, reason: '第三个等门');
    await app.pauseUpload(tasks[2]);
    server.chunkGate!.complete();
    final ready = await app.waitForUploadsReady(tasks.sublist(0, 2),
        timeout: const Duration(seconds: 10));
    expect(ready, isTrue);
    await pump(const Duration(milliseconds: 400)); // 槽位释放后等位循环应看见暂停退出
    expect(tasks[2].status, UploadStatus.paused);
    expect(server.inits, 2, reason: '暂停的等位任务不该进门 init');
    final done = await app.resumeUpload(tasks[2]).timeout(const Duration(seconds: 10));
    expect(done.status, UploadStatus.ready);
    expect(server.completes, 3);
  });

  // ---------------------------------------------------------------- A-H2

  test('A-H2:sendChat 目标会话已切换则拒绝发送,不落乐观行', () async {
    await openEmpty();
    expect(app.sendChat('你好', expectedSessionId: 's2'), isFalse);
    expect(channel.sent.where((m) => m['type'] == 'chat.send'), isEmpty);
    expect(app.chat.rows, isEmpty);
    expect(app.error, contains('会话已切换'));
    expect(app.sendChat('你好', expectedSessionId: 's1'), isTrue);
    expect(channel.sent.where((m) => m['type'] == 'chat.send').length, 1);
  });

  test('A-H2:enqueue 目标会话已切换则拒绝入队', () async {
    await openEmpty();
    expect(app.enqueue('排队消息', expectedSessionId: 's2'), 'session-changed');
    expect(app.queueCount('s1'), 0);
    expect(app.queueCount('s2'), 0);
    expect(app.enqueue('排队消息', expectedSessionId: 's1'), 'queued');
    expect(app.queueCount('s1'), 1);
  });

  test('A-H2:打断发送等待期间切会话,消息不发进新会话也不误打断', () async {
    await openEmpty();
    app.sendChat('第一轮'); // running
    final f = app.interruptAndSend('插队消息', expectedSessionId: 's1');
    await pump(const Duration(milliseconds: 30));
    expect(
        channel.sent.any((m) => m['type'] == 'chat.abort' && m['sessionId'] == 's1'),
        isTrue,
        reason: '先打断原会话');
    await app.openSession('s2'); // 等待落定期间切走
    final ok = await f.timeout(const Duration(seconds: 10));
    expect(ok, isFalse);
    expect(
        channel.sent
            .any((m) => m['type'] == 'chat.send' && m['content'] == '插队消息'),
        isFalse,
        reason: '消息绝不能发进新会话');
    expect(
        channel.sent.any((m) => m['type'] == 'chat.abort' && m['sessionId'] == 's2'),
        isFalse,
        reason: '不误打断新会话回合');
  });

  test('A-H2:附件上传等待期间切会话,附件传原会话但消息不发', () async {
    await openEmpty();
    server.chunkGate = Completer<void>();
    final f = await makeFile('big.bin', 5 * 1024 * 1024 + 1);
    final task = await app.startUpload(f.path, expectedSessionId: 's1');
    await until(() => server.chunkPuts.length == 1, reason: '上传在途');
    await app.openSession('s2'); // 上传等待期间切走
    server.chunkGate!.complete();
    final ready =
        await app.waitForUploadsReady([task], timeout: const Duration(seconds: 10));
    expect(ready, isTrue);
    expect(task.sessionId, 's1', reason: '附件传到原会话,没传错');
    final ok = app.sendChat('带附件的消息',
        filePaths: [task.serverPath!], expectedSessionId: 's1');
    expect(ok, isFalse, reason: '会话已切换,消息中止发送');
    expect(channel.sent.where((m) => m['type'] == 'chat.send'), isEmpty);
    // 切走后新起的附件也不许起跑到新会话
    await expectLater(app.startUpload(f.path, expectedSessionId: 's1'),
        throwsA(isA<Exception>()));
  });

  test('A-H2:排队消息立即发送等待期间切会话,塞回原会话队列不丢', () async {
    await openEmpty();
    app.enqueue('排队消息');
    app.sendChat('第一轮'); // running
    final f = app.sendQueuedNow('s1', 0);
    await pump(const Duration(milliseconds: 30));
    await app.openSession('s2');
    final ok = await f.timeout(const Duration(seconds: 10));
    expect(ok, isFalse);
    expect(app.queueOf('s1').map((m) => m.text), ['排队消息'],
        reason: '切走导致没发出去也要塞回原队列');
  });

  // ---------------------------------------------------------------- A-H3

  test('A-H3:附件起跑失败提示点名失败附件且说明消息未发', () {
    expect(attachmentStartFailureToast(const []), isNull);
    final one = attachmentStartFailureToast(const ['报告.pdf']);
    expect(one, contains('报告.pdf'));
    expect(one, contains('消息未发送'));
    expect(one, contains('附件已保留'));
    final all = attachmentStartFailureToast(const ['a.pdf', 'b.png']);
    expect(all, contains('a.pdf、b.png'), reason: '全部失败同样中止,不退化纯文本');
  });

  test('A-H3:附件文件不存在时 startUpload 抛错(供发送流程中止)', () async {
    await openEmpty();
    await expectLater(app.startUpload('${dir.path}/不存在.bin'),
        throwsA(isA<Object>()));
    expect(app.uploadTasks, isEmpty);
  });

  // ---------------------------------------------------------------- A-H4

  test('A-H4:明文判定 http/无 scheme 为明文,https 为加密', () {
    expect(isCleartextBaseUrl('http://192.168.1.5:3005'), isTrue);
    expect(isCleartextBaseUrl('192.168.1.5:3005'), isTrue,
        reason: '无 scheme 默认补 http,同样明文');
    expect(isCleartextBaseUrl('https://example.com:3005'), isFalse);
    expect(isCleartextBaseUrl('HTTPS://example.com'), isFalse);
    expect(isCleartextBaseUrl('  http://h:3005  '), isTrue);
    expect(isCleartextBaseUrl(''), isFalse, reason: '还没填地址不先警告');
    expect(kCleartextWarning, contains('未加密'));
  });

  test('A-H4:ZApp.cleartextConnection 跟随连接地址', () async {
    await openEmpty();
    expect(app.cleartextConnection, isTrue, reason: 'http://h:5190 是明文');
    final secure = ZApp(
      api: ZApi(baseUrl: 'https://h:5190', token: 'tk', http: http.fn),
      socket: ZSocket(
        uri: Uri.parse('wss://h:5190'),
        token: 'tk',
        factory: (_) async => FakeChannel(),
      ),
    );
    expect(secure.cleartextConnection, isFalse);
    secure.dispose();
  });

  // ---------------------------------------------------------------- A-H5

  test('A-H5:旧登录迟到 401 不能认领,并发 401 只认领一次', () {
    final guard = AuthExpiryGuard();
    final gen1 = guard.nextGeneration(); // 第一次登录
    expect(guard.tryClaim(gen1), isTrue, reason: '当前登录第一次失效正常处理');
    expect(guard.tryClaim(gen1), isFalse, reason: '并发 401 只处理一次,不重复 dispose');

    final gen2 = guard.nextGeneration(); // 重新登录
    expect(guard.tryClaim(gen1), isFalse,
        reason: '旧登录在途请求的迟到 401 不得误杀新登录');
    expect(guard.tryClaim(gen2), isTrue, reason: '新登录自己的失效可处理');
    expect(guard.tryClaim(gen2), isFalse);
  });

  test('A-H5:登出作废后在途 401 全部拒绝', () {
    final guard = AuthExpiryGuard();
    final gen = guard.nextGeneration();
    guard.invalidate(); // 登出
    expect(guard.tryClaim(gen), isFalse);
    final gen2 = guard.nextGeneration(); // 再登录恢复可用
    expect(guard.tryClaim(gen2), isTrue);
  });
}
