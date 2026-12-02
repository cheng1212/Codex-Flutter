import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 主题名:cream = 明快奶油(原版默认)/ citrus = 柑橘晨光(移植 zremote)/
/// sticker = 墨线贴纸(方案 A:柑橘加大号)。
enum ZTheme { cream, citrus, sticker }

/// **只保留柑橘晨光**:cream/sticker 已隐藏(调色板代码留档,选择器不再列出,
/// 存档里的旧值启动时归到 citrus)。后续 UI 调整只针对 citrus 做。
const Set<ZTheme> kVisibleThemes = {ZTheme.citrus};

extension ZThemeLabel on ZTheme {
  String get label => switch (this) {
    ZTheme.cream => '原版奶油',
    ZTheme.citrus => '柑橘晨光',
    ZTheme.sticker => '墨线贴纸',
  };
}

/// 深色模式:system 跟随系统(默认)/ light 强制浅色 / dark 强制深色。
/// 持久化键 'zcode.darkMode',见 [ZThemeController]。
enum ZDarkMode { system, light, dark }

extension ZDarkModeLabel on ZDarkMode {
  String get label => switch (this) {
    ZDarkMode.system => '跟随系统',
    ZDarkMode.light => '浅色',
    ZDarkMode.dark => '深色',
  };
}

/// 一套主题的全部设计 token。换主题 = 换一个 const 调色板,
/// UI 代码零改动(全部经 [ZT] 委托读取,详见文件尾说明)。
class ZPalette {
  final Color bg; // 页面底
  final Color surface; // 卡片
  final Color surfaceHi; // 高亮面板(= surfaceSoft)
  final Color ink; // 主文字
  final Color inkSoft; // 次级文字
  final Color inkFaint; // 暗文字
  final Color line; // 发丝线
  final Color edge; // 默认描边
  final Color primary; // 主色(2.0:只做装饰/进度/图标,不放白字)
  final Color primaryDeep; // 深主色(2.0:品牌操作色,按钮底)
  final Color aqua; // 青(运行中)
  final Color lemon; // 黄(排队填充/警示底)
  final Color rose; // 红(错误/危险)
  final Color grape; // 紫(思考)
  final Color onInk; // 主色/墨色填充上的文字
  // 文字安全的深色变体( citrus 专属):状态色直接当 10–12px 小字用对比度只有
  // 1.5–4.2:1(WCAG 1.4.3 要求 4.5:1),深变体实测 ≥5:1。null = 回落本色,
  // 隐藏主题(cream/sticker)不传即行为不变。非文本元素(描边/图标)同样换用,
  // 因鲜色系对 3:1 的非文本下限也不达标(柠檬 1.5:1)。
  final Color? aquaDeep;
  final Color? lemonDeep;
  final Color? roseDeep;
  final Color? grapeDeep;
  final Color? primaryTextSafe; // 橘的文字档;null = 回落 primaryDeep
  final double radius; // 全局圆角
  final bool neoShadow; // true = 墨线硬阴影(blur 0, neo-brutalist);false = 柔影
  final double borderWidth; // 默认描边宽度(citrus 墨线更粗更"硬")
  final double cardBorderWidth; // 会话卡等列表卡描边(cream 无框软卡 / citrus 墨线)
  final Color? bgDot; // 页面底的圆点纹理色;null = 纯平底色(cream/citrus)
  final double bgDotStep; // 圆点纹理的网格步长(逻辑像素)
  // ---- 2.0 新增 token(可选,留空即回落旧字段,隐藏主题字面量不动) ----
  final Color? lineStrong; // 强描边(卡片/输入框默认边);null = 回落 edge
  final Color? controlBorder; // 控件描边(输入框/选择器);null = 回落 edge
  final Color? surfaceRaised; // 抬升面(弹窗/抽屉/浮层);null = 回落 surface
  final Color? surfaceMuted; // 弱化面(中性徽章/禁用底);null = 回落 surfaceHi
  final Color? primaryPressed; // 主操作按压态;null = 回落 primaryDeep
  final Color? onBrand; // 品牌填充上的文字(浅=白,深=深棕);null = 回落 onInk
  final Color? primaryTint; // 橙色浅底(选中态);null = 回落 primary 12% 透明
  final Color? primaryBorder; // 橙色边框(选中态描边);null = 回落 primary

  const ZPalette({
    required this.bg,
    required this.surface,
    required this.surfaceHi,
    required this.ink,
    required this.inkSoft,
    required this.inkFaint,
    required this.line,
    required this.edge,
    required this.primary,
    required this.primaryDeep,
    required this.aqua,
    required this.lemon,
    required this.rose,
    required this.grape,
    required this.onInk,
    required this.radius,
    required this.neoShadow,
    required this.borderWidth,
    required this.cardBorderWidth,
    this.aquaDeep,
    this.lemonDeep,
    this.roseDeep,
    this.grapeDeep,
    this.primaryTextSafe,
    this.bgDot,
    this.bgDotStep = 16,
    this.lineStrong,
    this.controlBorder,
    this.surfaceRaised,
    this.surfaceMuted,
    this.primaryPressed,
    this.onBrand,
    this.primaryTint,
    this.primaryBorder,
  });
}

