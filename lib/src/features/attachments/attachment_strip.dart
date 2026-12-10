import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/platform.dart';
import '../../core/theme.dart';
import 'attachment_picker.dart';
import 'attachment_providers.dart';

/// 참고 사진 썸네일 줄 — 썸네일(탭=크게 보기, ×=빼기) + 추가 타일.
///
/// 저장소 쓰기는 하지 않는다. 추가는 [onAddImages] 로 원본 바이트를 넘기고, 빼기는
/// [onRemove] 로 키만 알린다 — 실제 파일 삭제 시점(편집 시트는 저장 후, 상세 화면은
/// 즉시)은 호출자가 정한다.
class AttachmentStrip extends StatelessWidget {
  const AttachmentStrip({
    super.key,
    required this.keys,
    this.onAddImages,
    this.onRemove,
    this.busy = false,
  });

  final List<String> keys;

  /// null 이면 추가 타일을 숨긴다 (읽기 전용).
  final Future<void> Function(List<Uint8List> images)? onAddImages;

  /// null 이면 × 버튼을 숨긴다.
  final void Function(String key)? onRemove;

  /// 사진을 처리(축소·저장) 중 — 추가 타일에 진행 표시.
  final bool busy;

  static double get _size => AppPlatform.isMobile ? 64 : 76;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: AppTokens.space8,
      runSpacing: AppTokens.space8,
      children: [
        for (var i = 0; i < keys.length; i++)
          _Thumb(
            key: ValueKey('attachment-thumb-${keys[i]}'),
            attachmentKey: keys[i],
            size: _size,
            onTap: () => showAttachmentViewer(context, keys, initialIndex: i),
            onRemove: onRemove == null ? null : () => onRemove!(keys[i]),
          ),
        if (onAddImages != null)
          _AddTile(size: _size, busy: busy, onAddImages: onAddImages!),
      ],
    );
  }
}

class _Thumb extends ConsumerWidget {
  const _Thumb({
    super.key,
    required this.attachmentKey,
    required this.size,
    required this.onTap,
    this.onRemove,
  });

