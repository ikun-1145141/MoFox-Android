import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:mofox_android/core/theme/app_theme.dart';
import 'package:mofox_android/features/chat/domain/chat_logic.dart';
import 'package:mofox_android/features/chat/domain/chat_models.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_avatar.dart';
import 'package:mofox_android/features/chat/presentation/widgets/chat_image.dart';

/// 主人和 Bot 的私聊消息列表。
///
/// 消息按时间从上到下排。内容比屏幕短时整列贴着底部（聊天软件的惯例），
/// 比屏幕长时可以往上翻历史。不用倒序列表来做这件事，倒序会让读屏软件把
/// 消息从新到旧念出来。
class ChatMessageList extends StatelessWidget {
  const ChatMessageList({
    required this.entries,
    required this.controller,
    required this.botTitle,
    required this.onRetry,
    required this.onCopy,
    required this.onQuote,
    required this.onSaveImages,
    this.ownerAvatar,
    this.botAvatar,
    this.onAvatarTap,
    super.key,
  });

  final List<ChatEntry> entries;
  final ScrollController controller;

  /// Bot 昵称，给 Bot 的头像取字，也用在引用条上。
  final String botTitle;
  final ValueChanged<String> onRetry;

  /// 长按气泡，在菜单里选了「复制」。参数是那条消息的文字（不带图片占位）。
  final ValueChanged<String> onCopy;

  /// 长按气泡，在菜单里选了「引用」。
  final ValueChanged<ChatEntry> onQuote;

  /// 长按气泡，在菜单里选了「保存图片」。参数是那条消息里的全部图片。
  final ValueChanged<List<ChatImage>> onSaveImages;

  /// 两边换过的头像；没换过时为 null，显示默认的。
  final Uint8List? ownerAvatar;
  final Uint8List? botAvatar;

  /// 点了哪一边的头像。不给的话头像点不了。
  final ValueChanged<ChatRole>? onAvatarTap;

  /// 不超过这么多项时整列直接排出来，这样内容不足一屏时可以贴底；
  /// 再多就用按需构建的列表，长历史不至于一次排完。
  static const int _inlineLimit = 100;

  static const EdgeInsetsGeometry _padding = EdgeInsets.fromLTRB(
    AppSpacing.sm,
    AppSpacing.sm,
    AppSpacing.sm,
    AppSpacing.sm,
  );

  @override
  Widget build(BuildContext context) {
    final items = buildChatListItems(entries);
    if (items.length <= _inlineLimit) {
      return LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          controller: controller,
          child: ConstrainedBox(
            // 至少撑满一屏，配合下面的靠底对齐，消息少时也停在输入栏上方。
            constraints: BoxConstraints(
              minHeight:
                  constraints.hasBoundedHeight ? constraints.maxHeight : 0,
            ),
            child: Padding(
              padding: _padding,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.end,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[for (final item in items) _buildItem(item)],
              ),
            ),
          ),
        ),
      );
    }
    return CustomScrollView(
      controller: controller,
      slivers: <Widget>[
        SliverPadding(
          padding: _padding,
          sliver: SliverList.builder(
            itemCount: items.length,
            itemBuilder: (context, index) => _buildItem(items[index]),
          ),
        ),
      ],
    );
  }

  Widget _buildItem(ChatItem item) => switch (item) {
        ChatDaySeparatorItem(:final label) => _DaySeparator(label),
        ChatMessageItem(:final entry, :final showAvatar, :final showTime) =>
          _MessageRow(
            entry: entry,
            showAvatar: showAvatar,
            showTime: showTime,
            botTitle: botTitle,
            ownerAvatar: ownerAvatar,
            botAvatar: botAvatar,
            onAvatarTap: onAvatarTap,
            onRetry: onRetry,
            onLongPress: (context) => showChatMessageActions(
              context,
              entry: entry,
              onCopy: onCopy,
              onQuote: onQuote,
              onSaveImages: onSaveImages,
            ),
          ),
      };
}

enum _MessageAction { copy, saveImages, quote }