/// 原版:明快奶油 Framer 风 — 奶油底 + 焦糖橙主色 + 暖棕文字,干净无辉光。
const ZPalette kZCream = ZPalette(
  bg: Color(0xFFFAF6EF),
  surface: Color(0xFFFFFFFF),
  surfaceHi: Color(0xFFFFF8F0),
  ink: Color(0xFF2B2118),
  inkSoft: Color(0xFF8A8275),
  inkFaint: Color(0xFFB9B1A4),
  line: Color(0xFFEDE5D8),
  edge: Color(0xFFE2D7C6),
  primary: Color(0xFFE8590C),
  primaryDeep: Color(0xFFC74405),
  aqua: Color(0xFF4C8A7E),
  lemon: Color(0xFFE9A13B),
  rose: Color(0xFFD65745),
  grape: Color(0xFF9B6FC9),
  onInk: Color(0xFFFFFFFF),
  radius: 12,
  neoShadow: false,
  borderWidth: 1.3,
  cardBorderWidth: 0,
);

/// 柑橘工坊 Citrus Atelier 浅色:暖米白底 + 品牌橙克制点缀 + 深墨文字。
/// bg #F7F5F0 / surface #FFFEFA / surfaceHi #F1EEE7 / surfaceRaised #FFFDF8 /
/// ink #24231F / inkSoft #77736A / inkFaint #A29C90 / edge #E7E2D8 /
/// line #EEEAE2 / primary #E96D28 / primaryPressed #D85C1C /
/// primaryTint #FFF0E5 / primaryBorder #F3C7A9 / primaryTextSafe #B95120。
/// 状态语义:aqua=成功 #16866B、lemon=等待 #B77A25、rose=失败 #C94C4C;
/// 运行中蓝 #337BC5 只在 [ZStatus] 出现。小字用 Deep 深变体保对比度。
const ZPalette kZCitrus = ZPalette(
  bg: Color(0xFFF7F5F0),
  surface: Color(0xFFFFFEFA),
  surfaceHi: Color(0xFFF1EEE7),
  surfaceRaised: Color(0xFFFFFDF8),
  surfaceMuted: Color(0xFFF0EEE8),
  ink: Color(0xFF24231F),
  inkSoft: Color(0xFF77736A),
  inkFaint: Color(0xFFA29C90),
  line: Color(0xFFEEEAE2),
  lineStrong: Color(0xFFE7E2D8),
  controlBorder: Color(0xFFE7E2D8),
  edge: Color(0xFFE7E2D8),
  primary: Color(0xFFE96D28),
  primaryDeep: Color(0xFFE96D28),
  primaryPressed: Color(0xFFD85C1C),
  primaryTint: Color(0xFFFFF0E5),
  primaryBorder: Color(0xFFF3C7A9),
  onBrand: Color(0xFFFFFFFF),
  aqua: Color(0xFF16866B),
  lemon: Color(0xFFB77A25),
  rose: Color(0xFFC94C4C),
  grape: Color(0xFF6B5CA5),
  onInk: Color(0xFFFFFFFF),
  primaryTextSafe: Color(0xFFB95120),
  aquaDeep: Color(0xFF0F6B54),
  lemonDeep: Color(0xFF8F5E14),
  roseDeep: Color(0xFFB03A3A),
  grapeDeep: Color(0xFF574A8A),
  radius: 16,
  neoShadow: false,
  borderWidth: 1.0,
  cardBorderWidth: 1.0,
);

/// 柑橘工坊深色:中性深灰阶,同布局只换颜色映射。
/// bg #17191C / surface #202328 / surfaceHi #282D33 / surfaceRaised #30363D /
/// ink #F1F0EC / inkSoft #AAA9A2 / inkFaint #777B82 / edge·line #373D43 /
/// primary #FF873F / primaryTint #3B2A20。状态色提亮保对比度。
const ZPalette kZCitrusDark = ZPalette(
  bg: Color(0xFF17191C),
  surface: Color(0xFF202328),
  surfaceHi: Color(0xFF282D33),
  surfaceRaised: Color(0xFF30363D),
  surfaceMuted: Color(0xFF282D33),
  ink: Color(0xFFF1F0EC),
  inkSoft: Color(0xFFAAA9A2),
  inkFaint: Color(0xFF777B82),
  line: Color(0xFF373D43),
  lineStrong: Color(0xFF373D43),
  controlBorder: Color(0xFF373D43),
  edge: Color(0xFF373D43),
  primary: Color(0xFFFF873F),
  primaryDeep: Color(0xFFFF873F),
  primaryPressed: Color(0xFFE96D28),
  primaryTint: Color(0xFF3B2A20),
  primaryBorder: Color(0xFF6B4530),
  onBrand: Color(0xFF2A1A0E),
  aqua: Color(0xFF3EC79F),
  lemon: Color(0xFFE0A83E),
  rose: Color(0xFFF08080),
  grape: Color(0xFFA99BFF),
  onInk: Color(0xFF24231F),
  primaryTextSafe: Color(0xFFFF9A5C),
  aquaDeep: Color(0xFF3EC79F),
  lemonDeep: Color(0xFFE0A83E),
  roseDeep: Color(0xFFF08080),
  grapeDeep: Color(0xFFA99BFF),
  radius: 16,
  neoShadow: false,
  borderWidth: 1.0,
  cardBorderWidth: 1.0,
);

