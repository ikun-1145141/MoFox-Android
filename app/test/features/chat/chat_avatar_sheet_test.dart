import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_avatar.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_avatar_sheet.dart';

import 'chat_test_support.dart';

/// 聊天状态的替身：面板从它那里拿现在的头像，换不换由它来做。
class _FakeChat extends ChatNotifier {
  Uint8List? ownerAvatar;
  Uint8List? botAvatar;
  bool busy = false;
  String? imageDir = '/chat/img/inst-1';

  final List<ChatRole> changed = <ChatRole>[];
  final List<ChatRole> reset = <ChatRole>[];

  /// 换头像时抛的异常；不给的话正常返回。
  Exception Function()? thrower;

  /// 换头像没能换上的原因；不给的话表示换上了。
  String? error;

  @override
  ChatState build() => ChatState(
        instanceId: 'inst-1',
        title: '小狐',
        entries: const <ChatEntry>[],
        bridge: const ChatBridgeStatus(enabled: true, upstreamConnected: true),
        availability: ChatAvailability.ready,
        noticeDismissed: true,
        imageDir: imageDir,
        ownerAvatar: ownerAvatar,
        botAvatar: botAvatar,
        avatarBusy: busy,
      );

  void refresh() => state = build();

  void _set(ChatRole role, Uint8List? bytes) {
    if (role == ChatRole.owner) {
      ownerAvatar = bytes;
    } else {
      botAvatar = bytes;
    }
  }

  @override
  Future<String?> changeAvatar(ChatRole role) async {
    changed.add(role);
    final thrower = this.thrower;
    if (thrower != null) throw thrower();
    if (error == null) _set(role, solidPng(16, 16));
    refresh();
    return error;
  }

  @override
  Future<void> resetAvatar(ChatRole role) async {
    reset.add(role);
    _set(role, null);
    refresh();
  }
}

