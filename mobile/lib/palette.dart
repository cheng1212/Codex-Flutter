// 主题变量：颜色、圆角、字号全部收在这里，页面只引用这些名字。
// 配色取自设计稿（浅色主色 #2563EB / 深色背景 #081220），支持浅色、深色、跟随系统。
//
// 为了让整套页面不必层层传 context，颜色以顶层 getter 暴露（ink、teal、paper…），
// 切换主题时由 ThemeController 换掉当前调色板并让整棵树重建一次。
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppPalette {
  final Brightness brightness;
  final Color primary, primarySoft, primaryText;
  final Color background, surface, surfaceAlt, border;
  final Color text, textSecondary, textTertiary;
  final Color userBubble, userBubbleText;
  final Color success, successBg;
  final Color warning, warningBg, warningLine;
  final Color danger, dangerBg;
  final Color thinking, thinkingBg;
  final Color codeBg, codeText;
  final Color diffAdd, diffRemove;
  final Color chartInput, chartOutput, chartCached;
  final Color shadow;

  const AppPalette({
    required this.brightness,
    required this.primary,
    required this.primarySoft,
    required this.primaryText,
    required this.background,
    required this.surface,
    required this.surfaceAlt,
    required this.border,
    required this.text,
    required this.textSecondary,
    required this.textTertiary,
    required this.userBubble,
    required this.userBubbleText,
    required this.success,
    required this.successBg,
    required this.warning,
    required this.warningBg,
    required this.warningLine,
    required this.danger,
    required this.dangerBg,
    required this.thinking,
    required this.thinkingBg,
    required this.codeBg,
    required this.codeText,
    required this.diffAdd,
    required this.diffRemove,
    required this.chartInput,
    required this.chartOutput,
    required this.chartCached,
    required this.shadow,
  });

  bool get isDark => brightness == Brightness.dark;
}

const lightPalette = AppPalette(
  brightness: Brightness.light,
  primary: Color(0xFF2563EB),
  primarySoft: Color(0xFFE8F0FF),
  primaryText: Color(0xFFFFFFFF),
  background: Color(0xFFF5F8FF),
  surface: Color(0xFFFFFFFF),
  surfaceAlt: Color(0xFFF1F5FB),
  border: Color(0xFFE3E9F3),
  text: Color(0xFF0F172A),
  textSecondary: Color(0xFF475569),
  textTertiary: Color(0xFF94A3B8),
  userBubble: Color(0xFFDCEBFF),
  userBubbleText: Color(0xFF0F172A),
  success: Color(0xFF16A34A),
  successBg: Color(0xFFE7F8EE),
  warning: Color(0xFFD97706),
  warningBg: Color(0xFFFFF4E5),
  warningLine: Color(0xFFF5CF94),
  danger: Color(0xFFDC2626),
  dangerBg: Color(0xFFFDECEC),
  thinking: Color(0xFF7C3AED),
  thinkingBg: Color(0xFFF2ECFF),
  codeBg: Color(0xFFF3F6FB),
  codeText: Color(0xFF1E3A8A),
  diffAdd: Color(0xFF16A34A),
  diffRemove: Color(0xFFDC2626),
  chartInput: Color(0xFF3B82F6),
  chartOutput: Color(0xFFA78BFA),
  chartCached: Color(0xFF86EFAC),
  shadow: Color(0x0F1E3A8A),
);

const darkPalette = AppPalette(
  brightness: Brightness.dark,
  primary: Color(0xFF3B82F6),
  primarySoft: Color(0xFF13284A),
  primaryText: Color(0xFFFFFFFF),
  background: Color(0xFF081220),
  surface: Color(0xFF111827),
  surfaceAlt: Color(0xFF0C1626),
  border: Color(0xFF1F2937),
  text: Color(0xFFE5E9F0),
  textSecondary: Color(0xFFA3AEC2),
  textTertiary: Color(0xFF64748B),
  userBubble: Color(0xFF1E3A6B),
  userBubbleText: Color(0xFFEFF5FF),
  success: Color(0xFF22C55E),
  successBg: Color(0xFF0F2A1C),
  warning: Color(0xFFF59E0B),
  warningBg: Color(0xFF2B2111),
  warningLine: Color(0xFF6B4E1A),
  danger: Color(0xFFF87171),
  dangerBg: Color(0xFF341417),
  thinking: Color(0xFFA78BFA),
  thinkingBg: Color(0xFF221A3A),
  codeBg: Color(0xFF0B1220),
  codeText: Color(0xFF93C5FD),
  diffAdd: Color(0xFF4ADE80),
  diffRemove: Color(0xFFF87171),
  chartInput: Color(0xFF3B82F6),
  chartOutput: Color(0xFFA78BFA),
  chartCached: Color(0xFF4ADE80),
  shadow: Color(0x40000000),
);

/// 当前调色板。只由 ThemeController 改写。
AppPalette pal = lightPalette;