/// 墨线贴纸 Sticker(方案 A,见 docs/ui-mockups/style-A-neo-sticker.html):
/// 柑橘系的"加大号"——底色更深、圆点纹理,墨线 2px 更粗、圆角 16 更圆,
/// 色块当贴纸用。色值取自原型 style-A 的 CSS;状态色语义与 citrus 同源
/// (running=橘 / done=青 / error=玫红 / queued=柠黄 / thinking=葡萄紫),
/// 因此所有 `neoShadow` 分流点会自动走 neo-brutalist 分支,与 citrus 同骨架。
const ZPalette kZSticker = ZPalette(
  bg: Color(0xFFFFE9CC), // 原型 body 底色(比 citrus 更深一档)
  surface: Color(0xFFFFFCF5), // 同 citrus:卡片保持亮面
  surfaceHi: Color(0xFFFFF3DE), // 同 citrus:高亮面板
  ink: Color(0xFF241C15), // 同 citrus:墨色
  inkSoft: Color(0xFF5C5044),
  inkFaint: Color(0xFF7A6853),
  line: Color(0xFFE8DCC8),
  edge: Color(0xFF241C15), // 描边 = 墨线(贴纸感的关键)
  primary: Color(0xFFFF6B1A),
  primaryDeep: Color(0xFFE05500),
  aqua: Color(0xFF0FB5A3),
  lemon: Color(0xFFFFC93C),
  rose: Color(0xFFE5484D),
  grape: Color(0xFF7C5CFF),
  onInk: Color(0xFFFFF6E9),
  radius: 16, // 原型 .bub 圆角 16
  neoShadow: true,
  borderWidth: 2.0, // 原型 2px 墨线
  cardBorderWidth: 2.0,
  bgDot: Color(0xFFE8B98A), // 原型 radial-gradient 点色
  bgDotStep: 16, // 原型 background-size:16px 16px
);

/// 主题切换开关:改 [ZT] 全局调色板 + 持久化。
/// notifier 挂在 MaterialApp 外层,切换时整树重建(所有色值都是 build 时读取)。
/// 深色模式见 [darkModeNotifier]/[setDarkMode]/[resolveDark]:模式本身持久化,
/// 是否深色由 main.dart 每帧解析后经 [applyDark] 同步进 [ZT](直接读 ZT.* 的
/// widget 不走 Theme.of,必须靠这个静态开关跟随)。
class ZThemeController {
  ZThemeController._();

  static final ValueNotifier<ZTheme> notifier = ValueNotifier<ZTheme>(
    ZTheme.citrus,
  );
  static final ValueNotifier<ZDarkMode> darkModeNotifier =
      ValueNotifier<ZDarkMode>(ZDarkMode.system);
  static const _kTheme = 'zcode.theme';
  static const _kDarkMode = 'zcode.darkMode';

  static ZDarkMode get darkMode => darkModeNotifier.value;

  /// 启动时读回持久化主题与深色模式。存档损坏/未知主题/已隐藏主题(cream/sticker)
  /// 一律归到柑橘——只留一套皮肤,免得旧存档把隐藏主题又带回来。
  /// 未知深色模式值归到跟随系统。深色解析需要系统亮度,启动时先用
  /// platformDispatcher 的当前值,main.dart build 时会再按 MediaQuery 校准。
  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    final stored = ZTheme.values.asNameMap()[p.getString(_kTheme)];
    final t = (stored != null && kVisibleThemes.contains(stored))
        ? stored
        : ZTheme.citrus;
    use(t);
    notifier.value = t;
    final dm =
        ZDarkMode.values.asNameMap()[p.getString(_kDarkMode)] ??
        ZDarkMode.system;
    darkModeNotifier.value = dm;
    _applyDark(_resolveFor(dm));
  }

  static Future<void> set(ZTheme t) async {
    use(t);
    notifier.value = t;
    final p = await SharedPreferences.getInstance();
    await p.setString(_kTheme, t.name);
  }

  static Future<void> setDarkMode(ZDarkMode m) async {
    darkModeNotifier.value = m;
    _applyDark(_resolveFor(m));
    final p = await SharedPreferences.getInstance();
    await p.setString(_kDarkMode, m.name);
  }

  /// 给定系统亮度解析当前是否深色。main.dart 用
  /// `MediaQuery.platformBrightnessOf(context)` 传入,跟随系统变化自动重建。
  static bool resolveDark(Brightness platformBrightness) =>
      switch (darkModeNotifier.value) {
        ZDarkMode.light => false,
        ZDarkMode.dark => true,
        ZDarkMode.system => platformBrightness == Brightness.dark,
      };

  /// main.dart 在每次 build 时调用:把解析结果同步进 [ZT] 静态 token。
  static void applyDark(bool dark) => _applyDark(dark);

  static bool _resolveFor(ZDarkMode m) => switch (m) {
    ZDarkMode.light => false,
    ZDarkMode.dark => true,
    ZDarkMode.system =>
      WidgetsBinding.instance.platformDispatcher.platformBrightness ==
          Brightness.dark,
  };

  static void _applyDark(bool dark) => ZT._setDark(dark);

  static void use(ZTheme t) => ZT._palette = paletteOf(t);

  /// 主题 → 调色板。UI 侧(如设置里的主题缩略色卡)请一律走这里,
  /// 别再自己写 switch —— 新增主题时只改这一处。
  static ZPalette paletteOf(ZTheme t) => switch (t) {
    ZTheme.cream => kZCream,
    ZTheme.citrus => kZCitrus,
    ZTheme.sticker => kZSticker,
  };
}

/// 主题 token 门面:全部委托给当前 [ZPalette]。
/// 历史上是 static const(明快奶油单主题),为支持双主题改成 getter——
/// 调用点写法不变,但 const 上下文里引用 ZT.* 的地方要摘掉 const。
/// 深色:当主题是 citrus 且深色开关打开时,[palette] 返回 [kZCitrusDark],
/// 全部 getter 自动跟随(隐藏主题没有深色版,保持浅色)。
abstract final class ZT {
  static ZPalette _palette = kZCitrus; // 唯一皮肤:柑橘晨光
  static bool _dark = false;

