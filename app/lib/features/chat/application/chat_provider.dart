import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show immutable, listEquals;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mofox_android/core/platform/platform_gateway.dart';
import 'package:mofox_android/core/runtime/runtime_bridge.dart';
import 'package:mofox_android/core/utils/app_logger.dart';
import 'package:mofox_android/features/chat/application/chat_avatar_image.dart';
import 'package:mofox_android/features/chat/application/chat_history_store.dart';
import 'package:mofox_android/features/chat/application/chat_image_cache.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/dashboard/application/process_console_provider.dart';
import 'package:mofox_android/features/instance/application/instance_repository.dart';
import 'package:mofox_android/features/instance/domain/instance.dart';
import 'package:mofox_android/features/settings/application/app_settings_provider.dart';

/// 聊天窗口的状态。
///
/// 是值对象：内容没变时 provider 不通知，免得状态轮询让页面反复重建。
@immutable
class ChatState {
  const ChatState({
    required this.instanceId,
    required this.title,
    required this.entries,
    required this.bridge,
    required this.availability,
    required this.noticeDismissed,
    this.imageDir,
    this.draftImages = const <String>[],
    this.replyTo,
    this.ownerAvatar,
    this.botAvatar,
    this.avatarBusy = false,
  });

  /// 聊天窗口当前对应的实例；一个实例都没有时为 null。
  final String? instanceId;

  /// 顶栏显示的名字：Bot 昵称。
  final String title;
  final List<ChatEntry> entries;
  final ChatBridgeStatus bridge;
  final ChatAvailability availability;

  /// 用户是否关掉了顶部的说明条。
  final bool noticeDismissed;

  /// 聊天图片目录的绝对路径。还没定下实例时为 null；这时发不了图、也存不了图。
  final String? imageDir;

  /// 选好了还没发出去的图片（聊天图片目录里的文件名）。
  final List<String> draftImages;

  /// 正要引用的那条消息；没在引用时为 null。
  final ChatEntry? replyTo;

  /// 换过的头像（PNG 的内容）；没换过时为 null，显示默认的文字头像。
  ///
  /// 主人的头像哪个实例都用同一份，Bot 的每个实例一份。只在聊天窗口里显示，
  /// 和 QQ 上的头像没有关系。
  final Uint8List? ownerAvatar;
  final Uint8List? botAvatar;

  /// 正在把选中的图做成头像。
  final bool avatarBusy;

  bool get canSend => availability == ChatAvailability.ready;

  /// 还能不能再选图。
  bool get canPickImages => draftImages.length < chatMaxSendImages;

  /// 现在能不能换头像：选中的图要先放进这个实例的图片目录。
  bool get canChangeAvatars => imageDir != null;

  /// 发出去时交给代理的引用，也是预览条上显示的东西。
  ChatQuote? get replyQuote => chatQuoteFor(replyTo?.message);

  /// 一张本机图片的完整路径。
  String? imagePathFor(ChatImage image) =>
      image.isLocal && imageDir != null ? '$imageDir/${image.name}' : null;

  String get statusLabel => chatStatusLabel(
        availability: availability,
        protocolConnected: bridge.protocolConnected,
        qqOnline: bridge.qqOnline,
      );

  @override
  bool operator ==(Object other) =>
      other is ChatState &&
      other.instanceId == instanceId &&
      other.title == title &&
      other.bridge == bridge &&
      other.availability == availability &&
      other.noticeDismissed == noticeDismissed &&
      other.imageDir == imageDir &&
      listEquals(other.draftImages, draftImages) &&
      other.replyTo?.id == replyTo?.id &&
      // 消息列表没变时保持同一个引用，所以比引用就够了。
      identical(other.entries, entries) &&
      // 头像同理：没换过就是同一份内容。
      identical(other.ownerAvatar, ownerAvatar) &&
      identical(other.botAvatar, botAvatar) &&
      other.avatarBusy == avatarBusy;

  @override
  int get hashCode => Object.hash(
        instanceId,
        title,
        bridge,
        availability,
        noticeDismissed,
        imageDir,
        draftImages.length,
        replyTo?.id,
        identityHashCode(entries),
        identityHashCode(ownerAvatar),
        identityHashCode(botAvatar),
        avatarBusy,
      );
}

