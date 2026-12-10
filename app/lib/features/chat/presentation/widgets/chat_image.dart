import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mofox_android/core/platform/platform_gateway.dart';
import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/features/chat/application/chat_image_cache.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';

/// 气泡里一张图最宽、最高各占这么多逻辑像素，按原比例缩在里面。
const double chatImageMaxWidth = 220;
const double chatImageMaxHeight = 260;

/// 待发送的小缩略图边长。
const double chatDraftThumbSize = 64;

/// 气泡里的图显示多大。决定尺寸的是这个盒子；解码分辨率另算。
const BoxConstraints _bubbleImageConstraints = BoxConstraints(
  maxWidth: chatImageMaxWidth,
  maxHeight: chatImageMaxHeight,
);

const BorderRadius _imageRadius = BorderRadius.all(
  Radius.circular(AppSpacing.sm + 2),
);

/// 聊天窗口里的一张图：气泡里的，或者待发送的小缩略图。
///
/// 本机的图直接读文件。远程图（QQ 图床上的）去问 [chatImageCacheProvider]：下好了
/// 就显示，没下就先占个位、这一帧排完之后去下，下失败了给一个能点的重试。
class ChatThumbnail extends ConsumerWidget {
  const ChatThumbnail({
    required this.image,
    this.onTap,
    this.boxed = false,
    super.key,
  });

  final ChatImage image;

  /// 缩成一个正方形的小图（待发送的那一排用）；否则按原比例，不超过
  /// [chatImageMaxWidth] × [chatImageMaxHeight]。
  final bool boxed;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final chat = ref.watch(chatProvider);
    final dir = chat.imageDir;

    Widget frame(Widget child) => GestureDetector(
          onTap: onTap,
          child: ClipRRect(borderRadius: _imageRadius, child: child),
        );

    // 按原比例显示，不超过上限。解码时不超过"上限 × 屏幕密度"：够清楚，又
    // 不至于把几千万像素的照片整张解进内存。（解码分辨率和显示大小是两回事：
    // 解码得再小，显示多大也是上面那个盒子说了算。）
    //
    // 相机拍的照片像素是横着存的，靠文件里的方向标记说明哪边朝上。这件事
    // Flutter 的解码器自己做了：解出来的已经是转正的、宽高也是转正之后的
    // （2026-12-09 在 Android 15 的模拟器上实测过），这里不用再管。
    Widget picture(File file) => frame(
          ConstrainedBox(
            constraints: _bubbleImageConstraints,
            child: Image(
              image: ResizeImage(
                FileImage(file),
                policy: ResizeImagePolicy.fit,
                width: (chatImageMaxWidth * dpr).round(),
                height: (chatImageMaxHeight * dpr).round(),
              ),
              fit: BoxFit.contain,
              gaplessPlayback: true,
              errorBuilder: (_, __, ___) => _ImageTile.missing(boxed: boxed),
            ),
          ),
        );

    final url = image.url;
    if (image.isLocal) {
      final path = chat.imagePathFor(image);
      if (path == null) return _ImageTile.missing(boxed: boxed);
      final file = File(path);
      if (!boxed) return picture(file);
      return frame(
        Image.file(
          file,
          fit: BoxFit.cover,
          width: chatDraftThumbSize,
          height: chatDraftThumbSize,
          // 小图只解到够显示的大小，几 MB 的照片不至于整张解进内存。
          cacheWidth: (chatDraftThumbSize * dpr).round(),
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => _ImageTile.missing(boxed: boxed),
        ),
      );
    }
    if (url == null) return _ImageTile.missing(boxed: boxed);

    final status =
        ref.watch(chatImageCacheProvider.select((cache) => cache[url]));
    switch (status) {
      case ChatImageFetched(:final name):
        if (dir == null) return _ImageTile.missing(boxed: boxed);
        return picture(File('$dir/$name'));
      case ChatImageFetching():
        return const _WaitingTile();
      case ChatImageFetchFailed():
        return _ImageTile.failed(
          boxed: boxed,
          retry: () => unawaited(
            ref.read(chatImageCacheProvider.notifier).retry(url),
          ),
        );
      case null:
        // 还没开始下。不在 build 里直接发起：这一帧排完再去。同一张图要了
        // 几次也只下一次（缓存那边认得出来）。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) {
            unawaited(ref.read(chatImageCacheProvider.notifier).fetch(url));
          }
        });
        return const _WaitingTile();
    }
  }
}

/// 图片还没到的时候占位的那块地方。
class _WaitingTile extends StatelessWidget {
  const _WaitingTile();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return _ImageFrame(
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
      // 正方形，和等下真图最可能的形状差不多；忽宽忽窄看着晃眼。
      size: chatImageMaxWidth * 0.6,
      child: SizedBox(
        width: AppSpacing.xl,
        height: AppSpacing.xl,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// 图片看不了的那块地方：一句说明，能重试的话再补一句怎么办。
class _ImageTile extends StatelessWidget {
  const _ImageTile._({
    required this.boxed,
    required this.icon,
    required this.label,
    this.hint,
    this.retry,
  });

  factory _ImageTile.missing({required bool boxed}) => _ImageTile._(
        boxed: boxed,
        icon: Icons.broken_image_outlined,
        label: '图片不在了',
      );

  // 说明和"怎么办"各占一行。写成一句的话，在这个方块里换行之后第二行
  // 只剩一个字。
  factory _ImageTile.failed({
    required bool boxed,
    required VoidCallback retry,
  }) =>
      _ImageTile._(
        boxed: boxed,
        icon: Icons.cloud_off_outlined,
        label: '没加载出来',
        hint: '点一下重试',
        retry: retry,
      );

  final bool boxed;
  final IconData icon;
  final String label;

  /// 第二行：接下来能做什么。
  final String? hint;
  final VoidCallback? retry;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return _ImageFrame(
      color: scheme.surfaceContainerHighest,
      onTap: retry,
      // 待发送的小图是一排正方形；气泡里的占位也用正方形。
      size: boxed ? chatDraftThumbSize : chatImageMaxWidth * 0.6,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // 待发送的小图只有 64 见方：放得下一个图标，放不下字。
          Icon(
            icon,
            size: boxed ? AppSpacing.xl : AppSpacing.xl + 4,
            color: scheme.onSurfaceVariant,
          ),
          if (!boxed) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            for (final line in <String?>[label, hint])
              if (line != null)
                Text(
                  line,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
          ],
        ],
      ),
    );
  }
}