/// 长按气泡弹出来的菜单：复制、保存图片、引用。
///
/// 直接长按就复制的话，带图的消息没法存图，也没法引用。所以长按一律弹菜单，
/// 复制是其中一项。
Future<void> showChatMessageActions(
  BuildContext context, {
  required ChatEntry entry,
  required ValueChanged<String> onCopy,
  required ValueChanged<ChatEntry> onQuote,
  required ValueChanged<List<ChatImage>> onSaveImages,
}) async {
  final message = entry.message;
  final text = chatQuoteTextOf(message.text).trim();
  final images = message.images;
  final action = await showModalBottomSheet<_MessageAction>(
    context: context,
    showDragHandle: true,
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (text.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.content_copy),
              title: const Text('复制'),
              onTap: () => Navigator.of(sheetContext).pop(_MessageAction.copy),
            ),
          if (images.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.download_outlined),
              title:
                  Text(images.length > 1 ? '保存 ${images.length} 张图片' : '保存图片'),
              onTap: () =>
                  Navigator.of(sheetContext).pop(_MessageAction.saveImages),
            ),
          ListTile(
            leading: const Icon(Icons.format_quote_outlined),
            title: const Text('引用'),
            onTap: () => Navigator.of(sheetContext).pop(_MessageAction.quote),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
      ),
    ),
  );
  // 收起菜单时什么都不做。
  if (action == null) return;
  switch (action) {
    case _MessageAction.copy:
      onCopy(text);
    case _MessageAction.saveImages:
      onSaveImages(images);
    case _MessageAction.quote:
      onQuote(entry);
  }
}

/// 气泡最宽占屏幕宽度的这个比例。再留出头像、时间和两侧边距的位置。
const double _bubbleWidthFraction = 0.8;

/// 宽屏（平板、横屏）上气泡最宽这么多逻辑像素，免得拉成一条长带。
const double _bubbleMaxWidth = 560;

class _DaySeparator extends StatelessWidget {
  const _DaySeparator(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.xs, bottom: AppSpacing.sm),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md - 2,
            vertical: AppSpacing.xs,
          ),
          decoration: ShapeDecoration(
            color: theme.colorScheme.surfaceContainerHigh,
            shape: const StadiumBorder(),
          ),
          child: Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

class _MessageRow extends StatelessWidget {
  const _MessageRow({
    required this.entry,
    required this.showAvatar,
    required this.showTime,
    required this.botTitle,
    required this.ownerAvatar,
    required this.botAvatar,
    required this.onAvatarTap,
    required this.onRetry,
    required this.onLongPress,
  });

  final ChatEntry entry;
  final bool showAvatar;
  final bool showTime;
  final String botTitle;

  /// 两边换过的头像；没换过时为 null。
  final Uint8List? ownerAvatar;
  final Uint8List? botAvatar;

  /// 点了哪一边的头像。
  final ValueChanged<ChatRole>? onAvatarTap;
  final ValueChanged<String> onRetry;

  /// 长按气泡。参数是气泡所在的 [BuildContext]，菜单从它弹出来。
  final ValueChanged<BuildContext> onLongPress;

