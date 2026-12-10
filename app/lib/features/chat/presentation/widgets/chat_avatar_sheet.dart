import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/core/utils/app_logger.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_avatar.dart';

/// 头像这一边的名字："Bot 的头像"还是"我的头像"。
String chatAvatarTitle(ChatRole role) =>
    role == ChatRole.owner ? '我的头像' : 'Bot 的头像';

/// 点头像弹出来的面板：看看现在的头像，换一张，或者恢复默认。
///
/// 和长按消息的菜单一个样式。换了之后面板不关：大预览直接变成新的，看得见。
///
/// 面板里能在两边的头像之间切换。主人的头像只在主人发的消息旁边点得到，
/// 一条消息都没有时（刚建的实例、清空记录之后）就只有这里能换。
Future<void> showChatAvatarSheet(
  BuildContext context, {
  required ChatRole role,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (_) => _AvatarSheet(role: role),
  );
}

class _AvatarSheet extends ConsumerStatefulWidget {
  const _AvatarSheet({required this.role});

  /// 打开时显示的那一边。
  final ChatRole role;

  @override
  ConsumerState<_AvatarSheet> createState() => _AvatarSheetState();
}

class _AvatarSheetState extends ConsumerState<_AvatarSheet> {
  /// 现在显示的那一边。
  late ChatRole _role = widget.role;

  /// 上一次没换上的原因；换上了、还没试过、或者主人没选时为 null。
  String? _error;

  bool get _isOwner => _role == ChatRole.owner;

  void _switchTo(ChatRole role) {
    if (role == _role) return;
    setState(() {
      _role = role;
      // 上一个原因是上一边的，不带到这一边来。
      _error = null;
    });
  }

  Future<void> _pick() async {
    final role = _role;
    setState(() => _error = null);
    String? error;
    try {
      error = await ref.read(chatProvider.notifier).changeAvatar(role);
    } on PlatformException catch (e) {
      error = '打不开选图界面：${e.message ?? '未知错误'}';
    } on Object catch (e) {
      appLogger.w('chat: 换头像失败: $e');
      error = '没换上，再试一次';
    }
    // 等着的工夫主人已经切到另一边了：这个原因是那一头的，不在这儿显示。
    if (!mounted || role != _role) return;
    setState(() => _error = error);
  }

  Future<void> _reset() async {
    final role = _role;
    setState(() => _error = null);
    try {
      await ref.read(chatProvider.notifier).resetAvatar(role);
    } on Object catch (e) {
      appLogger.w('chat: 恢复默认头像失败: $e');
      if (!mounted || role != _role) return;
      setState(() => _error = '没恢复成，再试一次');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final chat = ref.watch(chatProvider);
    final avatar = _isOwner ? chat.ownerAvatar : chat.botAvatar;
    final busy = chat.avatarBusy;
    final canChange = chat.canChangeAvatars;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );

    // 横屏、分屏时高度不够，让它能滚。竖屏手机上内容比面板矮，滚不动，
    // 往下一拖还是收起面板。
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.xl,
          0,
          AppSpacing.xl,
          AppSpacing.xl,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // 面板里的大预览。处理的时候右下角转个圈。是哪一边由下面的切换
            // 说了，预览自己就不再让读屏软件念一遍。
            ExcludeSemantics(
              child: Stack(
                alignment: Alignment.bottomRight,
                children: <Widget>[
                  ChatAvatar(
                    label: chat.title,
                    isBot: !_isOwner,
                    size: _previewSize,
                    image: avatar,
                  ),
                  if (busy)
                    const SizedBox(
                      width: _busySize,
                      height: _busySize,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            // 忙不忙是两边共用的一个标记，处理的时候不能切。
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<ChatRole>(
                segments: <ButtonSegment<ChatRole>>[
                  ButtonSegment(
                    value: ChatRole.bot,
                    label: Text(chatAvatarTitle(ChatRole.bot)),
                  ),
                  ButtonSegment(
                    value: ChatRole.owner,
                    label: Text(chatAvatarTitle(ChatRole.owner)),
                  ),
                ],
                selected: <ChatRole>{_role},
                onSelectionChanged:
                    busy ? null : (selection) => _switchTo(selection.single),
                expandedInsets: EdgeInsets.zero,
              ),
            ),
            const SizedBox(height: AppSpacing.xs + 2),
            Text(
              // 中文句子之间不加空格，写成一整条；拆成相邻的字符串会被要求补空格。
              '只在这个聊天窗口里显示，不会改 QQ 上的头像。',
              textAlign: TextAlign.center,
              style: muted,
            ),
            const SizedBox(height: AppSpacing.xl),
            Row(
              children: <Widget>[
                Expanded(
                  child: FilledButton.tonalIcon(
                    onPressed:
                        busy || !canChange ? null : () => unawaited(_pick()),
                    icon: const Icon(Icons.photo_library_outlined),
                    label: Text(avatar == null ? '从相册选一张' : '换一张'),
                  ),
                ),
                if (avatar != null) ...<Widget>[
                  const SizedBox(width: AppSpacing.md),
                  TextButton(
                    onPressed: busy ? null : () => unawaited(_reset()),
                    child: const Text('恢复默认'),
                  ),
                ],
              ],
            ),
            const SizedBox(height: AppSpacing.sm + 2),
            Semantics(
              liveRegion: true,
              child: Text(
                busy ? '正在处理…' : _error ?? (canChange ? '' : '聊天窗口还没准备好，稍后再试'),
                textAlign: TextAlign.center,
                style: _error == null || busy
                    ? muted
                    : muted?.copyWith(color: theme.colorScheme.error),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 面板里预览的大小。
  static const double _previewSize = 96;

  static const double _busySize = 28;
}
