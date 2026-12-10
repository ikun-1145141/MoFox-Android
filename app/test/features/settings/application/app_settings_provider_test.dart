import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/features/settings/application/app_settings_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('聊天窗口的开关和说明条标记都存在本机，重启之后还在', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final first = ProviderContainer();
    addTearDown(first.dispose);

    final loaded = await first.read(appSettingsProvider.future);
    expect(loaded.chatBridgeEnabled, isTrue);
    expect(loaded.chatNoticeDismissed, isFalse);

    await first.read(appSettingsProvider.notifier).setChatBridgeEnabled(enabled: false);
    await first.read(appSettingsProvider.notifier).setChatNoticeDismissed();

    // 换一个容器，相当于重启应用之后重新读设置。
    final second = ProviderContainer();
    addTearDown(second.dispose);

    final again = await second.read(appSettingsProvider.future);
    expect(again.chatBridgeEnabled, isFalse);
    expect(again.chatNoticeDismissed, isTrue);
  });
}
