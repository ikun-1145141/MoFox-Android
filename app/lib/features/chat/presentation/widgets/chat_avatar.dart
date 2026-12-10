import 'dart:typed_data';

import 'package:flutter/material.dart';

/// 聊天窗口里的头像。换了头像显示图片；没换时 Bot 显示昵称的第一个字
/// （没有昵称就是机器人图标），主人显示"我"。
///
/// 头像只是这个窗口里的样子，和 QQ 上的头像没有关系。
class ChatAvatar extends StatelessWidget {
  const ChatAvatar({
    required this.label,
    required this.isBot,
    this.size = defaultSize,
    this.image,
    this.onTap,
    super.key,
  });

  static const double defaultSize = 40;

  /// Bot 昵称，默认头像显示它的第一个字。
  final String label;

  final bool isBot;
  final double size;

  /// 换过的头像（PNG 的内容）；没换过时为 null。
  final Uint8List? image;

  /// 点一下做什么：通常是弹出换头像的面板。不给的话头像只是看，点不了。
  final VoidCallback? onTap;

  Radius get _radius => Radius.circular(size / 3);

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (background, foreground) = isBot
        ? (scheme.primaryContainer, scheme.onPrimaryContainer)
        : (scheme.secondaryContainer, scheme.onSecondaryContainer);
    // 按码点取第一个字：emoji 占两个 UTF-16 单元，按下标取会切成半个。
    final runes = label.trim().runes;

    Widget letter() => Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.all(_radius),
          ),
          child: isBot && runes.isEmpty
              ? Icon(
                  Icons.smart_toy_outlined,
                  size: size / 2,
                  color: foreground,
                )
              : Text(
                  isBot ? String.fromCharCode(runes.first) : '我',
                  style: TextStyle(
                    fontSize: size / 2.5,
                    fontWeight: FontWeight.w500,
                    color: foreground,
                  ),
                ),
        );

    final bytes = image;
    // 图片读不出来（文件坏了）就退回默认的，不留一块空白。
    final body = bytes == null
        ? letter()
        : ClipRRect(
            borderRadius: BorderRadius.all(_radius),
            child: Image.memory(
              bytes,
              width: size,
              height: size,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              excludeFromSemantics: true,
              errorBuilder: (_, __, ___) => letter(),
            ),
          );

    final name = isBot ? 'Bot 的头像' : '我的头像';
    if (onTap == null) {
      return Semantics(
        label: name,
        image: true,
        excludeSemantics: true,
        child: body,
      );
    }
    // 自成一个读屏节点：不然会和旁边的标题并成一个，读屏软件念名字的时候
    // 带上「点按更换」，点标题也成了换头像。
    // 点按的动作也交给读屏节点自己说：里面的内容被排除了，不然读屏软件
    // 不知道它能点。
    return Semantics(
      container: true,
      button: true,
      label: '$name，点按更换',
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        borderRadius: BorderRadius.all(_radius),
        onTap: onTap,
        child: body,
      ),
    );
  }
}
