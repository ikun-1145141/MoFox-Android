import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:mofox_android/features/chat/application/chat_avatar_image.dart';

import 'chat_test_support.dart';

/// 16×8 的 JPEG：左半红、右半蓝。用 make_jpeg.py 生成（验证工具目录里）。
const String _halfJpeg =
    '/9j/2wBDAAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAj/wAARCAAIABADAREAAhEAAxEA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oADAMBAAIAAwAAPwDlq5+vX65yvf68Rr//2Q==';

/// 同一张，文件头里带方向标记 6（相机的做法：像素横着存，标记说明要顺时针转
/// 90 度才正）。
const String _halfJpegTurned =
    '/9j/4QAiRXhpZgAASUkqAAgAAAABABIBAwABAAAABgAAAAAAAAD/2wBDAAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAj/wAARCAAIABADAREAAhEAAxEA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oADAMBAAIAAwAAPwDlq5+vX65yvf68Rr//2Q==';

const List<int> _red = <int>[220, 30, 30];
const List<int> _green = <int>[30, 200, 30];
const List<int> _blue = <int>[30, 30, 220];

/// 做头像要真的解码、编码，得放在真实的时间里。
Future<ChatAvatarImage> _make(WidgetTester tester, List<int> source) async {
  final avatar = await tester.runAsync(
    () => makeChatAvatar(Uint8List.fromList(source)),
  );
  return avatar!;
}

/// 解开做好的头像，按像素读颜色。同样要真实的时间。
Future<
    ({
      int width,
      int height,
      List<int> Function(int x, int y) at,
    })> _pixels(WidgetTester tester, Uint8List png) async {
  final image = await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(png);
    final frame = await codec.getNextFrame();
    final data = (await frame.image.toByteData())!;
    final (width, height) = (frame.image.width, frame.image.height);
    codec.dispose();
    frame.image.dispose();
    return (
      width: width,
      height: height,
      at: (int x, int y) => <int>[
            for (var channel = 0; channel < 4; channel++)
              data.getUint8((y * width + x) * 4 + channel),
          ],
    );
  });
  return image!;
}

/// 两个颜色差不太多（有损的图、缩放取样都会差一点）。
bool _near(List<int> actual, List<int> expected) {
  for (var channel = 0; channel < 3; channel++) {
    if ((actual[channel] - expected[channel]).abs() > 40) return false;
  }
  return true;
}

