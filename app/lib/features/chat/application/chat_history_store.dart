import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mofox_android/core/utils/app_logger.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:path_provider/path_provider.dart';

/// 每个实例在本机最多留存的聊天条数。
const int chatHistoryLimit = 500;

/// 聊天图片落盘之后至少留这么久。
///
/// 刚落盘的图可能还没被哪条留存的消息引用上（消息正在路上）。过了这个时间还没人
/// 引用，就是真的没人要了。
const Duration chatImageGracePeriod = Duration(minutes: 10);

String _safeInstanceId(String instanceId) =>
    instanceId.replaceAll(RegExp('[^A-Za-z0-9_-]'), '_');

/// 聊天记录和图片放在哪个目录下面。默认是应用的文档目录；测试里换成临时目录。
typedef ChatStorageRoot = Future<Directory> Function();

Future<Directory> _documentsDirectory() => getApplicationDocumentsDirectory();

/// 某个实例的聊天图片目录的绝对路径（应用私有目录下的 `chat/img/<实例ID>/`）。
Future<String> chatImageDirectoryFor(
  String instanceId, {
  ChatStorageRoot root = _documentsDirectory,
}) async {
  final base = await root();
  return '${base.path}/chat/img/${_safeInstanceId(instanceId)}';
}

/// 取图片目录的办法。单独抽成 provider，是为了测试里能换掉（那里没有 path_provider）。
final chatImageDirectoryProvider =
    Provider<Future<String> Function(String instanceId)>(
  (_) => chatImageDirectoryFor,
);

/// 聊天记录和聊天图片在本机的留存：每个实例一个记录文件（按行存 JSON）和一个
/// 图片目录。
///
/// 都在应用私有目录的 `chat/` 下，已被排除出系统备份。
class ChatHistoryStore {
  const ChatHistoryStore({ChatStorageRoot root = _documentsDirectory})
      : _root = root;

  final ChatStorageRoot _root;

  Future<File> _fileFor(String instanceId) async {
    final base = await _root();
    final name = _safeInstanceId(instanceId);
    return File('${base.path}/chat/$name.jsonl');
  }

  Future<Directory> _imageDirectoryFor(String instanceId) async {
    final base = await _root();
    return Directory(
      '${base.path}/chat/img/${_safeInstanceId(instanceId)}',
    );
  }

  Future<File> _avatarFile(ChatRole role, String instanceId) async {
    final base = await _root();
    // 主人的头像全局一份：几个实例里都是同一个人。Bot 的头像跟着实例。
    final name = role == ChatRole.owner ? 'owner' : _safeInstanceId(instanceId);
    return File('${base.path}/chat/avatar/$name.png');
  }

  /// 读某个角色换过的头像；没换过（或者文件读不了）时为 null。
  Future<Uint8List?> loadAvatar(ChatRole role, String instanceId) async {
    try {
      final file = await _avatarFile(role, instanceId);
      if (!file.existsSync()) return null;
      final bytes = await file.readAsBytes();
      return bytes.isEmpty ? null : bytes;
    } on FileSystemException catch (error) {
      appLogger.w('chat: 读取头像失败 role=${role.name}: $error');
      return null;
    }
  }

  /// 存某个角色的头像。先写临时文件再改名，同聊天记录一个道理。
  ///
  /// 存不上时返回 false：调用方不换头像，让人重试。
  Future<bool> saveAvatar(
    ChatRole role,
    String instanceId,
    Uint8List bytes,
  ) async {
    try {
      final file = await _avatarFile(role, instanceId);
      await file.parent.create(recursive: true);
      final temp = File('${file.path}.tmp');
      await temp.writeAsBytes(bytes, flush: true);
      await temp.rename(file.path);
      return true;
    } on FileSystemException catch (error) {
      appLogger.w('chat: 保存头像失败 role=${role.name}: $error');
      return false;
    }
  }