  static void _setDark(bool value) {
    _dark = value;
  }

  static bool get isDark => _dark;

  static ZPalette get palette =>
      (_dark && identical(_palette, kZCitrus)) ? kZCitrusDark : _palette;

  /// 当前主题的深色调色板(只有 citrus 有,隐藏主题回落自身浅色)。
  static ZPalette get darkPalette =>
      identical(_palette, kZCitrus) ? kZCitrusDark : _palette;

  // ---- palette -----------------------------------------------------------
  static Color get bg => palette.bg; // 页面底
  static Color get surface => palette.surface; // 卡片
  static Color get surfaceHi => palette.surfaceHi; // 高亮面板(= surfaceSoft)
  static Color get surfaceSoft => palette.surfaceHi; // 柔和面
  static Color get surfaceRaised =>
      palette.surfaceRaised ?? palette.surface; // 抬升面
  static Color get surfaceMuted =>
      palette.surfaceMuted ?? palette.surfaceHi; // 弱化面
  static Color get ink => palette.ink; // 主文字
  static Color get inkSoft => palette.inkSoft; // 次级文字
  static Color get inkFaint => palette.inkFaint; // 暗文字
  static Color get line => palette.line; // 发丝线
  static Color get lineStrong => palette.lineStrong ?? palette.edge; // 强描边
  static Color get controlBorder =>
      palette.controlBorder ?? palette.edge; // 控件描边
  static Color get edge => palette.edge; // 默认描边(2.0:语义线色,不再是墨色)

  static Color get primary => palette.primary; // 主色(装饰/进度/图标,不放白字)
  static Color get primaryDeep => palette.primaryDeep; // 品牌操作色(按钮底)
  static Color get primaryPressed =>
      palette.primaryPressed ?? palette.primaryDeep; // 按压态
  static Color get onBrand => palette.onBrand ?? palette.onInk; // 品牌填充上的文字
  static Color get primaryTint =>
      palette.primaryTint ?? palette.primary.withValues(alpha: 0.12); // 橙浅底(选中态)
  static Color get primaryBorder => palette.primaryBorder ?? palette.primary; // 橙描边
  static Color get aqua => palette.aqua; // 青(运行中)
  static Color get lemon => palette.lemon; // 黄(排队填充/警示底,配墨字)
  static Color get rose => palette.rose; // 红(错误/危险)
  static Color get grape => palette.grape; // 紫(思考)
  static Color get onInk => palette.onInk; // 主色填充上的文字

  /// 危险操作固定色:#C9473F + 白字,深浅模式同值。
  static Color get danger => const Color(0xFFC9473F);
  static Color get onDanger => onDarkFill;

  /// 浅填充上的深色字(浅=#241C15 / 深=#24160D);深填充上的浅色字(浅=白 / 深=#F7EBDD)。
  /// BigButton 按填充亮度二选一,白字不再压在蜜橘 #FF6B1A 上。
  static Color get onLightFill => _dark ? onBrand : ink;
  static Color get onDarkFill => _dark ? ink : onBrand;

  // 状态色的"文字安全"档:小字/图标一律用这里,鲜色只留给色点/底纹/聚焦框。
  // 依据:WCAG 1.4.3(文字 4.5:1)/1.4.11(非文本 3:1)。2.0 已统一为 [ZStatus] 前景色。
  static Color get primaryText =>
      palette.primaryTextSafe ?? palette.primaryDeep;
  static Color get aquaText => palette.aquaDeep ?? palette.aqua;
  static Color get lemonText => palette.lemonDeep ?? palette.lemon;
  static Color get roseText => palette.roseDeep ?? palette.rose;
  static Color get grapeText => palette.grapeDeep ?? palette.grape;

  static double get radius => palette.radius; // 全局圆角(= 卡片圆角 16)
  static double get borderWidth => palette.borderWidth; // 默认描边宽度(2.0:1.0)
  static double get cardBorderWidth =>
      palette.cardBorderWidth; // 列表卡描边(2.0:1.0)

  // ---- 圆角 token:小标签 8 / 按钮 12 / 搜索框 14 / 会话卡 16 / 设置卡 18 / 弹窗 22 / 浮层 24 / 胶囊 999
  static const double radiusSm = 8;
  static const double radiusButton = 12;
  static const double radiusCard = 16;
  static const double radiusDialog = 22;
  static const double radiusSearch = 14;
  static const double radiusSettingsCard = 18;
  static const double radiusDrawer = 24;
  static const double radiusCapsule = 999;

  // ---- 字体:中文优先 Noto Sans SC,英文/数字 Inter,代码 JetBrains Mono。
  // 注意:本仓库 pubspec 未打包字体文件,设备无此字体时 Flutter 自动回落系统字体;
  // 要锁定渲染需另在 pubspec 的 fonts 段打包(不在本次两文件范围内)。
  static const String mono = 'JetBrains Mono'; // 代码块保留等宽
  static const List<String> monoFallback = ['monospace'];
  static const String sans = 'Noto Sans SC'; // 主 UI 字体
  static const List<String> sansFallback = ['Inter', 'Roboto'];

  // ---- shadows / borders -------------------------------------------------

