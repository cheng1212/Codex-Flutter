// ImageEchoMap 单测:服务端路径 → 本地副本映射的持久化/上限/解析。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:codex_flutter/image_echo_map.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ImageEchoMap.debugReset();
  });

  test('rememberPairs 后 resolve 命中本地路径,未记过的原样返回', () async {
    await ImageEchoMap.rememberPairs(
      ['/computer/work/uploads/1_a.jpg', '/computer/work/uploads/2_b.jpg'],
      ['/phone/DCIM/a.jpg', '/phone/DCIM/b.jpg'],
    );
    expect(
      ImageEchoMap.resolve('/computer/work/uploads/1_a.jpg'),
      '/phone/DCIM/a.jpg',
    );
    expect(
      ImageEchoMap.resolve('/computer/work/uploads/2_b.jpg'),
      '/phone/DCIM/b.jpg',
    );
    // 别的设备发的图没映射:原样返回,渲染侧走占位
    expect(
      ImageEchoMap.resolve('/computer/work/uploads/9_x.jpg'),
      '/computer/work/uploads/9_x.jpg',
    );
  });

  test('映射落盘:重启(重置内存后 load)仍能解析', () async {
    await ImageEchoMap.rememberPairs(['/srv/a.jpg'], ['/phone/a.jpg']);
    final p = await SharedPreferences.getInstance();
    expect(jsonDecode(p.getString('zcode.imageEchoMap')!), {
      '/srv/a.jpg': '/phone/a.jpg',
    });
    ImageEchoMap.debugReset();
    await ImageEchoMap.load();
    expect(ImageEchoMap.resolve('/srv/a.jpg'), '/phone/a.jpg');
  });

  test('超上限删最旧,保留最近 200 条', () async {
    await ImageEchoMap.rememberPairs(
      [for (var i = 0; i < 205; i++) '/srv/$i.jpg'],
      [for (var i = 0; i < 205; i++) '/phone/$i.jpg'],
    );
    expect(ImageEchoMap.debugSnapshot.length, ImageEchoMap.maxEntries);
    expect(ImageEchoMap.resolve('/srv/0.jpg'), '/srv/0.jpg'); // 最旧的已被淘汰
    expect(ImageEchoMap.resolve('/srv/204.jpg'), '/phone/204.jpg');
  });
}