class ChatNotifier extends Notifier<ChatState> {
  /// 适配器连上之后，就绪日志迟迟没出现时，等这么久就当作 Bot 已就绪。
  ///
  /// 就绪日志的文案将来可能变；没有这个兜底，窗口会一直卡在"启动中"。
  static const Duration _readyFallbackDelay = Duration(seconds: 45);

  /// 消息落盘前的等待时间，合并连续到来的消息。
  static const Duration _saveDelay = Duration(seconds: 2);

  /// 聊天桥状态的轮询间隔。状态变化会实时推送，轮询只是防漏。
  static const Duration _pollInterval = Duration(seconds: 5);

  /// 在 build 里取一次记下来：整个 provider 被丢弃时要靠它把消息落盘，
  /// 那时候已经不能再向容器要东西了。
  late ChatHistoryStore _store;

  StreamSubscription<ChatBridgeEvent>? _events;
  Timer? _pollTimer;
  Timer? _readyFallbackTimer;
  Timer? _saveTimer;

  /// 上一次 build 留下的订阅和定时器已经收掉。每次重新 build 时复位。
  bool _disposed = false;
  bool _dirty = false;
  bool _readyFallback = false;
  bool _restoredLastInstance = false;
  int _loadGeneration = 0;
  int _nextLocalId = 0;

  /// 最近一次显示过的实例，没有在跑的 Bot 时沿用。
  String? _lastInstanceId;

  /// 当前实例最近一次清除聊天记录的时刻；null 表示没清除过。
  DateTime? _clearedAt;

  /// 当前已载入消息的实例。
  String? _loadedInstanceId;
  List<ChatEntry> _entries = const <ChatEntry>[];
  ChatBridgeStatus _bridge = ChatBridgeStatus.disabled;

  /// 当前实例的聊天图片目录。
  String? _imageDir;
  List<String> _draftImages = const <String>[];
  ChatEntry? _replyTo;

  /// 两边换过的头像。主人的那份读过一次之后就不用再读。
  Uint8List? _ownerAvatar;
  Uint8List? _botAvatar;
  bool _ownerAvatarLoaded = false;
  bool _avatarBusy = false;

  @override
  ChatState build() {
    _disposed = false;
    _store = ref.read(chatHistoryStoreProvider);
    ref.onDispose(() {
      _disposed = true;
      _events?.cancel();
      _events = null;
      _pollTimer?.cancel();
      _readyFallbackTimer?.cancel();
      _saveTimer?.cancel();
      _saveTimer = null;
      _flush();
    });

    // 只取用得着的几片：进程状态每几秒刷新一次，整个地监听会让这里跟着重建。
    final activeInstanceId = ref.watch(
      processConsoleProvider.select((console) => console.activeInstanceId),
    );
    ref.watch(
      processConsoleProvider
          .select((console) => console.botStatus == 'running'),
    );
    ref.watch(
      processConsoleProvider.select((console) => console.botReady),
    );
    // 设置里的开关：变了要重新判定能不能聊天（下面的 compose 会读到它）。
    ref.watch(
      appSettingsProvider.select(
        (settings) => settings.valueOrNull?.chatBridgeEnabled ?? true,
      ),
    );
    // 说明条点过「不再显示」就不再出现，这个标记存在设置里。
    ref.watch(
      appSettingsProvider.select(
        (settings) => settings.valueOrNull?.chatNoticeDismissed ?? false,
      ),
    );
    final instances = ref.watch(
      instancesProvider.select(
        (value) => value.valueOrNull ?? const <Instance>[],
      ),
    );

    // 跟着正在运行的实例；没有在跑的就沿用上次的。
    var instanceId = activeInstanceId;
    if (instanceId != null && !_contains(instances, instanceId)) {
      instanceId = null;
    }
    if (instanceId == null) {
      final last = _lastInstanceId;
      if (last != null && _contains(instances, last)) {
        instanceId = last;
      } else if (instances.isNotEmpty && !_restoredLastInstance) {
        // 冷启动后还没有在跑的 Bot：去磁盘上找最近聊过的那个实例。
        unawaited(_restoreLastInstance(instances));
      }
    }
    _lastInstanceId = instanceId;

    if (instanceId != _loadedInstanceId) {
      final previous = _loadedInstanceId;
      if (previous != null) unawaited(_store.save(previous, _entries));
      _loadedInstanceId = instanceId;
      _entries = const <ChatEntry>[];
      _clearedAt = null;
      // 选好的图和要引用的消息都是对着上一个实例的。
      _draftImages = const <String>[];
      _replyTo = null;
      // Bot 的头像也是。主人的头像不分实例，留着。
      _botAvatar = null;
      _avatarBusy = false;
      _loadGeneration++;
      unawaited(_load(instanceId));
      unawaited(_resolveImageDir(instanceId, _loadGeneration));
      unawaited(_loadAvatars(instanceId, _loadGeneration));
    }

    _events = ref.read(runtimeBridgeProvider).chatEvents().listen(
      _onBridgeEvent,
      onError: (Object error) {
        appLogger.w('chat: 聊天桥事件流异常: $error');
      },
    );
    ref.listen<ProcessConsoleState>(processConsoleProvider, (previous, next) {
      // Bot 起停之后聊天桥的状态会变，主动对一次，不等下一次轮询。
      if (previous?.botStatus != next.botStatus) {
        unawaited(_refreshBridge());
      }
    });
    _pollTimer = Timer.periodic(
      _pollInterval,
      (_) => unawaited(_refreshBridge()),
    );
    unawaited(_refreshBridge());
    return _compose();
  }

