import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';

void main() {
  group('ChatMessage', () {
    final time = DateTime.fromMillisecondsSinceEpoch(1700000000000);

    ChatMessage message({
      ChatRole role = ChatRole.owner,
      String text = '你好',
      ChatOrigin origin = ChatOrigin.app,
    }) =>
        ChatMessage(role: role, text: text, time: time, origin: origin);

    test('从原生层的映射解析', () {
      final parsed = ChatMessage.tryFromMap(<Object?, Object?>{
        'role': 'bot',
        'text': '在的',
        'time': 1700000000000,
        'origin': 'bot',
      });

      expect(parsed, isNotNull);
      expect(parsed!.role, ChatRole.bot);
      expect(parsed.text, '在的');
      expect(parsed.origin, ChatOrigin.bot);
      expect(parsed.time, time);
    });

    test('缺字段或类型不对时返回 null', () {
      expect(
        ChatMessage.tryFromMap(<Object?, Object?>{'role': 'bot'}),
        isNull,
      );
      expect(
        ChatMessage.tryFromMap(<Object?, Object?>{
          'role': 'bot',
          'text': 3,
          'time': 1700000000000,
          'origin': 'bot',
        }),
        isNull,
      );
      expect(
        ChatMessage.tryFromMap(<Object?, Object?>{
          'role': 'someone-else',
          'text': '在的',
          'time': 1700000000000,
          'origin': 'bot',
        }),
        isNull,
      );
    });

    test('去重键区分角色、时间和文本', () {
      expect(message().dedupeKey, message().dedupeKey);
      expect(message().dedupeKey, isNot(message(text: '别的').dedupeKey));
      expect(
        message().dedupeKey,
        isNot(message(role: ChatRole.bot).dedupeKey),
      );
    });

    test('存成 JSON 再读回来是同一条消息', () {
      final original = message();

      final restored = ChatMessage.tryFromJson(original.toJson());

      expect(restored, isNotNull);
      expect(restored!.dedupeKey, original.dedupeKey);
      expect(restored.origin, original.origin);
    });

    test('不是对象的 JSON 读不出消息', () {
      expect(ChatMessage.tryFromJson('你好'), isNull);
      expect(ChatMessage.tryFromJson(<Object?>['你好']), isNull);
      expect(ChatMessage.tryFromJson(null), isNull);
    });

    // ── 图片、引用、消息 ID ──

    test('从原生层的映射里读出图片、引用和消息 ID', () {
      final parsed = ChatMessage.tryFromMap(<Object?, Object?>{
        'role': 'bot',
        'text': '看到了[图片]',
        'time': 1700000000000,
        'origin': 'bot',
        'images': <Object?>[
          <Object?, Object?>{'name': 'a.png', 'url': null},
          <Object?, Object?>{'name': '', 'url': 'https://example.com/b.jpg'},
        ],
        'quote': <Object?, Object?>{
          'role': 'owner',
          'text': '看看这个',
          'hasImage': true,
          'messageId': -123,
          'messageLocal': true,
        },
        'messageId': -456,
        'messageLocal': true,
      });

      expect(parsed, isNotNull);
      expect(parsed!.images, const <ChatImage>[
        ChatImage(name: 'a.png'),
        ChatImage(url: 'https://example.com/b.jpg'),
      ]);
      expect(
        parsed.quote,
        const ChatQuote(
          role: ChatRole.owner,
          text: '看看这个',
          hasImage: true,
          messageId: -123,
        ),
      );
      expect(parsed.messageId, -456);
      expect(parsed.messageLocal, isTrue);
    });

    test('没有图片、引用、消息 ID 时和从前一样', () {
      final parsed = ChatMessage.tryFromMap(<Object?, Object?>{
        'role': 'bot',
        'text': '在的',
        'time': 1700000000000,
        'origin': 'bot',
        'images': null,
        'quote': null,
      });

      expect(parsed!.images, isEmpty);
      expect(parsed.quote, isNull);
      expect(parsed.messageId, 0);
      expect(parsed.messageLocal, isTrue);
    });

    test('图片那一段结构不对时，只留下说得清的那几张', () {
      final parsed = ChatMessage.tryFromMap(<Object?, Object?>{
        'role': 'bot',
        'text': '[图片][图片]',
        'time': 1700000000000,
        'origin': 'bot',
        'images': <Object?>[
          '不是映射',
          <Object?, Object?>{'name': 'a.png'},
          <Object?, Object?>{'name': '', 'url': null},
          <Object?, Object?>{'name': 'b.png', 'url': 3},
        ],
      });

      expect(
        parsed!.images,
        const <ChatImage>[ChatImage(name: 'a.png'), ChatImage(name: 'b.png')],
      );
    });

    test('引用那一段缺东西时当作没有引用', () {
      ChatMessage parse(Object? quote) =>
          ChatMessage.tryFromMap(<Object?, Object?>{
            'role': 'bot',
            'text': '嗯',
            'time': 1700000000000,
            'origin': 'bot',
            'quote': quote,
          })!;

      expect(parse(<Object?, Object?>{'text': '上一句'}).quote, isNull);
      expect(parse(<Object?, Object?>{'role': 'bot'}).quote, isNull);
      expect(parse('上一句').quote, isNull);
      expect(
        parse(<Object?, Object?>{'role': 'bot', 'text': '上一句'}).quote,
        // 没说的按默认值算：没图，ID 不知道，也不知道在 QQ 上有没有。
        const ChatQuote(role: ChatRole.bot, text: '上一句', hasImage: false),
      );
    });

    test('在 QQ 上有了 ID 的消息，读回来还是一条 QQ 上的消息', () {
      final parsed = ChatMessage.tryFromMap(<Object?, Object?>{
        'role': 'bot',
        'text': '在的',
        'time': 1700000000000,
        'origin': 'bot',
        'messageId': -987654321,
        'messageLocal': false,
      });

      expect(parsed!.messageId, -987654321);
      expect(parsed.messageLocal, isFalse);
    });

    test('去重键不看消息 ID', () {
      // Bot 的回复在 QQ 上的 ID 是事后补上的。换了 ID 还是同一条消息。
      final before = message();
      final after = before.withMessageId(777);

      expect(after.messageId, 777);
      expect(after.messageLocal, isFalse);
      expect(after.dedupeKey, before.dedupeKey);
      expect(
        before.withMessageId(777).text,
        before.text,
      );
    });

    test('去重键区分图片张数和引用了谁', () {
      final plain = message();
      final withImage = ChatMessage(
        role: ChatRole.owner,
        text: '你好',
        time: time,
        origin: ChatOrigin.app,
        images: const <ChatImage>[ChatImage(name: 'a.png')],
      );
      final withQuote = ChatMessage(
        role: ChatRole.owner,
        text: '你好',
        time: time,
        origin: ChatOrigin.app,
        quote: const ChatQuote(role: ChatRole.bot, text: '在吗', hasImage: false),
      );

      expect(plain.dedupeKey, isNot(withImage.dedupeKey));
      expect(plain.dedupeKey, isNot(withQuote.dedupeKey));
      expect(withImage.dedupeKey, isNot(withQuote.dedupeKey));
    });

    test('带图片和引用的消息存成 JSON 再读回来还是那样', () {
      final original = ChatMessage(
        role: ChatRole.owner,
        text: '看看这个[图片]',
        time: time,
        origin: ChatOrigin.app,
        images: const <ChatImage>[
          ChatImage(name: 'a.png'),
          ChatImage(url: 'https://example.com/b.jpg'),
        ],
        quote: const ChatQuote(
          role: ChatRole.bot,
          text: '上一句',
          hasImage: true,
          messageId: 55,
          messageLocal: false,
        ),
        messageId: -9,
      );

      final restored = ChatMessage.tryFromJson(original.toJson());

      expect(restored, isNotNull);
      expect(restored!.role, original.role);
      expect(restored.text, original.text);
      expect(restored.time, original.time);
      expect(restored.origin, original.origin);
      expect(restored.images, original.images);
      expect(restored.quote, original.quote);
      expect(restored.messageId, original.messageId);
      expect(restored.messageLocal, original.messageLocal);
      expect(restored.dedupeKey, original.dedupeKey);
    });

    test('这次更新之前存下来的记录照常读得出', () {
      final restored = ChatMessage.tryFromJson(<Object?, Object?>{
        'role': 'owner',
        'text': '你好',
        'time': 1700000000000,
        'origin': 'app',
      });

      expect(restored, isNotNull);
      expect(restored!.images, isEmpty);
      expect(restored.quote, isNull);
      expect(restored.messageId, 0);
      expect(restored.messageLocal, isTrue);
    });
  });

  group('ChatBridgeStatus', () {
    test('从原生层的映射解析', () {
      final status = ChatBridgeStatus.fromMap(
        const <Object?, Object?>{
          'enabled': true,
          'upstreamConnected': true,
          'listening': true,
          'listenError': '端口被占用',
          'protocolConnected': false,
          'qqOnline': null,
        },
      );

      expect(status.enabled, isTrue);
      expect(status.upstreamConnected, isTrue);
      expect(status.listening, isTrue);
      expect(status.listenError, '端口被占用');
      expect(status.protocolConnected, isFalse);
      expect(status.qqOnline, isNull);
    });

    test('字段缺失和类型不对都按"否"处理', () {
      final status = ChatBridgeStatus.fromMap(
        const <Object?, Object?>{'enabled': 'yes', 'qqOnline': 1},
      );

      expect(status.enabled, isFalse);
      expect(status.upstreamConnected, isFalse);
      expect(status.qqOnline, isNull);
    });

    test('内容相同即相等，QQ 在线状态未知与已下线不相等', () {
      const base = ChatBridgeStatus(enabled: true, protocolConnected: true);

      expect(
        base,
        const ChatBridgeStatus(enabled: true, protocolConnected: true),
      );
      expect(
        const ChatBridgeStatus(protocolConnected: true),
        isNot(const ChatBridgeStatus(protocolConnected: true, qqOnline: false)),
      );
    });
  });

  group('ChatBridgeEvent', () {
    final messagePayload = <Object?, Object?>{
      'role': 'bot',
      'text': '在的',
      'time': 1700000000000,
      'origin': 'bot',
    };

    test('解析新消息事件', () {
      final event = ChatBridgeEvent.tryFromMap(<Object?, Object?>{
        'type': 'message',
        'message': messagePayload,
      });

      expect(event, isA<ChatBridgeMessageEvent>());
      expect((event! as ChatBridgeMessageEvent).message.text, '在的');
    });

    test('解析状态事件', () {
      final event = ChatBridgeEvent.tryFromMap(<Object?, Object?>{
        'type': 'status',
        'status': <Object?, Object?>{'enabled': true, 'listening': true},
      });

      expect(event, isA<ChatBridgeStatusEvent>());
      expect((event! as ChatBridgeStatusEvent).status.listening, isTrue);
    });

    test('解析「回复在 QQ 上有了 ID」的事件', () {
      final event = ChatBridgeEvent.tryFromMap(<Object?, Object?>{
        'type': 'messageId',
        'was': -123,
        'messageId': -456,
      });

      expect(event, isA<ChatBridgeMessageIdEvent>());
      final update = event! as ChatBridgeMessageIdEvent;
      expect(update.was, -123);
      expect(update.messageId, -456);
    });

    test('换 ID 的事件缺了哪一头都不要', () {
      expect(
        ChatBridgeEvent.tryFromMap(
          <Object?, Object?>{'type': 'messageId', 'was': -123},
        ),
        isNull,
      );
      expect(
        ChatBridgeEvent.tryFromMap(
          <Object?, Object?>{'type': 'messageId', 'messageId': 5},
        ),
        isNull,
      );
      // 0 表示不知道，换成了 0 等于没换。
      expect(
        ChatBridgeEvent.tryFromMap(<Object?, Object?>{
          'type': 'messageId',
          'was': -123,
          'messageId': 0,
        }),
        isNull,
      );
    });

    test('类型不认识或内容残缺时不产生事件', () {
      expect(
        ChatBridgeEvent.tryFromMap(<Object?, Object?>{'type': 'unknown'}),
        isNull,
      );
      expect(
        ChatBridgeEvent.tryFromMap(<Object?, Object?>{'type': 'message'}),
        isNull,
      );
      expect(
        ChatBridgeEvent.tryFromMap(<Object?, Object?>{
          'type': 'message',
          'message': <Object?, Object?>{'role': 'bot'},
        }),
        isNull,
      );
      expect(ChatBridgeEvent.tryFromMap(<Object?, Object?>{}), isNull);
    });
  });

  group('ChatSendResult', () {
    test('成功时带着原生层记下的消息', () {
      final result = ChatSendResult.tryFromMap(<Object?, Object?>{
        'ok': true,
        'message': <Object?, Object?>{
          'role': 'owner',
          'text': '你好',
          'time': 1700000000000,
          'origin': 'app',
        },
      });

      expect(result, isNotNull);
      expect(result!.ok, isTrue);
      expect(result.message?.text, '你好');
      expect(result.error, isNull);
    });

    test('成功却没有消息视为无效结果', () {
      expect(
        ChatSendResult.tryFromMap(<Object?, Object?>{'ok': true}),
        isNull,
      );
    });

    test('失败时带着原因', () {
      final result = ChatSendResult.tryFromMap(<Object?, Object?>{
        'ok': false,
        'error': 'Bot 尚未就绪',
      });

      expect(result!.ok, isFalse);
      expect(result.error, 'Bot 尚未就绪');
    });

    test('failed 构造出来的结果一律是失败', () {
      const result = ChatSendResult.failed('发送失败');

      expect(result.ok, isFalse);
      expect(result.message, isNull);
      expect(result.error, '发送失败');
    });
  });

  group('decodeJsonObjectLine', () {
    test('正常的一行', () {
      expect(
        decodeJsonObjectLine('{"a":1}\n'),
        <Object?, Object?>{'a': 1},
      );
    });

    test('空行、坏行、不是对象的行都返回 null', () {
      expect(decodeJsonObjectLine('   '), isNull);
      expect(decodeJsonObjectLine('{半截'), isNull);
      expect(decodeJsonObjectLine('[1,2]'), isNull);
      expect(decodeJsonObjectLine('123'), isNull);
    });
  });
}
