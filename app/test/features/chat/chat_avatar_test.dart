import 'dart:typed_data';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsNode;
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_avatar.dart';

import 'chat_test_support.dart';

/// 聊天窗口里的头像：默认的字、换过的图、点按。
void main() {
  Widget wrap(Widget child, {ThemeData? theme}) => MaterialApp(
        theme: theme ?? AppTheme.light(),
        home: Scaffold(body: Center(child: child)),
      );

  /// 头像上的读屏节点。
  SemanticsNode node(WidgetTester tester) =>
      tester.getSemantics(find.byType(ChatAvatar));

  testWidgets('默认的 Bot 头像是昵称的第一个字', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(wrap(const ChatAvatar(label: '小狐', isBot: true)));

    expect(find.text('小'), findsOneWidget);
    expect(find.text('小狐'), findsNothing);
    expect(find.byType(Image), findsNothing);
    // 读屏软件听到的是「这是个头像」，不会再去念里面的字。
    expect(node(tester).label, 'Bot 的头像');
    expect(
      node(tester).getSemanticsData().flagsCollection.isImage,
      isTrue,
    );
    expect(
      node(tester).getSemanticsData().hasAction(SemanticsAction.tap),
      isFalse,
    );
    semantics.dispose();
  });

  testWidgets('昵称是表情开头的，取整个表情，不切成半个', (tester) async {
    await tester.pumpWidget(wrap(const ChatAvatar(label: '🦊小狐', isBot: true)));

    expect(find.text('🦊'), findsOneWidget);
  });

  testWidgets('Bot 没有昵称时是个机器人图标', (tester) async {
    await tester.pumpWidget(wrap(const ChatAvatar(label: '  ', isBot: true)));

    expect(find.byIcon(Icons.smart_toy_outlined), findsOneWidget);
    expect(find.byType(Text), findsNothing);
  });

  testWidgets('默认的主人的头像是个「我」', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(wrap(const ChatAvatar(label: '', isBot: false)));

    expect(find.text('我'), findsOneWidget);
    expect(node(tester).label, '我的头像');
    semantics.dispose();
  });

  testWidgets('换了头像显示图片，不再显示字', (tester) async {
    final png = solidPng(48, 24);
    await tester.pumpWidget(
      wrap(ChatAvatar(label: '小狐', isBot: true, image: png)),
    );
    // 解码要真实的时间。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();

    final image = tester.widget<Image>(find.byType(Image));
    expect((image.image as MemoryImage).bytes, png);
    expect(image.fit, BoxFit.cover);
    expect(tester.getSize(find.byType(Image)), const Size(40, 40));
    expect(find.byType(Text), findsNothing);
  });

  testWidgets('图片读不出来时退回默认的字，不留一块空白', (tester) async {
    await tester.pumpWidget(
      wrap(
        ChatAvatar(
          label: '小狐',
          isBot: true,
          image: Uint8List.fromList(<int>[1, 2, 3]),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();

    expect(find.text('小'), findsOneWidget);
    // 出错时 Image 这个部件还在，只是不画图了。
    expect(find.byType(RawImage), findsNothing);
  });

  testWidgets('能点的时候是个按钮：点了告诉外面，读屏节点也带着点按的动作', (tester) async {
    final semantics = tester.ensureSemantics();
    var taps = 0;
    await tester.pumpWidget(
      wrap(
        ChatAvatar(
          label: '小狐',
          isBot: true,
          onTap: () => taps++,
        ),
      ),
    );

    expect(tester.getSemantics(find.byType(ChatAvatar)).label, 'Bot 的头像，点按更换');
    final data = node(tester).getSemanticsData();
    expect(data.flagsCollection.isButton, isTrue);
    expect(data.hasAction(SemanticsAction.tap), isTrue);

    await tester.tap(find.byType(ChatAvatar));
    await tester.pumpAndSettle();
    expect(taps, 1);
    semantics.dispose();
  });

  testWidgets('大小按给定的来；深色模式下也排得出来', (tester) async {
    await tester.pumpWidget(
      wrap(
        const ChatAvatar(label: '小狐', isBot: true, size: 96),
        theme: AppTheme.dark(),
      ),
    );

    expect(tester.getSize(find.byType(ChatAvatar)), const Size(96, 96));
    expect(find.text('小'), findsOneWidget);
  });
}