  /// 2.0 弱硬阴影:主操作按钮可保留的微弱下沉(BoxShadow 0x33241C15, blur 0,
  /// offset 0,2)。普通卡片/列表/输入框一律无阴影,弹窗/抽屉走 [softShadow]。
  /// 旧版纯墨硬阴影已废止;调用点传的 dx/dy/color 仍被尊重(几何/颜色不改),
  /// 但默认不再是墨色实块。
  static List<BoxShadow> hard({double dx = 0, double dy = 2, Color? color}) {
    // 柑橘工坊:普通组件无硬阴影,只留极轻柔影;隐藏 sticker 主题保留墨线硬影。
    if (!palette.neoShadow) {
      return const [
        BoxShadow(color: Color(0x0F000000), blurRadius: 8, offset: Offset(0, 2)),
      ];
    }
    return [
      BoxShadow(
        color: color ?? const Color(0x33241C15),
        offset: Offset(dx, dy),
        blurRadius: 0,
      ),
    ];
  }

  /// 弹窗/抽屉/下拉柔和阴影:BoxShadow(0x140E0905, blur 16, offset 0,4)。
  static List<BoxShadow> get softShadow => const [
    BoxShadow(color: Color(0x140E0905), blurRadius: 16, offset: Offset(0, 4)),
  ];

  static BorderSide inkSide({double w = 1.0, Color? color}) =>
      BorderSide(width: w, color: color ?? edge);

  // ---- theme -------------------------------------------------------------

  /// [dark] 为 true 时返回深色 ThemeData(深色亮度/深色底面/浅色状态栏图标);
  /// 不传默认浅色,旧调用 `ZT.theme()` 行为不变。
  static ThemeData theme({bool dark = false}) {
    final p = dark ? darkPalette : _palette;
    final bg = p.bg;
    final surface = p.surface;
    final surfaceRaised = p.surfaceRaised ?? p.surface;
    final ink = p.ink;
    final inkSoft = p.inkSoft;
    final inkFaint = p.inkFaint;
    final line = p.line;
    final lineStrong = p.lineStrong ?? p.edge;
    final controlBorder = p.controlBorder ?? p.edge;
    final primary = p.primary;
    final primaryDeep = p.primaryDeep;
    final aqua = p.aqua;
    final rose = p.rose;
    final onInk = p.onInk;
    final onBrand = p.onBrand ?? p.onInk;
    final onDarkFill = dark ? ink : onBrand;
    final base = ThemeData(
      useMaterial3: true,
      brightness: dark ? Brightness.dark : Brightness.light,
      scaffoldBackgroundColor: bg,
      fontFamily: sans,
      fontFamilyFallback: sansFallback,
      colorScheme: dark
          ? ColorScheme.dark(
              primary: primary,
              onPrimary: onBrand,
              secondary: aqua,
              surface: surface,
              onSurface: ink,
              error: rose,
              onError: onDarkFill,
            )
          : ColorScheme.light(
              primary: primary,
              onPrimary: onInk,
              secondary: aqua,
              surface: surface,
              onSurface: ink,
              error: rose,
              onError: onInk,
            ),
    );
    final sansStyle = TextStyle(
      fontFamily: sans,
      fontFamilyFallback: sansFallback,
      color: ink,
    );
    return base.copyWith(
      textTheme: base.textTheme.copyWith(
        // 字号 2.0:display 28 / title 22 / titleSmall 18 / bodyLarge 16 /
        // body 14 / label 13 / caption 12;字重只留 400/500/600/700。
        displayLarge: sansStyle.copyWith(
          fontSize: 25,
          fontWeight: FontWeight.w700,
        ),
        titleLarge: sansStyle.copyWith(
          fontSize: 25,
          fontWeight: FontWeight.w700,
        ),
        titleMedium: sansStyle.copyWith(
          fontSize: 18,
          fontWeight: FontWeight.w600,
        ),
        titleSmall: sansStyle.copyWith(
          fontSize: 16,
          fontWeight: FontWeight.w600,
        ),
        bodyLarge: sansStyle.copyWith(fontSize: 16),
        bodyMedium: sansStyle.copyWith(fontSize: 14),
        bodySmall: sansStyle.copyWith(fontSize: 12, color: inkSoft),
        labelLarge: sansStyle.copyWith(
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
        labelMedium: sansStyle.copyWith(fontSize: 13),
        labelSmall: sansStyle.copyWith(fontSize: 12, color: inkSoft),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: bg,
        foregroundColor: ink,
        elevation: 0,
        centerTitle: false,
        systemOverlayStyle: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
        ),
      ),
      dividerTheme: DividerThemeData(color: line, thickness: 1, space: 1),
      cardTheme: CardThemeData(
        color: surface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          side: BorderSide(width: 1, color: lineStrong),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surface,
        hintStyle: TextStyle(
          color: inkFaint,
          fontSize: 13,
          fontFamily: sans,
          fontFamilyFallback: sansFallback,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusButton),
          borderSide: BorderSide(width: 1, color: controlBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusButton),
          borderSide: BorderSide(width: 1, color: controlBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusButton),
          borderSide: BorderSide(width: 1.5, color: primary),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusButton),
          borderSide: BorderSide(width: 1.5, color: rose),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusButton),
          borderSide: BorderSide(width: 2, color: rose),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: surfaceRaised,
        contentTextStyle: sansStyle.copyWith(fontSize: 13),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          side: BorderSide(width: 1, color: lineStrong),
        ),
      ),
      // 长按动作菜单:抬升面底 + 墨字,边框 1px 语义线色。
      popupMenuTheme: PopupMenuThemeData(
        color: surfaceRaised,
        surfaceTintColor: Colors.transparent,
        elevation: 6,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          side: BorderSide(width: 1, color: lineStrong),
        ),
        textStyle: sansStyle.copyWith(
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: surfaceRaised,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusDialog),
          side: BorderSide(width: 1, color: lineStrong),
        ),
        titleTextStyle: sansStyle.copyWith(
          fontSize: 16,
          fontWeight: FontWeight.w700,
        ),
        contentTextStyle: sansStyle.copyWith(fontSize: 13, color: inkSoft),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: surfaceRaised,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(radiusDrawer),
          ),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: surface,
        indicatorColor: p.primaryTint ?? primary.withValues(alpha: 0.12),
        labelTextStyle: WidgetStateProperty.resolveWith(
          (states) => TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w500,
            fontFamily: sans,
            color: states.contains(WidgetState.selected)
                ? (p.primaryTextSafe ?? primaryDeep)
                : inkSoft,
          ),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? onBrand : surface,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? primary : line,
        ),
        trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: primary),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.all(12),
          tapTargetSize: MaterialTapTargetSize.padded,
        ),
      ),
      // citrus 2.0 不再 neo-brutalist:InkSparkle 细闪;隐藏主题(sticker)仍 InkRipple。
      splashFactory: p.neoShadow
          ? InkRipple.splashFactory
          : InkSparkle.splashFactory,
    );
  }
}

