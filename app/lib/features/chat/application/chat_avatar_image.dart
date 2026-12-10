import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// 头像的边长（像素）。
///
/// 列表里显示 40 见方，面板里预览 96 见方；三倍屏上 96 要 288 像素，320 够了。
/// 原图比它还小的照样不放大。
const int chatAvatarPixels = 320;

/// 解码时短边最多这么长：头像最大 320 见方，留一倍余量，缩小时取样才不糊。
const int _decodeShortSide = 640;

/// 解码时长边最多这么长。头像只取正中间的正方形，两头多解出来的用不上。
const int _decodeLongSide = 4096;

/// 做好的头像：存在文件里的内容。一律是 PNG。
class ChatAvatarImage {
  const ChatAvatarImage({required this.bytes});

  final Uint8List bytes;
}

/// 选中的图解码不了（文件坏了，或者不是 Flutter 认得的图片格式）。
class ChatAvatarDecodeException implements Exception {
  const ChatAvatarDecodeException();

  @override
  String toString() => 'ChatAvatarDecodeException';
}

/// 把一张图做成头像：取正中间的正方形，缩到不超过 [chatAvatarPixels] 见方，
/// 存成 PNG。
///
/// 相机拍的照片像素是横着存的，靠文件里的方向标记说明哪边朝上。这件事
/// Flutter 的解码器自己做了，解出来的已经是转正的，这里直接裁。
/// `chat_avatar_image_test.dart` 里有一条测试守着这个前提。
///
/// 存成 PNG 而不是 JPG：Flutter 这边只能编码 PNG。照片因此大一些（一两百 KB），
/// 但头像只有两份，不碍事。
///
/// [source] 是选中的图的原始内容。解码不了时抛 [ChatAvatarDecodeException]。
Future<ChatAvatarImage> makeChatAvatar(Uint8List source) async {
  // 文件内容、描述符、解码器都要活到取完那一帧：解码是取帧的时候才做的，
  // 提前放掉的话解码器就拿不到数据了。
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(source);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final sourceWidth = descriptor.width;
    final sourceHeight = descriptor.height;
    final scale = _decodeScale(sourceWidth, sourceHeight);
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (sourceWidth * scale).round()),
      targetHeight: math.max(1, (sourceHeight * scale).round()),
    );
    // 动图只取第一帧。
    image = (await codec.getNextFrame()).image;
    final width = image.width;
    final height = image.height;
    final square = math.min(width, height);
    final side = math.min(chatAvatarPixels, square);

    final recorder = ui.PictureRecorder();
    // 正中间的正方形铺满整个画布。
    ui.Canvas(recorder).drawImageRect(
      image,
      ui.Rect.fromLTWH(
        (width - square) / 2,
        (height - square) / 2,
        square.toDouble(),
        square.toDouble(),
      ),
      ui.Rect.fromLTWH(0, 0, side.toDouble(), side.toDouble()),
      ui.Paint()..filterQuality = ui.FilterQuality.medium,
    );
    final picture = recorder.endRecording();
    ui.Image? cropped;
    try {
      cropped = await picture.toImage(side, side);
      final data = await cropped.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw const ChatAvatarDecodeException();
      return ChatAvatarImage(
        bytes: data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
    } finally {
      cropped?.dispose();
      picture.dispose();
    }
  } on ChatAvatarDecodeException {
    rethrow;
  } on Exception {
    throw const ChatAvatarDecodeException();
  } finally {
    image?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

/// 解码时缩到原来的多少：短边不超过 [_decodeShortSide]，长边不超过
/// [_decodeLongSide]，不放大。
double _decodeScale(int width, int height) {
  if (width <= 0 || height <= 0) throw const ChatAvatarDecodeException();
  return math.min(
    1,
    math.min(
      _decodeShortSide / math.min(width, height),
      _decodeLongSide / math.max(width, height),
    ),
  );
}
