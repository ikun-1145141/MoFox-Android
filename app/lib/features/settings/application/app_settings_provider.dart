import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _themeModeKey = 'theme_mode';
const String _dynamicColorKey = 'dynamic_color_enabled';
const String _mainImageModeKey = 'main_image_mode';
const String _terminalHapticsKey = 'terminal_haptics_enabled';
const String _lockScreenKeepAliveKey = 'lockScreenKeepAlive';
const String _chatBridgeEnabledKey = 'chat_bridge_enabled';
const String _chatNoticeDismissedKey = 'chat_notice_dismissed';

enum AppThemeMode {
  system,
  light,
  dark;

  String get label => switch (this) {
        AppThemeMode.system => '跟随系统',
        AppThemeMode.light => '浅色',
        AppThemeMode.dark => '深色',
      };
}

enum MainImageMode {
  expressive,
  compact,
  hidden;

  String get label => switch (this) {
        MainImageMode.expressive => '沉浸主图',
        MainImageMode.compact => '紧凑主图',
        MainImageMode.hidden => '隐藏主图',
      };

  String get description => switch (this) {
        MainImageMode.expressive => '首页与卡片使用更醒目的主题视觉',
        MainImageMode.compact => '保留主题色块，但减少占用空间',
        MainImageMode.hidden => '减少装饰，只保留内容本身',
      };
}

class AppSettings {
  const AppSettings({
    required this.themeMode,
    required this.dynamicColorEnabled,
    required this.mainImageMode,
    required this.terminalHapticsEnabled,
    required this.lockScreenKeepAlive,
    required this.chatBridgeEnabled,
    required this.chatNoticeDismissed,
  });

  final AppThemeMode themeMode;
  final bool dynamicColorEnabled;
  final MainImageMode mainImageMode;
  final bool terminalHapticsEnabled;

  /// 锁屏保活：实例运行期间持有 CPU partial wake lock，锁屏不进深度休眠。
  final bool lockScreenKeepAlive;

  /// 内置聊天窗口：开启后 Bot 启动时适配器改监听内部端口，由启动器内的
  /// 本地代理接管原 WS 端口。关闭即恢复 SnowLuma 直连 Bot。
  final bool chatBridgeEnabled;

  /// 聊天窗口顶部那条说明，用户点过「不再显示」之后不再出现。
  final bool chatNoticeDismissed;

  AppSettings copyWith({
    AppThemeMode? themeMode,
    bool? dynamicColorEnabled,
    MainImageMode? mainImageMode,
    bool? terminalHapticsEnabled,
    bool? lockScreenKeepAlive,
    bool? chatBridgeEnabled,
    bool? chatNoticeDismissed,
  }) {
    return AppSettings(
      themeMode: themeMode ?? this.themeMode,
      dynamicColorEnabled: dynamicColorEnabled ?? this.dynamicColorEnabled,
      mainImageMode: mainImageMode ?? this.mainImageMode,
      terminalHapticsEnabled:
          terminalHapticsEnabled ?? this.terminalHapticsEnabled,
      lockScreenKeepAlive:
          lockScreenKeepAlive ?? this.lockScreenKeepAlive,
      chatBridgeEnabled: chatBridgeEnabled ?? this.chatBridgeEnabled,
      chatNoticeDismissed:
          chatNoticeDismissed ?? this.chatNoticeDismissed,
    );
  }
}

class AppSettingsNotifier extends AsyncNotifier<AppSettings> {
  @override
  Future<AppSettings> build() async {
    final prefs = await SharedPreferences.getInstance();
    return AppSettings(
      themeMode: _readEnum(
        prefs.getString(_themeModeKey),
        AppThemeMode.values,
        AppThemeMode.system,
      ),
      dynamicColorEnabled: prefs.getBool(_dynamicColorKey) ?? true,
      mainImageMode: _readEnum(
        prefs.getString(_mainImageModeKey),
        MainImageMode.values,
        MainImageMode.expressive,
      ),
      terminalHapticsEnabled: prefs.getBool(_terminalHapticsKey) ?? true,
      lockScreenKeepAlive: prefs.getBool(_lockScreenKeepAliveKey) ?? false,
        chatBridgeEnabled: prefs.getBool(_chatBridgeEnabledKey) ?? true,
        chatNoticeDismissed: prefs.getBool(_chatNoticeDismissedKey) ?? false,
      );
    }

  Future<void> setThemeMode(AppThemeMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_themeModeKey, mode.name);
    _update((settings) => settings.copyWith(themeMode: mode));
  }

  Future<void> setDynamicColorEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_dynamicColorKey, enabled);
    _update((settings) => settings.copyWith(dynamicColorEnabled: enabled));
  }

  Future<void> setMainImageMode(MainImageMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_mainImageModeKey, mode.name);
    _update((settings) => settings.copyWith(mainImageMode: mode));
  }

  Future<void> setTerminalHapticsEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_terminalHapticsKey, enabled);
    _update((settings) => settings.copyWith(terminalHapticsEnabled: enabled));
  }

  Future<void> setLockScreenKeepAlive(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_lockScreenKeepAliveKey, enabled);
    _update((settings) => settings.copyWith(lockScreenKeepAlive: enabled));
  }

    Future<void> setChatBridgeEnabled({required bool enabled}) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_chatBridgeEnabledKey, enabled);
      _update((settings) => settings.copyWith(chatBridgeEnabled: enabled));
    }

    /// 聊天窗口顶部的说明，点过一次「不再显示」就永远不再出现。
    Future<void> setChatNoticeDismissed() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_chatNoticeDismissedKey, true);
      _update((settings) => settings.copyWith(chatNoticeDismissed: true));
    }

  void _update(AppSettings Function(AppSettings settings) update) {
    final current = state.valueOrNull;
    if (current == null) {
      // 设置已经成功写入 SharedPreferences，但首次加载可能仍在
      // 进行，或上一次加载失败。重建 Provider 以便 UI 不会永久
      // 停在“加载中”或忽略用户刚刚的操作。
      ref.invalidateSelf();
      return;
    }
    state = AsyncData(update(current));
  }
}

T _readEnum<T extends Enum>(String? value, List<T> values, T fallback) {
  for (final item in values) {
    if (item.name == value) return item;
  }
  return fallback;
}

final appSettingsProvider =
    AsyncNotifierProvider<AppSettingsNotifier, AppSettings>(
  AppSettingsNotifier.new,
);