/// 页面底纹理:调色板带 [ZPalette.bgDot] 时铺圆点纹(sticker),否则透明直通。
/// 只在 AppShell 的 body 外层包一次 —— 不要每个页面各包一次(会重复叠加)。
class ZDotBg extends StatelessWidget {
  final Widget child;
  const ZDotBg({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final dot = ZT.palette.bgDot;
    if (dot == null) return child;
    // RepaintBoundary:圆点网格每次 paint 全量画数千个圆,隔离后只在自身
    // 脏了(主题切换/尺寸变化)才重画,内容滚动/流式更新不再连带重绘底纹
    return RepaintBoundary(
      child: CustomPaint(
        painter: _DotPainter(color: dot, step: ZT.palette.bgDotStep),
        child: child,
      ),
    );
  }
}

class _DotPainter extends CustomPainter {
  final Color color;
  final double step;
  _DotPainter({required this.color, required this.step});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    const r = 0.55; // 对应原型 1.1px 直径
    for (double y = step / 2; y < size.height; y += step) {
      for (double x = step / 2; x < size.width; x += step) {
        canvas.drawCircle(Offset(x, y), r, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DotPainter old) =>
      old.color != color || old.step != step;
}

/// 硬卡:2.0 默认无阴影 + 1px 语义描边 + 16 圆角 + 16 内边距;
/// Material+Ink 让涟漪盖住底色。需要阴影时传 shadowDx/shadowDy(弱硬阴影)。
class HardCard extends StatelessWidget {
  final Widget child;
  final Color? color;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double shadowDx;
  final double shadowDy;
  final Color? borderColor;
  final double? borderWidth;
  final double? radius; // null = 会话卡圆角 16;设置大卡传 18

  const HardCard({
    super.key,
    required this.child,
    this.color,
    this.padding = const EdgeInsets.all(16),
    this.onTap,
    this.onLongPress,
    this.shadowDx = 0,
    this.shadowDy = 0,
    this.borderColor,
    this.borderWidth, // null = 用主题默认(1.0)
    this.radius,
  });

  @override
  Widget build(BuildContext context) {
    final shadows = (shadowDx != 0 || shadowDy != 0)
        ? ZT.hard(dx: shadowDx, dy: shadowDy)
        : null;
    return Material(
      color: Colors.transparent,
      child: Ink(
        decoration: ShapeDecoration(
          color: color ?? ZT.surface,
          shadows: shadows,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius ?? ZT.radiusCard),
            side: ZT.inkSide(
              w: borderWidth ?? ZT.borderWidth,
              color: borderColor ?? ZT.edge,
            ),
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(radius ?? ZT.radiusCard),
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }
}

/// 统一状态色(StatusChip 唯一口径):同状态一种前景色 + 一种背景色,
/// 文字与图标都走 fg,不只靠颜色区分。浅色表与深色表见简报,深色为暖深棕系。
enum ZStatusState { running, done, failed, queued, thinking, idle }

abstract final class ZStatus {
  static ({Color fg, Color bg}) of(ZStatusState state, {bool dark = false}) {
    // 柑橘工坊状态色:成功 #16866B/底 #E8F4EE、运行 #337BC5/底 #EAF2FC、
    // 等待 #B77A25/底 #FBF1DF、失败 #C94C4C/底 #FBECEC、中性 #77736A/底 #F0EEE8;
    // fg 为同色相深变体,保证 12px 小字对比度。深色相应提亮。
    if (dark) {
      return switch (state) {
        ZStatusState.running => (
          fg: const Color(0xFF7FB3E8),
          bg: const Color(0xFF1E2E42),
        ),
        ZStatusState.done => (
          fg: const Color(0xFF4CC79A),
          bg: const Color(0xFF17362B),
        ),
        ZStatusState.failed => (
          fg: const Color(0xFFF28B8B),
          bg: const Color(0xFF3D2226),
        ),
        ZStatusState.queued => (
          fg: const Color(0xFFE3B45C),
          bg: const Color(0xFF3A2E18),
        ),
        ZStatusState.thinking => (
          fg: const Color(0xFF7FB3E8),
          bg: const Color(0xFF1E2E42),
        ),
        ZStatusState.idle => (
          fg: const Color(0xFFAAA9A2),
          bg: const Color(0xFF282D33),
        ),
      };
    }
    return switch (state) {
      ZStatusState.running => (
        fg: const Color(0xFF2E6FAE),
        bg: const Color(0xFFEAF2FC),
      ),
      ZStatusState.done => (
        fg: const Color(0xFF12705A),
        bg: const Color(0xFFE8F4EE),
      ),
      ZStatusState.failed => (
        fg: const Color(0xFFB83A3A),
        bg: const Color(0xFFFBECEC),
      ),
      ZStatusState.queued => (
        fg: const Color(0xFF96620F),
        bg: const Color(0xFFFBF1DF),
      ),
      ZStatusState.thinking => (
        fg: const Color(0xFF2E6FAE),
        bg: const Color(0xFFEAF2FC),
      ),
      ZStatusState.idle => (
        fg: const Color(0xFF77736A),
        bg: const Color(0xFFF0EEE8),
      ),
    };
  }

  /// 会话 phase 字符串 → 状态(旧 phase 名全收敛到五态 + 空闲)。
  static ZStatusState fromPhase(String phase) {
    return switch (phase.toLowerCase()) {
      'running' ||
      'working' ||
      'processing' ||
      'prewarming' => ZStatusState.running,
      'queued' => ZStatusState.queued,
      'waitinginput' => ZStatusState.thinking,
      'waiting' || 'permission' => ZStatusState.queued,
      'reconnecting' || 'error' || 'failed' => ZStatusState.failed,
      'done' => ZStatusState.done,
      _ => ZStatusState.idle,
    };
  }
}

/// 状态徽章:前景色文字 + 状态底色胶囊,唯一口径见 [ZStatus]。
/// 柠檬黄填充场景(如排队条)同样用墨字:fg 永远是深色档,白字不压黄底。
class StatusChip extends StatelessWidget {
  final String phase;
  final bool compact;

  const StatusChip({super.key, required this.phase, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final p = phase.toLowerCase();
    final state = ZStatus.fromPhase(p);
    final label = switch (p) {
      'running' || 'working' || 'processing' => '运行中',
      'prewarming' => '预热中',
      'queued' => '排队中',
      'waitinginput' => '等待输入',
      'waiting' || 'permission' => '待确认',
      'reconnecting' => '断线',
      'error' || 'failed' => '异常',
      'done' => '已完成',
      'idle' || '' => '空闲',
      _ => phase,
    };
    final c = ZStatus.of(state, dark: ZT.isDark);
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 10,
        vertical: compact ? 3 : 4,
      ),
      decoration: ShapeDecoration(
        color: c.bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ZT.radiusSm),
          side: BorderSide(width: 1, color: c.fg.withValues(alpha: 0.25)),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          PulseDot(
            color: c.fg,
            animate: p == 'running' || p == 'waiting' || p == 'permission',
            size: compact ? 6 : 7,
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: compact ? 12 : 13,
              fontWeight: FontWeight.w500,
              color: c.fg,
              fontFamily: ZT.sans,
            ),
          ),
        ],
      ),
    );
  }
}

/// 鲜色 → 同色相文字安全档(状态徽章等小组件用;深变体映射在 [ZT] 有四处,
/// 这里收敛 vivid→deep 的换算,避免每个调用点各写一份 switch)。
Color deepOf(Color vivid) {
  if (identical(vivid, ZT.primary) || identical(vivid, ZT.primaryDeep)) {
    return ZT.primaryText;
  }
  if (identical(vivid, ZT.aqua)) {
    return ZT.aquaText;
  }
  if (identical(vivid, ZT.lemon)) {
    return ZT.lemonText;
  }
  if (identical(vivid, ZT.rose)) {
    return ZT.roseText;
  }
  if (identical(vivid, ZT.grape)) {
    return ZT.grapeText;
  }
  return vivid;
}

/// 脉冲点:呼吸指示。控制器必须在 initState 里创建(不要用 late 懒初始化——
/// unmount 时才首次创建会在 deactivated 树上查 TickerMode,触发断言崩溃)。
class PulseDot extends StatefulWidget {
  final Color color;
  final bool animate;
  final double size;