  /// 输入栏的「发送」：带上选好的图片和要引用的消息。
  ///
  /// 发不出去的话（Bot 没就绪）什么都不动，选好的图还在。
  Future<void> submit(String text) async {
    if (text.trim().isEmpty && _draftImages.isEmpty) return;
    if (!state.canSend) return;
    final images = _draftImages;
    final reply = chatQuoteFor(_replyTo?.message);
    // 图片从此归那条消息了，不再算待发送的。
    _draftImages = const <String>[];
    _replyTo = null;
    _publish();
    await send(text, imageNames: images, reply: reply);
  }

  /// 窗口发消息。先在列表里占位，交给 Bot 之后再换成它记下的那条。
  ///
  /// [imageNames] 是已经在聊天图片目录里的图片；[reply] 是要引用的消息。
  Future<void> send(
    String text, {
    List<String> imageNames = const <String>[],
    ChatQuote? reply,
  }) async {
    if (!state.canSend) return;
    final trimmed = text.trim();
    if (trimmed.isEmpty && imageNames.isEmpty) return;
    final id = 'local-${_nextLocalId++}';
    _entries = <ChatEntry>[
      ..._entries,
      ChatEntry(
        id: id,
        message: ChatMessage(
          role: ChatRole.owner,
          // 和代理记下的那条一个样子：图片排在文字后面，各占一个占位。
          text: trimmed + chatImagePlaceholder * imageNames.length,
          time: DateTime.now(),
          origin: ChatOrigin.app,
          images: <ChatImage>[
            for (final name in imageNames) ChatImage(name: name),
          ],
          quote: reply,
        ),
        sendState: ChatSendState.sending,
      ),
    ];
    _publish();

    final ChatSendResult result;
    try {
      result = await ref
          .read(runtimeBridgeProvider)
          .chatSend(trimmed, imageNames: imageNames, reply: reply);
    } catch (error) {
      appLogger.w('chat: 发送失败: $error');
      if (!_disposed) _settle(id, ChatSendResult.failed('发送失败：$error'));
      return;
    }
    if (_disposed) return;
    _settle(id, result);
  }

  /// 重发一条没发出去的消息。图片和引用都照旧。
  Future<void> retry(String entryId) async {
    for (final entry in _entries) {
      if (entry.id == entryId && entry.sendState == ChatSendState.failed) {
        final message = entry.message;
        _entries = _entries
            .where((candidate) => candidate.id != entryId)
            .toList(growable: false);
        await send(
          chatTypedTextOf(message),
          imageNames: <String>[
            for (final image in message.images)
              if (image.isLocal) image.name,
          ],
          reply: message.quote,
        );
        return;
      }
    }
  }

