/// 聊天界面的测试要用的东西：一张真的 PNG。
///
/// 界面里的图片要经过真的解码才有尺寸，所以不能用假的字节糊弄。
library;

import 'dart:io';
import 'dart:typed_data';

/// 一张纯色 PNG 的字节。[color] 是 RGB 三个分量。
Uint8List solidPng(
  int width,
  int height, {
  List<int> color = const <int>[255, 0, 0],
}) =>
    buildPng(width, height, color: (_, __) => color);

/// 一张 PNG（真彩色，不透明）。[color] 按像素给出 RGB 三个分量。
Uint8List buildPng(
  int width,
  int height, {
  required List<int> Function(int x, int y) color,
}) {
  final row = Uint8List(1 + width * 3);
  final raw = Uint8List(row.length * height);
  for (var y = 0; y < height; y++) {
    // 每一行的头一个字节是过滤方式：不过滤。
    row[0] = 0;
    for (var x = 0; x < width; x++) {
      row.setRange(1 + x * 3, 4 + x * 3, color(x, y));
    }
    raw.setRange(y * row.length, (y + 1) * row.length, row);
  }
  final header = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8) // 位深
    ..setUint8(9, 2) // 颜色类型：真彩色
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);
  final output = BytesBuilder()
    ..add(const <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
    ..add(_chunk('IHDR', header.buffer.asUint8List()))
    ..add(
      _chunk(
        'IDAT',
        Uint8List.fromList(ZLibEncoder().convert(raw)),
      ),
    )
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
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xedb88320 : crc >>> 1;
    }
  }
  return (crc ^ 0xffffffff) & 0xffffffff;
}

/// 一个实例的聊天图片目录的样子：建一个临时目录，用完整个删掉。
class TempImageDir {
  TempImageDir._(this.path);

  final String path;

  static Future<TempImageDir> create() async {
    final dir = await Directory.systemTemp.createTemp('mofox-chat-test-');
    return TempImageDir._(dir.path);
  }

  /// 写一张 [width] × [height] 的 PNG（默认红色），返回它在目录里的文件名。
  static Future<String> writePng(
    String dir,
    String name,
    int width,
    int height, {
    List<int> color = const <int>[255, 0, 0],
  }) async {
    final file = File('$dir/$name');
    await file.writeAsBytes(
      solidPng(width, height, color: color),
      flush: true,
    );
    return name;
  }

  /// 删掉临时目录。
  ///
  /// 尽力而为：刚解码过的图片那一会儿还被占着，Windows 上不让删。删不掉的
  /// 留在系统临时目录里，不碍事。
  static Future<void> dispose(String dir) async {
    final directory = Directory(dir);
    if (!directory.existsSync()) return;
    try {
      directory.deleteSync(recursive: true);
    } on FileSystemException {
      // 见上。
    }
  }
}
