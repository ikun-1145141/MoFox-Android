import 'package:flutter/material.dart';
import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_image.dart';

/// 聊天窗口底部的输入栏。
///
/// 单行输入，键盘上的回车即发送（手机聊天软件的惯例）；不能发的时候置灰
/// 并在输入框里说明原因。
///
/// 输入框是聊天软件惯用的那种圆角填充框：不带描边，和发送按钮一样高，
/// 比设置页里的表单框矮一截，把地方留给消息。
///
/// 输入栏上面还可以挂着两样东西：选好了还没发出去的图片，和正要引用的那条
/// 消息的预览。只选了图不写字也能发；只引用不写字、也不带图的话发不出去。
class ChatComposer extends StatefulWidget {
  const ChatComposer({
    required this.availability,
    required this.onSend,
    required this.onSent,
    this.draftImages = const <String>[],
    this.imageDir,
    this.canPickImages = true,
    this.replyQuote,
    this.botTitle = '',
    this.onPickImage,
    this.onRemoveDraftImage,
    this.onCancelReply,
    super.key,
  });

  final ChatAvailability availability;
  final ValueChanged<String> onSend;

  /// 发出去之后的通知，页面用它把列表滚到底。
  final VoidCallback onSent;

  /// 选好了还没发出去的图片（聊天图片目录里的文件名）。
  final List<String> draftImages;

  /// 聊天图片目录。发不出图（没有目录）时选图的按钮不亮。
  final String? imageDir;

  /// 还能不能再选图（一次最多 [chatMaxSendImages] 张）。
  final bool canPickImages;

  /// 正要引用的那条消息；没在引用时为 null。
  final ChatQuote? replyQuote;

  /// Bot 昵称，引用预览条上显示它。
  final String botTitle;
  final VoidCallback? onPickImage;
  final ValueChanged<String>? onRemoveDraftImage;
  final VoidCallback? onCancelReply;

  /// 不能发的时候输入框里显示的原因。
  static String disabledHintFor(ChatAvailability availability) =>
      switch (availability) {
        ChatAvailability.ready => '发消息…',
        ChatAvailability.starting => 'Bot 正在启动…',
        ChatAvailability.stopped => 'Bot 未运行',
        ChatAvailability.needsRestart => '重启 Bot 后才能聊天',
        ChatAvailability.noOwner => '未配置主人 QQ',
        ChatAvailability.disabled => '聊天窗口未启用',
        ChatAvailability.noInstance => '还没有实例',
      };

  @override
  State<ChatComposer> createState() => _ChatComposerState();
}

class _ChatComposerState extends State<ChatComposer> {
  final TextEditingController _controller = TextEditingController();
  bool _hasText = false;

  bool get _enabled => widget.availability == ChatAvailability.ready;

  bool get _hasImages => widget.draftImages.isNotEmpty;

