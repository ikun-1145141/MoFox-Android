import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable;
import 'package:mofox_android/features/chat/domain/chat_models.dart';

/// 聊天窗口当前能不能用。
enum ChatAvailability {
  /// 设置里的开关关着。
  disabled,

  /// 还没有任何实例。
  noInstance,

  /// Bot 没在跑。
  stopped,

  /// 这个实例没有配置主人 QQ，聊天窗口没有可以对应的聊天流。
  noOwner,

  /// 开关刚打开，但 Bot 是在它关着时启动的，要重启 Bot 才生效。
  needsRestart,

  /// Bot 进程在跑，但还没完全就绪。
  starting,

  /// 可以聊天。
  ready,
}

/// 判定聊天窗口当前能不能用。
///
/// [readyFallback]：就绪日志没等到、但适配器已经连上足够久时的兜底。
ChatAvailability chatAvailabilityFor({
  required bool hasInstance,
  required bool settingEnabled,
  required bool botRunning,
  required bool hasOwner,
  required bool botReady,
  required bool bridgeEnabled,
  required bool bridgeConnected,
  required bool readyFallback,
}) {
  if (!hasInstance) return ChatAvailability.noInstance;
  if (!settingEnabled) return ChatAvailability.disabled;
  if (!botRunning) return ChatAvailability.stopped;
  // 没有主人 QQ 就没有可以对应的聊天流：与其显示"在线"却发不出去，直接说明原因。
  if (!hasOwner) return ChatAvailability.noOwner;
  if (!bridgeEnabled) return ChatAvailability.needsRestart;
  if (!bridgeConnected || (!botReady && !readyFallback)) {
    return ChatAvailability.starting;
  }
  return ChatAvailability.ready;
}

/// 顶栏状态行的文字。Bot 在线时顺带说明 QQ 那一侧通没通。
String chatStatusLabel({
  required ChatAvailability availability,
  required bool protocolConnected,
  required bool? qqOnline,
}) =>
    switch (availability) {
      ChatAvailability.ready => switch ((protocolConnected, qqOnline)) {
          (true, false) => '在线 · QQ 未登录',
          (true, _) => '在线 · 同步到 QQ',
          (false, _) => '在线 · 仅本机',
        },
      ChatAvailability.starting => '启动中',
      ChatAvailability.disabled || ChatAvailability.needsRestart => '未启用',
      ChatAvailability.noOwner => '未配置主人 QQ',
      ChatAvailability.noInstance => '暂无实例',
      ChatAvailability.stopped => '未运行',
    };

/// 把新到的消息并进现有列表。
///
/// 按去重键合并，按时间升序排（时间相同的保持原有先后），尾部截断到
/// [limit] 条。正在发送的那条还没进 Bot，不参与去重。
List<ChatEntry> mergeChatMessages(
  List<ChatEntry> entries,
  Iterable<ChatMessage> incoming, {
  required int limit,
}) {
  final seen = <String>{
    for (final entry in entries)
      if (entry.sendState != ChatSendState.sending) entry.message.dedupeKey,
  };
  final merged = <ChatEntry>[...entries];
  for (final message in incoming) {
    if (!seen.add(message.dedupeKey)) continue;
    merged.add(
      ChatEntry(
        id: 'remote-${message.dedupeKey}',
        message: message,
        sendState: message.origin == ChatOrigin.app ? ChatSendState.sent : null,
      ),
    );
  }
  // Dart 的排序不保证稳定，带上原来的下标做次序，时间相同的才不会互换。
  final indexed = <(int, ChatEntry)>[
    for (var index = 0; index < merged.length; index++) (index, merged[index]),
  ];
  final overflow = merged.length - limit;
  return <ChatEntry>[
    for (final item in (indexed..sort(_byTimeThenOrder))) item.$2,
  ].skip(overflow > 0 ? overflow : 0).toList(growable: false);
}

int _byTimeThenOrder((int, ChatEntry) a, (int, ChatEntry) b) {
  final byTime = a.$2.message.time.compareTo(b.$2.message.time);
  return byTime != 0 ? byTime : a.$1.compareTo(b.$1);
}

// ── 图片和引用 ──

/// 引用一条消息时给人看的文字：去掉图片占位。有没有图由引用条另说。
String chatQuoteTextOf(String text) =>
    text.replaceAll(chatImagePlaceholder, '');

