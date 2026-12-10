import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable;

/// 一条聊天消息属于谁。
enum ChatRole { bot, owner }

/// 一条消息从哪里来。
enum ChatOrigin {
  /// 聊天窗口发出。
  app,

  /// QQ 私聊里发出。
  qq,

  /// Bot 的回复。
  bot,
}

/// 窗口发出的消息的发送状态。
enum ChatSendState { sending, sent, failed }

/// 正文里图片的占位。
///
/// 能给人看的图另记在 [ChatMessage.images] 里，顺序和占位一致；多出来的占位是
/// 没取到的图（数据不是图片、太大、存不下），原样显示成 `[图片]` 两个字。
const String chatImagePlaceholder = '[图片]';

/// 一次最多发几张图。代理那边也是这个数。
const int chatMaxSendImages = 4;

/// 消息里的一张图片。
///
/// 要么是本机图片目录里的文件（[name] 非空），要么是要去下载的地址（[url] 非空）。
@immutable
class ChatImage {
  const ChatImage({this.name = '', this.url});

  final String name;
  final String? url;

  bool get isLocal => name.isNotEmpty;

  static ChatImage? tryFromMap(Map<Object?, Object?> map) {
    final name = _asString(map['name']) ?? '';
    final url = _asString(map['url']);
    if (name.isEmpty && url == null) return null;
    return ChatImage(name: name, url: url);
  }

  Map<String, Object?> toJson() => <String, Object?>{'name': name, 'url': url};

  @override
  bool operator ==(Object other) =>
      other is ChatImage && other.name == name && other.url == url;

  @override
  int get hashCode => Object.hash(name, url);

  @override
  String toString() => 'ChatImage(${isLocal ? name : url})';
}

/// 一条消息引用了另一条。
@immutable
class ChatQuote {
  const ChatQuote({
    required this.role,
    required this.text,
    required this.hasImage,
    this.messageId = 0,
    this.messageLocal = true,
  });

  /// 被引用的那条是谁说的。
  final ChatRole role;

  /// 被引用那条的文字，不带图片占位；有没有图看 [hasImage]。
  final String text;
  final bool hasImage;

  /// 被引用那条的 ID；0 表示不知道。窗口里重发这条消息时要原样交还给代理。
  final int messageId;

  /// [messageId] 是不是只在本机有意义（QQ 上没有那条消息）。
  final bool messageLocal;

  static ChatQuote? tryFromMap(Map<Object?, Object?> map) {
    final role = _parseEnum(_asString(map['role']), ChatRole.values);
    final text = _asString(map['text']);
    if (role == null || text == null) return null;
    return ChatQuote(
      role: role,
      text: text,
      hasImage: _asBool(map['hasImage']),
      messageId: _asInt(map['messageId']) ?? 0,
      messageLocal: map['messageLocal'] != false,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'role': role.name,
        'text': text,
        'hasImage': hasImage,
        'messageId': messageId,
        'messageLocal': messageLocal,
      };

  @override
  bool operator ==(Object other) =>
      other is ChatQuote &&
      other.role == role &&
      other.text == text &&
      other.hasImage == hasImage &&
      other.messageId == messageId &&
      other.messageLocal == messageLocal;

  @override
  int get hashCode =>
      Object.hash(role, text, hasImage, messageId, messageLocal);

  @override
  String toString() => 'ChatQuote(${role.name}, $text)';
}

/// 聊天窗口里的一条消息。
@immutable
class ChatMessage {
  const ChatMessage({
    required this.role,
    required this.text,
    required this.time,
    required this.origin,
    this.images = const <ChatImage>[],
    this.quote,
    this.messageId = 0,
    this.messageLocal = true,
  });

  final ChatRole role;

  /// 一行可读文本。图片的位置是 [chatImagePlaceholder] 占位，顺序和 [images] 一致。
  final String text;
  final DateTime time;
  final ChatOrigin origin;

  /// 消息里的图片，按正文里占位的先后排；正文里没有占位的（截断了）排在后面。
  final List<ChatImage> images;

  /// 它引用了谁；没引用时为 null。
  final ChatQuote? quote;

  /// 引用这条消息时交给代理的 ID；0 表示还不知道（这次更新之前的旧记录）。
  final int messageId;

  /// [messageId] 是不是只在本机有意义（QQ 上没有这条消息）。
  final bool messageLocal;