  bool get _canSubmit => _enabled && (_hasText || _hasImages);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _enabled;
    final scheme = Theme.of(context).colorScheme;
    const radius = BorderRadius.all(Radius.circular(AppSpacing.xxl));
    final replyQuote = widget.replyQuote;
    final imageDir = widget.imageDir;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.sm + 4,
        AppSpacing.xs + 2,
        AppSpacing.sm + 4,
        AppSpacing.sm + 2,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (replyQuote != null)
            _ReplyPreview(
              quote: replyQuote,
              botTitle: widget.botTitle,
              onCancel: widget.onCancelReply,
            ),
          if (_hasImages)
            _DraftStrip(
              images: widget.draftImages,
              imageDir: imageDir,
              onRemove: widget.onRemoveDraftImage,
            ),
          Row(
            children: <Widget>[
              // 左边是选图的按钮。没有图片目录（发不出图）、或者已经选满了，就不亮。
              IconButton(
                tooltip: '发图片',
                onPressed: enabled && widget.canPickImages && imageDir != null
                    ? () => widget.onPickImage?.call()
                    : null,
                icon: const Icon(Icons.image_outlined),
              ),
              Expanded(
                child: TextField(
                  controller: _controller,
                  enabled: enabled,
                  textInputAction: TextInputAction.send,
                  style: Theme.of(context).textTheme.bodyLarge,
                  onChanged: (value) => setState(() {
                    _hasText = value.trim().isNotEmpty;
                  }),
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    hintText: !enabled
                        ? ChatComposer.disabledHintFor(widget.availability)
                        : _hasImages
                            ? '给图片配一句话…'
                            : '发消息…',
                    isDense: true,
                    // 不能发的时候换一层更淡的底色：看得出这里有个输入框，只是
                    // 没亮起来。沿用主题的底色的话，浅色下是一块白影，深色下
                    // 和背景分不开。
                    fillColor: enabled
                        ? scheme.surfaceContainerHigh
                        : scheme.onSurface.withValues(alpha: 0.08),
                    // 输入框里写的是不能发的原因，按普通提示的字色来，不跟着变暗。
                    hintStyle: enabled
                        ? null
                        : TextStyle(color: scheme.onSurfaceVariant),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.lg,
                      vertical: AppSpacing.md,
                    ),
                    border: const OutlineInputBorder(
                      borderRadius: radius,
                      borderSide: BorderSide.none,
                    ),
                    enabledBorder: const OutlineInputBorder(
                      borderRadius: radius,
                      borderSide: BorderSide.none,
                    ),
                    disabledBorder: const OutlineInputBorder(
                      borderRadius: radius,
                      borderSide: BorderSide.none,
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: radius,
                      borderSide: BorderSide(color: scheme.primary, width: 1.5),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              // 高度沿用主题的 48，点按范围不缩水；只把左右留白收窄一点。
              FilledButton(
                style: FilledButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: AppSpacing.lg + 2),
                ),
                onPressed: _canSubmit ? _submit : null,
                child: const Text('发送'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _submit() {
    if (!_canSubmit) return;
    final text = _controller.text;
    _controller.clear();
    setState(() => _hasText = false);
    widget.onSend(text);
    widget.onSent();
  }
}

/// 输入栏上方的引用预览：「回复 <Bot 昵称>：上一句……」，右边能取消。
class _ReplyPreview extends StatelessWidget {
  const _ReplyPreview({
    required this.quote,
    required this.botTitle,
    required this.onCancel,
  });

  final ChatQuote quote;
  final String botTitle;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isOwner = quote.role == ChatRole.owner;
    final text = quote.text.trim();
    final shown = <String>[
      if (text.isNotEmpty) text,
      if (quote.hasImage) chatImagePlaceholder,
    ].join(' ');
    final name = isOwner ? '我' : (botTitle.isEmpty ? 'Bot' : botTitle);
    final accent = theme.colorScheme.primary;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.sm + 4,
        0,
        AppSpacing.xs,
        AppSpacing.sm,
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 3,
            height: 36,
            margin: const EdgeInsets.only(right: AppSpacing.sm + 2),
            decoration: BoxDecoration(
              color: accent,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: <InlineSpan>[
                  TextSpan(
                    text: '回复 $name：',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (shown.isNotEmpty)
                    TextSpan(
                      text: shown,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: '取消引用',
            visualDensity: VisualDensity.compact,
            onPressed: onCancel,
            icon: const Icon(Icons.close, size: 18),
          ),
        ],
      ),
    );
  }
}

/// 输入栏上方那一排待发送的图片缩略图。每张右上角有一个撤掉的按钮。
class _DraftStrip extends StatelessWidget {
  const _DraftStrip({
    required this.images,
    required this.imageDir,
    required this.onRemove,
  });

  final List<String> images;
  final String? imageDir;
  final ValueChanged<String>? onRemove;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      // 上下各留一点，撤掉的按钮才不会顶到边。
      height: chatDraftThumbSize + AppSpacing.xl,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm + 4),
        itemCount: images.length,
        separatorBuilder: (_, __) => const SizedBox(width: AppSpacing.md),
        itemBuilder: (context, index) {
          final name = images[index];
          final image = ChatImage(name: name);
          return Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(
                  top: AppSpacing.xs + 2,
                  right: AppSpacing.xs + 2,
                  bottom: AppSpacing.xs,
                ),
                child: ChatThumbnail(
                  image: image,
                  boxed: true,
                  onTap: imageDir == null
                      ? null
                      : () => openChatImageViewer(context, image),
                ),
              ),
              Positioned(
                top: 0,
                right: 0,
                child: Material(
                  color: scheme.inverseSurface,
                  shape: const CircleBorder(),
                  child: Semantics(
                    button: true,
                    label: '撤掉这张图',
                    excludeSemantics: true,
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: onRemove == null ? null : () => onRemove!(name),
                      child: SizedBox(
                        width: AppSpacing.xl - 2,
                        height: AppSpacing.xl - 2,
                        child: Icon(
                          Icons.close,
                          size: 14,
                          color: scheme.onInverseSurface,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
