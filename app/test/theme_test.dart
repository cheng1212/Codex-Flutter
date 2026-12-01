import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:codex_flutter/theme.dart';

void main() {
  tearDown(() {
    // ZT 调色板是全局静态,每个用例结束回退默认(唯一可见主题),避免串扰。
    ZThemeController.use(ZTheme.citrus);
    ZThemeController.notifier.value = ZTheme.citrus;
  });

  group('只保留柑橘晨光', () {
    test('可见主题只有 citrus;cream/sticker 已隐藏(调色板代码留档)', () {
      expect(kVisibleThemes, {ZTheme.citrus});
      // 隐藏 ≠ 删除:调色板仍在,paletteOf 仍能解析(存档迁移/未来恢复都用得上)
      expect(ZThemeController.paletteOf(ZTheme.cream), same(kZCream));
      expect(ZThemeController.paletteOf(ZTheme.sticker), same(kZSticker));
    });
  });

  group('柑橘晨光 2.0 调色板(Citrus Dawn 2.0)', () {
    test('核心色值:2.0 轻描边/无硬影/语义描边', () {
      expect(kZCitrus.bg, const Color(0xFFFFF6E9)); // 奶油底
      expect(kZCitrus.surface, const Color(0xFFFFFCF5)); // 卡片
      expect(kZCitrus.ink, const Color(0xFF241C15)); // 墨色
      expect(kZCitrus.primary, const Color(0xFFFF6B1A)); // 蜜橘主色(装饰)
      expect(kZCitrus.primaryDeep, const Color(0xFFB84300)); // 2.0 操作橘
      expect(kZCitrus.aqua, const Color(0xFF08756B)); // 青(done,2.0 统一状态色)
      expect(kZCitrus.lemon, const Color(0xFFFFC93C)); // 柠檬黄(queued)
      expect(kZCitrus.rose, const Color(0xFFB4232A)); // 玫红(error,2.0 加深)
      expect(kZCitrus.grape, const Color(0xFF5B3FD6)); // 葡萄紫(thinking,2.0 统一状态色)
      expect(kZCitrus.onInk, const Color(0xFFFFF6E9)); // 墨底上的奶油字
      expect(kZCitrus.radius, 16); // 2.0 卡片圆角
      expect(kZCitrus.neoShadow, isFalse); // 2.0 废止纯墨硬阴影
      expect(kZCitrus.edge, const Color(0xFFD6C3A7)); // 描边 = 语义线色,不再取墨色
      expect(kZCitrus.borderWidth, 1.0); // 2.0 默认描边
    });

    test('文字安全深色变体:鲜色锚定不动,深档只新增(可达性口径)', () {
      // 2.0 操作橘 B84300 作文字/按钮底(白字 5.47:1)
      expect(kZCitrus.primaryDeep, const Color(0xFFB84300));
      // 深变体 = 对 WCAG 1.4.3(文字 4.5:1)/1.4.11(非文本 3:1)的 citrus 专属档
      expect(kZCitrus.primaryTextSafe, const Color(0xFFB84300));
      expect(kZCitrus.aquaDeep, const Color(0xFF08756B));
      expect(kZCitrus.lemonDeep, const Color(0xFF805900)); // 2.0 排队前景
      expect(kZCitrus.roseDeep, const Color(0xFFB4232A));
      expect(kZCitrus.grapeDeep, const Color(0xFF5B3FD6));
      // 隐藏主题未传深档 → 回落本色,行为不变
      expect(kZCream.aquaDeep, isNull);
      expect(ZT.palette.neoShadow, isFalse); // 2.0 柑橘无硬影
    });

    test('原版奶油调色板保持原值不变', () {
      expect(kZCream.bg, const Color(0xFFFAF6EF));
      expect(kZCream.primary, const Color(0xFFE8590C));
      expect(kZCream.primaryDeep, const Color(0xFFC74405));
      expect(kZCream.radius, 12);
      expect(kZCream.neoShadow, isFalse);
      expect(kZCream.borderWidth, 1.3);
    });
  });

  group('墨线贴纸调色板(方案 A)', () {
    test('色值与 docs/ui-mockups/style-A-neo-sticker.html 一致', () {
      expect(kZSticker.bg, const Color(0xFFFFE9CC)); // 原型 body 底色
      expect(kZSticker.ink, const Color(0xFF241C15));
      expect(kZSticker.primary, const Color(0xFFFF6B1A));
      expect(kZSticker.aqua, const Color(0xFF0FB5A3));
      expect(kZSticker.lemon, const Color(0xFFFFC93C));
      expect(kZSticker.rose, const Color(0xFFE5484D));
      expect(kZSticker.grape, const Color(0xFF7C5CFF));
      expect(kZSticker.radius, 16); // 原型 .bub 圆角 16
      expect(kZSticker.borderWidth, 2.0); // 原型 2px 墨线
      expect(kZSticker.neoShadow, isTrue); // 与 citrus 同属 neo-brutalist
      expect(kZSticker.edge, kZSticker.ink); // 描边 = 墨线
    });

    test('是柑橘的"加大号":底色更深、墨线更粗;2.0 后圆角与柑橘同为 16', () {
      expect(kZSticker.bg, isNot(kZCitrus.bg));
      expect(kZSticker.borderWidth, greaterThan(kZCitrus.borderWidth));
      expect(kZSticker.radius, kZCitrus.radius);
      // 状态色语义与 citrus 同源,分流点才能共用
      expect(kZSticker.primary, kZCitrus.primary);
      // 2.0 后柑橘的状态色已统一为语义前景色,贴纸仍保留原型值,故不再相等
      expect(kZSticker.aqua, const Color(0xFF0FB5A3));
      expect(kZSticker.grape, const Color(0xFF7C5CFF));
    });

    test('圆点纹理只在本主题开启;另两套保持纯平底色', () {
      expect(kZSticker.bgDot, const Color(0xFFE8B98A));
      expect(kZSticker.bgDotStep, 16);
      expect(kZCream.bgDot, isNull);
      expect(kZCitrus.bgDot, isNull);
    });
  });

  group('ZT 委托读取', () {
    test('use() 切换后所有 token 跟随当前调色板', () {
      ZThemeController.use(ZTheme.cream);
      expect(ZT.primary, kZCream.primary);
      expect(ZT.radius, 12);

      ZThemeController.use(ZTheme.citrus);
      expect(ZT.palette, same(kZCitrus));
      expect(ZT.primary, const Color(0xFFFF6B1A));
      expect(ZT.bg, const Color(0xFFFFF6E9));
      expect(ZT.radius, 16); // 2.0 卡片圆角

      ZThemeController.use(ZTheme.sticker);
      expect(ZT.palette, same(kZSticker));
      expect(ZT.bg, const Color(0xFFFFE9CC));
      expect(ZT.radius, 16);
      expect(ZT.cardBorderWidth, 2.0);
    });

    test('阴影风格:2.0 后所有主题均为单层弱硬阴影(blur 0);sticker 可传墨色/偏移', () {
      // 2.0 ZT.hard() 不再按 neoShadow 分流:一律单层弱阴影
      for (final t in ZTheme.values) {
        ZThemeController.use(t);
        final s = ZT.hard();
        expect(s.length, 1, reason: '${t.name} 应是单层弱阴影');
        expect(s.first.blurRadius, 0);
        expect(s.first.offset, const Offset(0, 2));
      }

      ZThemeController.use(ZTheme.sticker);
      final hard = ZT.hard(
          dx: 3,
          dy: 3,
          color: ZThemeController.paletteOf(ZTheme.sticker).ink);
      expect(hard.length, 1, reason: 'sticker 应是单层硬阴影');
      expect(hard.first.blurRadius, 0, reason: 'sticker 硬阴影 blur 应为 0');
      expect(hard.first.offset, const Offset(3, 3));
      expect(hard.first.color, ZThemeController.paletteOf(ZTheme.sticker).ink,
          reason: 'sticker 硬阴影 = 纯墨不透明');
    });

    test('深色主题产出深色 ThemeData;浅色主题产出亮色 ThemeData', () {
      ZThemeController.use(ZTheme.citrus);
      expect(ZT.theme().colorScheme.brightness, Brightness.light);
      expect(ZT.theme(dark: true).colorScheme.brightness, Brightness.dark);
    });

    test('paletteOf() 覆盖全部主题,且 use() 与之同源', () {
      for (final t in ZTheme.values) {
        ZThemeController.use(t);
        expect(ZT.palette, same(ZThemeController.paletteOf(t)),
            reason: '${t.name}: use() 必须与 paletteOf() 指向同一 const 实例');
      }
    });
  });

  group('ZDotBg 圆点纹理', () {
    testWidgets('有 bgDot 的主题铺 CustomPaint;无 bgDot 的主题透明直通', (tester) async {
      const child = SizedBox(key: Key('child'), width: 10, height: 10);

      ZThemeController.use(ZTheme.sticker);
      await tester.pumpWidget(const ZDotBg(child: child));
      expect(find.byType(CustomPaint), findsWidgets, reason: 'sticker 应铺纹理');

      ZThemeController.use(ZTheme.cream);
      await tester.pumpWidget(const ZDotBg(child: child));
      expect(find.byKey(const Key('child')), findsOneWidget);
      // cream 下 ZDotBg 直接返回 child,不引入自己的 CustomPaint
      expect(find.ancestor(of: find.byKey(const Key('child')), matching: find.byType(ZDotBg)),
          findsOneWidget);
    });
  });

  group('ZThemeController 持久化', () {
    test('set() 即时生效并写盘', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await ZThemeController.set(ZTheme.citrus);
      expect(ZT.palette, same(kZCitrus));
      expect(ZThemeController.notifier.value, ZTheme.citrus);
      final p = await SharedPreferences.getInstance();
      expect(p.getString('zcode.theme'), 'citrus');
    });

    test('load() 读回存档;隐藏主题/未知名/缺档一律归到柑橘', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{'zcode.theme': 'citrus'});
      await ZThemeController.load();
      expect(ZT.palette, same(kZCitrus));

      // 隐藏主题:旧存档里存的 cream/sticker 不能再把隐藏皮肤带回来
      SharedPreferences.setMockInitialValues(<String, Object>{'zcode.theme': 'sticker'});
      await ZThemeController.load();
      expect(ZT.palette, same(kZCitrus), reason: '已隐藏主题归到柑橘');

      SharedPreferences.setMockInitialValues(<String, Object>{'zcode.theme': 'cream'});
      await ZThemeController.load();
      expect(ZT.palette, same(kZCitrus));

      SharedPreferences.setMockInitialValues(<String, Object>{'zcode.theme': 'hacker-dark'});
      await ZThemeController.load();
      expect(ZT.palette, same(kZCitrus), reason: '未知名回退柑橘,不崩');

      SharedPreferences.setMockInitialValues(<String, Object>{});
      await ZThemeController.load();
      expect(ZT.palette, same(kZCitrus));
    });
  });
}