/// 引用 [message] 时交给代理的东西：它说了什么、有没有图，以及引用它要用的 ID。
ChatQuote? chatQuoteFor(ChatMessage? message) {
  if (message == null) return null;
  return ChatQuote(
    role: message.role,
    text: chatQuoteTextOf(message.text),
    hasImage: message.images.isNotEmpty,
    messageId: message.messageId,
    messageLocal: message.messageLocal,
  );
}

/// 窗口发出的那条消息当初输入的文字：去掉跟着图片加在末尾的占位。
///
/// 只去末尾那几个。用户自己敲了一串 `[图片]` 的话，它们留在原处。
String chatTypedTextOf(ChatMessage message) {
  var end = message.text.length;
  for (var index = 0; index < message.images.length; index++) {
    if (!message.text.substring(0, end).endsWith(chatImagePlaceholder)) break;
    end -= chatImagePlaceholder.length;
  }
  return message.text.substring(0, end);
}

/// 消息正文拆出来的一段：文字，或者一张图。
sealed class ChatContentPart {
  const ChatContentPart();
}

@immutable
class ChatTextPart extends ChatContentPart {
  const ChatTextPart(this.text);

  final String text;

  @override
  bool operator ==(Object other) => other is ChatTextPart && other.text == text;

  @override
  int get hashCode => text.hashCode;

  @override
  String toString() => 'ChatTextPart($text)';
}

@immutable
class ChatImagePart extends ChatContentPart {
  const ChatImagePart(this.image);

  final ChatImage image;

  @override
  bool operator ==(Object other) =>
      other is ChatImagePart && other.image == image;

  @override
  int get hashCode => image.hashCode;

  @override
  String toString() => 'ChatImagePart($image)';
}

/// 把消息正文拆成一段一段：占位换回图片，文字还是文字。
///
/// 第 n 个占位对应 [ChatMessage.images] 里第 n 张图。占位比图多时，多出来的仍是
/// 文字 `[图片]`（没取到的图）；图比占位多时（正文太长被截掉了）接在最后。
/// 相邻的文字合成一段，选起来、读起来都是连着的。
List<ChatContentPart> chatContentParts(ChatMessage message) {
  final chunks = message.text.split(chatImagePlaceholder);
  final parts = <ChatContentPart>[];
  var used = 0;
  void addText(String text) {
    if (text.isEmpty) return;
    final last = parts.lastOrNull;
    if (last is ChatTextPart) {
      parts[parts.length - 1] = ChatTextPart('${last.text}$text');
      return;
    }
    parts.add(ChatTextPart(text));
  }

  for (var index = 0; index < chunks.length; index++) {
    addText(chunks[index]);
    // 最后一段后面没有占位。
    if (index == chunks.length - 1) break;
    if (used < message.images.length) {
      parts.add(ChatImagePart(message.images[used++]));
    } else {
      addText(chatImagePlaceholder);
    }
  }
  for (; used < message.images.length; used++) {
    parts.add(ChatImagePart(message.images[used]));
  }
  return parts;
}

/// 远程图片下载下来之后，在图片目录里的文件名主干。
///
/// 由地址算出来：同一个地址只存一份，重启之后也找得回来。是两段互不相关的
/// 32 位哈希拼起来的，只为了认出"同一个地址"，不求密码学上的强度。
String chatImageCacheStem(String url) {
  var first = 0x811c9dc5;
  var second = 0x9747b28c;
  for (final byte in utf8.encode(url)) {
    // 每一步都截回 32 位：原生平台和网页上算出来的一样。
    first = ((first ^ byte) * 0x01000193) & 0xffffffff;
    second = ((second ^ byte) * 0x85ebca6b) & 0xffffffff;
    second ^= second >>> 15;
  }
  final a = first.toRadixString(16).padLeft(8, '0');
  final b = second.toRadixString(16).padLeft(8, '0');
  return '$a$b';
}