  /// 用系统界面选图，选中的加进待发送的图片里。
  ///
  /// 返回没能加入的张数（太大、不是图片、读不出来，或者超出了张数）。
  /// 选图界面打不开时抛出异常，由页面提示。
  Future<int> pickImages() async {
    final dir = _imageDir;
    final room = chatMaxSendImages - _draftImages.length;
    if (dir == null || room <= 0) return 0;
    final picked = await ref
        .read(platformGatewayProvider)
        .pickImages(dir: dir, limit: room);
    if (!_disposed && _imageDir == dir) {
      _draftImages = <String>[..._draftImages, ...picked.names];
      _publish();
    } else {
      for (final name in picked.names) {
        unawaited(_deleteImageFile(dir, name));
      }
    }
    return picked.failed;
  }

  /// 从待发送的图片里撤掉一张。它是专为发送挑出来的，没有哪条消息引用它。
  void removeDraftImage(String name) {
    if (!_draftImages.contains(name)) return;
    _draftImages = <String>[
      for (final image in _draftImages)
        if (image != name) image,
    ];
    _publish();
    final dir = _imageDir;
    if (dir != null) unawaited(_deleteImageFile(dir, name));
  }

  /// 开始引用一条消息；传 null 取消。
  void setReply(ChatEntry? entry) {
    if (entry?.id == _replyTo?.id) return;
    _replyTo = entry;
    _publish();
  }

  /// 把一张图存进相册。远程图先确保下到了本机。
  Future<SavedImage> saveImage(ChatImage image) async {
    final dir = _imageDir;
    if (dir == null) return const SavedImage(error: '图片目录还没准备好');
    final String path;
    if (image.isLocal) {
      path = '$dir/${image.name}';
    } else {
      final url = image.url;
      final name = url == null
          ? null
          : await ref.read(chatImageCacheProvider.notifier).fetch(url);
      if (name == null) return const SavedImage(error: '图片还没下载好');
      path = '$dir/$name';
    }
    try {
      return await ref.read(platformGatewayProvider).saveImageToGallery(path);
    } on PlatformException catch (error) {
      return SavedImage(error: error.message ?? '保存失败');
    }
  }

  /// 换头像：打开系统的选图界面，把选中的那张做成头像。
  ///
  /// 两边都由主人来换。Bot 那边只是这个窗口里的样子，不碰它在 QQ 上的头像。
  ///
  /// 返回没能换上的原因；换上了、或者主人没选就回来了，是 null。
  /// 选图界面打不开时抛 [PlatformException]，由面板提示。
  Future<String?> changeAvatar(ChatRole role) async {
    final dir = _imageDir;
    final instanceId = _loadedInstanceId;
    final generation = _loadGeneration;
    if (dir == null || instanceId == null) {
      return '聊天窗口还没准备好，稍后再试';
    }
    // 原生层把选中的图拷进聊天图片目录，交回来的是文件名。做完头像这份原件
    // 就没用了，删掉，免得当成没人要的聊天图片多留一阵。
    final picked =
        await ref.read(platformGatewayProvider).pickImages(dir: dir, limit: 1);
    if (_disposed || generation != _loadGeneration) {
      _discardPicked(dir, picked.names);
      return null;
    }
    if (picked.names.length != 1) {
      // 没选（或者选的读不出来、太大）时原生层一张都没拷进来。选多了的话
      // 用的是头一张，不算失败。
      return picked.failed > 0
          ? '这张图没能用上：只支持 JPG、PNG、GIF、WebP，单张不超过 20 MB'
          : null;
    }

    final staged = File('$dir/${picked.names.single}');
    _avatarBusy = true;
    _publish();
    try {
      final avatar = await makeChatAvatar(await staged.readAsBytes());
      if (_disposed) return null;
      if (!await _store.saveAvatar(role, instanceId, avatar.bytes)) {
        return '头像没存上，再试一次';
      }
      if (_disposed) return null;
      // Bot 的头像只属于选它时的那个实例，处理途中换了实例就不算数了。
      // 主人的头像不分实例，换了也照样换上。
      if (generation != _loadGeneration && role != ChatRole.owner) return null;
      _setAvatar(role, avatar.bytes);
      return null;
    } on ChatAvatarDecodeException {
      return '这张图读不出来，换一张试试';
    } on FileSystemException {
      return '这张图读不出来，换一张试试';
    } finally {
      unawaited(_deleteImageFile(dir, picked.names.single));
      if (!_disposed) {
        // 处理途中换了实例：忙不忙归新的那一轮管，这里只把该发布的发布出去。
        if (generation == _loadGeneration) _avatarBusy = false;
        _publish();
      }
    }
  }

