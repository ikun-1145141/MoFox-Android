import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_composer.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_image.dart';

import 'chat_test_support.dart';

/// 聊天状态的替身：输入栏里的缩略图要从它那里拿图片目录。
class _FakeChat extends ChatNotifier {
  _FakeChat(this.imageDir);

  final String? imageDir;

  @override
  ChatState build() => ChatState(
        instanceId: 'inst-1',
        title: '小狐',
        entries: const <ChatEntry>[],
        bridge: const ChatBridgeStatus(enabled: true, upstreamConnected: true),
        availability: ChatAvailability.ready,
        noticeDismissed: true,
        imageDir: imageDir,
      );
}

/// 输入栏：什么时候能发，发了之后发生什么。
void main() {
  late List<String> sent;

  /// 页面收到「发出去了」的次数。
  late int notified;

  Future<void> open(
    WidgetTester tester,
    ChatAvailability availability, {
    List<String> draftImages = const <String>[],
    String? imageDir,
    bool canPickImages = true,
    ChatQuote? replyQuote,
    String botTitle = '小狐',
    VoidCallback? onPickImage,
    ValueChanged<String>? onRemoveDraftImage,
    VoidCallback? onCancelReply,
  }) async {
    sent = <String>[];
    notified = 0;
    // 缩略图要从聊天状态里拿图片目录、看图片下载的状态。
    // 每次都换一棵新的树：上一个输入栏里推开的大图页不会留到下一次。
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: <Override>[
          chatProvider.overrideWith(() => _FakeChat(imageDir)),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: ChatComposer(
              availability: availability,
              onSend: sent.add,
              onSent: () => notified++,
              draftImages: draftImages,
              imageDir: imageDir,
              canPickImages: canPickImages,
              replyQuote: replyQuote,
              botTitle: botTitle,
              onPickImage: onPickImage,
              onRemoveDraftImage: onRemoveDraftImage,
              onCancelReply: onCancelReply,
            ),
          ),
        ),
      ),
    );
  }

  bool sendEnabled(WidgetTester tester) =>
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '发送'))
          .onPressed !=
      null;

  testWidgets('打字之后才能点发送；发出去后输入框清空', (tester) async {
    await open(tester, ChatAvailability.ready);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
    expect(find.text('发消息…'), findsOneWidget);
    expect(sendEnabled(tester), isFalse);

    await tester.enterText(find.byType(TextField), '你好呀');
    await tester.pump();
    expect(sendEnabled(tester), isTrue);

    await tester.tap(find.text('发送'));
    await tester.pump();

    expect(sent, <String>['你好呀']);
    expect(notified, 1);
    expect(find.text('你好呀'), findsNothing);
    expect(sendEnabled(tester), isFalse);
  });

  testWidgets('只有空格的内容发不出去', (tester) async {
    await open(tester, ChatAvailability.ready);
    await tester.enterText(find.byType(TextField), '   ');
    await tester.pump();
    expect(sendEnabled(tester), isFalse);

    // 键盘上的发送键也绕不过去。
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pump();
    expect(sent, isEmpty);
    expect(notified, 0);
  });

  testWidgets('键盘上的回车就是发送', (tester) async {
    await open(tester, ChatAvailability.ready);
    await tester.enterText(find.byType(TextField), '在吗');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pump();

    expect(sent, <String>['在吗']);
    expect(notified, 1);
  });

  testWidgets('不能聊天时输入框是灰的，里面写着原因', (tester) async {
    await open(tester, ChatAvailability.stopped);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
    expect(find.text('Bot 未运行'), findsOneWidget);
    expect(find.text('发消息…'), findsNothing);
    expect(sendEnabled(tester), isFalse);
  });

  test('每种不能聊天的原因都有一句话', () {
    for (final availability in ChatAvailability.values) {
      expect(ChatComposer.disabledHintFor(availability), isNotEmpty);
    }
    expect(ChatComposer.disabledHintFor(ChatAvailability.ready), '发消息…');
    expect(
      ChatComposer.disabledHintFor(ChatAvailability.needsRestart),
      '重启 Bot 后才能聊天',
    );
    expect(
      ChatComposer.disabledHintFor(ChatAvailability.noOwner),
      '未配置主人 QQ',
    );
  });

  group('选图和引用', () {
    late String dir;

    setUp(() async {
      dir = (await TempImageDir.create()).path;
    });

    tearDown(() => TempImageDir.dispose(dir));

    IconButton pickButton(WidgetTester tester) => tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.image_outlined),
        );

    /// 带着待发送的图片排出输入栏。缩略图要真的读盘、解码，所以等图
    /// 的那一段在真实的时间里做。
    Future<void> openWithImages(
      WidgetTester tester,
      List<String> names, {
      bool withDir = true,
      ValueChanged<String>? onRemove,
    }) async {
      await tester.runAsync(() async {
        for (final name in names) {
          await TempImageDir.writePng(dir, name, 80, 60);
        }
      });
      await open(
        tester,
        ChatAvailability.ready,
        draftImages: names,
        imageDir: withDir ? dir : null,
        onRemoveDraftImage: onRemove,
      );
      await tester.runAsync(() async {
        // 等缩略图读盘、解码。
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });
    }

    testWidgets('选图的按钮：能聊天、有图片目录、还没选满才亮', (tester) async {
      var picks = 0;
      await open(
        tester,
        ChatAvailability.ready,
        imageDir: dir,
        onPickImage: () => picks++,
      );
      expect(pickButton(tester).onPressed, isNotNull);

      await tester.tap(find.byTooltip('发图片'));
      await tester.pump();
      expect(picks, 1);

      // 选满了。
      await open(
        tester,
        ChatAvailability.ready,
        imageDir: dir,
        canPickImages: false,
        onPickImage: () => picks++,
      );
      expect(pickButton(tester).onPressed, isNull);

      // 没有图片目录：发不出图。
      await open(
        tester,
        ChatAvailability.ready,
        onPickImage: () => picks++,
      );
      expect(pickButton(tester).onPressed, isNull);

      // 不能聊天的时候选了也发不出去。
      await open(
        tester,
        ChatAvailability.starting,
        imageDir: dir,
        onPickImage: () => picks++,
      );
      expect(pickButton(tester).onPressed, isNull);
      expect(picks, 1);
    });

    testWidgets('只选了图不写字也能发', (tester) async {
      await openWithImages(tester, <String>['a.png']);
      expect(find.text('给图片配一句话…'), findsOneWidget);
      expect(find.text('发消息…'), findsNothing);
      expect(sendEnabled(tester), isTrue);

      await tester.tap(find.text('发送'));
      await tester.pump();

      expect(sent, <String>['']);
      expect(notified, 1);
      // 选好的图交给页面了：输入栏自己不记它们，发完还亮着，等页面把图清掉。
      expect(sendEnabled(tester), isTrue);
    });

    testWidgets('点待发送的缩略图打开大图；没有图片目录时点不开', (tester) async {
      await openWithImages(tester, <String>['a.png']);
      await tester.runAsync(() async {
        await tester.tap(find.byType(ChatThumbnail));
        await tester.pumpAndSettle();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pump();
      });
      expect(find.byType(ChatImageViewer), findsOneWidget);
      expect(find.byTooltip('保存到相册'), findsOneWidget);

      await openWithImages(tester, <String>['a.png'], withDir: false);
      await tester.runAsync(() async {
        await tester.tap(find.byType(ChatThumbnail));
        await tester.pumpAndSettle();
      });
      expect(find.byType(ChatImageViewer), findsNothing);
    });

    testWidgets('缩略图右上角的撤掉按钮认得出是哪一张', (tester) async {
      final removed = <String>[];
      await openWithImages(
        tester,
        <String>['a.png', 'b.png'],
        onRemove: removed.add,
      );
      expect(find.byType(ChatThumbnail), findsNWidgets(2));

      await tester.tap(find.byIcon(Icons.close).last);
      await tester.pump();

      expect(removed, <String>['b.png']);
    });

    testWidgets('引用预览写着回复谁、引用了什么', (tester) async {
      await open(tester, ChatAvailability.ready);
      expect(find.textContaining('回复'), findsNothing);

      await open(
        tester,
        ChatAvailability.ready,
        replyQuote: const ChatQuote(
          role: ChatRole.bot,
          text: '看看这个',
          hasImage: true,
        ),
      );
      expect(find.textContaining('回复 小狐：看看这个 [图片]'), findsOneWidget);

      // 引用自己的话，说「我」。
      await open(
        tester,
        ChatAvailability.ready,
        replyQuote: const ChatQuote(
          role: ChatRole.owner,
          text: '帮我查一下',
          hasImage: false,
        ),
      );
      expect(find.textContaining('回复 我：帮我查一下'), findsOneWidget);

      // 只有图的话只写占位。
      await open(
        tester,
        ChatAvailability.ready,
        replyQuote:
            const ChatQuote(role: ChatRole.bot, text: '', hasImage: true),
      );
      expect(find.textContaining('回复 小狐：[图片]'), findsOneWidget);

      // 不知道 Bot 叫什么，就叫 Bot。
      await open(
        tester,
        ChatAvailability.ready,
        botTitle: '',
        replyQuote:
            const ChatQuote(role: ChatRole.bot, text: '在的', hasImage: false),
      );
      expect(find.textContaining('回复 Bot：在的'), findsOneWidget);
    });

    testWidgets('引用很长时只占两行', (tester) async {
      await open(
        tester,
        ChatAvailability.ready,
        replyQuote: ChatQuote(
          role: ChatRole.bot,
          text: List<String>.generate(40, (index) => '第 $index 句').join(),
          hasImage: false,
        ),
      );

      // 多出来的用省略号收掉，不会撑出输入栏，也不会报溢出。
      expect(find.textContaining('回复 小狐：第 0 句第 1 句'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('引用预览上的叉是取消引用', (tester) async {
      var cancels = 0;
      await open(
        tester,
        ChatAvailability.ready,
        replyQuote:
            const ChatQuote(role: ChatRole.bot, text: '在的', hasImage: false),
        onCancelReply: () => cancels++,
      );

      await tester.tap(find.byTooltip('取消引用'));
      await tester.pump();

      expect(cancels, 1);
    });

    testWidgets('只引用、不写字也不带图，发不出去', (tester) async {
      await open(
        tester,
        ChatAvailability.ready,
        replyQuote:
            const ChatQuote(role: ChatRole.bot, text: '上一句', hasImage: false),
      );
      expect(sendEnabled(tester), isFalse);

      // 键盘上的发送键也绕不过去。
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(sent, isEmpty);

      await tester.enterText(find.byType(TextField), '好的');
      await tester.pump();
      expect(sendEnabled(tester), isTrue);
    });
  });
}
