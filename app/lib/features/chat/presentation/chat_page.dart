import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'package:mofox_android/app/router/app_router.dart';
import 'package:mofox_android/core/platform/platform_gateway.dart';
import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/core/ui/app_components.dart';
import 'package:mofox_android/features/chat/application/chat_provider.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/chat/presentation/chat_info.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_avatar.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_avatar_sheet.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_composer.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_image.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:mofox_android/features/dashboard/application/process_console_provider.dart';
import 'package:mofox_android/features/instance/application/instance_repository.dart';

/// 内置聊天窗口：和当前实例 Bot 的私聊，与 QQ 私聊共享同一段上下文。
///
/// 这里发的消息直接交给 Bot，不经过 QQ 协议端；Bot 的回复两边同时发。
class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key});

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends ConsumerState<ChatPage> {
  final ScrollController _scrollController = ScrollController();

  /// 离最新一条这么近就算"停在底部"。
  static const double _bottomSlack = 80;

  /// 用户是否停在最新一条上。是的话，新消息、键盘弹出都让列表继续贴底。
  bool _stickToBottom = true;

  /// 用户往上翻历史之后，攒下了几条新消息。大于 0 时显示「回到最新」。
  int _pending = 0;

  /// 提示显示了几次。大于 0 时列表底部显示 [_toastText]，它淡出后清零。
  int _toastId = 0;
  String _toastText = '';

  /// 「已复制」离列表底边的高度。「回到最新」也在右下角，窄屏上两者会
  /// 碰到，它在的时候往上让。
  static const double _toastBottom = AppSpacing.xl;
  static const double _toastBottomRaised =
      AppSpacing.xl + AppSpacing.xxl + AppSpacing.xl;

  /// 上一次滚动结束时的位置，用来判断内容在往哪边走。
  double _lastPixels = 0;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    // 页面带着历史消息第一次排出来时直接落在最新一条。
    _scrollToLatest();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chat = ref.watch(chatProvider);

    // 用户停在底部附近时才跟着新消息往下走；正在往上翻历史就不打扰，
    // 只记下攒了几条新的，给个按钮回来看。
    ref.listen(chatProvider.select((state) => state.entries), (
      previous,
      next,
    ) {
      if (previous == null || identical(previous, next)) return;
      if (_stickToBottom) {
        // 第一批消息（打开页面、历史读盘完成）直接落到底，不从顶上滑下来。
        _scrollToLatest(animate: previous.isNotEmpty);
        return;
      }
      final added = _countAppended(previous, next);
      if (added > 0) setState(() => _pending += added);
    });

    return Scaffold(
      // 键盘让出的空间由外层的页面壳处理；这里再处理一次，输入栏会被顶出屏幕。
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        toolbarHeight: 72,
        titleSpacing: 0,
        title: Row(
          children: <Widget>[
            const SizedBox(width: AppSpacing.lg),
            ChatAvatar(
              label: chat.title,
              isBot: true,
              image: chat.botAvatar,
              // 还没有实例时没处放选中的图，点了也换不了，就不给点。
              onTap: chat.canChangeAvatars
                  ? () => showChatAvatarSheet(context, role: ChatRole.bot)
                  : null,
            ),
            const SizedBox(width: AppSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Text(
                    chat.title.isEmpty ? '聊天' : chat.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  _StatusLabel(
                    label: chat.statusLabel,
                    online: chat.availability == ChatAvailability.ready,
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: <Widget>[
          IconButton(
            tooltip: '关于聊天窗口',
            onPressed: () => showChatInfo(context, botTitle: chat.title),
            icon: const Icon(Icons.info_outline),
          ),
          const SizedBox(width: AppSpacing.sm),
        ],
      ),
      body: Column(
        children: <Widget>[
          _NoticeBar(chat: chat),
          Expanded(
            child: Stack(
              children: <Widget>[
                NotificationListener<ScrollMetricsNotification>(
                  // 键盘弹出、横竖屏切换会改变列表的高度。停在底部时要跟着贴
                  // 回去，否则最新一条会被挤出屏幕。
                  onNotification: (_) {
                    if (_stickToBottom) _scrollToLatest();
                    return false;
                  },
                  child: chat.entries.isEmpty
                      ? _emptyState(context, chat)
                      : ChatMessageList(
                          entries: chat.entries,
                          controller: _scrollController,
                          botTitle: chat.title,
                          ownerAvatar: chat.ownerAvatar,
                          botAvatar: chat.botAvatar,
                          onAvatarTap: (role) =>
                              showChatAvatarSheet(context, role: role),
                          onRetry: (entryId) => unawaited(
                            ref.read(chatProvider.notifier).retry(entryId),
                          ),
                          onCopy: _copyMessage,
                          onQuote: (entry) =>
                              ref.read(chatProvider.notifier).setReply(entry),
                          onSaveImages: _saveImages,
                        ),
                ),
                if (_pending > 0)
                  Positioned(
                    right: AppSpacing.lg,
                    bottom: AppSpacing.lg,
                    child: _JumpToLatest(count: _pending, onTap: _jumpToLatest),
                  ),
                if (_toastId > 0)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: _pending > 0 ? _toastBottomRaised : _toastBottom,
                    child: Center(
                      // 每复制一次换一个新的，从头走一遍淡入淡出。
                      child: _Toast(
                        key: ValueKey<int>(_toastId),
                        message: _toastText,
                        onFinished: () => setState(() => _toastId = 0),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          ChatComposer(
            availability: chat.availability,
            draftImages: chat.draftImages,
            imageDir: chat.imageDir,
            canPickImages: chat.canPickImages,
            replyQuote: chat.replyQuote,
            botTitle: chat.title,
            onPickImage: _pickImages,
            onRemoveDraftImage: (name) =>
                ref.read(chatProvider.notifier).removeDraftImage(name),
            onCancelReply: () => ref.read(chatProvider.notifier).setReply(null),
            onSend: (text) => unawaited(
              ref.read(chatProvider.notifier).submit(text),
            ),
            onSent: _jumpToLatest,
          ),
        ],
      ),
    );
  }

  Widget _emptyState(BuildContext context, ChatState chat) {
    if (chat.instanceId == null) {
      return AppEmptyState(
        icon: Icons.chat_bubble_outline,
        title: '还没有实例',
        message: '创建实例并启动 Bot 后，就可以在这里和它聊天',
        action: FilledButton(
          onPressed: () => context.go(AppRoute.dashboard),
          child: const Text('去创建实例'),
        ),
      );
    }
    final name = chat.title.isEmpty ? 'Bot' : chat.title;
    return AppEmptyState(
      icon: Icons.forum_outlined,
      title: '还没有聊天记录',
      message: '和 $name 的私聊会显示在这里。在 QQ 里聊的也会同步过来。',
    );
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final pixels = position.pixels;
    if (position.maxScrollExtent - pixels <= _bottomSlack) {
      _stickToBottom = true;
    } else if (pixels < _lastPixels - 0.5) {
      // 内容在往下走，也就是在看更旧的消息。按位置的变化来判断，而不是
      // 按滚动方向：程序触发的滚动没有方向信息。
      _stickToBottom = false;
    }
    _lastPixels = pixels;
  }

  /// 滚到最新一条。等这一帧排完再动，那时列表的高度才是最终的。
  void _scrollToLatest({bool animate = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      if (animate && position.maxScrollExtent - position.pixels > 0.5) {
        _scrollController.animateTo(
          position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      } else {
        _scrollController.jumpTo(position.maxScrollExtent);
      }
    });
  }

  /// 回到最新一条：用户自己发的消息发出去了，或者点了「回到最新」。
  void _jumpToLatest() {
    setState(() {
      _stickToBottom = true;
      _pending = 0;
    });
    _scrollToLatest(animate: true);
  }

  /// 列表末尾新到了几条。占位换成真消息时条数不变，但末尾换了人，也算到了。
  int _countAppended(List<ChatEntry> previous, List<ChatEntry> next) {
    if (next.isEmpty) return 0;
    final grew = next.length - previous.length;
    final appended = previous.isEmpty ||
        previous.last.message.dedupeKey != next.last.message.dedupeKey;
    return appended ? math.max(1, grew) : math.max(0, grew);
  }

  /// 长按气泡选了「复制」：把那条消息的文字复制到剪贴板，在列表底部提示一声。
  void _copyMessage(String text) {
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    _showToast('已复制');
  }

  /// 点了选图的按钮。选了却没能加入的图（太大、不是图片、超出了张数）提示一声。
  Future<void> _pickImages() async {
    try {
      final failed = await ref.read(chatProvider.notifier).pickImages();
      if (failed > 0) {
        // 中文句子之间不加空格，写成一整条；拆成相邻的字符串会被要求补空格。
        _showToast(
          '$failed 张图片没能加入：一次最多 $chatMaxSendImages 张，单张不超过 20 MB，只支持 JPG、PNG、GIF、WebP',
        );
      }
    } on PlatformException catch (error) {
      _showToast('打不开选图界面：${error.message ?? '未知错误'}');
    }
  }

  /// 长按气泡选了「保存图片」。一张张存，存完提示一声。
  Future<void> _saveImages(List<ChatImage> images) async {
    final notifier = ref.read(chatProvider.notifier);
    final results = <SavedImage>[];
    for (final image in images) {
      results.add(await notifier.saveImage(image));
    }
    if (!mounted) return;
    final failures = results.where((result) => result.error != null).length;
    final String message;
    if (failures > 0) {
      final first = results.firstWhere((result) => result.error != null);
      message = failures == results.length
          ? '没存上：${first.error}'
          : '$failures 张没存上：${first.error}';
    } else if (results.length > 1) {
      message = '${results.length} 张图片都保存了';
    } else {
      message = chatSavedImageMessage(results.first);
    }
    _showToast(message);
  }

  /// 在列表底部、输入栏上方冒出来一下的提示。
  ///
  /// 不用 SnackBar：它贴在整个屏幕的底部，正好盖住输入栏。
  void _showToast(String message) {
    setState(() {
      _toastText = message;
      // 每次换一个新的，从头走一遍淡入淡出。
      _toastId += 1;
    });
  }
}

/// 复制、存图之后，列表底部中间冒出来一下的提示。
///
/// 出现在输入栏上方，不挡输入。自己走完淡入、停留、淡出，再让页面撤掉它。
class _Toast extends StatefulWidget {
  const _Toast({required this.message, required this.onFinished, super.key});

  final String message;
  final VoidCallback onFinished;

  @override
  State<_Toast> createState() => _ToastState();
}

class _ToastState extends State<_Toast> with SingleTickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 150),
  );

  Timer? _dismiss;

  @override
  void initState() {
    super.initState();
    _fade.forward();
    _dismiss = Timer(const Duration(milliseconds: 1400), () async {
      await _fade.reverse();
      // 淡出途中页面关掉的话，什么都不用做。
      if (mounted) widget.onFinished();
    });
  }

  @override
  void dispose() {
    _dismiss?.cancel();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return IgnorePointer(
      child: FadeTransition(
        opacity: _fade,
        child: Semantics(
          label: widget.message,
          liveRegion: true,
          excludeSemantics: true,
          child: Material(
            color: theme.colorScheme.inverseSurface,
            surfaceTintColor: Colors.transparent,
            elevation: 3,
            borderRadius: BorderRadius.circular(AppRadii.control),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.lg,
                vertical: AppSpacing.md - 2,
              ),
              child: ConstrainedBox(
                // 长提示（没存上的原因、旧系统上的保存位置）最多占这么多宽，
                // 两行写不完的省略。
                constraints: const BoxConstraints(maxWidth: 320),
                child: Text(
                  widget.message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onInverseSurface,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 往上翻历史时来了新消息，右下角出现的「回到最新」。
class _JumpToLatest extends StatelessWidget {
  const _JumpToLatest({required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return FilledButton.tonalIcon(
      onPressed: onTap,
      // 浮在消息上面，给一点阴影和底色，免得和气泡的文字糊在一起。
      style: FilledButton.styleFrom(elevation: 3),
      icon: const Icon(Icons.keyboard_arrow_down, size: 20),
      label: Text('$count 条新消息'),
    );
  }
}

/// 顶栏名字下面那一行：一个状态点加文字。
///
/// 状态不靠颜色单独表达：能不能用看文字，点只是辅助。
class _StatusLabel extends StatelessWidget {
  const _StatusLabel({required this.label, required this.online});

  final String label;
  final bool online;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          width: AppSpacing.sm,
          height: AppSpacing.sm,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: online ? theme.colorScheme.primary : null,
            border: online
                ? null
                : Border.all(color: theme.colorScheme.outline, width: 2),
          ),
        ),
        const SizedBox(width: AppSpacing.md),
        Text(
          label,
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// 顶栏下面那一行：用不了的原因和去处、端口被占的警告，或者可以关掉的说明。
class _NoticeBar extends ConsumerWidget {
  const _NoticeBar({required this.chat});

  final ChatState chat;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    Widget notice(
      IconData icon,
      String message, {
      List<Widget> actions = const <Widget>[],
    }) =>
        _NoticeCard(
          icon: icon,
          message: message,
          background: theme.colorScheme.surfaceContainerHighest,
          foreground: theme.colorScheme.onSurfaceVariant,
          actions: actions,
        );

    switch (chat.availability) {
      case ChatAvailability.disabled:
        return notice(
          Icons.pause_circle_outline,
          '聊天窗口未启用',
          actions: <Widget>[
            TextButton(
              onPressed: () => context.go(AppRoute.settings),
              child: const Text('去设置'),
            ),
          ],
        );
      case ChatAvailability.needsRestart:
        return notice(
          Icons.restart_alt,
          '聊天窗口未生效，重启 Bot 后启用',
          actions: <Widget>[
            TextButton(
              onPressed: () => unawaited(
                _runBotAction(ref, chat.instanceId, restart: true),
              ),
              child: const Text('重启'),
            ),
          ],
        );
      case ChatAvailability.stopped:
        return notice(
          Icons.smart_toy_outlined,
          'Bot 未运行，启动后可以继续聊天',
          actions: <Widget>[
            TextButton(
              onPressed: () => unawaited(
                _runBotAction(ref, chat.instanceId, restart: false),
              ),
              child: const Text('去启动'),
            ),
          ],
        );
      case ChatAvailability.starting:
        return notice(Icons.hourglass_top, 'Bot 正在启动，稍候即可聊天');
      case ChatAvailability.noOwner:
        return notice(Icons.person_off_outlined, '这个实例没有配置主人 QQ，聊天窗口无法使用');
      case ChatAvailability.noInstance:
        // 连实例都没有，谈不上"接没接入 QQ"。
        return const SizedBox.shrink();
      case ChatAvailability.ready:
        break;
    }

    final listenError = chat.bridge.listenError;
    if (listenError != null) {
      return _NoticeCard(
        icon: Icons.warning_amber_rounded,
        message: '$listenError，SnowLuma 连不上 Bot',
        background: theme.colorScheme.tertiaryContainer,
        foreground: theme.colorScheme.onTertiaryContainer,
      );
    }
    if (chat.noticeDismissed) return const SizedBox.shrink();
    return _NoticeCard(
      icon: Icons.info_outline,
      message: chat.bridge.protocolConnected
          ? '你发的消息直接交给 Bot，不发到 QQ；Bot 的回复这里和 QQ 都有。'
          : '没有接入 QQ，消息只在这里收发。',
      background: theme.colorScheme.secondaryContainer,
      foreground: theme.colorScheme.onSecondaryContainer,
      actions: <Widget>[
        IconButton(
          tooltip: '不再显示',
          visualDensity: VisualDensity.compact,
          onPressed: () => ref.read(chatProvider.notifier).dismissNotice(),
          icon: const Icon(Icons.close),
        ),
      ],
    );
  }
}

class _NoticeCard extends StatelessWidget {
  const _NoticeCard({
    required this.icon,
    required this.message,
    required this.background,
    required this.foreground,
    this.actions = const <Widget>[],
  });

  final IconData icon;
  final String message;
  final Color background;
  final Color foreground;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        0,
        AppSpacing.lg,
        AppSpacing.sm,
      ),
      child: Material(
        color: background,
        borderRadius: BorderRadius.circular(AppRadii.control),
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1, right: AppSpacing.sm),
                child: Icon(icon, size: 18, color: foreground),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Text(
                    message,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: foreground,
                        ),
                  ),
                ),
              ),
              ...actions,
            ],
          ),
        ),
      ),
    );
  }
}

/// 启动或重启某个实例的 Bot。
Future<void> _runBotAction(
  WidgetRef ref,
  String? instanceId, {
  required bool restart,
}) async {
  final instance = ref
      .read(instancesProvider)
      .valueOrNull
      ?.where((candidate) => candidate.id == instanceId)
      .firstOrNull;
  if (instance == null) return;
  final console = ref.read(processConsoleProvider.notifier);
  if (restart) {
    await console.restartBot(instance);
  } else {
    await console.startBot(instance);
  }
}