  @override
  Widget build(BuildContext context) {
    final isOwner = entry.message.role == ChatRole.owner;
    const gap = SizedBox(width: AppSpacing.sm);
    // 同一方连着发时只在第一条旁边放头像，后面的留出同样的位置。
    Widget avatar() => showAvatar
        ? ChatAvatar(
            label: isOwner ? '' : botTitle,
            isBot: !isOwner,
            image: isOwner ? ownerAvatar : botAvatar,
            onTap: onAvatarTap == null
                ? null
                : () => onAvatarTap!(
                      isOwner ? ChatRole.owner : ChatRole.bot,
                    ),
          )
        : const SizedBox(width: ChatAvatar.defaultSize);
    // 时间（或发送状态）占一个定宽的位置：不显示时间的那条也留着，
    // 同一组里的气泡才能对齐。
    Widget sideSlot() => _MessageSide(
          entry: entry,
          showTime: showTime,
          onRetry: onRetry,
          // 时间贴着气泡：主人的气泡在右边，时间就在它左边靠右对齐。
          alignEnd: isOwner,
        );
    Widget bubble() => _Bubble(
          message: entry.message,
          botTitle: botTitle,
          onLongPress: () => onLongPress(context),
        );
    // 头像顶对齐气泡；时间和发送状态贴着气泡底边。
    // 气泡放在 Flexible 里：长消息先让出时间槽的位置，再在剩下的宽度里换行。
    final bubbleLine = Flexible(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: isOwner
            ? <Widget>[
                sideSlot(),
                gap,
                Flexible(child: bubble()),
              ]
            : <Widget>[
                Flexible(child: bubble()),
                gap,
                sideSlot(),
              ],
      ),
    );
    return Padding(
      padding: EdgeInsets.only(
        top: showAvatar ? AppSpacing.sm : AppSpacing.xs,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment:
            isOwner ? MainAxisAlignment.end : MainAxisAlignment.start,
        children: isOwner
            ? <Widget>[bubbleLine, gap, avatar()]
            : <Widget>[avatar(), gap, bubbleLine],
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({
    required this.message,
    required this.botTitle,
    required this.onLongPress,
  });

  final ChatMessage message;

  /// Bot 昵称，给引用条取字。
  final String botTitle;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isOwner = message.role == ChatRole.owner;
    final parts = chatContentParts(message);
    final hasText = parts.any((part) => part is ChatTextPart);
    final quote = message.quote;
    final foreground = isOwner
        ? theme.colorScheme.onSecondaryContainer
        : theme.colorScheme.onSurface;

    // 气泡的底色、圆角和内边距。带文字的整条用它；只有图的消息没有气泡，
    // 只有它的引用条垫一层。
    //
    // 主人的气泡和主人的头像用同一个色。深色模式下它是偏灰的蓝；
    // 主容器色在深色模式下是一大块深蓝，太扎眼。
    final bubbleColor = isOwner
        ? theme.colorScheme.secondaryContainer
        : theme.colorScheme.surfaceContainerHigh;
    // 朝着头像的那个上角收窄一点，其余三角用控件圆角。
    final bubbleRadius = BorderRadius.only(
      topLeft: Radius.circular(isOwner ? AppRadii.control : AppSpacing.xs),
      topRight: Radius.circular(isOwner ? AppSpacing.xs : AppRadii.control),
      bottomLeft: const Radius.circular(AppRadii.control),
      bottomRight: const Radius.circular(AppRadii.control),
    );
    const bubblePadding = EdgeInsets.symmetric(
      horizontal: AppSpacing.md,
      vertical: AppSpacing.sm + 2,
    );
    final quoteBar = quote == null
        ? null
        : _QuoteBar(quote: quote, botTitle: botTitle, foreground: foreground);

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (quoteBar != null)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs + 2),
            // 只有图的时候引用条自己带一层气泡的底色：不然它悬在页面底色上，
            // 和下面的图看不出是一起的。
            child: hasText
                ? quoteBar
                : Container(
                    padding: bubblePadding,
                    decoration: BoxDecoration(
                      color: bubbleColor,
                      borderRadius: bubbleRadius,
                    ),
                    child: quoteBar,
                  ),
          ),
        // 什么都没有（认不出的消息段）：写一句说明。
        if (parts.isEmpty)
          Text(
            '（不支持的消息内容）',
            style: theme.textTheme.bodyLarge?.copyWith(
              color: foreground,
              fontStyle: FontStyle.italic,
            ),
          ),
        for (final (index, part) in parts.indexed)
          Padding(
            // 图和图、图和文字之间留一条缝；最后一块后面不用留。
            padding: EdgeInsets.only(
              bottom: index == parts.length - 1 ? 0 : AppSpacing.xs + 2,
            ),
            child: switch (part) {
              ChatTextPart(:final text) => Text(
                  text,
                  style: theme.textTheme.bodyLarge?.copyWith(color: foreground),
                ),
              ChatImagePart(:final image) => ChatThumbnail(
                  image: image,
                  // 点图看大图；长按照旧弹菜单（按在整个气泡上）。
                  onTap: () => openChatImageViewer(context, image),
                ),
            },
          ),
      ],
    );

    final who = isOwner ? '我' : 'Bot';
    final spoken = message.images.isEmpty
        ? message.text
        // 读屏软件不必把占位的方括号念出来。
        : '${chatQuoteTextOf(message.text).trim()}，${message.images.length} 张图片'
            .trim();
    return GestureDetector(
      onLongPress: onLongPress,
      child: Semantics(
        label: '$who：$spoken',
        hint: '长按复制、保存图片或引用',
        onLongPress: onLongPress,
        excludeSemantics: true,
        child: hasText
            // 带文字的照常放在气泡里。
            ? Container(
                constraints: BoxConstraints(
                  maxWidth: math.min(
                    MediaQuery.sizeOf(context).width * _bubbleWidthFraction,
                    _bubbleMaxWidth,
                  ),
                ),
                padding: bubblePadding,
                decoration: BoxDecoration(
                  color: bubbleColor,
                  borderRadius: bubbleRadius,
                ),
                child: content,
              )
            // 只有图的：不加底色，图自己带圆角，和聊天软件里一样。
            : ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: _bubbleMaxWidth),
                child: content,
              ),
      ),
    );
  }
}

