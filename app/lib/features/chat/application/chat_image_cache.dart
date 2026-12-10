import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mofox_android/core/utils/app_logger.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';

/// 远程图片最大这么大；再大的下到这里就停。
const int chatRemoteImageLimitBytes = 25 * 1024 * 1024;

/// 最多同时下几张。Bot 一口气发一排图时，排着队下完比一起挤着快。
const int _concurrency = 3;

/// 连上服务器、等到第一个字节，各给这么久。
const Duration _connectTimeout = Duration(seconds: 20);

/// 数据流停顿这么久就算断了。
const Duration _stallTimeout = Duration(seconds: 30);

/// 一张远程图片在本机的状态。
sealed class ChatImageFetch {
  const ChatImageFetch();
}

/// 还在下。
@immutable
class ChatImageFetching extends ChatImageFetch {
  const ChatImageFetching();

  @override
  bool operator ==(Object other) => other is ChatImageFetching;

  @override
  int get hashCode => (ChatImageFetching).hashCode;
}

/// 下好了。[name] 是它在聊天图片目录里的文件名。
@immutable
class ChatImageFetched extends ChatImageFetch {
  const ChatImageFetched(this.name);

  final String name;

  @override
  bool operator ==(Object other) =>
      other is ChatImageFetched && other.name == name;

  @override
  int get hashCode => name.hashCode;

  @override
  String toString() => 'ChatImageFetched($name)';
}

/// 没下下来。点一下可以重试。
@immutable
class ChatImageFetchFailed extends ChatImageFetch {
  const ChatImageFetchFailed();

  @override
  bool operator ==(Object other) => other is ChatImageFetchFailed;

  @override
  int get hashCode => (ChatImageFetchFailed).hashCode;
}

/// QQ 图床上的图片：下到聊天图片目录里，之后就一直用本机的那份。
///
/// 文件名由地址算出来（[chatImageCacheStem]），所以同一个地址只下一次，重启之后
/// 也找得回来，不必把"下过没有"另存一份。
class ChatImageCache extends Notifier<Map<String, ChatImageFetch>> {
  /// 现在用的图片目录；跟着聊天窗口的实例走。
  String? _dir;

  /// 换目录、或者这个 provider 被丢弃时加一。回来得太晚的下载结果靠它认出来该丢。
  int _generation = 0;

  final Map<String, Future<String?>> _inFlight = <String, Future<String?>>{};

  /// 简易的信号灯：同时最多 [_concurrency] 个下载。
  int _active = 0;
  final List<Completer<void>> _waiters = <Completer<void>>[];

  @override
  Map<String, ChatImageFetch> build() {
    final dir = ref.watch(chatProvider.select((chat) => chat.imageDir));
    // 回调写在 watch 后面：build 每次重跑都会先走到上一次留下的这个回调。
    ref.onDispose(() {
      _generation++;
      _inFlight.clear();
    });
    if (dir != _dir) {
      _dir = dir;
      _generation++;
      _inFlight.clear();
    }
    return const <String, ChatImageFetch>{};
  }

  /// 确保这张图在本机。返回它在图片目录里的文件名；下不下来时为 null。
  ///
  /// 同一张图同时要几次，只下一次，几次拿到的是同一个结果。
  Future<String?> fetch(String url) {
    final dir = _dir;
    if (dir == null) return Future<String?>.value();
    final running = _inFlight[url];
    if (running != null) return running;
    final current = state[url];
    if (current is ChatImageFetched) return Future<String?>.value(current.name);
    final generation = _generation;
    late final Future<String?> future;
    future = () async {
      try {
        final existing = await _findOnDisk(url, dir);
        if (existing != null) {
          _put(url, ChatImageFetched(existing), generation);
          return existing;
        }
        _put(url, const ChatImageFetching(), generation);
        final name = await _download(url, dir);
        _put(
          url,
          name == null ? const ChatImageFetchFailed() : ChatImageFetched(name),
          generation,
        );
        return name;
      } catch (error) {
        appLogger.w('chat: 下载聊天图片失败: $error');
        _put(url, const ChatImageFetchFailed(), generation);
        return null;
      } finally {
        _inFlight.removeWhere(
          (key, value) => key == url && identical(value, future),
        );
      }
    }();
    _inFlight[url] = future;
    return future;
  }

  /// 没下下来的那张再试一次。
  Future<void> retry(String url) => fetch(url);

  /// 图片目录里已经有这张图了的话，返回它的文件名。
  static const List<String> _extensions = <String>['jpg', 'png', 'gif', 'webp'];