  /// 去重键。同一条消息会被"实时事件"和"缓冲补拉"各送到一次，靠它合并。
  ///
  /// 不用原生给的序号：Bot 每次重启序号都从 1 重新开始，跨运行不唯一。
  /// 也不含消息 ID：Bot 的回复在 QQ 上的 ID 是事后补上的，一变就认不出同一条了。
  String get dedupeKey =>
      '${role.name}|${time.millisecondsSinceEpoch}|$text|${images.length}'
      '|${quote?.role.name}|${quote?.text}';

  /// 换了 ID 的同一条消息（Bot 的回复在 QQ 上的 ID 到了）。
  ChatMessage withMessageId(int id) =>
      _copied(messageId: id, messageLocal: false);

  ChatMessage _copied({int? messageId, bool? messageLocal}) => ChatMessage(
        role: role,
        text: text,
        time: time,
        origin: origin,
        images: images,
        quote: quote,
        messageId: messageId ?? this.messageId,
        messageLocal: messageLocal ?? this.messageLocal,
      );

  /// 从原生层给的映射解析；结构不对时返回 null，调用方当作没有这条消息。
  static ChatMessage? tryFromMap(Map<Object?, Object?> map) {
    final role = _parseEnum(_asString(map['role']), ChatRole.values);
    final text = _asString(map['text']);
    final origin = _parseEnum(_asString(map['origin']), ChatOrigin.values);
    final time = _asInt(map['time']);
    if (role == null || text == null || origin == null || time == null) {
      return null;
    }
    final rawQuote = map['quote'];
    return ChatMessage(
      role: role,
      text: text,
      time: DateTime.fromMillisecondsSinceEpoch(time),
      origin: origin,
      images: _asMaps(map['images'])
          .map(ChatImage.tryFromMap)
          .whereType<ChatImage>()
          .toList(growable: false),
      quote: rawQuote is Map<Object?, Object?>
          ? ChatQuote.tryFromMap(rawQuote)
          : null,
      messageId: _asInt(map['messageId']) ?? 0,
      messageLocal: map['messageLocal'] != false,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'role': role.name,
        'text': text,
        'time': time.millisecondsSinceEpoch,
        'origin': origin.name,
        'images': <Object?>[for (final image in images) image.toJson()],
        if (quote != null) 'quote': quote!.toJson(),
        // 这次更新之前的记录没有这三样；默认值不必写出来。
        if (messageId != 0) 'messageId': messageId,
        if (!messageLocal) 'messageLocal': false,
      };

  static ChatMessage? tryFromJson(Object? json) {
    if (json is! Map<Object?, Object?>) return null;
    return tryFromMap(json);
  }
}

/// 聊天列表里的一行：一条消息加上它在本机的发送状态。
@immutable
class ChatEntry {
  const ChatEntry({required this.id, required this.message, this.sendState});

  /// 本机生成的唯一键。窗口发出的消息在发送前后内容会被替换，靠它定位。
  final String id;
  final ChatMessage message;

  /// 只有窗口发出的消息有发送状态。
  final ChatSendState? sendState;

  ChatEntry withMessage(ChatMessage next, {ChatSendState? sendState}) =>
      ChatEntry(id: id, message: next, sendState: sendState ?? this.sendState);

  ChatEntry withSendState(ChatSendState? next) =>
      ChatEntry(id: id, message: message, sendState: next);
}

/// 聊天桥（原生层的本地代理）的状态。
@immutable
class ChatBridgeStatus {
  const ChatBridgeStatus({
    this.enabled = false,
    this.upstreamConnected = false,
    this.listening = false,
    this.listenError,
    this.protocolConnected = false,
    this.qqOnline,
  });

  factory ChatBridgeStatus.fromMap(Map<Object?, Object?> map) =>
      ChatBridgeStatus(
        enabled: _asBool(map['enabled']),
        upstreamConnected: _asBool(map['upstreamConnected']),
        listening: _asBool(map['listening']),
        listenError: _asString(map['listenError']),
        protocolConnected: _asBool(map['protocolConnected']),
        qqOnline: _asNullableBool(map['qqOnline']),
      );

  /// 开关关闭，或 Bot 没在跑。
  static const ChatBridgeStatus disabled = ChatBridgeStatus();

  /// 设置里的开关是否开启。
  final bool enabled;

  /// 代理是否已连上 Bot 的 OneBot 适配器。
  final bool upstreamConnected;

  /// 代理是否正在监听 SnowLuma 要连的端口。
  final bool listening;

  /// 监听失败的原因（通常是端口被别的程序占用）。
  final String? listenError;

  /// SnowLuma 是否连着代理。
  final bool protocolConnected;

  /// SnowLuma 心跳里的 online；null 表示未知。
  final bool? qqOnline;