void main() {
  testWidgets('横图取正中间的正方形，存成不透明的 PNG', (tester) async {
    // 左边四分之一红、右边四分之一蓝，中间绿。
    final avatar = await _make(
      tester,
      buildPng(
        64,
        32,
        color: (x, _) => x < 16
            ? _red
            : x >= 48
                ? _blue
                : _green,
      ),
    );
    final image = await _pixels(tester, avatar.bytes);

    expect((image.width, image.height), (32, 32));
    for (final (x, y) in <(int, int)>[(0, 0), (31, 0), (16, 16), (0, 31)]) {
      expect(image.at(x, y).take(3), _green, reason: '($x, $y)');
    }
    expect(image.at(0, 0)[3], 255);
    expect(
      avatar.bytes.sublist(0, 8),
      <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A],
    );
  });

  testWidgets('竖图同上', (tester) async {
    final avatar = await _make(
      tester,
      buildPng(
        32,
        64,
        color: (_, y) => y < 16
            ? _red
            : y >= 48
                ? _blue
                : _green,
      ),
    );
    final image = await _pixels(tester, avatar.bytes);

    expect((image.width, image.height), (32, 32));
    expect(image.at(16, 16).take(3), _green);
  });

  testWidgets('大图缩到 320 见方；小图不放大', (tester) async {
    final big =
        await _pixels(tester, (await _make(tester, solidPng(1000, 800))).bytes);
    final small =
        await _pixels(tester, (await _make(tester, solidPng(20, 60))).bytes);

    expect((big.width, big.height), (320, 320));
    expect((small.width, small.height), (20, 20));
  });

  testWidgets('Flutter 解码时自己按方向标记转正（头像直接裁，靠的是这个）', (tester) async {
    // 存下来是 16×8、标记 6 的文件，解出来是 8×16。要是哪天引擎升级后不转了，
    // 这条会红：那时候头像和聊天里的图片都得自己转。
    final size = await tester.runAsync(() async {
      final codec =
          await ui.instantiateImageCodec(base64Decode(_halfJpegTurned));
      final frame = await codec.getNextFrame();
      final (width, height) = (frame.image.width, frame.image.height);
      codec.dispose();
      frame.image.dispose();
      return (width, height);
    });
    expect(size, (8, 16));
  });

  testWidgets('JPEG 也是取正中间；带方向标记的照片裁的是转正之后的', (tester) async {
    final plain = await _pixels(
      tester,
      (await _make(tester, base64Decode(_halfJpeg))).bytes,
    );
    final turned = await _pixels(
      tester,
      (await _make(tester, base64Decode(_halfJpegTurned))).bytes,
    );

    // 16×8 取中间 8×8：左红右蓝。
    expect((plain.width, plain.height), (8, 8));
    expect(_near(plain.at(2, 4), _red), isTrue, reason: '左边该是红的');
    expect(_near(plain.at(6, 4), _blue), isTrue, reason: '右边该是蓝的');
    // 标记 6 的解出来是 8×16（红在上、蓝在下），取中间还是上红下蓝。
    expect((turned.width, turned.height), (8, 8));
    expect(_near(turned.at(4, 2), _red), isTrue, reason: '上边该是红的');
    expect(_near(turned.at(4, 6), _blue), isTrue, reason: '下边该是蓝的');
  });

  testWidgets('带透明的地方留着透明', (tester) async {
    final image =
        await _pixels(tester, (await _make(tester, _rgbaPng())).bytes);

    expect((image.width, image.height), (4, 4));
    expect(image.at(3, 0)[3], 255, reason: '右上角本来就不透明');
    expect(image.at(0, 3)[3], 0, reason: '左下角本来是透明的');
  });

  testWidgets('读不出来的内容给一个明确的异常', (tester) async {
    Future<void> expectFailure(List<int> source) => tester.runAsync(
          () => expectLater(
            makeChatAvatar(Uint8List.fromList(source)),
            throwsA(isA<ChatAvatarDecodeException>()),
          ),
        );
    await expectFailure(<int>[1, 2, 3, 4, 5]);
    // 是 PNG 的样子，内容却坏了。
    await expectFailure(
      <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13],
    );
  });
}

/// 4×4 的 RGBA PNG：只有右上角不透明。
Uint8List _rgbaPng() {
  const width = 4;
  const height = 4;
  final row = Uint8List(1 + width * 4);
  final raw = Uint8List(row.length * height);
  for (var y = 0; y < height; y++) {
    row[0] = 0;
    for (var x = 0; x < width; x++) {
      final opaque = x == 3 && y == 0;
      row.setRange(
        1 + x * 4,
        5 + x * 4,
        <int>[200, 50, 50, if (opaque) 255 else 0],
      );
    }
    raw.setRange(y * row.length, (y + 1) * row.length, row);
  }
  final header = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8)
    ..setUint8(9, 6) // 颜色类型：带透明通道的真彩色
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);
  final output = BytesBuilder()
    ..add(const <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    ..add(_chunk('IHDR', header.buffer.asUint8List()))
    ..add(_chunk('IDAT', Uint8List.fromList(ZLibEncoder().convert(raw))))
    ..add(_chunk('IEND', Uint8List(0)));
  return output.toBytes();
}

List<int> _chunk(String type, List<int> data) {
  final body = <int>[...type.codeUnits, ...data];
  return <int>[
    ...(ByteData(4)..setUint32(0, data.length)).buffer.asUint8List(),
    ...body,
    ...(ByteData(4)..setUint32(0, _crc32(body))).buffer.asUint8List(),
  ];
}

int _crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xEDB88320 : crc >>> 1;
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