/// 占位块的外框：和真的图一样带圆角，要能点的时候点得到。
class _ImageFrame extends StatelessWidget {
  const _ImageFrame({
    required this.color,
    required this.child,
    this.onTap,
    this.size,
  });

  final Color color;
  final Widget child;
  final VoidCallback? onTap;

  /// 正方形的边长；不给的话随里面的内容大小。
  final double? size;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: ClipRRect(
        borderRadius: _imageRadius,
        child: Container(
          width: size,
          height: size,
          color: color,
          alignment: Alignment.center,
          padding: const EdgeInsets.all(AppSpacing.sm),
          child: child,
        ),
      ),
    );
  }
}

/// 打开看大图的整页。再点返回就关掉。
void openChatImageViewer(BuildContext context, ChatImage image) {
  Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => ChatImageViewer(image: image)),
  );
}

/// 看大图：铺满一屏，可以缩放，右上角能存进相册。
class ChatImageViewer extends ConsumerWidget {
  const ChatImageViewer({required this.image, super.key});

  final ChatImage image;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chat = ref.watch(chatProvider);
    final Widget body;
    if (image.isLocal) {
      final path = chat.imagePathFor(image);
      body =
          path == null ? const _ViewerMessage('图片不在了') : _Zoomable(File(path));
    } else {
      final url = image.url;
      final status = url == null
          ? null
          : ref.watch(chatImageCacheProvider.select((cache) => cache[url]));
      final dir = chat.imageDir;
      switch (status) {
        case ChatImageFetched(:final name) when dir != null:
          body = _Zoomable(File('$dir/$name'));
        case ChatImageFetchFailed():
          body = _ViewerMessage(
            '图片没加载出来',
            action: url == null
                ? null
                : () => unawaited(
                      ref.read(chatImageCacheProvider.notifier).retry(url),
                    ),
          );
        case ChatImageFetching():
        case ChatImageFetched():
        case null:
          if (url != null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (context.mounted) {
                unawaited(ref.read(chatImageCacheProvider.notifier).fetch(url));
              }
            });
          }
          body = const _ViewerMessage('正在加载…', busy: true);
      }
    }

    final theme = Theme.of(context);
    // 主题给顶栏的标题定了字色（浅色下是深色）；黑底上得单独说一遍，
    // 否则标题是一团看不清的深灰。
    final titleStyle =
        theme.appBarTheme.titleTextStyle ?? theme.textTheme.titleLarge;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        titleTextStyle: titleStyle?.copyWith(color: Colors.white),
        title: const Text('图片'),
        actions: <Widget>[
          IconButton(
            tooltip: '保存到相册',
            icon: const Icon(Icons.download_outlined),
            onPressed: () => unawaited(_save(context, ref)),
          ),
          const SizedBox(width: AppSpacing.sm),
        ],
      ),
      body: body,
    );
  }

  Future<void> _save(BuildContext context, WidgetRef ref) async {
    final result = await ref.read(chatProvider.notifier).saveImage(image);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(chatSavedImageMessage(result))),
    );
  }
}

/// 铺满一屏，图按比例缩在中间，可以放大到 5 倍。
///
/// 解码时不超过两屏的物理像素：放大两倍以内还是清楚的，再大的照片也不会
/// 整张解进内存。小图不特意放大解码，显示时由绘制放大。
class _Zoomable extends StatelessWidget {
  const _Zoomable(this.file);

  final File file;

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final size = MediaQuery.sizeOf(context);
    return SizedBox.expand(
      child: InteractiveViewer(
        minScale: 1,
        maxScale: 5,
        child: Image(
          image: ResizeImage(
            FileImage(file),
            policy: ResizeImagePolicy.fit,
            width: (size.width * 2 * dpr).round(),
            height: (size.height * 2 * dpr).round(),
          ),
          fit: BoxFit.contain,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => const _ViewerMessage('图片读不出来'),
        ),
      ),
    );
  }
}

/// 大图页中间的一句话；可以带一个重试。
class _ViewerMessage extends StatelessWidget {
  const _ViewerMessage(this.message, {this.busy = false, this.action});

  final String message;
  final bool busy;
  final VoidCallback? action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (busy) ...<Widget>[
            const CircularProgressIndicator(),
            const SizedBox(height: AppSpacing.lg),
          ],
          Text(message, style: const TextStyle(color: Colors.white)),
          if (action != null) ...<Widget>[
            const SizedBox(height: AppSpacing.lg),
            OutlinedButton(
              onPressed: action,
              style: OutlinedButton.styleFrom(foregroundColor: Colors.white),
              child: const Text('重试'),
            ),
          ],
        ],
      ),
    );
  }
}

/// 保存到相册之后提示的那句话。
String chatSavedImageMessage(SavedImage result) {
  final error = result.error;
  if (error != null) return '没存上：$error';
  if (result.inGallery) return '已保存到相册';
  return '已保存到 ${result.path ?? '应用目录'}（卸载时会一并删除）';
}