  /// 恢复默认头像（Bot 是昵称的第一个字，主人是"我"）。
  Future<void> resetAvatar(ChatRole role) async {
    final instanceId = _loadedInstanceId;
    final generation = _loadGeneration;
    if (instanceId == null || _avatarOf(role) == null) return;
    await _store.deleteAvatar(role, instanceId);
    if (_disposed) return;
    // 同上：主人的头像不分实例，处理途中换了实例也照样恢复。
    if (generation != _loadGeneration && role != ChatRole.owner) return;
    _setAvatar(role, null);
    _publish();
  }

  void _discardPicked(String dir, List<String> names) {
    for (final name in names) {
      unawaited(_deleteImageFile(dir, name));
    }
  }

  Uint8List? _avatarOf(ChatRole role) =>
      role == ChatRole.owner ? _ownerAvatar : _botAvatar;

  void _setAvatar(ChatRole role, Uint8List? bytes) {
    if (role == ChatRole.owner) {
      _ownerAvatar = bytes;
      // 换过、恢复过都算"读过了"，省得启动时读盘的结果回头把它盖掉。
      _ownerAvatarLoaded = true;
    } else {
      _botAvatar = bytes;
    }
  }

  Future<void> _deleteImageFile(String dir, String name) async {
    try {
      final file = File('$dir/$name');
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException catch (error) {
      appLogger.w('chat: 删除聊天图片失败: $error');
    }
  }

  /// 关掉顶部的说明条。标记存进设置，重启之后也不会再出现。
  void dismissNotice() {
    unawaited(ref.read(appSettingsProvider.notifier).setChatNoticeDismissed());
  }

  /// 清除当前实例在本机留存的聊天记录，图片目录整个清掉。
  Future<void> clearHistory() async {
    final instanceId = _loadedInstanceId;
    if (instanceId == null) return;
    // 代理还记着 Bot 本次运行期间的消息，切走再切回时会把它们取回来。
    // 记下清除的时刻，早于它的不再合并。
    _clearedAt = DateTime.now();
    _entries = const <ChatEntry>[];
    _draftImages = const <String>[];
    _replyTo = null;
    _dirty = false;
    _saveTimer?.cancel();
    _saveTimer = null;
    _publish();
    await _store.deleteImages(instanceId);
    await _store.save(instanceId, _entries);
  }

  // ── 内部 ──

  ChatState _compose() {
    final console = ref.read(processConsoleProvider);
    final settingEnabled =
        ref.read(appSettingsProvider).valueOrNull?.chatBridgeEnabled ?? true;
    final instances =
        ref.read(instancesProvider).valueOrNull ?? const <Instance>[];
    final instanceId = _loadedInstanceId;
    final instance = instanceId == null
        ? null
        : instances
            .where((candidate) => candidate.id == instanceId)
            .firstOrNull;
    return ChatState(
      instanceId: instanceId,
      title: instance == null || instance.botNickname.trim().isEmpty
          ? (instance?.name ?? '')
          : instance.botNickname,
      entries: _entries,
      bridge: _bridge,
      imageDir: _imageDir,
      draftImages: _draftImages,
      replyTo: _replyTo,
      ownerAvatar: _ownerAvatar,
      botAvatar: _botAvatar,
      avatarBusy: _avatarBusy,
      availability: chatAvailabilityFor(
        hasInstance: instanceId != null,
        settingEnabled: settingEnabled,
        botRunning:
            instanceId != null && console.botStatusFor(instanceId) == 'running',
        hasOwner: instance != null && instance.ownerQq.trim().isNotEmpty,
        botReady: console.botReady,
        bridgeEnabled: _bridge.enabled,
        bridgeConnected: _bridge.upstreamConnected,
        readyFallback: _readyFallback,
      ),
      noticeDismissed:
          ref.read(appSettingsProvider).valueOrNull?.chatNoticeDismissed ??
              false,
    );
  }

  void _publish() {
    if (_disposed) return;
    final next = _compose();
    if (next != state) state = next;
  }

  Future<void> _restoreLastInstance(List<Instance> instances) async {
    _restoredLastInstance = true;
    final latest =
        await _store.latestInstanceId(instances.map((instance) => instance.id));
    if (_disposed || latest == null) return;
    _lastInstanceId = latest;
    ref.invalidateSelf();
  }

  Future<void> _load(String? instanceId) async {
    if (instanceId == null) return;
    final generation = _loadGeneration;
    final stored = await _store.load(instanceId);
    if (_disposed || generation != _loadGeneration) return;
    _entries = stored;
    _publish();
    await _pullRecent();
    // 记录读出来了，才谈得上把旧消息告诉代理。
    unawaited(_seedProxy());
  }

  Future<void> _resolveImageDir(String? instanceId, int generation) async {
    if (instanceId == null) return;
    try {
      final dir = await ref.read(chatImageDirectoryProvider)(instanceId);
      if (_disposed || generation != _loadGeneration) return;
      Directory(dir).createSync(recursive: true);
      if (_disposed || generation != _loadGeneration) return;
      _imageDir = dir;
      _publish();
    } catch (error) {
      appLogger.w('chat: 找不到聊天图片目录: $error');
    }
  }

  /// 读出两边换过的头像。Bot 的跟着实例；主人的读过一次就记着，换实例不用重读。
  Future<void> _loadAvatars(String? instanceId, int generation) async {
    if (instanceId == null) return;
    final bot = await _store.loadAvatar(ChatRole.bot, instanceId);
    if (!_ownerAvatarLoaded) {
      final owner = await _store.loadAvatar(ChatRole.owner, instanceId);
      // 等着读盘的工夫主人已经换过了：以换过的为准。
      if (!_ownerAvatarLoaded) _setAvatar(ChatRole.owner, owner);
    }
    if (_disposed || generation != _loadGeneration) return;
    _botAvatar = bot;
    _publish();
  }

  /// 把代理这一轮记下的消息取回来，和本机留存的合并。
  Future<void> _pullRecent() async {
    final generation = _loadGeneration;
    // 代理记的是正在运行的那个 Bot 的消息；窗口显示的不是它就不合并。
    if (_loadedInstanceId == null || _loadedInstanceId != _activeInstanceId()) {
      return;
    }
    try {
      final recent = await ref.read(runtimeBridgeProvider).chatRecent();
      if (_disposed || generation != _loadGeneration || recent.isEmpty) return;
      final clearedAt = _clearedAt;
      _entries = mergeChatMessages(
        _entries,
        clearedAt == null
            ? recent
            : recent.where(
                (message) => message.time.isAfter(clearedAt),
              ),
        limit: chatHistoryLimit,
      );
      _markDirty();
      _publish();
    } catch (error) {
      appLogger.w('chat: 拉取最近消息失败: $error');
    }
  }

  Future<void> _refreshBridge() async {
    try {
      final status = await ref.read(runtimeBridgeProvider).chatStatus();
      if (_disposed) return;
      _applyBridgeStatus(status);
    } catch (error) {
      appLogger.w('chat: 读取聊天桥状态失败: $error');
    }
  }

  void _onBridgeEvent(ChatBridgeEvent event) {
    if (_disposed) return;
    switch (event) {
      case ChatBridgeMessageEvent(:final message):
        if (_loadedInstanceId == null ||
            _loadedInstanceId != _activeInstanceId()) {
          return;
        }
        _entries = mergeChatMessages(
          _entries,
          <ChatMessage>[message],
          limit: chatHistoryLimit,
        );
        _markDirty();
        _publish();
      case ChatBridgeStatusEvent(:final status):
        _applyBridgeStatus(status);
      case ChatBridgeMessageIdEvent(:final was, :final messageId):
        _applyMessageId(was, messageId);
    }
  }

  /// Bot 的一条回复在 QQ 上有了 ID：列表里那条换上新的。
  void _applyMessageId(int was, int messageId) {
    final index = _entries.indexWhere(
      (entry) => entry.message.messageLocal && entry.message.messageId == was,
    );
    if (index < 0) return;
    final entry = _entries[index];
    _entries = <ChatEntry>[
      ..._entries.sublist(0, index),
      entry.withMessage(entry.message.withMessageId(messageId)),
      ..._entries.sublist(index + 1),
    ];
    _markDirty();
    _publish();
  }

  void _applyBridgeStatus(ChatBridgeStatus status) {
    final wasConnected = _bridge.enabled && _bridge.upstreamConnected;
    final isConnected = status.enabled && status.upstreamConnected;
    final changed = status != _bridge;
    var fallbackChanged = false;
    _bridge = status;
    if (isConnected && !wasConnected) {
      // 适配器刚连上（Bot 刚启动或重启）：开始计就绪兜底的时间，
      // 把代理这一轮记下的消息取回来，并把旧消息告诉它。
      _startReadyFallback();
      unawaited(_pullRecent());
      unawaited(_seedProxy());
    } else if (!isConnected) {
      // 断开了：就绪兜底不再计时，下次连上重新计。状态也照常发出去，
      // 不然它停在旧的"已连接"，下次连上会被当成一直连着，上面的事都不做。
      _readyFallbackTimer?.cancel();
      fallbackChanged = _readyFallback;
      _readyFallback = false;
    }
    if (changed || fallbackChanged) _publish();
  }

  void _startReadyFallback() {
    _readyFallbackTimer?.cancel();
    _readyFallback = false;
    _readyFallbackTimer = Timer(_readyFallbackDelay, () {
      _readyFallback = true;
      _publish();
    });
  }

  void _settle(String localId, ChatSendResult result) {
    final message = result.ok ? result.message : null;
    if (message == null) {
      _entries = <ChatEntry>[
        for (final entry in _entries)
          if (entry.id == localId)
            entry.withSendState(ChatSendState.failed)
          else
            entry,
      ];
    } else if (_entries.any(
      (entry) =>
          entry.id != localId && entry.message.dedupeKey == message.dedupeKey,
    )) {
      // 这条消息已经从事件流先到了：去掉本地的占位，免得显示两条。
      // 占位自己不算：它和代理记下的那条偶尔连时间都一样，算进去的话
      // 这条消息会被整个拿掉。
      _entries = _entries
          .where((entry) => entry.id != localId)
          .toList(growable: false);
    } else {
      _entries = mergeChatMessages(
        <ChatEntry>[
          for (final entry in _entries)
            if (entry.id == localId)
              entry.withMessage(message, sendState: ChatSendState.sent)
            else
              entry,
        ],
        const <ChatMessage>[],
        limit: chatHistoryLimit,
      );
    }
    _markDirty();
    _publish();
  }

  void _markDirty() {
    _dirty = true;
    _saveTimer ??= Timer(_saveDelay, () {
      _saveTimer = null;
      _flush();
    });
  }

  void _flush() {
    final instanceId = _loadedInstanceId;
    if (!_dirty || instanceId == null) return;
    _dirty = false;
    unawaited(
      _store.save(
        instanceId,
        _entries,
        // 待发送的图片还没有消息引用，清理时别当成没人要的。
        keepImages: _draftImages.toSet(),
      ),
    );
  }

  /// 把聊天记录里还认得出 ID 的消息告诉代理。
  ///
  /// 代理的消息表只在内存里，Bot 每次连上来是空的；而 Bot 自己的聊天历史还在，
  /// 它回过头引用较早的窗口消息时要答得上来。Bot 没连着、或者窗口显示的不是
  /// 正在跑的那个实例时不用回灌。
  Future<void> _seedProxy() async {
    if (!_bridge.enabled ||
        !_bridge.upstreamConnected ||
        _loadedInstanceId == null ||
        _loadedInstanceId != _activeInstanceId()) {
      return;
    }
    final messages = <ChatMessage>[
      for (final entry in _entries)
        if (entry.message.messageId != 0) entry.message,
    ];
    if (messages.isEmpty) return;
    try {
      await ref.read(runtimeBridgeProvider).chatSeed(messages);
    } catch (error) {
      appLogger.w('chat: 把聊天记录告诉代理失败: $error');
    }
  }

  String? _activeInstanceId() =>
      ref.read(processConsoleProvider).activeInstanceId;

  static bool _contains(List<Instance> instances, String instanceId) =>
      instances.any((instance) => instance.id == instanceId);
}

final chatProvider = NotifierProvider<ChatNotifier, ChatState>(
  ChatNotifier.new,
);
