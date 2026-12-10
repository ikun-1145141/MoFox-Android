import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/core/runtime/runtime_bridge.dart';
import 'package:mofox_android/features/chat/application/chat_history_store.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/dashboard/application/process_console_provider.dart';
import 'package:mofox_android/features/instance/application/instance_repository.dart';
import 'package:mofox_android/features/instance/domain/instance.dart';
import 'package:mofox_android/features/settings/application/app_settings_provider.dart';

import 'chat_test_support.dart';

/// 实例列表的替身：换实例的测试要往里再加一个。
final _instanceList = StateProvider<List<Instance>>(
  (_) => const <Instance>[],
);

/// 存头像之前先等一下的替身：用来停在「正在处理」的中间看。
class GatedStore extends ChatHistoryStore {
  GatedStore({required super.root});

  /// 不为 null 时，存头像要等它放行。
  Completer<void>? gate;

  @override
  Future<bool> saveAvatar(
    ChatRole role,
    String instanceId,
    Uint8List bytes,
  ) async {
    await gate?.future;
    return super.saveAvatar(role, instanceId, bytes);
  }
}

/// 界面交给原生层的东西：发出去的一条。
typedef Sent = ({String text, List<String> images, ChatQuote? reply});

/// 和原生的通道说得上话的替身：只实现聊天桥用得到的那几个。
class FakeBridge implements RuntimeBridge {
  ChatBridgeStatus status = const ChatBridgeStatus(
    enabled: true,
    upstreamConnected: true,
    listening: true,
    protocolConnected: true,
  );

  /// 代理记下的最近消息；窗口每次连上都会来拉一次。
  List<ChatMessage> recent = const <ChatMessage>[];

  final List<Sent> sent = <Sent>[];
  final List<List<ChatMessage>> seeded = <List<ChatMessage>>[];
  final StreamController<ChatBridgeEvent> events =
      StreamController<ChatBridgeEvent>.broadcast();

  /// 下一次发消息的结果。不给的话照代理的样子回一条成功的。
  Future<ChatSendResult> Function(
    String text,
    List<String> images,
    ChatQuote? reply,
  )? onSend;

  @override
  Stream<ChatBridgeEvent> chatEvents() => events.stream;

  @override
  Future<List<ChatMessage>> chatRecent({int limit = 300}) async => recent;

  @override
  Future<ChatBridgeStatus> chatStatus() async => status;

  @override
  Future<void> chatSeed(Iterable<ChatMessage> messages) async {
    seeded.add(messages.toList());
  }