  const PulseDot({
    super.key,
    required this.color,
    this.animate = false,
    this.size = 7,
  });

  @override
  State<PulseDot> createState() => _PulseDotState();
}

class _PulseDotState extends State<PulseDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    // citrus(zremote 呼吸)=白色高光层 0..1 渐隐渐显,圆点本体不动;
    // cream=整点 0.35..1 淡入淡出。控制器区间按主题分流。
    final citrus = ZT.palette.neoShadow;
    _c = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
      lowerBound: citrus ? 0 : 0.35,
      upperBound: 1,
    );
    if (widget.animate) _c.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant PulseDot old) {
    super.didUpdateWidget(old);
    widget.animate ? _c.repeat(reverse: true) : _c.animateTo(0);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final citrus = ZT.palette.neoShadow;
    final dot = Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        color: widget.color,
        shape: BoxShape.circle,
        // citrus=zremote:圆点带墨圈,呼吸靠白色高光层
        border: citrus
            ? Border.all(width: 1, color: ZT.ink.withValues(alpha: 0.55))
            : null,
      ),
      child: (!widget.animate || !citrus)
          ? null
          : FadeTransition(
              opacity: Tween(begin: 0.35, end: 1.0).animate(_c),
              child: const DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white,
                ),
              ),
            ),
    );
    return citrus ? dot : FadeTransition(opacity: _c, child: dot);
  }
}