  @override
  bool operator ==(Object other) =>
      other is ChatBridgeStatus &&
      other.enabled == enabled &&
      other.upstreamConnected == upstreamConnected &&
      other.listening == listening &&
      other.listenError == listenError &&
      other.protocolConnected == protocolConnected &&
      other.qqOnline == qqOnline;

  @override
  int get hashCode => Object.hash(
        enabled,
        upstreamConnected,
        listening,
        listenError,
        protocolConnected,
        qqOnline,
      );
}

/// 原生层通过事件通道推来的聊天桥事件。
abstract class ChatBridgeEvent {
  const ChatBridgeEvent();

  const factory ChatBridgeEvent.message(ChatMessage message) =
      ChatBridgeMessageEvent;

  const factory ChatBridgeEvent.status(ChatBridgeStatus status) =
      ChatBridgeStatusEvent;

  const factory ChatBridgeEvent.messageId({
    required int was,
    required int messageId,
  }) = ChatBridgeMessageIdEvent;

  static ChatBridgeEvent? tryFromMap(Map<Object?, Object?> map) {
    switch (_asString(map['type'])) {
      case 'message':
        final payload = map['message'];
        if (payload is Map<Object?, Object?>) {
          final message = ChatMessage.tryFromMap(payload);
          if (message != null) return ChatBridgeEvent.message(message);
        }
      case 'status':
        final payload = map['status'];
        if (payload is Map<Object?, Object?>) {
          return ChatBridgeEvent.status(ChatBridgeStatus.fromMap(payload));
        }
      case 'messageId':
        final was = _asInt(map['was']);
        final messageId = _asInt(map['messageId']);
        if (was != null && messageId != null && messageId != 0) {
          return ChatBridgeEvent.messageId(was: was, messageId: messageId);
        }
    }
    return null;
  }
}

class ChatBridgeMessageEvent extends ChatBridgeEvent {
  const ChatBridgeMessageEvent(this.message);

  final ChatMessage message;
}

class ChatBridgeStatusEvent extends ChatBridgeEvent {
  const ChatBridgeStatusEvent(this.status);

  final ChatBridgeStatus status;
}

/// Bot 的一条回复在 QQ 上有了 ID。
///
/// 它是窗口里显示的那一刻还没发出去的回复，当时先用一个只在本机有意义的 ID
/// （[was]）；SnowLuma 回话之后，[messageId] 才是它在 QQ 上的 ID。
class ChatBridgeMessageIdEvent extends ChatBridgeEvent {
  const ChatBridgeMessageIdEvent({required this.was, required this.messageId});

  final int was;
  final int messageId;
}

/// 窗口发消息的结果。
class ChatSendResult {
  const ChatSendResult({required this.ok, this.message, this.error});

  /// 原生层没给出有效结果时用它。
  const ChatSendResult.failed(String this.error)
      : ok = false,
        message = null;

  final bool ok;

  /// 发送成功时原生层记下的那条消息。
  final ChatMessage? message;
  final String? error;

  static ChatSendResult? tryFromMap(Map<Object?, Object?> map) {
    final ok = _asBool(map['ok']);
    final payload = map['message'];
    final message = payload is Map<Object?, Object?>
        ? ChatMessage.tryFromMap(payload)
        : null;
    if (ok && message == null) return null;
    return ChatSendResult(
      ok: ok,
      message: message,
      error: _asString(map['error']),
    );
  }
}

T? _parseEnum<T extends Enum>(String? value, List<T> values) {
  for (final item in values) {
    if (item.name == value) return item;
  }
  return null;
}

String? _asString(Object? value) => value is String ? value : null;

int? _asInt(Object? value) => value is int ? value : null;

bool _asBool(Object? value) => value is bool && value;

bool? _asNullableBool(Object? value) => value is bool ? value : null;

/// 列表里的映射；不是列表、或者里面混了别的东西时，只要那些是映射的。
Iterable<Map<Object?, Object?>> _asMaps(Object? value) => value is List<Object?>
    ? value.whereType<Map<Object?, Object?>>()
    : const <Map<Object?, Object?>>[];

/// 把一行 JSON 解成对象；空行或坏行返回 null。聊天缓存按行存，坏一行不影响其余。
Map<Object?, Object?>? decodeJsonObjectLine(String line) {
  final trimmed = line.trim();
  if (trimmed.isEmpty) return null;
  try {
    final decoded = jsonDecode(trimmed);
    return decoded is Map<Object?, Object?> ? decoded : null;
  } on FormatException {
    return null;
  }
}
