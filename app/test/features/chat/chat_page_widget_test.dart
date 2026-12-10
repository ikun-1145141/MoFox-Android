import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/core/platform/platform_gateway.dart';
import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/features/chat/application/chat_image_cache.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/chat/presentation/chat_page.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_avatar.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_composer.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_image.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_message_list.dart';

import 'chat_test_support.dart';

/// 界面交给状态的东西：发出去的一条。
typedef Submitted = ({String text, List<String> images, ChatQuote? reply});

/// 直接给出页面状态的聊天 provider，不碰进程管理和事件流。
///
/// 页面上会改状态的那几个操作（引用、选图、发送、存图、换头像）也在这儿照
/// 真实的样子改一份状态、记下调用，页面才能接着往下走。
class FakeChat extends ChatNotifier {
  FakeChat(this.entries);

  List<ChatEntry> entries;
  List<String> draftImages = <String>[];
  ChatEntry? replyTo;
  String? imageDir;

  /// 两边换过的头像；没换过时为 null。
  Uint8List? ownerAvatar;
  Uint8List? botAvatar;

  /// 选图之后交给界面的结果。
  List<String> picked = <String>[];
  int pickFailed = 0;
  int pickCalls = 0;
  final List<Submitted> submitted = <Submitted>[];
  final List<ChatImage> saved = <ChatImage>[];
  final List<String> retried = <String>[];

  /// 面板让换头像、恢复默认的记录。
  final List<ChatRole> avatarChanges = <ChatRole>[];
  final List<ChatRole> avatarResets = <ChatRole>[];

  ChatState compose() => ChatState(
        instanceId: 'inst-1',
        title: '小狐',
        entries: entries,
        bridge: const ChatBridgeStatus(
          enabled: true,
          upstreamConnected: true,
          listening: true,
          protocolConnected: true,
          qqOnline: true,
        ),
        availability: ChatAvailability.ready,
        noticeDismissed: true,
        imageDir: imageDir,
        draftImages: draftImages,
        replyTo: replyTo,
        ownerAvatar: ownerAvatar,
        botAvatar: botAvatar,
      );

  @override
  ChatState build() => compose();

  /// 换一份页面状态。
  set current(ChatState value) => state = value;

  ChatState get current => state;

  /// 照真实的样子把一次改动写进页面状态。
  void refresh() => state = compose();

  void _setAvatar(ChatRole role, Uint8List? bytes) {
    if (role == ChatRole.owner) {
      ownerAvatar = bytes;
    } else {
      botAvatar = bytes;
    }
  }

  @override
  Future<String?> changeAvatar(ChatRole role) async {
    avatarChanges.add(role);
    _setAvatar(role, solidPng(16, 16));
    state = compose();
    return null;
  }

  @override
  Future<void> resetAvatar(ChatRole role) async {
    avatarResets.add(role);
    _setAvatar(role, null);
    state = compose();
  }

  @override
  void setReply(ChatEntry? entry) {
    replyTo = entry;
    state = compose();
  }

  @override
  Future<int> pickImages() async {
    pickCalls++;
    final room = chatMaxSendImages - draftImages.length;
    draftImages = <String>[...draftImages, ...picked.take(room)];
    state = compose();
    return pickFailed;
  }

  @override
  void removeDraftImage(String name) {
    draftImages = <String>[
      for (final image in draftImages)
        if (image != name) image,
    ];
    state = compose();
  }

  @override
  Future<void> submit(String text) async {
    final images = draftImages;
    final quote = chatQuoteFor(replyTo?.message);
    submitted.add((text: text, images: images, reply: quote));
    entries = <ChatEntry>[
      ...entries,
      ChatEntry(
        id: 'local-${submitted.length}',
        message: ChatMessage(
          role: ChatRole.owner,
          text: text.trim() + chatImagePlaceholder * images.length,
          time: DateTime(2026, 11, 28, 21),
          origin: ChatOrigin.app,
          images: <ChatImage>[for (final name in images) ChatImage(name: name)],
          quote: quote,
        ),
        sendState: ChatSendState.sending,
      ),
    ];
    draftImages = <String>[];
    replyTo = null;
    state = compose();
  }

  @override
  Future<void> retry(String entryId) async {
    retried.add(entryId);
  }

  @override
  Future<SavedImage> saveImage(ChatImage image) async {
    saved.add(image);
    return const SavedImage(inGallery: true);
  }
}

ChatState _stateWith(List<ChatEntry> entries) => ChatState(
      instanceId: 'inst-1',
      title: '小狐',
      entries: entries,
      bridge: const ChatBridgeStatus(
        enabled: true,
        upstreamConnected: true,
        listening: true,
        protocolConnected: true,
        qqOnline: true,
      ),
      availability: ChatAvailability.ready,
      noticeDismissed: true,
    );