// ---- 兼容旧名字（页面里大量使用），语义见右侧注释
Color get ink => pal.text; // 主文字
Color get teal => pal.primary; // 主色
Color get paper => pal.background; // 页面背景
Color get muted => pal.textSecondary; // 次要文字
Color get border => pal.border; // 描边
Color get surface => pal.surface; // 卡片
Color get surfaceAlt => pal.surfaceAlt;
Color get primarySoft => pal.primarySoft;
Color get faint => pal.textTertiary;
Color get amber => pal.warning;
Color get amberBg => pal.warningBg;
Color get amberLine => pal.warningLine;
Color get rose => pal.danger;
Color get roseBg => pal.dangerBg;
Color get grape => pal.thinking;
Color get grapeBg => pal.thinkingBg;
Color get green => pal.success;
Color get greenBg => pal.successBg;
Color get codeBg => pal.codeBg;

/// 圆角与间距
class Radii {
  static const card = 16.0;
  static const chip = 10.0;
  static const bubble = 18.0;
  static const input = 22.0;
}

const monoFont = 'monospace';

/// 主题模式：浅色 / 深色 / 跟随系统，记在本机。
class ThemeController extends ChangeNotifier with WidgetsBindingObserver {
  ThemeMode mode = ThemeMode.system;

  Future<void> load() async {
    WidgetsBinding.instance.addObserver(this);
    final prefs = await SharedPreferences.getInstance();
    mode = switch (prefs.getString('themeMode')) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    _apply();
  }

  Future<void> setMode(ThemeMode next) async {
    mode = next;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('themeMode', next.name);
    _apply();
  }

  @override
  void didChangePlatformBrightness() {
    if (mode == ThemeMode.system) _apply();
  }

  void _apply() {
    final system = WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final dark = mode == ThemeMode.dark || (mode == ThemeMode.system && system == Brightness.dark);
    final next = dark ? darkPalette : lightPalette;
    final changed = !identical(next, pal);
    pal = next;
    notifyListeners();
    if (changed) WidgetsBinding.instance.addPostFrameCallback((_) => _rebuildAll());
  }

  /// 颜色是顶层 getter，不随 InheritedWidget 通知；换主题时把每个元素都标脏重建一次。
  static void _rebuildAll() {
    void visit(Element e) {
      e.markNeedsBuild();
      e.visitChildren(visit);
    }

    final root = WidgetsBinding.instance.rootElement;
    if (root != null) visit(root);
  }
}

final themeController = ThemeController();

ThemeData buildTheme(AppPalette p) {
  final scheme = ColorScheme.fromSeed(
    seedColor: p.primary,
    brightness: p.brightness,
    primary: p.primary,
    surface: p.surface,
    error: p.danger,
  );
  OutlineInputBorder outline(Color c) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: c),
      );
  return ThemeData(
    useMaterial3: true,
    brightness: p.brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: p.background,
    canvasColor: p.background,
    dividerColor: p.border,
    appBarTheme: AppBarTheme(
      backgroundColor: p.background,
      foregroundColor: p.text,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      titleTextStyle: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: p.text),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: p.surface,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
    ),
    dialogTheme: DialogThemeData(backgroundColor: p.surface, surfaceTintColor: Colors.transparent),
    popupMenuTheme: PopupMenuThemeData(color: p.surface, surfaceTintColor: Colors.transparent),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: p.isDark ? const Color(0xFF1E293B) : const Color(0xFF0F172A),
      contentTextStyle: const TextStyle(color: Colors.white),
    ),
    listTileTheme: ListTileThemeData(textColor: p.text, iconColor: p.textSecondary),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: p.surface,
      surfaceTintColor: Colors.transparent,
      indicatorColor: p.primarySoft,
      height: 64,
      labelTextStyle: WidgetStateProperty.resolveWith(
        (s) => TextStyle(
          fontSize: 11.5,
          fontWeight: s.contains(WidgetState.selected) ? FontWeight.w700 : FontWeight.w500,
          color: s.contains(WidgetState.selected) ? p.primary : p.textSecondary,
        ),
      ),
      iconTheme: WidgetStateProperty.resolveWith(
        (s) => IconThemeData(color: s.contains(WidgetState.selected) ? p.primary : p.textSecondary),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: p.surface,
      selectedColor: p.primary,
      side: BorderSide(color: p.border),
      labelStyle: TextStyle(fontSize: 13, color: p.text),
      secondaryLabelStyle: TextStyle(fontSize: 13, color: p.primaryText, fontWeight: FontWeight.w700),
      showCheckmark: false,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(Radii.chip)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: p.primary,
        foregroundColor: p.primaryText,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: p.primary,
      foregroundColor: p.primaryText,
      shape: const CircleBorder(),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: p.primary),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: p.surface,
      hintStyle: TextStyle(color: p.textTertiary),
      border: outline(p.border),
      enabledBorder: outline(p.border),
      focusedBorder: outline(p.primary),
      contentPadding: const EdgeInsets.all(15),
    ),
    textTheme: Typography.material2021(platform: TargetPlatform.android)
        .englishLike
        .apply(bodyColor: p.text, displayColor: p.text),
  );
}