/// 气泡上方的引用条：谁说的，说了什么。
class _QuoteBar extends StatelessWidget {
  const _QuoteBar({
    required this.quote,
    required this.botTitle,
    required this.foreground,
  });

  final ChatQuote quote;

  /// Bot 昵称，引用的是 Bot 的话时显示它。
  final String botTitle;

  /// 气泡里文字的颜色，和气泡底色配好的。
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isOwner = quote.role == ChatRole.owner;
    final text = quote.text.trim();
    final shown = <String>[
      if (text.isNotEmpty) text,
      if (quote.hasImage) chatImagePlaceholder,
    ].join(' ');
    final accent = theme.colorScheme.primary;
    return Container(
      padding: const EdgeInsets.only(left: AppSpacing.sm + 2),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: accent, width: 3)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            isOwner ? '我' : (botTitle.isEmpty ? 'Bot' : botTitle),
            style: theme.textTheme.labelMedium?.copyWith(
              color: accent,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (shown.isNotEmpty)
            Text(
              shown,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              // 比正文淡一点：它是上下文，不是这句话本身。
              style: theme.textTheme.bodySmall?.copyWith(
                color: foreground.withValues(alpha: 0.75),
              ),
            ),
        ],
      ),
    );
  }
}

/// 气泡旁边的定宽位置：时间，或者窗口发出的消息的发送状态。
class _MessageSide extends StatelessWidget {
  const _MessageSide({
    required this.entry,
    required this.showTime,
    required this.onRetry,
    required this.alignEnd,
  });

  final ChatEntry entry;

  /// 这一条要不要标时间。同一分钟里的第二条及以后不重复标。
  final bool showTime;

  final ValueChanged<String> onRetry;
  final bool alignEnd;

  /// 定宽。放得下"发送中"和四位数字的时间。
  static const double width = 46;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mutedStyle = theme.textTheme.labelSmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final child = switch (entry.sendState) {
      ChatSendState.sending => Text('发送中', style: mutedStyle),
      ChatSendState.failed => Semantics(
          button: true,
          label: '没发出去，点按重试',
          excludeSemantics: true,
          child: IconButton(
            tooltip: '没发出去，点按重试',
            // 按钮占满时间槽，点得着的范围够大；留白把图标推到靠气泡的那一头，
            // 和时间的位置对齐。（IconButton 的 alignment 参数管不到图标的位置。）
            padding: alignEnd
                ? const EdgeInsets.only(left: width - 18)
                : const EdgeInsets.only(right: width - 18),
            // 和一行字的气泡差不多高，图标正好对着气泡的中线。主题默认会把
            // 按钮连布局一起撑到 48 高，这一行就比气泡高出一截。
            style: IconButton.styleFrom(
              minimumSize: const Size(width, 40),
              maximumSize: const Size(width, 40),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => onRetry(entry.id),
            icon: Icon(
              Icons.error_outline,
              size: 18,
              color: theme.colorScheme.error,
            ),
          ),
        ),
      ChatSendState.sent || null => showTime
          ? Text(formatChatTime(entry.message.time), style: mutedStyle)
          : const SizedBox.shrink(),
    };
    return SizedBox(
      width: width,
      child: Padding(
        padding: const EdgeInsets.only(bottom: AppSpacing.xs),
        child: Align(
          alignment: alignEnd ? Alignment.centerRight : Alignment.centerLeft,
          child: child,
        ),
      ),
    );
  }
}
