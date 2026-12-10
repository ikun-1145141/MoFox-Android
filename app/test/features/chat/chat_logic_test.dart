import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/chat/domain/chat_ports.dart';

void main() {
  group('chatBridgePortFor', () {
    test('内部端口是 WS 端口加 10000', () {
      expect(chatBridgePortFor(8096), 18096);
      expect(chatBridgePortFor(8095), 18095);
    });

    test('WS 端口很大、加上去会越界时往回让 20000', () {
      // 55535 是不越界的最后一个：55535 + 10000 恰好是 65535。
      expect(chatBridgePortFor(55535), 65535);
      expect(chatBridgePortFor(55536), 45536);
      expect(chatBridgePortFor(65535), 55535);
    });
  });

  group('chatAvailabilityFor', () {
    ChatAvailability availability({
      bool hasInstance = true,
      bool settingEnabled = true,
      bool botRunning = true,
      bool hasOwner = true,
      bool botReady = true,
      bool bridgeEnabled = true,
      bool bridgeConnected = true,
      bool readyFallback = false,
    }) =>
        chatAvailabilityFor(
          hasInstance: hasInstance,
          settingEnabled: settingEnabled,
          botRunning: botRunning,
          hasOwner: hasOwner,
          botReady: botReady,
          bridgeEnabled: bridgeEnabled,
          bridgeConnected: bridgeConnected,
          readyFallback: readyFallback,
        );

    test('一切就绪时可以聊天', () {
      expect(availability(), ChatAvailability.ready);
    });

    test('没有实例时其余条件都不看', () {
      expect(
        availability(hasInstance: false, settingEnabled: false),
        ChatAvailability.noInstance,
      );
    });

    test('开关关着时不能聊天', () {
      expect(
        availability(settingEnabled: false, botRunning: false),
        ChatAvailability.disabled,
      );
    });

    test('Bot 没在跑时不能聊天', () {
      expect(
        availability(botRunning: false, bridgeConnected: false),
        ChatAvailability.stopped,
      );
    });

    test('实例没有配置主人 QQ 时直接说明原因，不显示成可以聊天', () {
      expect(availability(hasOwner: false), ChatAvailability.noOwner);
    });

    test('Bot 没在跑时，没配置主人 QQ 这件事先不提', () {
      expect(
        availability(hasOwner: false, botRunning: false),
        ChatAvailability.stopped,
      );
    });

    test('开关刚打开、Bot 还是旧配置时提示重启', () {
      expect(
        availability(bridgeEnabled: false, bridgeConnected: false),
        ChatAvailability.needsRestart,
      );
    });

    test('适配器还没连上时是启动中', () {
      expect(
        availability(bridgeConnected: false),
        ChatAvailability.starting,
      );
    });

    test('连上了但没等到就绪日志时仍是启动中', () {
      expect(availability(botReady: false), ChatAvailability.starting);
    });

    test('就绪日志没等到，但兜底时间到了就算就绪', () {
      expect(
        availability(botReady: false, readyFallback: true),
        ChatAvailability.ready,
      );
    });
  });

  group('chatStatusLabel', () {
    String label(
      ChatAvailability availability, {
      bool protocolConnected = false,
      bool? qqOnline,
    }) =>
        chatStatusLabel(
          availability: availability,
          protocolConnected: protocolConnected,
          qqOnline: qqOnline,
        );

    test('可以聊天时说明 QQ 那一侧通没通', () {
      expect(
        label(ChatAvailability.ready, protocolConnected: true, qqOnline: true),
        '在线 · 同步到 QQ',
      );
      expect(
        label(ChatAvailability.ready, protocolConnected: true),
        '在线 · 同步到 QQ',
      );
      expect(
        label(ChatAvailability.ready, protocolConnected: true, qqOnline: false),
        '在线 · QQ 未登录',
      );
      expect(
        label(ChatAvailability.ready, qqOnline: true),
        '在线 · 仅本机',
      );
    });

    test('不能聊天时只说原因', () {
      expect(label(ChatAvailability.starting), '启动中');
      expect(label(ChatAvailability.disabled), '未启用');
      expect(label(ChatAvailability.needsRestart), '未启用');
      expect(label(ChatAvailability.noOwner), '未配置主人 QQ');
      expect(label(ChatAvailability.stopped), '未运行');
      expect(label(ChatAvailability.noInstance), '暂无实例');
    });
  });

  group('mergeChatMessages', () {
    final base = DateTime(2026, 11, 27, 20);

    ChatMessage at(int minutes, String text, {ChatRole role = ChatRole.bot}) =>
        ChatMessage(
          role: role,
          text: text,
          time: base.add(Duration(minutes: minutes)),
          origin: role == ChatRole.bot ? ChatOrigin.bot : ChatOrigin.qq,
        );

    ChatEntry pending(String text) => ChatEntry(
          id: 'local-1',
          message: ChatMessage(
            role: ChatRole.owner,
            text: text,
            time: base,
            origin: ChatOrigin.app,
          ),
          sendState: ChatSendState.sending,
        );

    test('新消息按时间升序排列', () {
      final merged = mergeChatMessages(
        const <ChatEntry>[],
        <ChatMessage>[at(2, '丙'), at(0, '甲'), at(1, '乙')],
        limit: 500,
      );

      expect(
        merged.map((entry) => entry.message.text),
        <String>['甲', '乙', '丙'],
      );
    });

    test('同一条消息送到两次只留一条', () {
      final first = mergeChatMessages(
        const <ChatEntry>[],
        <ChatMessage>[at(0, '甲')],
        limit: 500,
      );

      final second =
          mergeChatMessages(first, <ChatMessage>[at(0, '甲')], limit: 500);

      expect(second, hasLength(1));
    });

    test('时间相同的消息保持原来的先后', () {
      final sameTime = base.add(const Duration(minutes: 3));

      final merged = mergeChatMessages(
        const <ChatEntry>[],
        <ChatMessage>[
          ChatMessage(
            role: ChatRole.bot,
            text: '先',
            time: sameTime,
            origin: ChatOrigin.bot,
          ),
          ChatMessage(
            role: ChatRole.bot,
            text: '后',
            time: sameTime,
            origin: ChatOrigin.bot,
          ),
        ],
        limit: 500,
      );

      expect(merged.map((entry) => entry.message.text), <String>['先', '后']);
    });

    test('正在发送的那条不参与去重', () {
      // 时间、文本都和占位那条一样：占位要是算进去了，这条会被当成重复。
      final delivered = ChatMessage(
        role: ChatRole.owner,
        text: '你好',
        time: base,
        origin: ChatOrigin.app,
      );

      final merged = mergeChatMessages(
        <ChatEntry>[pending('你好')],
        <ChatMessage>[delivered],
        limit: 500,
      );

      expect(merged, hasLength(2));
    });

    test('已经送达的占位和补拉回来的同一条只留一条', () {
      final delivered = ChatMessage(
        role: ChatRole.owner,
        text: '你好',
        time: base,
        origin: ChatOrigin.app,
      );
      final settled = <ChatEntry>[
        ChatEntry(
          id: 'local-1',
          message: delivered,
          sendState: ChatSendState.sent,
        ),
      ];

      final merged =
          mergeChatMessages(settled, <ChatMessage>[delivered], limit: 500);

      expect(merged, hasLength(1));
    });

    test('超出上限时丢掉最旧的', () {
      final merged = mergeChatMessages(
        const <ChatEntry>[],
        <ChatMessage>[
          for (var minute = 0; minute < 5; minute++) at(minute, '$minute'),
        ],
        limit: 3,
      );

      expect(
        merged.map((entry) => entry.message.text),
        <String>['2', '3', '4'],
      );
    });

    test('QQ 那一侧不用发送状态，窗口发出去的算已送达', () {
      final merged = mergeChatMessages(
        const <ChatEntry>[],
        <ChatMessage>[
          at(0, '主人', role: ChatRole.owner),
          at(1, 'Bot'),
          ChatMessage(
            role: ChatRole.owner,
            text: '窗口发的',
            time: base.add(const Duration(minutes: 2)),
            origin: ChatOrigin.app,
          ),
        ],
        limit: 500,
      );

      expect(merged.map((entry) => entry.sendState), <ChatSendState?>[
        null,
        null,
        ChatSendState.sent,
      ]);
    });

    test('不会改动传进来的列表', () {
      final original = <ChatEntry>[pending('你好')];

      mergeChatMessages(original, <ChatMessage>[at(0, '甲')], limit: 500);

      expect(original, hasLength(1));
    });
  });

  group('buildChatListItems', () {
    final base = DateTime(2026, 11, 27, 20);

    ChatEntry at(
      int minutes,
      String text, {
      ChatRole role = ChatRole.bot,
      ChatSendState? sendState,
    }) =>
        ChatEntry(
          id: text,
          message: ChatMessage(
            role: role,
            text: text,
            time: base.add(Duration(minutes: minutes)),
            origin: role == ChatRole.bot ? ChatOrigin.bot : ChatOrigin.app,
          ),
          sendState: sendState,
        );

    // 头像：A 显示、a 不显示；时间：T 显示、t 不显示。
    String describe(List<ChatItem> items) => items
        .map(
          (item) => switch (item) {
            ChatDaySeparatorItem() => '|',
            ChatMessageItem(:final showAvatar, :final showTime) =>
              '${showAvatar ? 'A' : 'a'}${showTime ? 'T' : 't'}',
          },
        )
        .join();

    test('开头有一条日期分隔', () {
      final items = buildChatListItems(<ChatEntry>[at(0, '甲')], now: base);

      expect(items.first, isA<ChatDaySeparatorItem>());
      expect((items.first as ChatDaySeparatorItem).label, '今天');
    });

    test('同一方连着发时只有第一条带头像', () {
      final items = buildChatListItems(
        <ChatEntry>[
          at(0, '甲'),
          at(1, '乙'),
          at(2, '丙'),
        ],
        now: base,
      );

      expect(describe(items), '|ATaTaT');
    });

    test('换了说话的人就重新带头像', () {
      final items = buildChatListItems(
        <ChatEntry>[
          at(0, '甲'),
          at(1, '乙', role: ChatRole.owner),
        ],
        now: base,
      );

      expect(describe(items), '|ATAT');
    });

    test('隔得太久就算是新的一组', () {
      final items =
          buildChatListItems(<ChatEntry>[at(0, '甲'), at(6, '乙')], now: base);

      expect(describe(items), '|ATAT');
    });

    test('上一条没发出去时，下一条重新带头像', () {
      final items = buildChatListItems(
        <ChatEntry>[
          at(0, '甲', role: ChatRole.owner, sendState: ChatSendState.failed),
          at(1, '乙', role: ChatRole.owner),
        ],
        now: base,
      );

      expect(describe(items), '|ATAT');
    });

    test('同一分钟里的连续消息只标一次时间', () {
      final items = buildChatListItems(
        <ChatEntry>[
          at(0, '甲'),
          at(0, '乙'),
        ],
        now: base,
      );

      expect(describe(items), '|ATat');
    });

    test('同一分钟里换了说话的人，时间也只标一次', () {
      final items = buildChatListItems(
        <ChatEntry>[
          at(0, '甲'),
          at(0, '乙', role: ChatRole.owner),
        ],
        now: base,
      );

      expect(describe(items), '|ATAt');
    });

    test('换了分钟就重新标时间', () {
      final items =
          buildChatListItems(<ChatEntry>[at(0, '甲'), at(1, '乙')], now: base);

      expect(describe(items), '|ATaT');
    });

    test('上一条没发完时，下一条重新标时间', () {
      final items = buildChatListItems(
        <ChatEntry>[
          at(0, '甲', role: ChatRole.owner, sendState: ChatSendState.failed),
          at(0, '乙', role: ChatRole.owner),
        ],
        now: base,
      );

      expect(describe(items), '|ATAT');
    });

    test('跨天时插入新的日期分隔', () {
      final yesterday = base.subtract(const Duration(days: 1));
      final items = buildChatListItems(
        <ChatEntry>[
          ChatEntry(
            id: '昨天',
            message: ChatMessage(
              role: ChatRole.bot,
              text: '早',
              time: yesterday,
              origin: ChatOrigin.bot,
            ),
          ),
          ChatEntry(
            id: '今天',
            message: ChatMessage(
              role: ChatRole.bot,
              text: '晚',
              time: base,
              origin: ChatOrigin.bot,
            ),
          ),
        ],
        now: base,
      );
      final labels = items
          .whereType<ChatDaySeparatorItem>()
          .map((item) => item.label)
          .toList();

      expect(labels, <String>['昨天', '今天']);
    });

    test('列表项带着原来的消息条目', () {
      final entry = at(0, '甲');

      final item = buildChatListItems(<ChatEntry>[entry], now: base).last;

      expect((item as ChatMessageItem).entry, same(entry));
    });
  });

  group('formatChatDay', () {
    final now = DateTime(2026, 11, 27, 23);

    test('今天和昨天', () {
      expect(formatChatDay(DateTime(2026, 11, 27, 0, 1), now: now), '今天');
      expect(formatChatDay(DateTime(2026, 11, 26, 23, 59), now: now), '昨天');
    });

    test('同一年只给月日，跨年带上年', () {
      expect(formatChatDay(DateTime(2026, 1, 5), now: now), '1月5日');
      expect(formatChatDay(DateTime(2025, 12, 31), now: now), '2025年12月31日');
    });
  });

  group('formatChatTime', () {
    test('时分各补足两位', () {
      expect(formatChatTime(DateTime(2026, 11, 27, 9, 5)), '09:05');
      expect(formatChatTime(DateTime(2026, 11, 27, 20, 41)), '20:41');
    });
  });

  // ── 图片和引用 ──

  group('chatContentParts', () {
    ChatMessage message(
      String text, {
      List<ChatImage> images = const <ChatImage>[],
    }) =>
        ChatMessage(
          role: ChatRole.bot,
          text: text,
          time: DateTime(2026, 12, 6, 20),
          origin: ChatOrigin.bot,
          images: images,
        );

    const local = ChatImage(name: 'a.png');
    const remote = ChatImage(url: 'https://example.com/b.jpg');

    test('只有文字的消息就是一段文字', () {
      expect(
        chatContentParts(message('在的')),
        const <ChatContentPart>[ChatTextPart('在的')],
      );
    });

    test('占位换成图片，先后不变', () {
      expect(
        chatContentParts(
          message('看这个[图片]怎么样[图片]', images: <ChatImage>[local, remote]),
        ),
        const <ChatContentPart>[
          ChatTextPart('看这个'),
          ChatImagePart(local),
          ChatTextPart('怎么样'),
          ChatImagePart(remote),
        ],
      );
    });

    test('只有图片的消息', () {
      expect(
        chatContentParts(message('[图片]', images: const <ChatImage>[local])),
        const <ChatContentPart>[ChatImagePart(local)],
      );
    });

    test('没取到的图（占位比图多）原样显示成文字', () {
      expect(
        chatContentParts(message('[图片][图片]', images: const <ChatImage>[local])),
        const <ChatContentPart>[
          ChatImagePart(local),
          // 相邻的文字合成一段。
          ChatTextPart('[图片]'),
        ],
      );
    });

    test('正文太长被截掉了占位时，多出来的图接在最后', () {
      expect(
        chatContentParts(message('字', images: <ChatImage>[local, remote])),
        const <ChatContentPart>[
          ChatTextPart('字'),
          ChatImagePart(local),
          ChatImagePart(remote),
        ],
      );
    });

    test('什么都没有的消息拆出来是空的', () {
      expect(chatContentParts(message('')), isEmpty);
    });
  });

  group('chatTypedTextOf', () {
    ChatMessage ownerMessage(String text, int images) => ChatMessage(
          role: ChatRole.owner,
          text: text,
          time: DateTime(2026, 12, 6, 20),
          origin: ChatOrigin.app,
          images: <ChatImage>[
            for (var index = 0; index < images; index++)
              ChatImage(name: '$index.png'),
          ],
        );

    test('带图发出去的消息，输入的文字是去掉末尾占位的部分', () {
      expect(chatTypedTextOf(ownerMessage('看看这个[图片]', 1)), '看看这个');
      expect(chatTypedTextOf(ownerMessage('[图片][图片]', 2)), '');
    });

    test('用户自己敲出来的 [图片] 留在原处', () {
      expect(
        chatTypedTextOf(ownerMessage('[图片]不是真的图[图片]', 1)),
        '[图片]不是真的图',
      );
    });
  });

  group('chatQuoteFor', () {
    final time = DateTime(2026, 12, 6, 20);

    test('引用一条消息时带着它的 ID，文字里不留图片占位', () {
      const quote =
          ChatQuote(role: ChatRole.owner, text: '上一句', hasImage: false);
      final quoteOf = chatQuoteFor(
        ChatMessage(
          role: ChatRole.owner,
          text: '上一句[图片]',
          time: time,
          origin: ChatOrigin.app,
          images: const <ChatImage>[ChatImage(name: 'a.png')],
          quote: quote,
          messageId: -123,
        ),
      );

      // 它自己引用了谁不带到下一次引用里。
      expect(
        quoteOf,
        const ChatQuote(
          role: ChatRole.owner,
          text: '上一句',
          hasImage: true,
          messageId: -123,
        ),
      );
    });

    test('不引用时什么都没有', () {
      expect(chatQuoteFor(null), isNull);
    });
  });

  group('chatImageCacheStem', () {
    test('同一个地址算出来的一样，不同地址的不一样', () {
      const url = 'https://gchat.qpic.cn/gchatpic_new/0/0-0-ABC/0';
      expect(chatImageCacheStem(url), chatImageCacheStem(url));
      expect(
        chatImageCacheStem(url),
        isNot(chatImageCacheStem('$url?term=2')),
      );
      expect(
        chatImageCacheStem(url),
        isNot(chatImageCacheStem(url.replaceFirst('ABC', 'abc'))),
      );
    });

    test('是 16 位十六进制', () {
      expect(
        RegExp(r'^[0-9a-f]{16}$')
            .hasMatch(chatImageCacheStem('https://x/y.png')),
        isTrue,
      );
    });
  });

  group('chatImageExtension', () {
    test('认得出四种图片格式', () {
      expect(chatImageExtension(<int>[0xff, 0xd8, 0xff, 0xe0]), 'jpg');
      expect(
        chatImageExtension(
          <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a],
        ),
        'png',
      );
      expect(chatImageExtension('GIF89a'.codeUnits), 'gif');
      expect(
        chatImageExtension(
          <int>[0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, ...'WEBP'.codeUnits],
        ),
        'webp',
      );
    });

    test('RIFF 开头的不一定是 WebP', () {
      expect(
        chatImageExtension(
          <int>[0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, ...'WAVE'.codeUnits],
        ),
        '',
      );
    });

    test('别的都不认', () {
      expect(chatImageExtension(<int>[]), '');
      expect(chatImageExtension('<html>'.codeUnits), '');
      expect(chatImageExtension(<int>[0x89, 0x50]), '');
    });
  });

  group('chatReferencedImageKeys', () {
    final time = DateTime(2026, 12, 6, 20);

    ChatEntry entry(List<ChatImage> images, {ChatSendState? sendState}) =>
        ChatEntry(
          id: 'e',
          message: ChatMessage(
            role: ChatRole.bot,
            text: '',
            time: time,
            origin: ChatOrigin.bot,
            images: images,
          ),
          sendState: sendState,
        );

    test('本机图记文件名，远程图记下载之后的文件名主干', () {
      const url = 'https://gchat.qpic.cn/gchatpic_new/0/0-0-ABC/0';
      final keys = chatReferencedImageKeys(<ChatEntry>[
        entry(const <ChatImage>[ChatImage(name: 'a.png'), ChatImage(url: url)]),
      ]);

      expect(keys, <String>{'a.png', chatImageCacheStem(url)});
    });
  });
}