/// 按文件头认图片格式，返回扩展名（不带点）；认不出返回空串。
String chatImageExtension(List<int> head) {
  bool startsWith(List<int> signature) {
    if (head.length < signature.length) return false;
    for (var index = 0; index < signature.length; index++) {
      if (head[index] != signature[index]) return false;
    }
    return true;
  }

  if (startsWith(<int>[0xff, 0xd8, 0xff])) return 'jpg';
  if (startsWith(<int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) {
    return 'png';
  }
  if (startsWith(<int>[0x47, 0x49, 0x46, 0x38])) return 'gif';
  if (startsWith(<int>[0x52, 0x49, 0x46, 0x46]) &&
      head.length >= 12 &&
      ascii.decode(head.sublist(8, 12)) == 'WEBP') {
    return 'webp';
  }
  return '';
}

/// 留存的消息引用到的图片文件。
///
/// 本机图记文件名，远程图记下载之后的文件名主干（见 [chatImageCacheStem]）。
/// 清理图片目录时，不在这张表里的才是没人要的。
Set<String> chatReferencedImageKeys(Iterable<ChatEntry> entries) => <String>{
      for (final entry in entries)
        for (final image in entry.message.images)
          if (image.isLocal)
            image.name
          else
            chatImageCacheStem(image.url ?? ''),
    };

/// 同一方连续发送、间隔不超过这么久时，后面的消息不再重复头像。
const Duration chatMergeWindow = Duration(minutes: 5);

/// 聊天列表里的一个可展示项。
sealed class ChatItem {
  const ChatItem();
}

class ChatMessageItem extends ChatItem {
  const ChatMessageItem({
    required this.entry,
    required this.showAvatar,
    required this.showTime,
  });

  final ChatEntry entry;

  /// 是否显示头像；和上一条是同一方连续发送时为 false。
  final bool showAvatar;

  /// 是否显示时间。和上一条在同一分钟里时不重复标：时间已经标过了。
  final bool showTime;
}

class ChatDaySeparatorItem extends ChatItem {
  const ChatDaySeparatorItem(this.label);

  final String label;
}

/// 把消息列表变成聊天列表的展示项：插入日期分隔，合并同一方的连续消息，
/// 同一分钟里的连续消息只标一次时间。
///
/// [now] 是判断"今天""昨天"的基准，默认取当前时间；测试里传固定值。
List<ChatItem> buildChatListItems(
  List<ChatEntry> entries, {
  DateTime? now,
}) {
  final items = <ChatItem>[];
  final today = now ?? DateTime.now();
  ChatEntry? previous;
  for (final entry in entries) {
    final time = entry.message.time;
    final last = previous;
    if (last == null || !_isSameDay(last.message.time, time)) {
      // 一天的第一条：前面放日期分隔，头像和时间都标。
      items
        ..add(ChatDaySeparatorItem(formatChatDay(time, now: today)))
        ..add(
          ChatMessageItem(entry: entry, showAvatar: true, showTime: true),
        );
      previous = entry;
      continue;
    }
    // 到这里上一条一定有值，而且和这一条在同一天。
    final mergedWithLast = last.message.role == entry.message.role &&
        !last.sendState.isUnfinished &&
        time.difference(last.message.time) <= chatMergeWindow;
    items.add(
      ChatMessageItem(
        entry: entry,
        showAvatar: !mergedWithLast,
        // 上一条没发完（发送中、失败）时重新标时间：这一条可能是重发的。
        showTime: !_isSameMinute(last.message.time, time) ||
            last.sendState.isUnfinished,
      ),
    );
    previous = entry;
  }
  return items;
}

extension on ChatSendState? {
  /// 发送中和发送失败的这条不算"上一条"：紧接着重发的那条要重新带头像。
  bool get isUnfinished =>
      this == ChatSendState.sending || this == ChatSendState.failed;
}

bool _isSameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

bool _isSameMinute(DateTime a, DateTime b) =>
    _isSameDay(a, b) && a.hour == b.hour && a.minute == b.minute;

/// 日期分隔条上的文字：今天、昨天，或者具体日期。
String formatChatDay(DateTime time, {required DateTime now}) {
  if (_isSameDay(time, now)) return '今天';
  final yesterday = now.subtract(const Duration(days: 1));
  if (_isSameDay(time, yesterday)) return '昨天';
  final monthAndDay = '${time.month}月${time.day}日';
  return time.year == now.year ? monthAndDay : '${time.year}年$monthAndDay';
}

/// 消息旁边的时间，形如 `20:41`。
String formatChatTime(DateTime time) =>
    '${time.hour.toString().padLeft(2, '0')}:'
    '${time.minute.toString().padLeft(2, '0')}';
