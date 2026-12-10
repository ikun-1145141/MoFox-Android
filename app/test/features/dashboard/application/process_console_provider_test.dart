import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/features/chat/application/chat_history_store.dart';
import 'package:mofox_android/features/dashboard/application/process_console_provider.dart';
import 'package:mofox_android/features/instance/domain/instance.dart';
import 'package:mofox_android/features/settings/application/app_settings_provider.dart';

/// 启动 Bot 时找聊天图片目录的替身：测试里没有 path_provider。
Future<String> imageDirectoryFor(String instanceId) async =>
    '/data/chat/img/$instanceId';

ProviderContainer createContainer({Override? extra}) => ProviderContainer(
      overrides: <Override>[
        chatImageDirectoryProvider.overrideWithValue(imageDirectoryFor),
        if (extra != null) extra,
      ],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const codec = StandardMethodCodec();

  late TestDefaultBinaryMessenger messenger;
  late List<String> actions;
  late Map<Object?, Object?> lastProcessArgs;
  late List<bool> keepScreenOnValues;
  late Map<String, String> processStatus;

  void emitProcessEvent(String name, String line) {
    messenger.handlePlatformMessage(
      'mofox/runtime/events',
      codec.encodeSuccessEnvelope(<String, Object?>{
        'topic': 'process',
        'payload': <String, Object?>{'name': name, 'line': line},
      }),
      (_) {},
    );
  }

  setUp(() {
    messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    actions = <String>[];
    lastProcessArgs = <Object?, Object?>{};
    keepScreenOnValues = <bool>[];
    processStatus = <String, String>{
      'bot': 'stopped',
      'snowluma': 'stopped',
      'activeInstanceId': '',
    };

    messenger
      ..setMockMethodCallHandler(
        const MethodChannel('mofox/runtime'),
        (call) async {
          switch (call.method) {
            case 'processStatus':
              return Map<String, String>.of(processStatus);
            case 'runInstallTask':
              final arguments = call.arguments! as Map<Object?, Object?>;
              final task = arguments['task']! as String;
              actions.add(task);
              return <String, Object?>{
                'success': true,
                'logs': <String>[],
              };
            case 'startProcess':
              final arguments = call.arguments! as Map<Object?, Object?>;
              final name = arguments['name']! as String;
              final args = arguments['args']! as Map<Object?, Object?>;
              actions.add('start:$name');
              lastProcessArgs = args;
              processStatus[name] = 'running';
              processStatus['activeInstanceId'] =
                  args['instanceId']?.toString() ?? '';
              return null;
            case 'stopProcess':
              final arguments = call.arguments! as Map<Object?, Object?>;
              final name = arguments['name']! as String;
              actions.add('stop:$name');
              processStatus[name] = 'stopped';
              if (processStatus['bot'] == 'stopped' &&
                  processStatus['snowluma'] == 'stopped') {
                processStatus['activeInstanceId'] = '';
              }
              return null;
            case 'restartProcess':
              final arguments = call.arguments! as Map<Object?, Object?>;
              final name = arguments['name']! as String;
              final args = arguments['args']! as Map<Object?, Object?>;
              actions.add('restart:$name');
              processStatus[name] = 'running';
              processStatus['activeInstanceId'] =
                  args['instanceId']?.toString() ?? '';
              return null;
          }
          return null;
        },
      )
      ..setMockMethodCallHandler(
        const MethodChannel('mofox/platform'),
        (call) async {
          if (call.method == 'setKeepScreenOn') {
            final arguments = call.arguments! as Map<Object?, Object?>;
            keepScreenOnValues.add(arguments['enabled']! as bool);
          }
          return null;
        },
      )
      ..setMockMessageHandler('mofox/runtime/events', (message) async {
        codec.decodeMethodCall(message);
        return codec.encodeSuccessEnvelope(null);
      });
  });

  tearDown(() {
    messenger
      ..setMockMethodCallHandler(const MethodChannel('mofox/runtime'), null)
      ..setMockMethodCallHandler(const MethodChannel('mofox/platform'), null)
      ..setMockMessageHandler('mofox/runtime/events', null);
  });

  test('SnowLuma start goes straight to the process (no install tasks)', () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);

    await notifier.startSnowluma(_instance);

    // 方案 C：启动不再每次跑 install/verify；首次安装由 OOBE 承接，
    // 升级由启动脚本内的版本对齐承接，手动维护走设置页管理目录。
    expect(actions, <String>['start:snowluma']);
    expect(container.read(processConsoleProvider).errorMessage, isNull);
    expect(keepScreenOnValues, <bool>[true, false]);
  });

  test('SnowLuma restart also skips install tasks', () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);

    await notifier.restartSnowluma(_instance);

    expect(actions, <String>['restart:snowluma']);
    expect(container.read(processConsoleProvider).errorMessage, isNull);
  });

  test('cancelSnowlumaLogin stops the snowluma process', () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.startSnowluma(_instance);
    actions.clear();

    await notifier.cancelSnowlumaLogin();

    expect(actions, <String>['stop:snowluma']);
    expect(container.read(processConsoleProvider).snowlumaStatus, 'stopped');
    expect(container.read(processConsoleProvider).activeInstanceId, isNull);
  });

  test('QR payload from process stream is cleared by MOFOX_LOGIN_OK', () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.startSnowluma(_instance);

    emitProcessEvent(
      'snowluma',
      'MOFOX_QR_IMAGE=/root/snowluma/cache/screen.png',
    );
    await pumpEventQueue();
    final payload =
        container.read(processConsoleProvider).snowlumaQrPayload;
    expect(payload, isNotNull);
    expect(payload, startsWith('file:/root/snowluma/cache/screen.png#'));

    emitProcessEvent('snowluma', 'MOFOX_LOGIN_OK=1');
    await pumpEventQueue();
    expect(
      container.read(processConsoleProvider).snowlumaQrPayload,
      isNull,
    );
  });

  test('legacy 配置加载 log line also clears the QR payload', () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.startSnowluma(_instance);

    emitProcessEvent(
      'snowluma',
      'MOFOX_QR_IMAGE=/root/snowluma/cache/screen.png',
    );
    await pumpEventQueue();
    expect(
      container.read(processConsoleProvider).snowlumaQrPayload,
      isNotNull,
    );

    emitProcessEvent('snowluma', '[info] 配置加载完成');
    await pumpEventQueue();
    expect(
      container.read(processConsoleProvider).snowlumaQrPayload,
      isNull,
    );
  });

  test('MOFOX_WEBUI_URL from process stream updates snowlumaWebuiUrl',
      () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.startSnowluma(_instance);
    expect(container.read(processConsoleProvider).snowlumaWebuiUrl, isNull);

    emitProcessEvent(
      'snowluma',
      'MOFOX_WEBUI_URL=http://127.0.0.1:5099/?token=x',
    );
    await pumpEventQueue();

    expect(
      container.read(processConsoleProvider).snowlumaWebuiUrl,
      'http://127.0.0.1:5099/?token=x',
    );
  });

  test('starting the bot hands over the chat image directory', () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.refreshStatus();

    await notifier.startBot(_instance);

    // 聊天桥开着：窗口发图片要经过的目录交给原生层，代理在那里开取图服务。
    expect(lastProcessArgs['chatBridge'], '1');
    expect(
      lastProcessArgs['chatImageDir'],
      '/data/chat/img/${_instance.id}',
    );
  });

  test('no chat image directory when the chat bridge is switched off',
      () async {
    final container = createContainer(
      extra: appSettingsProvider.overrideWith(FakeSettingsNotifier.new),
    );
    addTearDown(container.dispose);
    await container.read(appSettingsProvider.future);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.refreshStatus();

    await notifier.startBot(_instance);

    expect(lastProcessArgs.containsKey('chatBridge'), isFalse);
    expect(lastProcessArgs.containsKey('chatImageDir'), isFalse);
  });

  test('a missing chat image directory does not keep the bot from starting',
      () async {
    final container = createContainer(
      extra: chatImageDirectoryProvider.overrideWithValue(
        (_) async => throw StateError('no documents directory'),
      ),
    );
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.refreshStatus();

    await notifier.startBot(_instance);

    expect(actions, <String>['start:bot']);
    expect(lastProcessArgs['chatBridge'], '1');
    expect(lastProcessArgs.containsKey('chatImageDir'), isFalse);
  });

  test('only the active instance reports the global bot as running', () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.refreshStatus();

    await notifier.startBot(_instance);

    final state = container.read(processConsoleProvider);
    expect(state.activeInstanceId, _instance.id);
    expect(state.botStatusFor(_instance.id), 'running');
    expect(state.botStatusFor('another-instance'), 'stopped');
  });

  test('starting a second instance does not steal the active process',
      () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.refreshStatus();
    await notifier.startBot(_instance);
    actions.clear();

    await notifier.startBot(_otherInstance);

    final state = container.read(processConsoleProvider);
    expect(actions, isEmpty);
    expect(state.activeInstanceId, _instance.id);
    expect(state.botStatusFor(_otherInstance.id), 'stopped');
    expect(state.errorMessage, contains('另一个实例'));
  });

  test('a running process with unknown ownership cannot be claimed', () async {
    processStatus['bot'] = 'running';
    processStatus['activeInstanceId'] = '';
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.refreshStatus();
    actions.clear();

    await notifier.startBot(_instance);

    expect(actions, isEmpty);
    expect(
      container.read(processConsoleProvider).errorMessage,
      contains('身份未知'),
    );
  });

  test('stopping all active processes clears the active instance', () async {
    final container = createContainer();
    addTearDown(container.dispose);
    final notifier = container.read(processConsoleProvider.notifier);
    await notifier.refreshStatus();
    await notifier.startBot(_instance);

    await notifier.stopActiveInstance(_instance.id);

    final state = container.read(processConsoleProvider);
    expect(actions, contains('stop:bot'));
    expect(state.activeInstanceId, isNull);
    expect(state.botStatus, 'stopped');
    expect(state.snowlumaStatus, 'stopped');
  });
}

final Instance _instance = Instance(
  id: 'test-instance',
  name: '测试实例',
  botQq: '123456',
  botNickname: 'Bot',
  ownerQq: '654321',
  wsPort: 8095,
  channel: 'main',
  installSnowluma: true,
  installWebui: false,
  installDir: '/root/instances/test-instance',
  createdAt: DateTime.utc(2026),
);

final Instance _otherInstance = Instance(
  id: 'other-instance',
  name: '另一个实例',
  botQq: '223456',
  botNickname: 'Other',
  ownerQq: '654321',
  wsPort: 8096,
  channel: 'main',
  installSnowluma: true,
  installWebui: false,
  installDir: '/root/instances/other-instance',
  createdAt: DateTime.utc(2026),
);

/// 设置里的开关关着的替身，省得动 SharedPreferences。
class FakeSettingsNotifier extends AppSettingsNotifier {
  @override
  Future<AppSettings> build() async => const AppSettings(
        themeMode: AppThemeMode.system,
        dynamicColorEnabled: true,
        mainImageMode: MainImageMode.expressive,
        terminalHapticsEnabled: true,
        lockScreenKeepAlive: false,
        chatBridgeEnabled: false,
        chatNoticeDismissed: true,
      );
}