  /// 恢复默认头像：把换过的那个文件删掉。
  Future<void> deleteAvatar(ChatRole role, String instanceId) async {
    try {
      final file = await _avatarFile(role, instanceId);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException catch (error) {
      appLogger.w('chat: 删除头像失败 role=${role.name}: $error');
    }
  }

  /// 读出某个实例留存的消息。坏行跳过，不影响其余。
  Future<List<ChatEntry>> load(String instanceId) async {
    final entries = <ChatEntry>[];
    try {
      final file = await _fileFor(instanceId);
      if (!file.existsSync()) return entries;
      await for (final line in file
          .openRead()
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        final json = decodeJsonObjectLine(line);
        if (json == null) continue;
        final message = ChatMessage.tryFromJson(json);
        if (message == null) continue;
        entries.add(
          ChatEntry(
            id: 'history-${entries.length}',
            message: message,
            sendState: switch (json['failed']) {
              true => ChatSendState.failed,
              _ when message.origin == ChatOrigin.app => ChatSendState.sent,
              _ => null,
            },
          ),
        );
      }
    } on FileSystemException catch (error) {
      appLogger.w('chat: 读取聊天记录失败 instance=$instanceId: $error');
      return const <ChatEntry>[];
    } on FormatException {
      // 末尾有半截的多字节字符（保存到一半被杀），已经读出来的照常用。
    }
    return entries;
  }

  /// 把某个实例的消息整体写回。
  ///
  /// [keepImages] 是待发送的图片：还没有消息引用它们，清理时不能当没人要。
  Future<void> save(
    String instanceId,
    List<ChatEntry> entries, {
    Set<String> keepImages = const <String>{},
  }) async {
    try {
      final file = await _fileFor(instanceId);
      await file.parent.create(recursive: true);
      final buffer = StringBuffer();
      for (final entry in entries) {
        // 发送中的那条还没有结果，等有了结果再落盘。
        if (entry.sendState == ChatSendState.sending) continue;
        buffer.writeln(
          jsonEncode(<String, Object?>{
            ...entry.message.toJson(),
            if (entry.sendState == ChatSendState.failed) 'failed': true,
          }),
        );
      }
      // 先写临时文件再改名：写到一半被杀，主文件仍是上一份完整的内容。
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(buffer.toString(), flush: true);
      await temp.rename(file.path);
    } on FileSystemException catch (error) {
      appLogger.w('chat: 保存聊天记录失败 instance=$instanceId: $error');
      return;
    }
    await pruneImages(instanceId, entries, keepImages: keepImages);
  }

  /// 清掉没人要的聊天图片：留存的消息不引用、也不是待发送的，落盘又有一阵子了。
  Future<void> pruneImages(
    String instanceId,
    List<ChatEntry> entries, {
    Set<String> keepImages = const <String>{},
  }) async {
    try {
      final dir = await _imageDirectoryFor(instanceId);
      if (!dir.existsSync()) return;
      final referenced = chatReferencedImageKeys(entries);
      final deadline = DateTime.now().subtract(chatImageGracePeriod);
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        // 远程图下载下来之后以 <主干>.<扩展名> 存，消息里只有地址能对上主干。
        // 写到一半的 `.part` 不算数：下完会改名的，没改名的就是不要的。
        final wanted = !name.endsWith('.part') &&
            (keepImages.contains(name) ||
                referenced.contains(name) ||
                referenced.contains(name.split('.').first));
        if (wanted) continue;
        if (entity.lastModifiedSync().isBefore(deadline)) {
          entity.deleteSync();
        }
      }
    } on FileSystemException catch (error) {
      appLogger.w('chat: 清理聊天图片失败 instance=$instanceId: $error');
    }
  }

  /// 删除实例时调用，把它的聊天记录、图片和 Bot 的头像一并清掉。
  /// 主人的头像别的实例还在用，不动。
  Future<void> delete(String instanceId) async {
    try {
      final file = await _fileFor(instanceId);
      if (file.existsSync()) file.deleteSync();
      final images = await _imageDirectoryFor(instanceId);
      if (images.existsSync()) images.deleteSync(recursive: true);
      final avatar = await _avatarFile(ChatRole.bot, instanceId);
      if (avatar.existsSync()) avatar.deleteSync();
    } on FileSystemException catch (error) {
      appLogger.w('chat: 删除聊天记录失败 instance=$instanceId: $error');
    }
  }

  /// 清除聊天记录时调用：图片整个目录一起清掉（待发送的也在里面，一并作废）。
  ///
  /// 头像不在图片目录里，是用户挑的样子而不是聊天内容，不清。
  Future<void> deleteImages(String instanceId) async {
    try {
      final images = await _imageDirectoryFor(instanceId);
      if (images.existsSync()) images.deleteSync(recursive: true);
    } on FileSystemException catch (error) {
      appLogger.w('chat: 删除聊天图片失败 instance=$instanceId: $error');
    }
  }

  /// 给定实例里最近有聊天记录的那个；都没有时返回 null。
  Future<String?> latestInstanceId(Iterable<String> instanceIds) async {
    String? latest;
    DateTime? latestModified;
    for (final instanceId in instanceIds) {
      try {
        final file = await _fileFor(instanceId);
        if (!file.existsSync()) continue;
        final modified = file.lastModifiedSync();
        if (latestModified == null || modified.isAfter(latestModified)) {
          latestModified = modified;
          latest = instanceId;
        }
      } on FileSystemException {
        continue;
      }
    }
    return latest;
  }
}

/// 聊天记录在本机的留存。同样是为了测试里能换掉目录。
final chatHistoryStoreProvider =
    Provider<ChatHistoryStore>((_) => const ChatHistoryStore());