/// 大按钮:品牌操作色填充 + 白字(浅)/深棕字(深) + 弱硬阴影 + 按压下沉。
/// 默认填充 [ZT.primaryDeep](浅 #B84300 / 深 #F08A4B);显式传 color 时文字色
/// 按填充亮度自动选(浅底配深字、深底配浅字),白字不再压在蜜橘 #FF6B1A 上。
class BigButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool expand;
  final Color? color;
  final Color? textColor;

  const BigButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.expand = false,
    this.color,
    this.textColor,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final fill = color ?? ZT.primaryDeep;
    final fg =
        textColor ??
        (fill.computeLuminance() > 0.25 ? ZT.onLightFill : ZT.onDarkFill);
    final button = _PressSink(
      pressed: enabled,
      onTap: onPressed,
      builder: (pressed) => Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 18),
        decoration: ShapeDecoration(
          color: !enabled
              ? ZT.line
              : (pressed && color == null ? ZT.primaryPressed : fill),
          shadows: enabled ? ZT.softShadow : null,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(ZT.radiusButton),
            side: BorderSide(width: 1, color: enabled ? fill : ZT.line),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 16, color: enabled ? fg : ZT.inkFaint),
              const SizedBox(width: 7),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: enabled ? fg : ZT.inkFaint,
                fontFamily: ZT.sans,
              ),
            ),
          ],
        ),
      ),
    );
    if (expand) {
      return SizedBox(
        width: double.infinity,
        child: Center(child: button),
      );
    }
    return button;
  }
}

/// 按压状态容器:按下时 builder(pressed=true),松手回调 onTap。
class _PressSink extends StatefulWidget {
  final bool pressed;
  final VoidCallback? onTap;
  final Widget Function(bool pressed) builder;

  const _PressSink({required this.pressed, this.onTap, required this.builder});

  @override
  State<_PressSink> createState() => _PressSinkState();
}

class _PressSinkState extends State<_PressSink> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: widget.pressed ? (_) => setState(() => _down = true) : null,
      onTapUp: (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      onTap: widget.onTap,
      child: widget.builder(_down),
    );
  }
}

/// 主题化对话框工厂:统一面板底色、20 圆角、1px 描边、标题行图标 18 + 16 加粗墨字。
/// 所有确认/输入类弹窗走这里,别再用裸 AlertDialog(没有主题特征)。
AlertDialog zDialog({
  required String title,
  IconData icon = Icons.tune_rounded,
  Color? accent,
  required Widget content,
  List<Widget> actions = const [],
}) {
  final acc = accent ?? ZT.primary;
  return AlertDialog(
    backgroundColor: ZT.surfaceRaised,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(ZT.radiusDialog),
      side: ZT.inkSide(w: 1, color: ZT.edge),
    ),
    titlePadding: const EdgeInsets.fromLTRB(18, 18, 18, 0),
    contentPadding: const EdgeInsets.fromLTRB(18, 12, 18, 6),
    actionsPadding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
    title: Row(
      children: [
        Icon(icon, size: 18, color: acc),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            title,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: ZT.ink,
            ),
          ),
        ),
      ],
    ),
    content: content,
    actions: actions,
  );
}

/// 对话框统一按钮:primary 走品牌操作色实心,danger 走加深玫红 + 白字,
/// 否则描边幽灵款(12 圆角、1px 描边)。
Widget dialogAction(
  String label, {
  required VoidCallback? onPressed,
  bool primary = false,
  Color? color,
  bool danger = false,
}) {
  if (danger) {
    return BigButton(
      label: label,
      onPressed: onPressed,
      color: ZT.danger,
      textColor: ZT.onDanger,
    );
  }
  if (primary) {
    return BigButton(
      label: label,
      onPressed: onPressed,
      color: color ?? ZT.primaryDeep,
    );
  }
  return OutlinedButton(
    onPressed: onPressed,
    style: OutlinedButton.styleFrom(
      side: ZT.inkSide(),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ZT.radiusButton),
      ),
      foregroundColor: ZT.inkSoft,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    ),
    child: Text(
      label,
      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
    ),
  );
}

/// 底部弹层顶部把手 + 金色顶线,包一层即有"自家弹层"的样子。
Widget sheetHandle() {
  return Center(
    child: Container(
      width: 36,
      height: 4,
      margin: const EdgeInsets.only(top: 10, bottom: 6),
      decoration: BoxDecoration(
        color: ZT.inkFaint.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(99),
      ),
    ),
  );
}

/// ---------------------------------------------------------------- Agent 输出渲染设计令牌
///
/// Agent 消息渲染(MemoMarkdown/AssistantBlock/UserBubble/工具卡)统一引用本组,
/// 调整信息密度只改这里——禁止在渲染层散落魔法数。
/// 语义分层:结论 > 标题 > 正文 > 代码 > 工具活动(视觉重量递减)。
/// 字号 2.0:caption 12 / label 13 / body 14 / bodyLarge 16 / titleSmall 18 /
/// title 22 / display 28;字重只留 400/500/600/700;常规文字不低于 12。
abstract final class AgentText {
  static const double captionSize = 12;
  static const double labelSize = 13;
  static const double bodySize = 14;
  static const double bodyHeight = 1.55;
  static const double bodyLargeSize = 16;
  static const double heading1Size = 22;
  static const double heading2Size = 18;
  static const double heading3Size = 16;
  static const double headingHeight = 1.3;
  static const double codeSize = 12;
  static const double codeHeight = 1.55;
  static const double titleSize = 22;
  static const double displaySize = 28;
  static const double smallSize = 12; // 2.0:10.5 已废止,最小 12
}

/// Agent 渲染间距令牌:4/8/12/16/24/32/40,禁 32+ 随机空白。
abstract final class AgentSpace {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
  static const double xxxl = 40;
}