/// 点头像弹出来的面板：换一张、恢复默认、出了事怎么说。
void main() {
  const description = '只在这个聊天窗口里显示，不会改 QQ 上的头像。';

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

  /// 面板现在显示的是哪一边。
  Set<ChatRole> shown(WidgetTester tester) => tester
      .widget<SegmentedButton<ChatRole>>(
        find.byType(SegmentedButton<ChatRole>),
      )
      .selected;

  /// 面板上切换两头的那一排，处理的时候不能切。
  ValueChanged<Set<ChatRole>>? switcher(WidgetTester tester) => tester
      .widget<SegmentedButton<ChatRole>>(
        find.byType(SegmentedButton<ChatRole>),
      )
      .onSelectionChanged;

  /// 让图片解码完。
  Future<void> decode(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
  }

  Future<_FakeChat> openSheet(
    WidgetTester tester,
    ChatRole role, {
    _FakeChat? chat,
  }) async {
    final theChat = chat ?? _FakeChat();
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[chatProvider.overrideWith(() => theChat)],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () =>
                    unawaited(showChatAvatarSheet(context, role: role)),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    return theChat;
  }

  testWidgets('Bot 的头像面板：没换过时是「从相册选一张」，没有「恢复默认」', (tester) async {
    await openSheet(tester, ChatRole.bot);

    expect(shown(tester), <ChatRole>{ChatRole.bot});
    expect(find.text('Bot 的头像'), findsOneWidget);
    expect(find.text('我的头像'), findsOneWidget, reason: '能切到另一边');
    expect(find.text(description), findsOneWidget);
    expect(buttonWith(tester, '从相册选一张')!.onPressed, isNotNull);
    expect(find.text('换一张'), findsNothing);
    expect(find.text('恢复默认'), findsNothing);
    // 大预览是默认的字。
    expect(tester.getSize(find.byType(ChatAvatar)), const Size(96, 96));
    expect(find.text('小'), findsOneWidget);
    expect(find.text('聊天窗口还没准备好，稍后再试'), findsNothing);
    expect(find.text('正在处理…'), findsNothing);
  });

  testWidgets('我的头像面板：标题和预览都是主人这边的', (tester) async {
    await openSheet(tester, ChatRole.owner);

    expect(shown(tester), <ChatRole>{ChatRole.owner});
    expect(find.text('我的头像'), findsOneWidget);
    expect(find.text('我'), findsOneWidget);
  });

  testWidgets('在面板里切到另一边：预览和按钮跟着换，换的是切过去的那一边', (tester) async {
    // 一条消息都没有时，主人的头像在消息旁边点不到，只能从 Bot 的面板切过去。
    final chat = _FakeChat()..botAvatar = solidPng(16, 16);
    await openSheet(tester, ChatRole.bot, chat: chat);

    await tester.tap(find.text('我的头像'));
    await tester.pumpAndSettle();

    expect(shown(tester), <ChatRole>{ChatRole.owner});
    expect(find.text('我'), findsOneWidget, reason: '主人还没换过');
    expect(buttonWith(tester, '从相册选一张'), isNotNull);
    expect(find.text('恢复默认'), findsNothing);

    await tester.runAsync(() async {
      await tester.tap(find.text('从相册选一张'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
    });

    expect(chat.changed, <ChatRole>[ChatRole.owner]);
    expect(chat.ownerAvatar, isNotNull);
    expect(chat.botAvatar, isNotNull, reason: 'Bot 的没动');
    expect(buttonWith(tester, '换一张'), isNotNull);
    expect(buttonWith(tester, '恢复默认'), isNotNull);
  });

  testWidgets('切到哪边，恢复的就是哪边的', (tester) async {
    final chat = _FakeChat()
      ..ownerAvatar = solidPng(16, 16)
      ..botAvatar = solidPng(16, 16);
    await openSheet(tester, ChatRole.bot, chat: chat);

    await tester.tap(find.text('我的头像'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复默认'));
    await tester.pumpAndSettle();

    expect(chat.reset, <ChatRole>[ChatRole.owner]);
    expect(chat.ownerAvatar, isNull);
    expect(chat.botAvatar, isNotNull);
  });

  testWidgets('没换上的原因不带到另一边', (tester) async {
    final chat = _FakeChat()..error = '这张图读不出来，换一张试试';
    await openSheet(tester, ChatRole.bot, chat: chat);
    await tester.tap(find.text('从相册选一张'));
    await tester.pumpAndSettle();
    expect(find.text('这张图读不出来，换一张试试'), findsOneWidget);

    await tester.tap(find.text('我的头像'));
    await tester.pumpAndSettle();

    expect(find.text('这张图读不出来，换一张试试'), findsNothing);
  });

  testWidgets('大预览不让读屏软件再念一遍：是哪一边由切换那一排说', (tester) async {
    await openSheet(tester, ChatRole.bot);

    expect(
      find.descendant(
        of: find.byType(ExcludeSemantics),
        matching: find.byType(ChatAvatar),
      ),
      findsOneWidget,
    );
  });

  testWidgets('换过之后：按钮变成「换一张」，多了「恢复默认」，预览是图片', (tester) async {
    final chat = _FakeChat()..botAvatar = solidPng(16, 16);
    await openSheet(tester, ChatRole.bot, chat: chat);
    await decode(tester);

    expect(buttonWith(tester, '换一张')!.onPressed, isNotNull);
    expect(find.text('从相册选一张'), findsNothing);
    expect(buttonWith(tester, '恢复默认')!.onPressed, isNotNull);
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('小'), findsNothing);
  });

  testWidgets('点了选图交给状态去换；换完面板不关，预览当场换成新的', (tester) async {
    final chat = await openSheet(tester, ChatRole.bot);

    await tester.runAsync(() async {
      await tester.tap(find.text('从相册选一张'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
    });

    expect(chat.changed, <ChatRole>[ChatRole.bot]);
    expect(find.text('Bot 的头像'), findsOneWidget, reason: '面板不关');
    expect(find.text('换一张'), findsOneWidget);
    expect(find.text('恢复默认'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('小'), findsNothing);
  });

  testWidgets('没换上时在面板里说原因（红色），原来的头像不变', (tester) async {
    final chat = _FakeChat()
      ..botAvatar = solidPng(8, 8)
      ..error = '这张图读不出来，换一张试试';
    await openSheet(tester, ChatRole.bot, chat: chat);

    await tester.tap(find.text('换一张'));
    await tester.pumpAndSettle();

    final reason = find.text('这张图读不出来，换一张试试');
    expect(reason, findsOneWidget);
    expect(
      tester.widget<Text>(reason).style?.color,
      Theme.of(tester.element(reason)).colorScheme.error,
    );
    // 读屏软件会念出来的那句。
    final semantics = tester.ensureSemantics();
    await tester.pump();
    expect(
      tester
          .getSemantics(reason)
          .getSemanticsData()
          .flagsCollection
          .isLiveRegion,
      isTrue,
    );
    expect(buttonWith(tester, '换一张'), isNotNull, reason: '还是换过的头像');
    semantics.dispose();
  });

  testWidgets('选图界面打不开时如实说', (tester) async {
    final chat = _FakeChat()
      ..thrower = () => PlatformException(
            code: 'NO_IMAGE_PICKER',
            message: '没有能选图的应用',
          );
    await openSheet(tester, ChatRole.owner, chat: chat);

    await tester.tap(find.text('从相册选一张'));
    await tester.pumpAndSettle();

    expect(find.text('打不开选图界面：没有能选图的应用'), findsOneWidget);
    expect(find.text('我的头像'), findsOneWidget, reason: '面板不关');
  });

  testWidgets('状态那边抛了别的错：说没换上，面板不崩', (tester) async {
    final chat = _FakeChat()..thrower = () => Exception('boom');
    await openSheet(tester, ChatRole.bot, chat: chat);

    await tester.tap(find.text('从相册选一张'));
    await tester.pumpAndSettle();

    expect(find.text('没换上，再试一次'), findsOneWidget);
    expect(find.text('Bot 的头像'), findsOneWidget);
  });

  testWidgets('正在处理时说一声，两个按钮先不能点', (tester) async {
    final chat = await openSheet(tester, ChatRole.bot);
    chat
      ..botAvatar = solidPng(8, 8)
      ..busy = true
      ..refresh();
    // 右下角的转圈一直在动，不能等它停下来。
    await tester.pump();

    expect(find.text('正在处理…'), findsOneWidget);
    expect(buttonWith(tester, '换一张')!.onPressed, isNull);
    expect(buttonWith(tester, '恢复默认')!.onPressed, isNull);
    expect(switcher(tester), isNull, reason: '忙不忙是两边共用的一个标记');
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });

  testWidgets('没在处理的时候能切', (tester) async {
    await openSheet(tester, ChatRole.owner);

    expect(switcher(tester), isNotNull);
    expect(shown(tester), <ChatRole>{ChatRole.owner});
  });

  testWidgets('没有图片目录时按钮不亮，并说明为什么', (tester) async {
    final chat = _FakeChat()..imageDir = null;
    await openSheet(tester, ChatRole.bot, chat: chat);

    expect(buttonWith(tester, '从相册选一张')!.onPressed, isNull);
    expect(find.text('聊天窗口还没准备好，稍后再试'), findsOneWidget);
  });

  testWidgets('点「恢复默认」交给状态，预览回到默认的字', (tester) async {
    final chat = _FakeChat()..ownerAvatar = solidPng(16, 16);
    await openSheet(tester, ChatRole.owner, chat: chat);
    expect(find.byType(Image), findsOneWidget);

    await tester.tap(find.text('恢复默认'));
    await tester.pumpAndSettle();

    expect(chat.reset, <ChatRole>[ChatRole.owner]);
    expect(find.text('恢复默认'), findsNothing);
    expect(find.text('从相册选一张'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    expect(find.text('我'), findsOneWidget);
    expect(find.text('我的头像'), findsOneWidget);
  });
}