  @override
  Future<ChatSendResult> chatSend(
    String text, {
    List<String> imageNames = const <String>[],
    ChatQuote? reply,
  }) async {
    sent.add((text: text, images: imageNames, reply: reply));
    final custom = onSend?.call(text, imageNames, reply);
    if (custom != null) return custom;
    return ChatSendResult(
      ok: true,
      message: ChatMessage(
        role: ChatRole.owner,
        text: text + chatImagePlaceholder * imageNames.length,
        time: DateTime.now(),
        origin: ChatOrigin.app,
        images: <ChatImage>[
          for (final name in imageNames) ChatImage(name: name),
        ],
        quote: reply,
        messageId: -777,
      ),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 进程状态的替身：直接说 Bot 在不在跑。
class FakeConsole extends ProcessConsoleNotifier {
  @override
  ProcessConsoleState build() => ProcessConsoleState.initial();

  void botRunning(String instanceId) {
    state = ProcessConsoleState(
      status: const <String, String>{'bot': 'running', 'snowluma': 'stopped'},
      botLogs: const <String>[],
      snowlumaLogs: const <String>[],
      activeInstanceId: instanceId,
      botReady: true,
    );
  }
}

/// 设置的替身：聊天窗口开着，省得动 SharedPreferences。
class FakeSettingsNotifier extends AppSettingsNotifier {
  @override
  Future<AppSettings> build() async => const AppSettings(
        themeMode: AppThemeMode.system,
        dynamicColorEnabled: true,
        mainImageMode: MainImageMode.expressive,
        terminalHapticsEnabled: true,
        lockScreenKeepAlive: false,
        chatBridgeEnabled: true,
        chatNoticeDismissed: true,
      );
}

/// 聊天窗口的状态：图片和引用怎么交给代理，回复的 ID 怎么换，记录和头像怎么存。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const instanceId = 'inst-1';
  final base = DateTime(2026, 12, 6, 20);

  Instance instanceFor(String id) => Instance(
        id: id,
        name: '测试实例',
        botQq: '123456',
        botNickname: '小狐',
        ownerQq: '654321',
        wsPort: 8095,
        channel: 'main',
        installSnowluma: true,
        installWebui: false,
        installDir: '/root/instances/$id',
        createdAt: DateTime.utc(2026),
      );
  final instance = instanceFor(instanceId);

  late Directory root;
  late String imageDir;
  late ChatHistoryStore store;
  late FakeBridge bridge;
  late List<MethodCall> platformCalls;
  late List<String> pickResult;
  late int pickFailed;
  late ProviderContainer container;

  ChatNotifier notifier() => container.read(chatProvider.notifier);

  ChatState state() => container.read(chatProvider);

  File imageFile(String name) => File('$imageDir/$name');

  /// 等窗口把这一轮异步的事情做完。
  ///
  /// 读记录、定图片目录都要真的读盘（Windows 上一次读盘要几十毫秒），光把
  /// 事件队列走一遍不够。
  Future<void> settle({
    Duration pause = const Duration(milliseconds: 400),
  }) async {
    await Future<void>.delayed(pause);
    await pumpEventQueue();
  }

  /// 等到 [condition] 成立；等太久了就当失败。
  Future<void> until(bool Function() condition) async {
    for (var tries = 0; tries < 300 && !condition(); tries++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(condition(), isTrue, reason: '等了两三秒还没等到');
  }

  /// 让窗口以为代理断开又连上了：它会重新拉取代理记下的最近消息。
  Future<void> reconnect() async {
    bridge.events.add(
      const ChatBridgeStatusEvent(ChatBridgeStatus(enabled: true)),
    );
    await settle(pause: const Duration(milliseconds: 50));
    // 断开要如实发出去，哪怕离上次连上还不到就绪兜底的时间。
    expect(state().bridge.upstreamConnected, isFalse);
    expect(state().availability, isNot(ChatAvailability.ready));
    bridge.events.add(
      const ChatBridgeStatusEvent(
        ChatBridgeStatus(
          enabled: true,
          upstreamConnected: true,
          protocolConnected: true,
        ),
      ),
    );
    await settle();
  }

  /// 开一个窗口：实例在跑，代理连着。
  ///
  /// [withStore] 换掉存取的替身；[withImageDir] 为假时图片目录定不下来。
  Future<void> openWindow({
    List<ChatEntry> history = const <ChatEntry>[],
    ChatHistoryStore? withStore,
    bool withImageDir = true,
  }) async {
    final theStore = withStore ?? store;
    await theStore.save(instanceId, history);
    container = ProviderContainer(
      overrides: <Override>[
        runtimeBridgeProvider.overrideWithValue(bridge),
        processConsoleProvider.overrideWith(FakeConsole.new),
        _instanceList.overrideWith((ref) => <Instance>[instance]),
        instancesProvider.overrideWith(
          (ref) async => ref.watch(_instanceList),
        ),
        appSettingsProvider.overrideWith(FakeSettingsNotifier.new),
        chatHistoryStoreProvider.overrideWithValue(theStore),
        chatImageDirectoryProvider.overrideWithValue(
          (id) async => withImageDir
              ? '${root.path}/chat/img/$id'
              : throw StateError('找不到目录'),
        ),
      ],
    );
    addTearDown(container.dispose);
    (container.read(processConsoleProvider.notifier) as FakeConsole)
        .botRunning(instanceId);
    // 和真实的页面一样有人盯着这个 provider。没人听的话，它要等到下一次
    // 被读到才跟着依赖变化重建（Riverpod 的规矩），这里等不到。
    container.listen(chatProvider, (_, __) {});
    // 等实例列表、聊天记录、图片目录都到位，代理的状态也拉回来。
    await settle();
  }

  ChatMessage botReply({
    required int messageId,
    bool local = true,
    String text = '在的',
    List<ChatImage> images = const <ChatImage>[],
  }) =>
      ChatMessage(
        role: ChatRole.bot,
        text: text,
        time: base,
        origin: ChatOrigin.bot,
        images: images,
        messageId: messageId,
        messageLocal: local,
      );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('mofox-chat-state-');
    imageDir = '${root.path}/chat/img/$instanceId';
    Directory(imageDir).createSync(recursive: true);
    store = ChatHistoryStore(root: () async => root);
    bridge = FakeBridge();
    platformCalls = <MethodCall>[];
    pickResult = <String>[];
    pickFailed = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('mofox/platform'),
      (call) async {
        platformCalls.add(call);
        switch (call.method) {
          case 'pickImages':
            return <String, Object?>{
              'names': pickResult,
              'failed': pickFailed,
            };
          case 'saveImageToGallery':
            return <String, Object?>{'location': 'gallery'};
        }
        return null;
      },
    );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('mofox/platform'), null);
    // 窗口被丢掉时才把消息落盘（异步的），等它写完再删目录。
    await settle(pause: const Duration(milliseconds: 300));
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 上刚写过的文件可能还被占着。留在系统临时目录里，不碍事。
    }
  });

  test('Bot 连上之后，把聊天记录里认得出 ID 的消息告诉代理', () async {
    // 代理刚重启过，消息表是空的；Bot 的聊天历史还在，它回过头引用较早的
    // 窗口消息时要答得上来。
    final history = <ChatEntry>[
      ChatEntry(
        id: 'a',
        message: ChatMessage(
          role: ChatRole.owner,
          text: '帮我查一下',
          time: base,
          origin: ChatOrigin.app,
          messageId: -5,
        ),
      ),
      ChatEntry(
        id: 'b',
        message: ChatMessage(
          role: ChatRole.bot,
          text: '看看这个[图片]',
          time: base,
          origin: ChatOrigin.bot,
          images: const <ChatImage>[
            ChatImage(url: 'https://example.com/a.png'),
          ],
          messageId: 777,
          messageLocal: false,
        ),
      ),
      // 这次更新之前的记录没有 ID，交上去也没用。
      ChatEntry(
        id: 'c',
        message: ChatMessage(
          role: ChatRole.owner,
          text: '更早的一条',
          time: base,
          origin: ChatOrigin.app,
        ),
      ),
    ];

    await openWindow(history: history);

    expect(state().imageDir, imageDir);
    final seeded = bridge.seeded.last;
    expect(
      seeded.map((message) => message.messageId),
      <int>[-5, 777],
    );
    expect(seeded[0].text, '帮我查一下');
    expect(seeded[0].images, isEmpty);
    expect(seeded[1].images, hasLength(1));
    expect(seeded[1].messageLocal, isFalse);
    expect(seeded[1].time, base);
    expect(state().imageDir, imageDir);
  });

  test('发消息带上选好的图和引用', () async {
    await openWindow();
    // 代理记着一条 Bot 的回复；窗口重新连上时把它取回来。
    bridge.recent = <ChatMessage>[botReply(messageId: -555)];
    await reconnect();
    expect(state().availability, ChatAvailability.ready);
    expect(
      state().entries.map((entry) => entry.message.text),
      <String>['在的'],
    );

    // 用户选了一张图：原生层把它拷进了图片目录，交回来的是文件名。
    imageFile('a.png').writeAsBytesSync(<int>[1, 2, 3]);
    pickResult = <String>['a.png'];
    expect(await notifier().pickImages(), 0);
    expect(state().draftImages, <String>['a.png']);
    expect(platformCalls.single.method, 'pickImages');
    expect(
      (platformCalls.single.arguments as Map<Object?, Object?>)['dir'],
      imageDir,
    );
    expect(
      (platformCalls.single.arguments as Map<Object?, Object?>)['limit'],
      chatMaxSendImages,
    );

    final quoted = state().entries.single;
    notifier().setReply(quoted);
    expect(state().replyTo?.id, quoted.id);

    await notifier().submit('看看这个');

    final sent = bridge.sent.single;
    expect(sent.text, '看看这个');
    expect(sent.images, <String>['a.png']);
    expect(sent.reply?.messageId, -555);
    expect(sent.reply?.messageLocal, isTrue);
    expect(sent.reply?.text, '在的');
    expect(sent.reply?.hasImage, isFalse);

    // 列表里那条换成了代理记下的：带着图和引用条。
    final mine = state().entries.last;
    expect(mine.sendState, ChatSendState.sent);
    expect(mine.message.role, ChatRole.owner);
    expect(mine.message.text, '看看这个[图片]');
    expect(mine.message.images, const <ChatImage>[ChatImage(name: 'a.png')]);
    expect(mine.message.quote?.text, '在的');
    expect(mine.message.messageId, -777);
    expect(state().entries, hasLength(2));
    // 待发送的图和引用都清掉了。
    expect(state().draftImages, isEmpty);
    expect(state().replyTo, isNull);
  });

  test('消息先从事件流到了、发送结果后到：不留两条', () async {
    await openWindow();
    final echoed = ChatMessage(
      role: ChatRole.owner,
      text: '你好',
      time: base.add(const Duration(minutes: 1)),
      origin: ChatOrigin.app,
      messageId: -9,
    );
    bridge.onSend = (text, images, reply) async {
      bridge.events.add(ChatBridgeMessageEvent(echoed));
      await settle(pause: const Duration(milliseconds: 50));
      return ChatSendResult(ok: true, message: echoed);
    };

    await notifier().send('你好');

    final entries = state().entries;
    expect(entries, hasLength(1));
    expect(entries.single.message.messageId, -9);
    expect(entries.single.sendState, ChatSendState.sent);
  });

  test('代理记下的那条和占位连时间都一样：换成它记下的，不会丢', () async {
    await openWindow();
    // 占位的时间精确到毫秒，代理记的精确到秒，千分之一的概率撞在一起。
    bridge.onSend = (text, images, reply) async {
      final placeholder = state().entries.last.message;
      return ChatSendResult(
        ok: true,
        message: placeholder.withMessageId(-777),
      );
    };

    await notifier().send('你好');

    final entries = state().entries;
    expect(entries, hasLength(1));
    expect(entries.single.sendState, ChatSendState.sent);
    expect(entries.single.message.messageId, -777);
  });

  test('没发出去的带图消息，重发时图片和引用照旧', () async {
    await openWindow();
    imageFile('a.png').writeAsBytesSync(<int>[1]);
    pickResult = <String>['a.png'];
    await notifier().pickImages();
    const quote = ChatQuote(
      role: ChatRole.bot,
      text: '上一句',
      hasImage: false,
      messageId: -3,
    );
    await notifier()
        .send('看看这个', imageNames: const <String>['a.png'], reply: quote);

    // 只失败这一次；重发时代理已经好了。
    bridge.onSend = (_, __, ___) async {
      bridge.onSend = null;
      return const ChatSendResult.failed('图片不见了，或图片服务没有启动');
    };
    await notifier()
        .send('再看看', imageNames: const <String>['a.png'], reply: quote);

    final failed = state().entries.last;
    expect(failed.sendState, ChatSendState.failed);
    expect(failed.message.text, '再看看[图片]');

    await notifier().retry(failed.id);

    final again = bridge.sent.last;
    expect(again.text, '再看看');
    expect(again.images, <String>['a.png']);
    expect(again.reply, quote);
    // 那条失败的从列表里拿掉了，换成重发的。
    expect(
      state().entries.where((entry) => entry.sendState == ChatSendState.failed),
      isEmpty,
    );
    expect(
      state().entries.where((entry) => entry.message.text == '再看看[图片]'),
      hasLength(1),
    );
  });

  test('回复在 QQ 上有了 ID 之后，列表里那条换上新的，重新拉取也不重复', () async {
    final first = botReply(messageId: -1);
    await openWindow();
    bridge.recent = <ChatMessage>[first];
    await reconnect();
    final stored = state().entries.single;
    expect(stored.message.messageId, -1);
    expect(stored.message.messageLocal, isTrue);

    bridge.events.add(const ChatBridgeMessageIdEvent(was: -1, messageId: 777));
    await settle(pause: const Duration(milliseconds: 50));

    final updated = state().entries.single;
    expect(updated.id, stored.id);
    expect(updated.message.messageId, 777);
    expect(updated.message.messageLocal, isFalse);
    expect(updated.message.dedupeKey, stored.message.dedupeKey);

    // 代理那边也换好了；窗口重新连上时再拉一次，不该多出一条。
    bridge.recent = <ChatMessage>[
      botReply(messageId: 777, local: false),
    ];
    await reconnect();

    expect(state().entries, hasLength(1));
    expect(state().entries.single.message.messageId, 777);

    // 存下来的记录里也是新 ID。窗口被丢掉时才落盘，等它写完。
    container.dispose();
    await settle();
    final saved = await store.load(instanceId);
    expect(saved.single.message.messageId, 777);
  });

  test('Bot 重启之后，把窗口里已有的消息重新告诉代理', () async {
    // 代理的消息表只在内存里，Bot 每次重启都是空的。
    await openWindow(
      history: <ChatEntry>[
        ChatEntry(
          id: 'a',
          message: ChatMessage(
            role: ChatRole.owner,
            text: '帮我查一下',
            time: base,
            origin: ChatOrigin.app,
            messageId: -5,
          ),
        ),
      ],
    );
    expect(bridge.seeded.single.single.messageId, -5);

    await notifier().send('谢谢');
    final sentId = state().entries.last.message.messageId;

    // 代理重启过，自己什么都不记得了；窗口把两条都告诉它。
    bridge.recent = const <ChatMessage>[];
    await reconnect();

    expect(bridge.seeded, hasLength(2));
    expect(
      bridge.seeded.last.map((message) => message.messageId),
      <int>[-5, sentId],
    );
    expect(state().entries, hasLength(2));
  });

  test('撤掉待发送的图时把文件删掉', () async {
    await openWindow();
    imageFile('a.png').writeAsBytesSync(<int>[1]);
    imageFile('b.png').writeAsBytesSync(<int>[1]);
    pickResult = <String>['a.png', 'b.png'];
    await notifier().pickImages();

    notifier().removeDraftImage('a.png');
    await settle(pause: const Duration(milliseconds: 50));

    expect(state().draftImages, <String>['b.png']);
    expect(imageFile('a.png').existsSync(), isFalse);
    expect(imageFile('b.png').existsSync(), isTrue);
  });

  test('清除聊天记录时图片目录整个清掉', () async {
    await openWindow(
      history: <ChatEntry>[
        ChatEntry(
          id: 'a',
          message: ChatMessage(
            role: ChatRole.owner,
            text: '看[图片]',
            time: base,
            origin: ChatOrigin.app,
            images: const <ChatImage>[ChatImage(name: 'old.png')],
          ),
        ),
      ],
    );
    imageFile('old.png').writeAsBytesSync(<int>[1]);
    imageFile('draft.png').writeAsBytesSync(<int>[1]);

    await notifier().clearHistory();

    expect(state().entries, isEmpty);
    expect(Directory(imageDir).existsSync(), isFalse);
    expect(await store.load(instanceId), isEmpty);
  });

  test('保存图片走平台通道，给的是图片目录里的路径', () async {
    await openWindow();
    imageFile('a.png').writeAsBytesSync(<int>[1]);

    final result = await notifier().saveImage(const ChatImage(name: 'a.png'));

    expect(result.inGallery, isTrue);
    expect(platformCalls.single.method, 'saveImageToGallery');
    expect(
      (platformCalls.single.arguments as Map<Object?, Object?>)['path'],
      imageFile('a.png').path,
    );
  });

  test('平台层没给结果时如实说没存上', () async {
    await openWindow();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('mofox/platform'), (
      call,
    ) async {
      throw PlatformException(code: 'boom', message: '相册满了');
    });

    final result = await notifier().saveImage(const ChatImage(name: 'a.png'));

    expect(result.error, '相册满了');
  });

  group('头像', () {
    const red = <int>[220, 30, 30];
    const blue = <int>[30, 30, 220];
    const other = 'inst-2';

    /// 照选完图的样子走一遍：原生层把选中的图拷进这个实例的图片目录，交回来
    /// 的是文件名。
    void picked(
      String id,
      List<int> source, {
      String name = 'staged.png',
    }) {
      final dir = '${root.path}/chat/img/$id';
      Directory(dir).createSync(recursive: true);
      File('$dir/$name').writeAsBytesSync(source);
      pickResult = <String>[name];
    }

    /// 解开一张 PNG，给出左上角那个像素的 RGB。
    Future<List<int>> cornerColor(Uint8List png) async {
      final codec = await ui.instantiateImageCodec(png);
      final frame = await codec.getNextFrame();
      final data = (await frame.image.toByteData())!;
      final color = <int>[data.getUint8(0), data.getUint8(1), data.getUint8(2)];
      codec.dispose();
      frame.image.dispose();
      return color;
    }

    File avatarFile(String id) => File('${root.path}/chat/avatar/$id.png');

    test('选中的图做成头像：存下来、界面换上、暂存的原件删掉', () async {
      await openWindow();
      picked(instanceId, buildPng(64, 32, color: (_, __) => red));

      expect(await notifier().changeAvatar(ChatRole.owner), isNull);

      final avatar = state().ownerAvatar!;
      expect(await cornerColor(avatar), red);
      expect(state().botAvatar, isNull);
      expect(await store.loadAvatar(ChatRole.owner, instanceId), avatar);
      expect(avatarFile('owner').existsSync(), isTrue);
      // 原件只是中转用的，做完就删，免得当成没人要的聊天图片多留一阵。
      expect(imageFile('staged.png').existsSync(), isFalse);
      expect(state().avatarBusy, isFalse);
      // 只要一张，放进这个实例的图片目录。
      final call = platformCalls.single;
      expect(call.method, 'pickImages');
      expect((call.arguments as Map<Object?, Object?>)['dir'], imageDir);
      expect((call.arguments as Map<Object?, Object?>)['limit'], 1);

      // Bot 那边一样，只是各存各的。
      picked(instanceId, buildPng(32, 64, color: (_, __) => blue));
      expect(await notifier().changeAvatar(ChatRole.bot), isNull);
      expect(await cornerColor(state().botAvatar!), blue);
      expect(avatarFile(instanceId).existsSync(), isTrue);
      expect(state().ownerAvatar, avatar);
    });

    test('没选就回来：什么都不变', () async {
      await openWindow();
      pickResult = <String>[];

      expect(await notifier().changeAvatar(ChatRole.bot), isNull);

      expect(state().botAvatar, isNull);
      expect(state().avatarBusy, isFalse);
      expect(avatarFile(instanceId).existsSync(), isFalse);
    });

    test('选的图原生层没拷进来：说出规矩，旧头像不动', () async {
      await openWindow();
      picked(instanceId, solidPng(8, 8));
      await notifier().changeAvatar(ChatRole.owner);
      final before = state().ownerAvatar;
      platformCalls.clear();
      // 太大、不是图片、读不出来，原生层都说不出是哪一种。
      pickResult = <String>[];
      pickFailed = 1;

      expect(
        await notifier().changeAvatar(ChatRole.owner),
        '这张图没能用上：只支持 JPG、PNG、GIF、WebP，单张不超过 20 MB',
      );

      expect(state().ownerAvatar, same(before));
      expect(platformCalls.single.method, 'pickImages');
    });

    test('选的图解码不了：说读不出来，旧头像不动，原件照样删掉', () async {
      await openWindow();
      await notifier().changeAvatar(ChatRole.bot);
      final before = state().botAvatar;
      // 是 PNG 的样子，内容却坏了。
      picked(instanceId, <int>[0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 0]);

      expect(
        await notifier().changeAvatar(ChatRole.bot),
        '这张图读不出来，换一张试试',
      );

      expect(state().botAvatar, same(before));
      expect(state().avatarBusy, isFalse);
      expect(imageFile('staged.png').existsSync(), isFalse);
    });

    test('存不上时如实说，界面不换', () async {
      // 存放的地方被一个同名文件挡着，目录建不出来。
      File('${root.path}/blocker').writeAsBytesSync(<int>[1]);
      final blocked = ChatHistoryStore(
        root: () async => Directory('${root.path}/blocker'),
      );
      await openWindow(withStore: blocked);
      picked(instanceId, solidPng(8, 8));

      expect(await notifier().changeAvatar(ChatRole.owner), '头像没存上，再试一次');

      expect(state().ownerAvatar, isNull);
      expect(state().avatarBusy, isFalse);
    });

    test('处理的过程中显示忙，做完清掉', () async {
      final gated = GatedStore(root: () async => root)
        ..gate = Completer<void>();
      await openWindow(withStore: gated);
      picked(instanceId, solidPng(8, 8));

      final change = notifier().changeAvatar(ChatRole.owner);
      await until(() => state().avatarBusy);

      expect(state().ownerAvatar, isNull, reason: '还没做完就先不换');
      gated.gate!.complete();
      expect(await change, isNull);
      expect(state().avatarBusy, isFalse);
      expect(state().ownerAvatar, isNotNull);
    });

    test('处理途中换了实例：Bot 的不算数，主人的照样换上', () async {
      final gated = GatedStore(root: () async => root)
        ..gate = Completer<void>();
      await openWindow(withStore: gated);

      Future<void> switchAway() async {
        container.read(_instanceList.notifier).state = <Instance>[
          instance,
          instanceFor(other),
        ];
        (container.read(processConsoleProvider.notifier) as FakeConsole)
            .botRunning(other);
        await settle();
        expect(state().instanceId, other);
      }

      picked(instanceId, buildPng(8, 8, color: (_, __) => red));
      var change = notifier().changeAvatar(ChatRole.bot);
      await until(() => state().avatarBusy);
      await switchAway();
      gated.gate!.complete();
      expect(await change, isNull);
      expect(state().botAvatar, isNull, reason: '那是上一个实例的头像');
      expect(state().avatarBusy, isFalse);
      // 文件是给上一个实例存的，切回去还在。
      expect(avatarFile(instanceId).existsSync(), isTrue);

      gated.gate = Completer<void>();
      picked(other, solidPng(8, 8, color: blue));
      change = notifier().changeAvatar(ChatRole.owner);
      await until(() => state().avatarBusy);
      gated.gate!.complete();
      expect(await change, isNull);
      expect(await cornerColor(state().ownerAvatar!), blue);

      // 主人的头像不分实例：处理途中切回第一个实例，也照样换上。
      gated.gate = Completer<void>();
      picked(other, buildPng(8, 8, color: (_, __) => red));
      change = notifier().changeAvatar(ChatRole.owner);
      await until(() => state().avatarBusy);
      (container.read(processConsoleProvider.notifier) as FakeConsole)
          .botRunning(instanceId);
      await settle();
      expect(state().instanceId, instanceId);
      gated.gate!.complete();
      expect(await change, isNull);
      expect(await cornerColor(state().ownerAvatar!), red);
    });

    test('恢复默认：文件删掉，界面回到默认；没换过时什么都不做', () async {
      await openWindow();
      picked(instanceId, solidPng(8, 8));
      await notifier().changeAvatar(ChatRole.bot);

      await notifier().resetAvatar(ChatRole.bot);

      expect(state().botAvatar, isNull);
      expect(await store.loadAvatar(ChatRole.bot, instanceId), isNull);
      expect(avatarFile(instanceId).existsSync(), isFalse);

      // 本来就是默认的：不报错。
      await notifier().resetAvatar(ChatRole.bot);
      expect(state().botAvatar, isNull);
    });

    test('重新打开窗口：换过的头像还在', () async {
      await openWindow();
      picked(instanceId, solidPng(8, 8));
      await notifier().changeAvatar(ChatRole.owner);
      picked(instanceId, solidPng(8, 8, color: blue));
      await notifier().changeAvatar(ChatRole.bot);
      final ownerAvatar = state().ownerAvatar;
      final botAvatar = state().botAvatar;

      container.dispose();
      await settle();
      await openWindow();

      expect(state().ownerAvatar, ownerAvatar);
      expect(state().botAvatar, botAvatar);
    });

    test('换实例时 Bot 的头像跟着换，主人的不变', () async {
      await openWindow();
      picked(instanceId, buildPng(8, 8, color: (_, __) => red));
      await notifier().changeAvatar(ChatRole.bot);
      await notifier().changeAvatar(ChatRole.owner);
      final ownerAvatar = state().ownerAvatar;

      container.read(_instanceList.notifier).state = <Instance>[
        instance,
        instanceFor(other),
      ];
      (container.read(processConsoleProvider.notifier) as FakeConsole)
          .botRunning(other);
      await settle();

      expect(state().instanceId, other);
      expect(state().botAvatar, isNull, reason: '新实例还没换过');
      expect(state().ownerAvatar, same(ownerAvatar));

      picked(other, solidPng(8, 8, color: blue));
      await notifier().changeAvatar(ChatRole.bot);
      expect(await cornerColor(state().botAvatar!), blue);

      // 切回去：第一个实例自己的头像还在。
      (container.read(processConsoleProvider.notifier) as FakeConsole)
          .botRunning(instanceId);
      await settle();

      expect(state().instanceId, instanceId);
      expect(await cornerColor(state().botAvatar!), red);
      expect(state().ownerAvatar, same(ownerAvatar));
    });

    test('清除聊天记录不动头像', () async {
      await openWindow();
      picked(instanceId, solidPng(8, 8));
      await notifier().changeAvatar(ChatRole.bot);
      picked(instanceId, solidPng(8, 8));
      await notifier().changeAvatar(ChatRole.owner);

      await notifier().clearHistory();

      expect(state().botAvatar, isNotNull);
      expect(state().ownerAvatar, isNotNull);
      expect(avatarFile(instanceId).existsSync(), isTrue);
      expect(avatarFile('owner').existsSync(), isTrue);
    });

    test('没有图片目录时换不了，也不去打开选图界面', () async {
      await openWindow(withImageDir: false);
      expect(state().canChangeAvatars, isFalse);

      expect(
        await notifier().changeAvatar(ChatRole.owner),
        '聊天窗口还没准备好，稍后再试',
      );

      expect(platformCalls, isEmpty);
    });

    test('头像没换时前后两份状态相等；换了一份内容就不等', () {
      // 是值对象：内容没变就不通知，免得状态轮询让页面反复重建。
      final entries = <ChatEntry>[];
      final avatar = solidPng(4, 4);
      ChatState make(
        Uint8List? owner,
        Uint8List? bot, {
        bool busy = false,
      }) =>
          ChatState(
            instanceId: instanceId,
            title: '小狐',
            entries: entries,
            bridge: const ChatBridgeStatus(enabled: true),
            availability: ChatAvailability.ready,
            noticeDismissed: true,
            ownerAvatar: owner,
            botAvatar: bot,
            avatarBusy: busy,
          );

      expect(make(avatar, null), make(avatar, null));
      // 内容一样、但不是同一份：宁可多通知一次，也不能漏掉真的换了。
      expect(make(avatar, null), isNot(make(Uint8List.fromList(avatar), null)));
      expect(make(avatar, null), isNot(make(null, null)));
      expect(make(avatar, null), isNot(make(avatar, null, busy: true)));
    });
  });
}
