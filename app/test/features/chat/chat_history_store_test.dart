import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/features/chat/application/chat_history_store.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';

import 'chat_test_support.dart';

/// 聊天记录和聊天图片在本机的留存：存了读得回来，没人要的图片会被清掉。
void main() {
  late Directory root;
  late ChatHistoryStore store;
  late String imageDir;

  const instance = 'inst-1';
  final time = DateTime(2026, 12, 6, 20);

  ChatEntry entry(
    int index, {
    List<ChatImage> images = const <ChatImage>[],
    ChatQuote? quote,
    ChatSendState? sendState,
  }) =>
      ChatEntry(
        id: '$index',
        message: ChatMessage(
          role: ChatRole.owner,
          text: '消息 $index${chatImagePlaceholder * images.length}',
          time: time.add(Duration(minutes: index)),
          origin: ChatOrigin.app,
          images: images,
          quote: quote,
          messageId: -100 - index,
        ),
        sendState: sendState,
      );

  File imageFile(String name) => File('$imageDir/$name');

  /// 把文件的修改时间设到 [minutesAgo] 分钟前。
  void aged(File file, int minutesAgo) => file.setLastModifiedSync(
        DateTime.now().subtract(Duration(minutes: minutesAgo)),
      );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('mofox-chat-store-');
    store = ChatHistoryStore(root: () async => root);
    imageDir = '${root.path}/chat/img/$instance';
    Directory(imageDir).createSync(recursive: true);
  });

  tearDown(() async {
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 上刚读过的文件可能还被占着。留在系统临时目录里，不碍事。
    }
  });

  group('聊天记录', () {
    test('带图片、引用和消息 ID 的消息存了再读出来还是那样', () async {
      const quote = ChatQuote(
        role: ChatRole.bot,
        text: '在吗',
        hasImage: false,
        messageId: 77,
        messageLocal: false,
      );
      final stored = <ChatEntry>[
        entry(
          0,
          images: const <ChatImage>[ChatImage(name: 'a.png')],
          quote: quote,
        ),
        entry(
          1,
          images: const <ChatImage>[
            ChatImage(url: 'https://example.com/b.jpg'),
            ChatImage(name: 'c.png'),
          ],
        ),
      ];

      await store.save(instance, stored);
      final loaded = await store.load(instance);

      expect(loaded, hasLength(2));
      expect(loaded[0].message.images, stored[0].message.images);
      expect(loaded[0].message.quote, quote);
      expect(loaded[0].message.messageId, -100);
      expect(loaded[0].message.messageLocal, isTrue);
      expect(loaded[0].message.text, '消息 0[图片]');
      // 窗口发出的、没标成失败的，读出来是已发送。
      expect(loaded[0].sendState, ChatSendState.sent);
      expect(loaded[1].message.messageId, -101);
    });

    test('这次更新之前存下来的记录照常读得出', () async {
      // 从前的文件里一行只有角色、文字、时间和来路。
      File('${root.path}/chat/$instance.jsonl').writeAsStringSync(
        '${jsonEncode(<Object?, Object?>{
              'role': 'bot',
              'text': '在的',
              'time': time.millisecondsSinceEpoch,
              'origin': 'bot',
            })}\n'
        '${jsonEncode(<Object?, Object?>{
              'role': 'owner',
              'text': '在吗',
              'time': time.millisecondsSinceEpoch,
              'origin': 'app',
              'failed': true,
            })}\n',
      );

      final loaded = await store.load(instance);

      expect(loaded, hasLength(2));
      expect(loaded[0].message.images, isEmpty);
      expect(loaded[0].message.quote, isNull);
      expect(loaded[0].message.messageId, 0);
      expect(loaded[0].sendState, isNull);
      expect(loaded[1].sendState, ChatSendState.failed);
    });

    test('发送中的那条不落盘', () async {
      await store.save(instance, <ChatEntry>[
        entry(0, sendState: ChatSendState.sent),
        entry(1, sendState: ChatSendState.sending),
      ]);

      final loaded = await store.load(instance);

      expect(loaded.map((item) => item.message.text), <String>['消息 0']);
    });
  });

  group('聊天图片的清理', () {
    test('留存的消息引用的、待发送的、刚落盘的都留着', () async {
      const url = 'https://gchat.qpic.cn/gchatpic_new/0/0-0-ABC/0';
      final kept = <File>[
        imageFile('message.png'), // 留存的消息引用的
        imageFile('draft.png'), // 选好了还没发出去的
        imageFile('fresh.png'), // 刚落盘的（消息可能还在路上）
        imageFile('${chatImageCacheStem(url)}.jpg'), // 远程图下载下来的
        imageFile('downloading.part'), // 正在下载的
      ];
      for (final file in kept) {
        file.writeAsBytesSync(<int>[1, 2, 3]);
      }
      aged(kept[0], 60);
      aged(kept[1], 60);
      aged(kept[3], 60);
      aged(kept[4], 1);

      await store.pruneImages(
        instance,
        <ChatEntry>[
          entry(
            0,
            images: const <ChatImage>[
              ChatImage(name: 'message.png'),
              ChatImage(url: url),
            ],
          ),
        ],
        keepImages: <String>{'draft.png'},
      );

      for (final file in kept) {
        expect(file.existsSync(), isTrue, reason: '${file.path} 该留着');
      }
    });

    test('没人引用、落盘又有一阵子了的清掉', () async {
      final orphan = imageFile('orphan.png')..writeAsBytesSync(<int>[1]);
      final stale = imageFile('stale.part')..writeAsBytesSync(<int>[1]);
      aged(orphan, 11);
      aged(stale, 11);

      await store.pruneImages(instance, <ChatEntry>[]);

      expect(orphan.existsSync(), isFalse);
      expect(stale.existsSync(), isFalse);
      expect(Directory(imageDir).listSync(), isEmpty);
    });

    test('没有图片目录时什么都不做，也不出错', () async {
      Directory(imageDir).deleteSync(recursive: true);

      await store.pruneImages(instance, <ChatEntry>[]);
      await store.save(instance, <ChatEntry>[entry(0)]);

      expect(Directory(imageDir).existsSync(), isFalse);
    });

    test('保存聊天记录时顺手清理', () async {
      final orphan = imageFile('orphan.png')..writeAsBytesSync(<int>[1]);
      aged(orphan, 11);

      await store.save(instance, <ChatEntry>[entry(0)]);

      expect(orphan.existsSync(), isFalse);
    });

    test('清除聊天记录时图片目录整个清掉', () async {
      imageFile('a.png').writeAsBytesSync(<int>[1]);
      imageFile('draft.png').writeAsBytesSync(<int>[1]);

      await store.deleteImages(instance);

      expect(Directory(imageDir).existsSync(), isFalse);
    });

    test('删除实例时记录和图片目录一起删', () async {
      await store.save(instance, <ChatEntry>[entry(0)]);
      imageFile('a.png').writeAsBytesSync(<int>[1]);

      await store.delete(instance);

      expect(File('${root.path}/chat/$instance.jsonl').existsSync(), isFalse);
      expect(Directory(imageDir).existsSync(), isFalse);
      expect(await store.load(instance), isEmpty);
    });

    test('最近有聊天记录的实例', () async {
      await store.save('inst-1', <ChatEntry>[entry(0)]);
      await store.save('inst-2', <ChatEntry>[entry(0)]);
      // 修改时间的精度是秒（Android、Linux 上都是）：隔几十毫秒写两个文件分不出
      // 先后，Windows 上才分得出。所以要的先后直接设上去，不靠真实的时间。
      aged(File('${root.path}/chat/inst-1.jsonl'), 2);
      aged(File('${root.path}/chat/inst-2.jsonl'), 1);

      expect(
        await store.latestInstanceId(<String>['inst-1', 'inst-2', 'inst-3']),
        'inst-2',
      );
      expect(
        await store.latestInstanceId(<String>['inst-3']),
        isNull,
      );
    });
  });

  group('头像', () {
    final png = solidPng(8, 8);
    File avatarFile(String name) => File('${root.path}/chat/avatar/$name.png');

    test('存了读得回来；主人的全局一份，Bot 的跟着实例', () async {
      expect(await store.saveAvatar(ChatRole.owner, instance, png), isTrue);
      expect(await store.saveAvatar(ChatRole.bot, instance, png), isTrue);

      expect(await store.loadAvatar(ChatRole.owner, instance), png);
      expect(await store.loadAvatar(ChatRole.bot, instance), png);
      expect(avatarFile('owner').readAsBytesSync(), png);
      expect(avatarFile(instance).readAsBytesSync(), png);
      // 换一个实例读：主人的还是那一份，Bot 的不是。
      expect(await store.loadAvatar(ChatRole.owner, 'inst-2'), png);
      expect(await store.loadAvatar(ChatRole.bot, 'inst-2'), isNull);
    });

    test('没换过、文件是空的、或者读不了，都算没换过', () async {
      expect(await store.loadAvatar(ChatRole.bot, instance), isNull);

      avatarFile(instance)
        ..createSync(recursive: true)
        ..writeAsBytesSync(<int>[]);
      expect(await store.loadAvatar(ChatRole.bot, instance), isNull);

      // 同一个位置上是个目录：读不出来，不抛。
      avatarFile(instance).deleteSync();
      Directory(avatarFile(instance).path).createSync();
      expect(await store.loadAvatar(ChatRole.bot, instance), isNull);
    });

    test('恢复默认之后读不出来；没换过时恢复默认也不出错', () async {
      await store.deleteAvatar(ChatRole.bot, instance);

      await store.saveAvatar(ChatRole.bot, instance, png);
      await store.deleteAvatar(ChatRole.bot, instance);

      expect(await store.loadAvatar(ChatRole.bot, instance), isNull);
      expect(avatarFile(instance).existsSync(), isFalse);
    });

    test('清除聊天记录时头像留着', () async {
      await store.saveAvatar(ChatRole.bot, instance, png);
      await store.saveAvatar(ChatRole.owner, instance, png);

      await store.deleteImages(instance);

      expect(await store.loadAvatar(ChatRole.bot, instance), png);
      expect(await store.loadAvatar(ChatRole.owner, instance), png);
    });

    test('删除实例时连它的 Bot 头像一起删，主人的和别的实例的留着', () async {
      await store.saveAvatar(ChatRole.bot, instance, png);
      await store.saveAvatar(ChatRole.bot, 'inst-2', png);
      await store.saveAvatar(ChatRole.owner, instance, png);

      await store.delete(instance);

      expect(await store.loadAvatar(ChatRole.bot, instance), isNull);
      expect(await store.loadAvatar(ChatRole.bot, 'inst-2'), png);
      expect(await store.loadAvatar(ChatRole.owner, instance), png);
    });

    test('实例 ID 里的斜杠之类只变成文件名的一部分，跑不出头像目录', () async {
      await store.saveAvatar(ChatRole.bot, 'a/../../evil', png);

      final avatars = Directory('${root.path}/chat/avatar').listSync();
      expect(avatars, hasLength(1));
      expect(avatars.single.path, endsWith('.png'));
      // 根目录下只有 chat 这一个，没有被写到别处去。
      expect(
        root.listSync().map(
              (entity) =>
                  entity.uri.pathSegments.where((s) => s.isNotEmpty).last,
            ),
        <String>['chat'],
      );
    });
  });
}