/// 聊天列表的几何行为：消息落在屏幕的什么位置、会不会跟着新消息走。
///
/// 这些都只有把页面真正排出来才能验证。
void main() {
  final base = DateTime(2026, 11, 28, 20);

  ChatEntry entry(
    int index,
    String text, {
    required DateTime time,
    bool owner = false,
    List<ChatImage> images = const <ChatImage>[],
    ChatQuote? quote,
  }) =>
      ChatEntry(
        id: '$index',
        message: ChatMessage(
          role: owner ? ChatRole.owner : ChatRole.bot,
          text: text,
          time: time,
          origin: owner ? ChatOrigin.app : ChatOrigin.bot,
          images: images,
          quote: quote,
        ),
      );

  ChatEntry at(int index, {bool owner = false}) => entry(
        index,
        '消息 $index',
        time: base.add(Duration(minutes: index)),
        owner: owner,
      );

  List<ChatEntry> many(int count) => <ChatEntry>[
        for (var index = 0; index < count; index++)
          at(index, owner: index.isOdd),
      ];

  /// 360 × 800 的手机屏幕。
  Future<void> phone(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Widget listApp({
    required List<ChatEntry> entries,
    required ScrollController controller,
    ValueChanged<String>? onCopy,
    ValueChanged<String>? onRetry,
    ValueChanged<ChatEntry>? onQuote,
    ValueChanged<List<ChatImage>>? onSaveImages,
    List<Override> overrides = const <Override>[],
  }) =>
      ProviderScope(
        overrides: overrides,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: ChatMessageList(
              entries: entries,
              controller: controller,
              botTitle: '小狐',
              onRetry: onRetry ?? (_) {},
              onCopy: onCopy ?? (_) {},
              onQuote: onQuote ?? (_) {},
              onSaveImages: onSaveImages ?? (_) {},
            ),
          ),
        ),
      );

  group('ChatMessageList', () {
    testWidgets('消息比屏幕短时整列贴着底部', (tester) async {
      await phone(tester);
      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        listApp(
          entries: <ChatEntry>[at(0), at(1, owner: true), at(2)],
          controller: controller,
        ),
      );

      final list = tester.getRect(find.byType(ChatMessageList));
      final last = tester.getRect(find.text('消息 2'));
      final first = tester.getRect(find.text('消息 0'));
      // 三条消息都在屏幕里，最后一条紧挨着列表底部，而不是从顶部开始排。
      expect(last.bottom, lessThanOrEqualTo(list.bottom));
      expect(list.bottom - last.bottom, lessThan(40));
      expect(first.top, greaterThan(list.top + 100));
      expect(controller.position.maxScrollExtent, 0);
    });

    testWidgets('消息比屏幕长时只构建看得见的那几条', (tester) async {
      await phone(tester);
      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        listApp(entries: many(400), controller: controller),
      );

      // 从顶部开始：第一条在，最后几条还没构建出来。
      expect(find.text('消息 0'), findsOneWidget);
      expect(find.text('消息 399'), findsNothing);
      expect(controller.position.maxScrollExtent, greaterThan(0));
    });

    testWidgets('长按气泡弹菜单，选了「复制」才交给复制回调', (tester) async {
      await phone(tester);
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final copied = <String>[];

      await tester.pumpWidget(
        listApp(
          entries: <ChatEntry>[at(0), at(1, owner: true)],
          controller: controller,
          onCopy: copied.add,
        ),
      );

      await tester.longPress(find.text('消息 1'));
      await tester.pumpAndSettle();
      // 长按只是弹菜单，还没复制。
      expect(copied, isEmpty);
      expect(find.text('复制'), findsOneWidget);
      expect(find.text('引用'), findsOneWidget);
      expect(find.text('保存图片'), findsNothing, reason: '没有图片就不显示存图');

      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      expect(copied, <String>['消息 1']);
      expect(find.text('复制'), findsNothing);
    });

    testWidgets('把菜单收起来什么都不做', (tester) async {
      await phone(tester);
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final copied = <String>[];
      final quoted = <ChatEntry>[];

      await tester.pumpWidget(
        listApp(
          entries: <ChatEntry>[at(0)],
          controller: controller,
          onCopy: copied.add,
          onQuote: quoted.add,
        ),
      );

      await tester.longPress(find.text('消息 0'));
      await tester.pumpAndSettle();
      // 点菜单外面的空白处，把它收起来。
      await tester.tapAt(const Offset(180, 60));
      await tester.pumpAndSettle();

      expect(copied, isEmpty);
      expect(quoted, isEmpty);
      expect(find.text('引用'), findsNothing);
    });

    testWidgets('长按选了「引用」，把那条消息交给引用回调', (tester) async {
      await phone(tester);
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final quoted = <ChatEntry>[];

      await tester.pumpWidget(
        listApp(
          entries: <ChatEntry>[at(0)],
          controller: controller,
          onQuote: quoted.add,
        ),
      );

      await tester.longPress(find.text('消息 0'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('引用'));
      await tester.pumpAndSettle();

      expect(quoted.single.message.text, '消息 0');
    });

    testWidgets('同一分钟里的消息只在第一条旁边显示时间', (tester) async {
      await phone(tester);
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final sameMinute = <ChatEntry>[
        for (var index = 0; index < 3; index++)
          entry(
            index,
            '消息 $index',
            time: base.add(Duration(seconds: index)),
            owner: index == 1,
          ),
      ];

      await tester.pumpWidget(
        listApp(entries: sameMinute, controller: controller),
      );

      // 时间还在，只是同一分钟的几条不重复标。
      expect(find.text('20:00'), findsOneWidget);
    });

    testWidgets('没发出去的消息，重试的图标紧挨着气泡', (tester) async {
      await phone(tester);
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final retried = <String>[];

      await tester.pumpWidget(
        listApp(
          entries: <ChatEntry>[
            ChatEntry(
              id: 'failed',
              message: ChatMessage(
                role: ChatRole.owner,
                text: '没发出去的一条',
                time: base,
                origin: ChatOrigin.app,
              ),
              sendState: ChatSendState.failed,
            ),
          ],
          controller: controller,
          onRetry: retried.add,
        ),
      );

      // 量的是气泡的边缘：文字两边各有 12 的内边距。
      final bubble = tester.getRect(
        find
            .ancestor(
              of: find.text('没发出去的一条'),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      final icon = tester.getRect(find.byIcon(Icons.error_outline));
      // 图标在气泡左边，中间只隔一条缝，上下和气泡对得齐。
      expect(icon.right, lessThanOrEqualTo(bubble.left));
      expect(bubble.left - icon.right, lessThanOrEqualTo(12));
      expect((icon.center.dy - bubble.center.dy).abs(), lessThanOrEqualTo(4));

      // 看得到的只是个小图标，点得到的范围不小。
      final button = tester.getRect(find.byType(IconButton));
      expect(button.size.width, greaterThanOrEqualTo(40));
      expect(button.size.height, greaterThanOrEqualTo(40));
      await tester.tap(find.byType(IconButton));
      expect(retried, <String>['failed']);
    });

    testWidgets('宽屏上气泡不会被拉成一条长带', (tester) async {
      // 800 × 600 的横屏或平板。
      tester.view.physicalSize = const Size(1600, 1200);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final longText = '字' * 600;

      await tester.pumpWidget(
        listApp(
          entries: <ChatEntry>[entry(0, longText, time: base)],
          controller: controller,
        ),
      );

      // 气泡最宽 560，减去左右各 12 的留白。
      expect(tester.getSize(find.text(longText)).width, lessThanOrEqualTo(536));
    });
  });

  // ── 图片和引用在气泡里的样子 ──
  group('ChatMessageList 的图片和引用', () {
    late String dir;
    late FakeChat chat;

    setUp(() async {
      dir = (await TempImageDir.create()).path;
      chat = FakeChat(const <ChatEntry>[])..imageDir = dir;
    });

    tearDown(() => TempImageDir.dispose(dir));

    /// 排出一张列表。图片要真的读盘、解码，所以整个过程在真实的时间里做。
    Future<void> pumpList(WidgetTester tester, List<ChatEntry> entries) async {
      await phone(tester);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          listApp(
            entries: entries,
            controller: ScrollController(),
            overrides: <Override>[chatProvider.overrideWith(() => chat)],
          ),
        );
        // 等图片读盘、解码。
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });
    }

    /// 这块屏幕上，带文字的气泡里一张图最多这么宽：气泡有左右各 12 的内边距。
    const double widthInBubble = 218;

    testWidgets('图排在文字后面，最宽 220、最高 260', (tester) async {
      await tester.runAsync(() async {
        await TempImageDir.writePng(dir, 'wide.png', 880, 660);
        await TempImageDir.writePng(dir, 'tall.png', 330, 1040);
        await TempImageDir.writePng(dir, 'small.png', 60, 40);
      });
      ChatEntry withImage(int index, String text, String name) => entry(
            index,
            text,
            time: base.add(Duration(minutes: index)),
            images: <ChatImage>[ChatImage(name: name)],
          );

      await pumpList(
        tester,
        <ChatEntry>[
          withImage(0, '宽的[图片]', 'wide.png'),
          withImage(1, '长的[图片]', 'tall.png'),
          withImage(2, '小的[图片]', 'small.png'),
        ],
      );

      final sizes = tester
          .widgetList<ChatThumbnail>(find.byType(ChatThumbnail))
          .map((thumbnail) => tester.getSize(find.byWidget(thumbnail)))
          .toList();
      double ratio(Size size) => size.height / size.width;

      // 4:3 的横图按宽收，比例不变。
      expect(sizes[0].width, widthInBubble);
      expect(ratio(sizes[0]), moreOrLessEquals(0.75, epsilon: 0.01));
      // 特别长的图按高收。
      expect(sizes[1].height, chatImageMaxHeight);
      expect(sizes[1].width, lessThan(90));
      // 本来就小的原样显示。
      expect(sizes[2], const Size(60, 40));
    });

    testWidgets('只有图的消息，图自己带圆角，不占气泡的底色', (tester) async {
      await tester.runAsync(
        () => TempImageDir.writePng(dir, 'only.png', 200, 200),
      );

      await pumpList(
        tester,
        <ChatEntry>[
          entry(
            0,
            '[图片]',
            time: base,
            images: const <ChatImage>[ChatImage(name: 'only.png')],
          ),
        ],
      );

      expect(tester.getSize(find.byType(ChatThumbnail)), const Size(200, 200));
      // 图从气泡的位置开始，外面没有包一层带内边距的气泡。
      final image = tester.getRect(find.byType(ChatThumbnail));
      final list = tester.getRect(find.byType(ChatMessageList));
      expect(
        image.left,
        list.left + AppSpacing.sm + ChatAvatar.defaultSize + AppSpacing.sm,
      );
      // 占位没有变成文字。
      expect(find.text(chatImagePlaceholder), findsNothing);
    });

    testWidgets('没取到的图原样显示成「[图片]」两个字', (tester) async {
      await pumpList(
        tester,
        <ChatEntry>[
          // 占位两个，图只有一个：另一个没取到。
          entry(
            0,
            '[图片][图片]',
            time: base,
            images: const <ChatImage>[
              ChatImage(url: 'https://example.com/a.png'),
            ],
          ),
        ],
      );

      expect(find.text(chatImagePlaceholder), findsOneWidget);
    });

    testWidgets('本机的图不见了，显示一句说明', (tester) async {
      await pumpList(
        tester,
        <ChatEntry>[
          entry(
            0,
            '看[图片]',
            time: base,
            images: const <ChatImage>[ChatImage(name: 'gone.png')],
          ),
        ],
      );

      expect(find.text('图片不在了'), findsOneWidget);
      expect(find.text('看'), findsOneWidget);
    });

    testWidgets('带图的消息，菜单里有「保存图片」；复制的是不带占位的文字', (tester) async {
      const images = <ChatImage>[
        ChatImage(name: 'gone.png'),
        ChatImage(name: 'gone.png'),
      ];
      const onlyImage = <ChatImage>[ChatImage(name: 'gone.png')];
      final copied = <String>[];
      final saved = <List<ChatImage>>[];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          listApp(
            entries: <ChatEntry>[
              entry(0, '看这两张[图片][图片]', time: base, images: images),
              entry(
                1,
                '[图片]',
                time: base.add(const Duration(minutes: 1)),
                images: onlyImage,
              ),
            ],
            controller: ScrollController(),
            onCopy: copied.add,
            onSaveImages: saved.add,
            overrides: <Override>[chatProvider.overrideWith(() => chat)],
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });

      await tester.longPress(find.text('看这两张'));
      await tester.pumpAndSettle();
      expect(find.text('保存 2 张图片'), findsOneWidget);
      await tester.tap(find.text('保存 2 张图片'));
      await tester.pumpAndSettle();
      expect(saved.single, images);
      // 文件不在了也一样能存：交给状态的是消息里的图。

      await tester.longPress(find.text('看这两张'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      expect(copied, <String>['看这两张']);

      // 只有图的消息没有文字可复制。
      await tester.longPress(find.text('图片不在了').last);
      await tester.pumpAndSettle();
      expect(find.text('复制'), findsNothing);
      expect(find.text('保存图片'), findsOneWidget);
    });

    testWidgets('点图打开大图，上面有「保存到相册」', (tester) async {
      await tester.runAsync(
        () => TempImageDir.writePng(dir, 'view.png', 120, 90),
      );

      await pumpList(
        tester,
        <ChatEntry>[
          entry(
            0,
            '[图片]',
            time: base,
            images: const <ChatImage>[ChatImage(name: 'view.png')],
          ),
        ],
      );

      await tester.runAsync(() async {
        await tester.tap(find.byType(ChatThumbnail));
        await tester.pumpAndSettle();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });

      expect(find.byType(ChatImageViewer), findsOneWidget);
      expect(find.byTooltip('保存到相册'), findsOneWidget);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      // 黑底上的标题是白的。主题给顶栏标题定的字色在浅色下是深色，照搬
      // 过来就是一团看不清的深灰。
      final titleContext = tester.element(find.text('图片'));
      expect(
        DefaultTextStyle.of(titleContext).style.color,
        Colors.white,
      );
    });

    testWidgets('远程图下载下来之后显示；下不下来给一个能点的重试', (tester) async {
      const good = 'https://example.com/good.png';
      const bad = 'https://example.com/bad.png';
      final png = solidPng(150, 100);
      var askedBad = 0;
      await phone(tester);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          listApp(
            entries: <ChatEntry>[
              entry(
                0,
                '[图片]',
                time: base,
                images: const <ChatImage>[ChatImage(url: good)],
              ),
              entry(
                1,
                '[图片]',
                time: base.add(const Duration(minutes: 1)),
                images: const <ChatImage>[ChatImage(url: bad)],
              ),
            ],
            controller: ScrollController(),
            overrides: <Override>[
              chatProvider.overrideWith(() => chat),
              chatImageHttpProvider.overrideWithValue((uri) async {
                if (uri.toString() == bad) {
                  askedBad++;
                  return const ChatHttpResponse(
                    status: 404,
                    body: Stream<List<int>>.empty(),
                  );
                }
                return ChatHttpResponse(
                  status: 200,
                  body: Stream<List<int>>.value(png),
                );
              }),
            ],
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });

      // 下好了的那张：文件在图片目录里，名字由地址算出来。
      final cached = Directory(dir)
          .listSync()
          .map((entity) => entity.uri.pathSegments.last)
          .toList();
      expect(cached, <String>['${chatImageCacheStem(good)}.png']);
      final thumbnails =
          tester.widgetList<ChatThumbnail>(find.byType(ChatThumbnail)).toList();
      expect(thumbnails, hasLength(2));
      expect(
        tester.getSize(find.byWidget(thumbnails[0])),
        const Size(150, 100),
      );

      // 下不下来的那张：说明和"怎么办"各占一行，整块能点着重试。
      final retryTile = find
          .ancestor(
            of: find.text('没加载出来'),
            matching: find.byType(GestureDetector),
          )
          .first;
      expect(retryTile, findsOneWidget);
      expect(find.text('点一下重试'), findsOneWidget);
      expect(askedBad, 1);
      await tester.runAsync(() async {
        await tester.tap(retryTile);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });
      expect(askedBad, 2, reason: '点一下重试就再要一次');
    });

    testWidgets('引用了别的消息的回复，气泡上方显示引用条', (tester) async {
      await pumpList(
        tester,
        <ChatEntry>[
          entry(
            0,
            '查到了',
            time: base,
            quote: const ChatQuote(
              role: ChatRole.owner,
              text: '帮我查一下',
              hasImage: false,
            ),
          ),
          entry(
            1,
            '看到了',
            time: base.add(const Duration(minutes: 1)),
            quote: const ChatQuote(
              role: ChatRole.bot,
              text: '看看这个',
              hasImage: true,
            ),
          ),
        ],
      );

      // 引用条上是"谁说的"加一句原文；引用的是带图的消息时标出有图。
      expect(find.text('我'), findsOneWidget);
      expect(find.text('帮我查一下'), findsOneWidget);
      expect(find.text('小狐'), findsOneWidget);
      expect(find.text('看看这个 [图片]'), findsOneWidget);
      // 引用条在气泡里，排在正文上面。
      final quoteBar = tester.getRect(find.text('帮我查一下'));
      final body = tester.getRect(find.text('查到了'));
      expect(quoteBar.bottom, lessThan(body.top));
    });

    testWidgets('只有图的消息带引用条时，引用条自己垫一层气泡的底色', (tester) async {
      await tester.runAsync(
        () => TempImageDir.writePng(dir, 'only.png', 120, 90),
      );
      const ownerQuote = ChatQuote(
        role: ChatRole.owner,
        text: '那张横的发我一遍',
        hasImage: false,
      );
      const botQuote = ChatQuote(
        role: ChatRole.bot,
        text: '好嘞，发你',
        hasImage: false,
      );
      await pumpList(
        tester,
        <ChatEntry>[
          entry(
            0,
            '[图片]',
            time: base,
            images: const <ChatImage>[ChatImage(name: 'only.png')],
          ),
          entry(
            1,
            '[图片]',
            time: base.add(const Duration(minutes: 1)),
            images: const <ChatImage>[ChatImage(name: 'only.png')],
            quote: ownerQuote,
          ),
          entry(
            2,
            '[图片]',
            time: base.add(const Duration(minutes: 2)),
            owner: true,
            images: const <ChatImage>[ChatImage(name: 'only.png')],
            quote: botQuote,
          ),
        ],
      );

      final scheme = Theme.of(tester.element(find.text('好嘞，发你'))).colorScheme;

      /// 往上找最近的一块底色；没有的话为 null。
      Color? colorBehind(Finder finder) {
        final containers = find.ancestor(
          of: finder,
          matching: find.byType(Container),
        );
        for (final container in tester.widgetList<Container>(containers)) {
          final decoration = container.decoration;
          if (decoration is BoxDecoration && decoration.color != null) {
            return decoration.color;
          }
        }
        return null;
      }

      // 引用条垫的是各自气泡的底色，不然它悬在页面底色上，和图不像一体的。
      expect(colorBehind(find.text('那张横的发我一遍')), scheme.surfaceContainerHigh);
      expect(colorBehind(find.text('好嘞，发你')), scheme.secondaryContainer);
      // 图自己照旧不加底色；没有引用条的那张旁边什么都没垫。
      final thumbs = find.byType(ChatThumbnail);
      expect(thumbs, findsNWidgets(3));
      expect(colorBehind(thumbs.at(0)), isNull);
      expect(colorBehind(thumbs.at(1)), isNull);
      expect(colorBehind(thumbs.at(2)), isNull);
    });

    testWidgets('读屏软件听到的是一句话加几张图', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester
          .runAsync(() => TempImageDir.writePng(dir, 'sem.png', 60, 60));

      await pumpList(
        tester,
        <ChatEntry>[
          entry(
            0,
            '看这两张[图片][图片]',
            time: base,
            images: const <ChatImage>[
              ChatImage(name: 'sem.png'),
              ChatImage(name: 'sem.png'),
            ],
          ),
        ],
      );

      expect(find.bySemanticsLabel('Bot：看这两张，2 张图片'), findsOneWidget);
      semantics.dispose();
    });
  });

  group('ChatPage', () {
    late FakeChat chat;

    /// 和真实的页面壳一样：外面还有一层 Scaffold，键盘的空间由它让出来。
    Future<void> openPage(WidgetTester tester, List<ChatEntry> entries) async {
      await phone(tester);
      chat = FakeChat(entries);
      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[chatProvider.overrideWith(() => chat)],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const Scaffold(body: ChatPage()),
          ),
        ),
      );
      // 按需构建的列表要先落到底，再按真实高度修正几次。
      await tester.pumpAndSettle();
    }

    Rect visibleList(WidgetTester tester) =>
        tester.getRect(find.byType(ChatMessageList));

    /// 最新的一条应当完整地出现在列表底部附近。
    void expectAtBottom(WidgetTester tester, String text) {
      final list = visibleList(tester);
      final last = tester.getRect(find.text(text));
      expect(last.bottom, lessThanOrEqualTo(list.bottom));
      expect(list.bottom - last.bottom, lessThan(40));
    }

    ScrollController listController(WidgetTester tester) =>
        tester.widget<ChatMessageList>(find.byType(ChatMessageList)).controller;

    testWidgets('带着长历史打开时落在最新一条上', (tester) async {
      await openPage(tester, many(400));

      expectAtBottom(tester, '消息 399');
      // 最旧的消息没有被构建出来：列表是按需构建的。
      expect(find.text('消息 0'), findsNothing);
      expect(find.textContaining('条新消息'), findsNothing);
    });

    testWidgets('停在底部时，新消息到来继续贴底', (tester) async {
      await openPage(tester, many(400));
      chat.current = _stateWith(many(401));
      await tester.pumpAndSettle();

      expectAtBottom(tester, '消息 400');
      expect(find.textContaining('条新消息'), findsNothing);
    });

    testWidgets('往上翻历史时新消息不拉人，点「回到最新」才回去', (tester) async {
      await openPage(tester, many(400));
      listController(tester).jumpTo(0);
      await tester.pumpAndSettle();
      expect(find.text('消息 0'), findsOneWidget);

      chat.current = _stateWith(many(401));
      await tester.pumpAndSettle();

      // 还停在顶部附近，只提示有一条新的。
      expect(listController(tester).offset, lessThan(200));
      expect(find.text('消息 399'), findsNothing);
      expect(find.text('1 条新消息'), findsOneWidget);

      await tester.tap(find.text('1 条新消息'));
      await tester.pumpAndSettle();

      expectAtBottom(tester, '消息 400');
      expect(find.text('1 条新消息'), findsNothing);
    });

    testWidgets('手指往上翻之后也一样', (tester) async {
      await openPage(tester, many(400));

      await tester.drag(find.byType(ChatMessageList), const Offset(0, 600));
      await tester.pumpAndSettle();

      chat.current = _stateWith(many(401));
      await tester.pumpAndSettle();

      expect(find.text('消息 399'), findsNothing);
      expect(find.text('1 条新消息'), findsOneWidget);

      await tester.tap(find.text('1 条新消息'));
      await tester.pumpAndSettle();

      expectAtBottom(tester, '消息 400');
    });

    testWidgets('攒了几条就提示几条', (tester) async {
      await openPage(tester, many(400));
      listController(tester).jumpTo(0);
      await tester.pumpAndSettle();

      chat.current = _stateWith(many(401));
      await tester.pumpAndSettle();
      chat.current = _stateWith(many(402));
      await tester.pumpAndSettle();
      chat.current = _stateWith(many(403));
      await tester.pumpAndSettle();

      expect(find.text('3 条新消息'), findsOneWidget);
    });

    testWidgets('长按消息，在菜单里选「复制」才复制，并提示一声', (tester) async {
      await openPage(tester, many(400));
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.longPress(find.text('消息 399'));
      await tester.pumpAndSettle();
      expect(copied, isNull, reason: '长按本身不复制');

      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();

      expect(copied, '消息 399');
      expect(find.text('已复制'), findsOneWidget);
      // 提示浮在输入栏上方，不盖住它。
      final toast = tester.getRect(find.text('已复制'));
      final composer = tester.getRect(find.byType(ChatComposer));
      expect(toast.bottom, lessThanOrEqualTo(composer.top));

      // 停一会儿自己消失。
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(find.text('已复制'), findsNothing);
    });

    testWidgets('长按选「引用」，输入栏上方出现回复预览，可以取消', (tester) async {
      await openPage(tester, many(400));

      await tester.longPress(find.text('消息 398'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('引用'));
      await tester.pumpAndSettle();

      expect(chat.replyTo?.message.text, '消息 398');
      expect(find.textContaining('回复 小狐：消息 398'), findsOneWidget);
      expect(find.byTooltip('取消引用'), findsOneWidget);

      await tester.tap(find.byTooltip('取消引用'));
      await tester.pumpAndSettle();

      expect(chat.replyTo, isNull);
      expect(find.textContaining('回复 小狐'), findsNothing);
    });

    testWidgets('键盘弹出把列表压矮后，最新一条仍然看得见', (tester) async {
      await openPage(tester, many(400));
      final before = visibleList(tester).height;

      final resetInsets = tester.view.resetViewInsets;
      addTearDown(resetInsets);
      tester.view.viewInsets = const FakeViewPadding(bottom: 900);
      await tester.pumpAndSettle();

      final list = visibleList(tester);
      expect(list.height, lessThan(before - 250));
      expectAtBottom(tester, '消息 399');
    });

    testWidgets('没有记录时显示空状态，第一条消息到来后出现在底部', (tester) async {
      await openPage(tester, const <ChatEntry>[]);
      expect(find.text('还没有聊天记录'), findsOneWidget);
      expect(find.byType(ChatMessageList), findsNothing);

      chat.current = _stateWith(<ChatEntry>[at(0), at(1, owner: true)]);
      await tester.pumpAndSettle();

      expectAtBottom(tester, '消息 1');
    });
  });

  group('ChatPage 的图片和引用', () {
    late FakeChat chat;
    late String dir;

    setUp(() async {
      dir = (await TempImageDir.create()).path;
    });

    tearDown(() => TempImageDir.dispose(dir));

    /// 打开页面。[withImageDir] 为假时图片目录还没定下来（发不了图）。
    ///
    /// 图片要真的读盘、解码，所以整个过程在真实的时间里做。
    Future<void> openPage(
      WidgetTester tester,
      List<ChatEntry> entries, {
      bool withImageDir = true,
    }) async {
      await phone(tester);
      chat = FakeChat(entries)..imageDir = withImageDir ? dir : null;
      await tester.runAsync(() async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: <Override>[chatProvider.overrideWith(() => chat)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const Scaffold(body: ChatPage()),
            ),
          ),
        );
        // 按需构建的列表要先落到底，再按真实高度修正几次。
        await tester.pumpAndSettle();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
      });
    }

    /// 让界面按新的状态重排，等图片读盘、解码。
    Future<void> refresh(WidgetTester tester) async {
      await tester.runAsync(() async {
        chat.refresh();
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });
    }

    bool sendEnabled(WidgetTester tester) =>
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '发送'))
            .onPressed !=
        null;

    IconButton pickButton(WidgetTester tester) => tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.image_outlined),
        );

    testWidgets('选图的按钮：没有图片目录时不亮；有目录时点了让状态去选图', (tester) async {
      await openPage(tester, const <ChatEntry>[], withImageDir: false);
      expect(pickButton(tester).onPressed, isNull);

      chat.imageDir = dir;
      await refresh(tester);
      expect(pickButton(tester).onPressed, isNotNull);

      chat.picked = <String>['a.png', 'b.png'];
      await tester.runAsync(() async {
        await tester.tap(find.byTooltip('发图片'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
      });
      expect(chat.pickCalls, 1);
      expect(chat.draftImages, <String>['a.png', 'b.png']);
    });

    testWidgets('选好 4 张之后不能再选', (tester) async {
      await openPage(tester, const <ChatEntry>[]);
      chat.draftImages = <String>['a.png', 'b.png', 'c.png', 'd.png'];
      await refresh(tester);

      expect(pickButton(tester).onPressed, isNull);
    });

    testWidgets('选了却没能全加进来时，提示几张没能加入、为什么', (tester) async {
      await openPage(tester, const <ChatEntry>[]);
      chat.pickFailed = 2;

      await tester.runAsync(() async {
        await tester.tap(find.byTooltip('发图片'));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      });

      // 原生层只说几张没加进来，说不出是哪一张、为什么，所以把规矩都写上。
      expect(
        find.text(
          '2 张图片没能加入：一次最多 4 张，单张不超过 20 MB，只支持 JPG、PNG、GIF、WebP',
        ),
        findsOneWidget,
      );
    });

    testWidgets('选了图不写字也能发；发出去时文字、图片、引用一起交给状态', (tester) async {
      await tester.runAsync(
        () => TempImageDir.writePng(dir, 'a.png', 80, 60),
      );
      await openPage(tester, many(400));

      await tester.longPress(find.text('消息 398'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('引用'));
      await tester.pumpAndSettle();
      expect(chat.replyTo?.message.text, '消息 398');

      chat.draftImages = <String>['a.png'];
      await refresh(tester);
      expect(find.byType(ChatThumbnail), findsOneWidget);
      expect(find.textContaining('回复 小狐：消息 398'), findsOneWidget);
      expect(sendEnabled(tester), isTrue, reason: '不写字也能发');

      await tester.runAsync(() async {
        await tester.tap(find.text('发送'));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
      });

      final sent = chat.submitted.single;
      expect(sent.text, '');
      expect(sent.images, <String>['a.png']);
      expect(sent.reply?.text, '消息 398');
      // 发出去之后待发送的图和引用都清掉了，列表里多了一条发送中的。
      expect(chat.draftImages, isEmpty);
      expect(chat.replyTo, isNull);
      expect(chat.entries.last.message.text, '[图片]');
      expect(chat.entries.last.message.quote?.text, '消息 398');
      expect(find.textContaining('回复 小狐'), findsNothing);
      // 待发送的那条没了，列表里那条带着图。
      expect(find.byType(ChatThumbnail), findsOneWidget);
      expect(sendEnabled(tester), isFalse);
    });

    testWidgets('待发送的图能单独撤掉', (tester) async {
      await tester.runAsync(() async {
        await TempImageDir.writePng(dir, 'a.png', 80, 60);
        await TempImageDir.writePng(dir, 'b.png', 80, 60);
      });
      await openPage(tester, const <ChatEntry>[]);
      chat.draftImages = <String>['a.png', 'b.png'];
      await refresh(tester);
      expect(find.byType(ChatThumbnail), findsNWidgets(2));

      await tester.runAsync(() async {
        await tester.tap(find.byIcon(Icons.close).first);
        await tester.pumpAndSettle();
      });

      expect(chat.draftImages, <String>['b.png']);
      expect(find.byType(ChatThumbnail), findsOneWidget);
    });

    testWidgets('长按选「保存图片」，图交给状态去存', (tester) async {
      await tester.runAsync(
        () => TempImageDir.writePng(dir, 'save.png', 80, 60),
      );
      await openPage(
        tester,
        <ChatEntry>[
          ChatEntry(
            id: 'img',
            message: ChatMessage(
              role: ChatRole.bot,
              text: '[图片]',
              time: base,
              origin: ChatOrigin.bot,
              images: const <ChatImage>[ChatImage(name: 'save.png')],
            ),
          ),
        ],
      );

      await tester.longPress(find.byType(ChatThumbnail));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存图片'));
      await tester.runAsync(() async {
        await tester.pumpAndSettle();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });

      expect(chat.saved.single.name, 'save.png');
      expect(find.text('已保存到相册'), findsOneWidget);
    });
  });

  group('ChatPage 的头像', () {
    late FakeChat chat;

    /// 两条消息：Bot 一条、主人一条。头像要真的解码，所以放在真实的时间里排。
    Future<void> openPage(
      WidgetTester tester, {
      bool withImageDir = true,
    }) async {
      await phone(tester);
      chat = FakeChat(<ChatEntry>[at(0), at(1, owner: true)])
        ..imageDir = withImageDir ? '/chat/img/inst-1' : null;
      await tester.runAsync(() async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: <Override>[chatProvider.overrideWith(() => chat)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const Scaffold(body: ChatPage()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
      });
    }

    /// 等图片解码、换上。
    Future<void> settleImages(WidgetTester tester) async {
      await tester.runAsync(() async {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });
    }

    // Scaffold 里消息列表排在顶栏前面，所以不能按序号数头像，按它在哪儿找。
    final inAppBar = find.descendant(
      of: find.byType(AppBar),
      matching: find.byType(ChatAvatar),
    );
    // 消息列表里的头像：Bot 那条一个，主人那条一个。
    final inList = find.descendant(
      of: find.byType(ChatMessageList),
      matching: find.byType(ChatAvatar),
    );

    /// 这个头像显示的图片；显示默认的字时为 null。
    Uint8List? avatarBytes(WidgetTester tester, Finder avatar) {
      final finder = find.descendant(of: avatar, matching: find.byType(Image));
      if (finder.evaluate().isEmpty) return null;
      return (tester.widget<Image>(finder).image as MemoryImage).bytes;
    }

    /// 带着这段字的按钮。选图的那个是 FilledButton 的子类，按祖先找。
    ButtonStyleButton? buttonWith(WidgetTester tester, String text) {
      final found = find
          .ancestor(
            of: find.text(text),
            matching: find.bySubtype<ButtonStyleButton>(),
          )
          .evaluate();
      return found.isEmpty ? null : found.first.widget as ButtonStyleButton;
    }

    /// 把面板收起来。
    Future<void> closeSheet(WidgetTester tester) async {
      await tester.tapAt(const Offset(180, 60));
      await tester.runAsync(() async {
        await tester.pumpAndSettle();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
      });
    }

    testWidgets('没换过时显示默认的字', (tester) async {
      await openPage(tester);

      expect(inAppBar, findsOneWidget);
      expect(inList, findsNWidgets(2));
      expect(find.byType(Image), findsNothing);
      // 顶栏和 Bot 的消息是昵称的第一个字，主人的是「我」。
      expect(find.text('小'), findsNWidgets(2));
      expect(find.text('我'), findsOneWidget);
    });

    testWidgets('换了头像：顶栏和消息行显示图片', (tester) async {
      await openPage(tester);
      final botAvatar = solidPng(16, 16);
      final ownerAvatar = solidPng(16, 16, color: const <int>[0, 0, 255]);
      chat
        ..botAvatar = botAvatar
        ..ownerAvatar = ownerAvatar
        ..refresh();
      await settleImages(tester);

      expect(avatarBytes(tester, inAppBar), botAvatar, reason: '顶栏');
      expect(avatarBytes(tester, inList.at(0)), botAvatar, reason: 'Bot 的消息');
      expect(avatarBytes(tester, inList.at(1)), ownerAvatar, reason: '主人的消息');
      expect(find.text('小'), findsNothing);
      expect(find.text('我'), findsNothing);
    });

    testWidgets('点顶栏的头像弹出 Bot 的面板，点消息旁边的弹出对应那一边的', (tester) async {
      await openPage(tester);
      expect(inList, findsNWidgets(2));

      await tester.tap(inAppBar);
      await tester.pumpAndSettle();
      expect(find.text('Bot 的头像'), findsOneWidget);
      await closeSheet(tester);
      expect(find.text('Bot 的头像'), findsNothing);

      await tester.tap(inList.at(1));
      await tester.pumpAndSettle();
      expect(find.text('我的头像'), findsOneWidget);
      await closeSheet(tester);

      await tester.tap(inList.at(0));
      await tester.pumpAndSettle();
      expect(find.text('Bot 的头像'), findsOneWidget);
    });

    testWidgets('在面板里选了图：顶栏和消息行当场换成新的', (tester) async {
      await openPage(tester);
      await tester.tap(inAppBar);
      await tester.pumpAndSettle();

      await tester.runAsync(() async {
        await tester.tap(find.text('从相册选一张'));
        await tester.pumpAndSettle();
      });
      expect(chat.avatarChanges, <ChatRole>[ChatRole.bot]);
      await closeSheet(tester);

      expect(avatarBytes(tester, inAppBar), chat.botAvatar, reason: '顶栏');
      expect(
        avatarBytes(tester, inList.at(0)),
        chat.botAvatar,
        reason: 'Bot 的消息',
      );
      expect(avatarBytes(tester, inList.at(1)), isNull, reason: '主人的没换');
      expect(find.text('我'), findsOneWidget);
    });

    testWidgets('顶栏的头像是自己的读屏节点，不和名字并在一起', (tester) async {
      await openPage(tester);
      final semantics = tester.ensureSemantics();
      await tester.pump();

      expect(tester.getSemantics(inAppBar).label, 'Bot 的头像，点按更换');
      // 名字和状态照旧念成一条，不带「点按更换」：不然读屏软件听上去，
      // 点名字也是换头像。
      final title = tester.getSemantics(find.text('小狐')).label;
      expect(title, isNot(contains('头像')));
      expect(title, contains('小狐'));
      semantics.dispose();
    });

    testWidgets('没有图片目录时，顶栏的头像点了没反应；消息旁边的还能打开面板，但选不了', (tester) async {
      await openPage(tester, withImageDir: false);

      await tester.tap(inAppBar);
      await tester.pumpAndSettle();
      expect(find.text('Bot 的头像'), findsNothing);

      await tester.tap(inList.at(1));
      await tester.pumpAndSettle();

      expect(find.text('我的头像'), findsOneWidget);
      expect(find.text('聊天窗口还没准备好，稍后再试'), findsOneWidget);
      expect(buttonWith(tester, '从相册选一张')!.onPressed, isNull);
    });
  });
}
