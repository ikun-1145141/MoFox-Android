import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/features/chat/application/chat_image_cache.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';

import 'chat_test_support.dart';

/// 聊天窗口的图片目录已经定下来了；测试里可以换目录。
class ImageDirChat extends ChatNotifier {
  ImageDirChat(this.imageDir);

  String? imageDir;

  ChatState get fresh => ChatState(
        instanceId: 'inst-1',
        title: '',
        entries: const <ChatEntry>[],
        bridge: ChatBridgeStatus.disabled,
        availability: ChatAvailability.ready,
        noticeDismissed: true,
        imageDir: imageDir,
      );

  @override
  ChatState build() => fresh;

  void useDirectory(String? dir) {
    imageDir = dir;
    state = fresh;
  }
}

/// QQ 图床上的图片下到本机：同一个地址只下一次，下不下来能重试，目录换了不串。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ImageDirChat chat;
  late List<Uri> asked;
  late ChatHttpResponse Function(Uri uri) respond;
  late ProviderContainer container;

  const url = 'https://gchat.qpic.cn/gchatpic_new/0/0-0-ABC/0';

  setUp(() {
    dir = Directory.systemTemp.createTempSync('mofox-chat-cache-');
    chat = ImageDirChat(dir.path);
    asked = <Uri>[];
    respond = (_) => const ChatHttpResponse(
          status: 404,
          body: Stream<List<int>>.empty(),
        );
    container = ProviderContainer(
      overrides: <Override>[
        chatProvider.overrideWith(() => chat),
        chatImageHttpProvider.overrideWithValue((uri) async {
          asked.add(uri);
          return respond(uri);
        }),
      ],
    );
  });

  tearDown(() {
    container.dispose();
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 上刚写过的文件可能还被占着。留在系统临时目录里，不碍事。
    }
  });

  ChatImageCache cache() => container.read(chatImageCacheProvider.notifier);

  Map<String, ChatImageFetch> state() => container.read(chatImageCacheProvider);

  ChatHttpResponse image(List<int> bytes, {int status = 200}) =>
      ChatHttpResponse(status: status, body: Stream<List<int>>.value(bytes));

  List<String> filesIn(String path) => Directory(path)
      .listSync()
      .map((entity) => entity.uri.pathSegments.last)
      .toList();

  test('下载下来存进图片目录，文件名由地址算出来', () async {
    final png = solidPng(40, 30);
    respond = (_) => image(png);

    final name = await cache().fetch(url);

    expect(name, '${chatImageCacheStem(url)}.png');
    expect(File('${dir.path}/$name').readAsBytesSync(), png);
    expect(state()[url], ChatImageFetched(name!));
    // 下过一次就不再要了。
    expect(await cache().fetch(url), name);
    expect(asked, hasLength(1));
  });

  test('重启之后目录里已经有这张图，不再下载', () async {
    final stem = chatImageCacheStem(url);
    File('${dir.path}/$stem.jpg').writeAsBytesSync(<int>[1, 2, 3]);

    final name = await cache().fetch(url);

    expect(name, '$stem.jpg');
    expect(asked, isEmpty);
  });

  test('同一张图同时要几次，只下一次', () async {
    respond = (_) => image(solidPng(40, 30));

    final first = cache().fetch(url);
    final second = cache().fetch(url);

    expect(identical(first, second), isTrue);
    expect(await first, await second);
    expect(asked, hasLength(1));
  });

  test('回来的不是图片：不存，也不留半截文件', () async {
    respond = (_) => image('<html>不是图片</html>'.codeUnits);

    expect(await cache().fetch(url), isNull);
    expect(state()[url], const ChatImageFetchFailed());
    expect(filesIn(dir.path), isEmpty);
  });

  test('传输到一半断了：不留半截文件，算失败', () async {
    respond = (_) => ChatHttpResponse(
          status: 200,
          body: Stream<List<int>>.error(const SocketException('连接断了')),
        );

    expect(await cache().fetch(url), isNull);
    expect(state()[url], const ChatImageFetchFailed());
    expect(filesIn(dir.path), isEmpty);
  });

  test('服务器不给：算失败，之后能重试', () async {
    expect(await cache().fetch(url), isNull);
    expect(state()[url], const ChatImageFetchFailed());

    final png = solidPng(40, 30);
    respond = (_) => image(png);

    final name = await cache().retry(url).then((_) => cache().fetch(url));

    expect(File('${dir.path}/$name').readAsBytesSync(), png);
    expect(asked, hasLength(2));
  });

  test('超过 25 MB 的不存', () async {
    final megabyte = Uint8List(1024 * 1024);
    respond = (_) => ChatHttpResponse(
          status: 200,
          body: Stream<List<int>>.fromIterable(
            List<List<int>>.generate(26, (_) => megabyte),
          ),
        );

    expect(await cache().fetch(url), isNull);
    expect(state()[url], const ChatImageFetchFailed());
    expect(filesIn(dir.path), isEmpty);
  });

  test('下载到一半图片目录换了：这一份不记到新目录的账上', () async {
    final body = StreamController<List<int>>();
    respond = (_) => ChatHttpResponse(status: 200, body: body.stream);
    final pending = cache().fetch(url);
    while (asked.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    final other = Directory.systemTemp.createTempSync('mofox-chat-cache-');
    try {
      chat.useDirectory(other.path);
      body.add(solidPng(40, 30));
      await body.close();
      await pending;

      expect(state(), isEmpty);
      expect(filesIn(other.path), isEmpty);

      // 再要一次：给新目录下。
      respond = (_) => image(solidPng(40, 30));
      final name = await cache().fetch(url);

      expect(name, isNotNull);
      expect(File('${other.path}/$name').existsSync(), isTrue);
      expect(asked, hasLength(2));
    } finally {
      other.deleteSync(recursive: true);
    }
  });

  test('图片目录还没定下来时什么都不做', () async {
    cache();
    chat.useDirectory(null);

    expect(await cache().fetch(url), isNull);
    expect(asked, isEmpty);
    expect(state(), isEmpty);
  });
}