  final String attachmentKey;
  final double size;
  final VoidCallback onTap;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final file = ref.watch(attachmentFileProvider(attachmentKey));
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final Widget content = switch (file) {
      AsyncData(value: final File f) => Image.file(
        f,
        fit: BoxFit.cover,
        cacheWidth: (size * dpr).round(),
        errorBuilder: (_, _, _) => _placeholder(scheme, broken: true),
      ),
      AsyncData() || AsyncError() => _placeholder(scheme, broken: true),
      _ => _placeholder(scheme),
    };
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: Material(
              color: scheme.surfaceContainerHighest,
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppTokens.radiusM),
                side: BorderSide(color: scheme.outlineVariant),
              ),
              child: InkWell(
                onTap: onTap,
                child: Tooltip(message: '크게 보기', child: content),
              ),
            ),
          ),
          if (onRemove != null)
            Positioned(
              top: -6,
              right: -6,
              child: Tooltip(
                message: '사진 빼기',
                child: Material(
                  color: scheme.inverseSurface,
                  shape: const CircleBorder(),
                  child: InkWell(
                    key: ValueKey('attachment-remove-$attachmentKey'),
                    customBorder: const CircleBorder(),
                    onTap: onRemove,
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: Icon(
                        Icons.close_rounded,
                        size: 14,
                        color: scheme.onInverseSurface,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _placeholder(ColorScheme scheme, {bool broken = false}) => Center(
    child: broken
        ? Icon(
            Icons.broken_image_outlined,
            color: scheme.onSurfaceVariant,
            size: 22,
          )
        : const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
  );
}

class _AddTile extends StatelessWidget {
  const _AddTile({
    required this.size,
    required this.busy,
    required this.onAddImages,
  });

  final double size;
  final bool busy;
  final Future<void> Function(List<Uint8List>) onAddImages;

  Future<void> _pick(BuildContext context, AttachmentSource source) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final images = await pickAttachmentBytes(source);
      if (source == AttachmentSource.clipboard && images.isEmpty) {
        messenger?.showSnackBar(
          const SnackBar(
            content: Text('클립보드에 이미지가 없어요.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      if (images.isNotEmpty) await onAddImages(images);
    } catch (e) {
      debugPrint('[attachments] 가져오기 실패: $e');
      messenger?.showSnackBar(
        const SnackBar(
          content: Text('사진을 가져오지 못했어요.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sources = availableAttachmentSources();
    return SizedBox(
      width: size,
      height: size,
      child: MenuAnchor(
        menuChildren: [
          for (final s in sources)
            MenuItemButton(
              key: ValueKey('attachment-source-${s.name}'),
              leadingIcon: Icon(attachmentSourceIcon(s), size: 18),
              onPressed: () => _pick(context, s),
              child: Text(attachmentSourceLabel(s)),
            ),
        ],
        builder: (context, controller, _) => Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTokens.radiusM),
            side: BorderSide(color: scheme.outline),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('attachment-add'),
            onTap: busy
                ? null
                : () => controller.isOpen
                      ? controller.close()
                      : controller.open(),
            child: Tooltip(
              message: AppPlatform.isMobile ? '사진 추가' : '사진 추가 (끌어놓기도 가능)',
              child: Center(
                child: busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.add_photo_alternate_outlined,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '사진',
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 데스크탑 — 이미지 파일을 [child] 위로 끌어놓으면 [onImages] 로 넘긴다.
/// 끌고 있는 동안 테두리로 표시. 모바일에선 [child] 그대로.
class AttachmentDropZone extends StatefulWidget {
  const AttachmentDropZone({
    super.key,
    required this.onImages,
    required this.child,
  });

  final Future<void> Function(List<Uint8List> images) onImages;
  final Widget child;

  @override
  State<AttachmentDropZone> createState() => _AttachmentDropZoneState();
}

class _AttachmentDropZoneState extends State<AttachmentDropZone> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    if (!AppPlatform.isDesktop) return widget.child;
    final scheme = Theme.of(context).colorScheme;
    return DropTarget(
      onDragEntered: (_) => setState(() => _hovering = true),
      onDragExited: (_) => setState(() => _hovering = false),
      onDragDone: (details) async {
        setState(() => _hovering = false);
        final images = <Uint8List>[
          for (final f in details.files.where(
            (f) => looksLikeImagePath(f.path),
          ))
            await f.readAsBytes(),
        ];
        if (images.isNotEmpty) await widget.onImages(images);
      },
      child: Stack(
        children: [
          widget.child,
          if (_hovering)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.06),
                    border: Border.all(color: scheme.primary, width: 2),
                    borderRadius: BorderRadius.circular(AppTokens.radiusL),
                  ),
                  child: Center(
                    child: Text(
                      '여기에 놓으면 사진이 붙어요',
                      style: Theme.of(
                        context,
                      ).textTheme.titleSmall?.copyWith(color: scheme.primary),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 사진 크게 보기 — 좌우 넘기기(화살표 키·스와이프), 확대(핀치·스크롤), Esc 닫기.
Future<void> showAttachmentViewer(
  BuildContext context,
  List<String> keys, {
  int initialIndex = 0,
}) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black87,
    builder: (_) => _AttachmentViewer(keys: keys, initialIndex: initialIndex),
  );
}

class _CloseViewerIntent extends Intent {
  const _CloseViewerIntent();
}

class _PageIntent extends Intent {
  const _PageIntent(this.delta);
  final int delta;
}

class _AttachmentViewer extends StatefulWidget {
  const _AttachmentViewer({required this.keys, required this.initialIndex});

  final List<String> keys;
  final int initialIndex;

  @override
  State<_AttachmentViewer> createState() => _AttachmentViewerState();
}

class _AttachmentViewerState extends State<_AttachmentViewer> {
  late final PageController _pages = PageController(
    initialPage: widget.initialIndex,
  );
  late int _index = widget.initialIndex;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  void _go(int delta) {
    final next = (_index + delta).clamp(0, widget.keys.length - 1);
    if (next == _index) return;
    _pages.animateToPage(
      next,
      duration: AppTokens.motionMid,
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    final multi = widget.keys.length > 1;
    // Esc 는 전용 Intent — DismissIntent 는 아래 Scaffold 가 삼킨다.
    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.escape): _CloseViewerIntent(),
        SingleActivator(LogicalKeyboardKey.arrowLeft): _PageIntent(-1),
        SingleActivator(LogicalKeyboardKey.arrowRight): _PageIntent(1),
      },
      child: Actions(
        actions: {
          _CloseViewerIntent: CallbackAction<_CloseViewerIntent>(
            onInvoke: (_) => Navigator.of(context).pop(),
          ),
          _PageIntent: CallbackAction<_PageIntent>(
            onInvoke: (i) => _go(i.delta),
          ),
        },
        child: Focus(
          autofocus: true,
          child: Dialog.fullscreen(
            backgroundColor: Colors.transparent,
            child: Stack(
              children: [
                PageView.builder(
                  controller: _pages,
                  itemCount: widget.keys.length,
                  onPageChanged: (i) => setState(() => _index = i),
                  itemBuilder: (_, i) => GestureDetector(
                    onTap: () => Navigator.of(context).pop(),
                    child: InteractiveViewer(
                      maxScale: 5,
                      child: Center(
                        child: _FullImage(attachmentKey: widget.keys[i]),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: AppTokens.space16,
                  right: AppTokens.space16,
                  child: IconButton.filledTonal(
                    key: const ValueKey('attachment-viewer-close'),
                    tooltip: '닫기 (Esc)',
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ),
                if (multi) ...[
                  Positioned(
                    bottom: AppTokens.space24,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: Text(
                        '${_index + 1} / ${widget.keys.length}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  if (AppPlatform.isDesktop && _index > 0)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.all(AppTokens.space16),
                        child: IconButton.filledTonal(
                          tooltip: '이전 (←)',
                          icon: const Icon(Icons.chevron_left_rounded),
                          onPressed: () => _go(-1),
                        ),
                      ),
                    ),
                  if (AppPlatform.isDesktop && _index < widget.keys.length - 1)
                    Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: const EdgeInsets.all(AppTokens.space16),
                        child: IconButton.filledTonal(
                          tooltip: '다음 (→)',
                          icon: const Icon(Icons.chevron_right_rounded),
                          onPressed: () => _go(1),
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FullImage extends ConsumerWidget {
  const _FullImage({required this.attachmentKey});

  final String attachmentKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return switch (ref.watch(attachmentFileProvider(attachmentKey))) {
      AsyncData(value: final File f) => Image.file(f, fit: BoxFit.contain),
      AsyncData() || AsyncError() => const Text(
        '사진을 불러오지 못했어요',
        style: TextStyle(color: Colors.white70),
      ),
      _ => const CircularProgressIndicator(),
    };
  }
}
