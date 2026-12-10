import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/chat/presentation/chat_info.dart';

/// 聊天状态的替身：确认框从它那里拿实例的名字，点了「清除」由它来删。
class _FakeChat extends ChatNotifier {
  _FakeChat(this.title);

  final String title;

  /// 「清除」被点了几次。
  int cleared = 0;

  @override
  ChatState build() => ChatState(
        instanceId: 'inst-1',
        title: title,
        entries: const <ChatEntry>[],
        bridge: const ChatBridgeStatus(enabled: true, upstreamConnected: true),
        availability: ChatAvailability.ready,
        noticeDismissed: true,
      );

  @override
  Future<void> clearHistory() async {
    cleared++;
  }
}

/// 聊天的两个对话框：清除记录前的确认、关于聊天窗口的说明。
///
/// 前者删东西，说了删什么就得删什么；后者是用户判断「这里的消息会不会发到
/// QQ」的地方。
void main() {
  /// 排一个页面，上面的按钮打开 [show] 指定的对话框。
  Future<_FakeChat> open(
    WidgetTester tester,
    void Function(BuildContext context, WidgetRef ref) show, {
    String title = '小狐',
  }) async {
    final chat = _FakeChat(title);
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[chatProvider.overrideWith(() => chat)],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => show(context, ref),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    return chat;
  }

  /// 打开清除记录的确认框，返回里面的说明文字。
  Future<String> openConfirm(WidgetTester tester, {String title = '小狐'}) async {
    await open(
      tester,
      (context, ref) => unawaited(confirmClearChatHistory(context, ref: ref)),
      title: title,
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    return tester.widget<Text>(find.textContaining('在这台手机上留存的')).data!;
  }

  testWidgets('清除记录前点名是谁的，并说清楚图片也一起删', (tester) async {
    final text = await openConfirm(tester);

    expect(find.text('清除聊天记录？'), findsOneWidget);
    expect(text, contains('「小狐」'));
    expect(text, contains('聊天记录和图片'));
    expect(text, contains('无法恢复'));
    // 相册里的那一份是用户自己存出去的，不归这里删，得说明白。
    expect(text, contains('已经保存到相册的图片也不会被删'));
    expect(text, contains('Bot 自己保存的对话记录不受影响'));
  });

  testWidgets('实例没有名字时说「这个实例」', (tester) async {
    final text = await openConfirm(tester, title: '  ');

    expect(text, contains('将删除 这个实例 在'));
  });

  testWidgets('点取消不清除，点清除才清', (tester) async {
    final chat = await open(
      tester,
      (context, ref) => unawaited(confirmClearChatHistory(context, ref: ref)),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(find.text('清除聊天记录？'), findsNothing);
    expect(chat.cleared, 0);

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除'));
    await tester.pumpAndSettle();

    expect(find.text('清除聊天记录？'), findsNothing);
    expect(chat.cleared, 1);
  });

  testWidgets('说明里写清楚这里发的消息和图片不发到 QQ', (tester) async {
    await open(
      tester,
      (context, _) => showChatInfo(context, botTitle: '小狐'),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('关于聊天窗口'), findsOneWidget);
    expect(find.text('这里显示的是你和 小狐 的私聊，和 QQ 私聊是同一段上下文。'), findsOneWidget);
    expect(find.text('• 你在这里发的消息直接交给 Bot，不会发到 QQ。'), findsOneWidget);
    expect(
      find.text('• 可以发图片，长按消息能保存图片或引用它。这里发的图片和文字一样直接交给 Bot，不发到 QQ。'),
      findsOneWidget,
    );
    // 头像会让人想到 QQ 上的头像：说清楚两边不相干，也不会传出去。
    expect(
      find.text('• 点头像可以换头像，你和 Bot 的都能换。头像只在这个窗口里显示，不会改 QQ 上的头像，也不会上传。'),
      findsOneWidget,
    );
    expect(
      find.text('聊天记录和图片只保存在这台手机上，可以在 设置 → 聊天 里清除。只有你点了「保存到相册」的图片会留在相册里。'),
      findsOneWidget,
    );
  });

  testWidgets('Bot 没有名字时说明里叫它 Bot', (tester) async {
    await open(
      tester,
      (context, _) => showChatInfo(context, botTitle: ' '),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('这里显示的是你和 Bot 的私聊，和 QQ 私聊是同一段上下文。'), findsOneWidget);
  });

  testWidgets('点「知道了」关掉说明', (tester) async {
    await open(
      tester,
      (context, _) => showChatInfo(context, botTitle: '小狐'),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();

    expect(find.text('关于聊天窗口'), findsNothing);
  });
}
