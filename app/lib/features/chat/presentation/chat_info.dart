import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';

/// 清除聊天记录前先确认。
///
/// 只清除聊天窗口当前显示的那个实例的记录，所以对话框里点名是谁的。
/// 图片跟着记录一起删，对话框里也得说清楚。
Future<void> confirmClearChatHistory(
  BuildContext context, {
  required WidgetRef ref,
}) async {
  final title = ref.read(chatProvider).title.trim();
  final whose = title.isEmpty ? '这个实例' : '「$title」';
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('清除聊天记录？'),
      content: Text(
        '将删除 $whose 在这台手机上留存的聊天记录和图片，无法恢复。Bot 自己保存的对话记录不受影响；已经保存到相册的图片也不会被删。',
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: Theme.of(context).colorScheme.error,
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('清除'),
        ),
      ],
    ),
  );
  if (confirmed != true) return;
  await ref.read(chatProvider.notifier).clearHistory();
}

/// 聊天窗口的说明：这里发的消息去哪、Bot 的回复去哪、头像会不会传出去。
///
/// 发送方式和 QQ 不一样（不经过协议端），第一次用容易误解，所以留一个入口。
void showChatInfo(BuildContext context, {required String botTitle}) {
  final name = botTitle.trim().isEmpty ? 'Bot' : botTitle;
  showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('关于聊天窗口'),
      scrollable: true,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('这里显示的是你和 $name 的私聊，和 QQ 私聊是同一段上下文。'),
          const SizedBox(height: AppSpacing.md),
          const Text('• 你在这里发的消息直接交给 Bot，不会发到 QQ。'),
          const SizedBox(height: AppSpacing.xs),
          const Text('• Bot 的回复会同时出现在这里和 QQ 私聊；没有接入 QQ 时只出现在这里。'),
          const SizedBox(height: AppSpacing.xs),
          const Text('• 你在 QQ 里发的消息，Bot 的回复也会出现在这里。'),
          const SizedBox(height: AppSpacing.xs),
          const Text(
            '• 可以发图片，长按消息能保存图片或引用它。这里发的图片和文字一样直接交给 Bot，不发到 QQ。',
          ),
          const SizedBox(height: AppSpacing.xs),
          const Text(
            '• 点头像可以换头像，你和 Bot 的都能换。头像只在这个窗口里显示，不会改 QQ 上的头像，也不会上传。',
          ),
          const SizedBox(height: AppSpacing.xs),
          const Text(
            '• 这里不是 Bot 的控制台：以 / 开头的消息不会执行 /help、/status 这类控制台命令。',
          ),
          const SizedBox(height: AppSpacing.md),
          const Text(
            '聊天记录和图片只保存在这台手机上，可以在 设置 → 聊天 里清除。只有你点了「保存到相册」的图片会留在相册里。',
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('知道了'),
        ),
      ],
    ),
  );
}