  Future<String?> _findOnDisk(String url, String dir) async {
    final stem = chatImageCacheStem(url);
    for (final extension in _extensions) {
      final file = File('$dir/$stem.$extension');
      if (file.existsSync()) return file.uri.pathSegments.last;
    }
    return null;
  }

  void _put(String url, ChatImageFetch value, int generation) {
    // 目录已经换了：这是给上一个实例下的图，别记到这一张表上。
    if (generation != _generation) return;
    state = <String, ChatImageFetch>{...state, url: value};
  }

  Future<String?> _download(String url, String dir) async {
    await _acquire();
    try {
      final uri = Uri.parse(url);
      final response =
          await ref.read(chatImageHttpProvider)(uri).timeout(_connectTimeout);
      if (response.status != HttpStatus.ok) {
        throw HttpException('HTTP ${response.status}', uri: uri);
      }
      final stem = chatImageCacheStem(url);
      // 先写临时文件，写完认过格式再改名：名字只在文件完整之后才出现。
      return await _save(response.body, File('$dir/$stem.part'), stem);
    } finally {
      _release();
    }
  }

  /// 边收边写盘。内存里只留认格式用的开头几个字节。
  Future<String?> _save(
    Stream<List<int>> source,
    File temp,
    String stem,
  ) async {
    temp.parent.createSync(recursive: true);
    final output = temp.openWrite();
    final head = <int>[];
    var total = 0;
    try {
      await for (final chunk in source.timeout(_stallTimeout)) {
        if (head.length < 12) {
          for (final byte in chunk.take(12 - head.length)) {
            head.add(byte);
          }
        }
        total += chunk.length;
        if (total > chatRemoteImageLimitBytes) {
          throw const FormatException('图片超过 25 MB');
        }
        output.add(chunk);
      }
      final extension = chatImageExtension(head);
      if (extension.isEmpty) throw const FormatException('不是图片');
      await output.flush();
      await output.close();
      final target = File('${temp.parent.path}/$stem.$extension');
      if (temp.existsSync()) await temp.rename(target.path);
      return target.uri.pathSegments.last;
    } catch (_) {
      // 没写完的不能留下：名字还没出现，但占着地方。
      try {
        await output.close();
      } on IOException catch (error) {
        appLogger.w('chat: 关闭下载中的图片文件失败: $error');
      }
      if (temp.existsSync()) {
        try {
          temp.deleteSync();
        } on FileSystemException catch (error) {
          // 删不掉就留给清理（它只动放了 10 分钟以上的半截文件）。这里
          // 再抛一次的话，盖掉的是没下成的真正原因。
          appLogger.w('chat: 删除没下完的图片失败: $error');
        }
      }
      rethrow;
    }
  }

  Future<void> _acquire() {
    if (_active < _concurrency) {
      _active++;
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future;
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      // 名额直接交给下一个排队的。
      _waiters.removeAt(0).complete();
    } else {
      _active--;
    }
  }
}

final chatImageCacheProvider =
    NotifierProvider<ChatImageCache, Map<String, ChatImageFetch>>(
  ChatImageCache.new,
);

/// 一个 HTTP 回应：状态码，和正文的数据流。
class ChatHttpResponse {
  const ChatHttpResponse({required this.status, required this.body});

  final int status;
  final Stream<List<int>> body;
}

/// 发一个 GET、拿回回应的办法。抽成 provider 是为了测试里能换掉，不真的联网。
typedef ChatHttpOpen = Future<ChatHttpResponse> Function(Uri uri);

final chatImageHttpProvider = Provider<ChatHttpOpen>((_) => openOverHttp);

Future<ChatHttpResponse> openOverHttp(Uri uri) async {
  final client = HttpClient()..connectionTimeout = _connectTimeout;
  try {
    final request = await client.getUrl(uri).timeout(_connectTimeout);
    request.headers.set(HttpHeaders.userAgentHeader, 'Mozilla/5.0');
    final response = await request.close().timeout(_connectTimeout);
    if (response.statusCode != HttpStatus.ok) {
      client.close(force: true);
      return ChatHttpResponse(
        status: response.statusCode,
        body: const Stream<List<int>>.empty(),
      );
    }
    // 连接跟着这条流走：读完、读出错、或者没人读了，都把它关掉。
    late final StreamController<List<int>> relay;
    relay = StreamController<List<int>>(
      onCancel: () => client.close(force: true),
    );
    response.listen(
      relay.add,
      onError: relay.addError,
      onDone: () {
        client.close(force: true);
        relay.close();
      },
    );
    return ChatHttpResponse(status: response.statusCode, body: relay.stream);
  } catch (_) {
    client.close(force: true);
    rethrow;
  }
}
