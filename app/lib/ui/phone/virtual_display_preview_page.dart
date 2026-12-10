// Adapted from iamr0s/Ruto-GLM (Apache-2.0) — see THIRD_PARTY_NOTICES.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/phone_state.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/list_page_row.dart';
import '../common/search_capsule.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';

/// Opens [VirtualDisplayPreviewPage] for [preferredDisplayId] (if active),
/// directly opens the sole active virtual screen when only one exists, or shows
/// a compact Liquid Glass sheet picker when multiple virtual screens are active.
Future<void> openVirtualDisplayPreview(
  BuildContext context,
  List<PhoneVirtualDisplay> displays, {
  int? preferredDisplayId,
}) async {
  if (displays.isEmpty) {
    showBriefNotice(context, '当前没有运行中的虚拟屏幕');
    return;
  }
  PhoneVirtualDisplay? target;
  if (preferredDisplayId != null && preferredDisplayId > 0) {
    for (final d in displays) {
      if (d.displayId == preferredDisplayId) {
        target = d;
        break;
      }
    }
  }
  if (target == null && displays.length == 1) {
    target = displays.first;
  }
  target ??= await showAppSheet<PhoneVirtualDisplay>(
    context,
    builder: (sheetCtx) => SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetHeader('选择要查看的虚拟屏幕'),
          SheetGroup(
            children: [
              for (final d in displays)
                ListPageRow(
                  icon: AppIcons.thisPhone,
                  title: '虚拟屏 #${d.displayId} · ${d.name}',
                  subtitle: d.foregroundPackage != null &&
                          d.foregroundPackage!.isNotEmpty
                      ? '${d.width}×${d.height} · ${d.foregroundPackage}'
                      : '${d.width}×${d.height} · 点击查看并触控接管',
                  onTap: () => Navigator.of(sheetCtx).pop(d),
                ),
            ],
          ),
          const SizedBox(height: 12),
        ],
      ),
    ),
  );
  if (target == null || !context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => VirtualDisplayPreviewPage(display: target!),
    ),
  );
}

/// Live hardware-accelerated preview & manual touch-takeover screen for a
/// Shizuku-backed background [PhoneVirtualDisplay].
///
/// Renders via Flutter's native GPU [Texture] backed by Android's
/// `SurfaceProducer` (falling back to a `TextureView` [AndroidView]) so the
/// full `width × height` virtual display frame scales cleanly to fit the
/// viewport with zero right/bottom cropping and exact 1:1 touch mapping.
class VirtualDisplayPreviewPage extends ConsumerStatefulWidget {
  const VirtualDisplayPreviewPage({super.key, required this.display});

  final PhoneVirtualDisplay display;

  @override
  ConsumerState<VirtualDisplayPreviewPage> createState() =>
      _VirtualDisplayPreviewPageState();
}

class _VirtualDisplayPreviewPageState
    extends ConsumerState<VirtualDisplayPreviewPage> {
  static const int _actionDown = 0;
  static const int _actionUp = 1;
  static const int _actionMove = 2;
  static const int _actionCancel = 3;

  String? _activeAppLabel;
  bool _releasing = false;
  bool _immersive = false;
  bool _seenLive = false;
  int? _textureId;
  bool _attachingTexture = false;
  int? _activePointerId;
  Offset? _touchFeedbackNorm;
  Timer? _touchFadeTimer;

  PhoneControlController? _phoneCtrl;

  @override
  void initState() {
    super.initState();
    _phoneCtrl = ref.read(phoneControlProvider.notifier);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      unawaited(_attachGpuTexture());
    }
  }

  Future<void> _attachGpuTexture() async {
    if (_attachingTexture) return;
    _attachingTexture = true;
    final d = widget.display;
    final id = await _phoneCtrl?.attachDisplayPreview(
      d.displayId,
      width: d.width > 0 ? d.width : 1080,
      height: d.height > 0 ? d.height : 2400,
    );
    if (!mounted) {
      if (id != null) {
        unawaited(_phoneCtrl?.detachDisplayPreview(id));
      }
      return;
    }
    setState(() {
      _textureId = id;
      _attachingTexture = false;
    });
  }

  @override
  void dispose() {
    _touchFadeTimer?.cancel();
    final tid = _textureId;
    _textureId = null;
    if (tid != null) {
      unawaited(_phoneCtrl?.detachDisplayPreview(tid));
    }
    super.dispose();
  }

  void _sendTouch(
    PhoneVirtualDisplay d,
    BoxConstraints box,
    Offset localPosition,
    int action,
  ) {
    final w = box.maxWidth;
    final h = box.maxHeight;
    if (w <= 0 || h <= 0) return;
    final nx = (localPosition.dx / w).clamp(0.0, 1.0);
    final ny = (localPosition.dy / h).clamp(0.0, 1.0);
    final logicalW = (d.width > 0 ? d.width : 1080).toDouble();
    final logicalH = (d.height > 0 ? d.height : 2400).toDouble();
    unawaited(
      ref.read(phoneControlProvider.notifier).injectDisplayTouch(
            displayId: d.displayId,
            x: nx * logicalW,
            y: ny * logicalH,
            action: action,
          ),
    );
    if (action == _actionDown || action == _actionMove) {
      _touchFadeTimer?.cancel();
      if (mounted) {
        setState(() => _touchFeedbackNorm = Offset(nx, ny));
      }
    } else {
      _touchFadeTimer?.cancel();
      _touchFadeTimer = Timer(const Duration(milliseconds: 140), () {
        if (mounted) setState(() => _touchFeedbackNorm = null);
      });
    }
  }

  Future<void> _pickAndLaunchApp() async {
    final apps = await ref
        .read(phoneControlProvider.notifier)
        .listInstalledApps();
    if (!mounted) return;
    final chosen = await showAppSheet<PhoneInstalledApp>(
      context,
      heightFactor: 0.72,
      builder: (sheetCtx) => _VirtualDisplayAppPicker(apps: apps),
    );
    if (!mounted || chosen == null) return;
    final res = await ref
        .read(phoneControlProvider.notifier)
        .launchAppOnDisplay(chosen.packageName, widget.display.displayId);
    if (!mounted) return;
    if (res.ok) {
      setState(() => _activeAppLabel = res.label ?? chosen.label);
      showBriefNotice(
        context,
        '已在虚拟屏 #${widget.display.displayId} 启动 ${res.label ?? chosen.label}',
      );
    } else {
      showBriefNotice(context, '启动 ${chosen.label} 失败，请确认 Root / Shizuku 特权引擎正常');
    }
  }

  Future<void> _promptInputText() async {
    final result = await showAppDialog<({String text, bool clear})>(
      context: context,
      builder: (_) =>
          _VirtualDisplayInputDialog(displayId: widget.display.displayId),
    );
    if (result == null || !mounted) return;
    final ok = await ref
        .read(phoneControlProvider.notifier)
        .inputTextOnDisplay(
          widget.display.displayId,
          result.text,
          clear: result.clear,
        );
    if (mounted) {
      showBriefNotice(
        context,
        ok ? '文本已提交到虚拟屏输入框' : '未能提交文本（请先点击虚拟屏中的输入框聚焦）',
      );
    }
  }

  Future<void> _releaseAndClose() async {
    if (_releasing) return;
    setState(() => _releasing = true);
    final ok = await ref
        .read(phoneControlProvider.notifier)
        .releaseDisplay(widget.display.displayId);
    if (!mounted) return;
    showBriefNotice(
      context,
      ok ? '已销毁虚拟屏 #${widget.display.displayId}' : '销毁虚拟屏失败',
    );
    Navigator.of(context).maybePop();
  }

  Widget _buildViewport(
    BuildContext context,
    PhoneVirtualDisplay d,
    bool isAndroid,
  ) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    if (!isAndroid) {
      return ColoredBox(
        color: theme.colorScheme.surfaceContainerHigh,
        child: Center(
          child: Text(
            '虚拟屏 #${d.displayId} (${d.width}×${d.height})\n仅 Android 真机渲染画面',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: dsh.textTertiary,
            ),
          ),
        ),
      );
    }

    final tid = _textureId;
    if (tid != null) {
      return LayoutBuilder(
        builder: (context, constraints) => Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            if (_activePointerId != null && _activePointerId != e.pointer) {
              return;
            }
            _activePointerId = e.pointer;
            _sendTouch(d, constraints, e.localPosition, _actionDown);
          },
          onPointerMove: (e) {
            if (_activePointerId != e.pointer) return;
            _sendTouch(d, constraints, e.localPosition, _actionMove);
          },
          onPointerUp: (e) {
            if (_activePointerId != e.pointer) return;
            _activePointerId = null;
            _sendTouch(d, constraints, e.localPosition, _actionUp);
          },
          onPointerCancel: (e) {
            if (_activePointerId != e.pointer) return;
            _activePointerId = null;
            _sendTouch(d, constraints, e.localPosition, _actionCancel);
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              const ColoredBox(color: Colors.black),
              Texture(
                textureId: tid,
                filterQuality: FilterQuality.medium,
              ),
              if (_touchFeedbackNorm case final norm?)
                Positioned(
                  left: norm.dx * constraints.maxWidth - 14,
                  top: norm.dy * constraints.maxHeight - 14,
                  child: IgnorePointer(
                    child: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: theme.colorScheme.primary.withValues(alpha: 0.28),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.85),
                          width: 1.5,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    }

    if (_attachingTexture) {
      return ColoredBox(
        color: Colors.black,
        child: Center(
          child: Icon(
            AppIcons.thisPhone,
            size: 28,
            color: Colors.white.withValues(alpha: 0.35),
          ),
        ),
      );
    }

    // Fallback to upgraded TextureView PlatformView if GPU texture is unavailable.
    return AndroidView(
      viewType: 'agy/virtual_display_view',
      creationParams: <String, Object>{
        'displayId': d.displayId,
        'width': d.width,
        'height': d.height,
      },
      creationParamsCodec: const StandardMessageCodec(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final surfaces = DshSurfaces.of(context);
    final padding = MediaQuery.paddingOf(context);
    final top = padding.top > 8 ? padding.top : 8.0;
    final liveDisplays = ref.watch(
      phoneControlProvider.select((p) => p.virtualDisplays),
    );
    final liveMatch = liveDisplays
        .where((e) => e.displayId == widget.display.displayId)
        .firstOrNull;
    if (liveMatch != null) _seenLive = true;
    final d = liveMatch ?? widget.display;
    final displayClosed =
        (_seenLive || liveDisplays.isNotEmpty) && liveMatch == null;
    final ratio = (d.width > 0 && d.height > 0) ? d.width / d.height : 9 / 19.5;
    final isAndroid = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    final subtitleText = displayClosed
        ? '虚拟屏已释放'
        : _activeAppLabel != null
        ? '${d.width}×${d.height} · $_activeAppLabel'
        : (d.foregroundPackage != null && d.foregroundPackage!.isNotEmpty)
        ? '${d.width}×${d.height} · ${d.foregroundPackage}'
        : '${d.width}×${d.height} · 可直接触控接管';

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dshSystemOverlay(theme.brightness),
      child: AppBackdrop(
        child: Scaffold(
          backgroundColor: _immersive ? Colors.black : Colors.transparent,
          body: Stack(
            fit: StackFit.expand,
            children: [
              // Centered full-frame live virtual display canvas (zero cropping)
              AnimatedPadding(
                duration: AppMotion.of(context, AppMotion.quick),
                curve: AppMotion.std,
                padding: _immersive
                    ? EdgeInsets.fromLTRB(
                        4,
                        top + 4,
                        4,
                        padding.bottom + 4,
                      )
                    : EdgeInsets.fromLTRB(
                        10,
                        top + 60,
                        10,
                        padding.bottom + 82,
                      ),
                child: Center(
                  child: AspectRatio(
                    aspectRatio: ratio.clamp(0.25, 4.0),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: _immersive
                            ? BorderRadius.circular(14)
                            : AppShape.radiusXl,
                        border: Border.all(
                          color: surfaces.chrome.rim.withValues(
                            alpha: _immersive ? 0.35 : 0.72,
                          ),
                          width: 1.0,
                        ),
                        boxShadow: _immersive ? const [] : surfaces.sheet.shadows,
                      ),
                      child: ClipRRect(
                        borderRadius: _immersive
                            ? BorderRadius.circular(14)
                            : AppShape.radiusXl,
                        child: _buildViewport(context, d, isAndroid),
                      ),
                    ),
                  ),
                ),
              ),
              if (!_immersive) ...[
                // Floating Liquid Glass top bar
                Positioned(
                  top: top,
                  left: 12,
                  right: 12,
                  height: 56,
                  child: Row(
                    children: [
                      GlassIconButton(
                        icon: AppIcons.back,
                        tooltip: '返回对话',
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: GlassSurface(
                            tier: GlassTier.chrome,
                            stadium: true,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 6,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '虚拟屏 #${d.displayId} · ${d.name}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleSmall,
                                ),
                                Text(
                                  subtitleText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: displayClosed
                                        ? dsh.warning
                                        : dsh.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      GlassIconButton(
                        icon: AppIcons.mediaUpscale,
                        tooltip: '全屏沉浸接管',
                        onPressed: () {
                          HapticFeedback.selectionClick();
                          setState(() => _immersive = true);
                        },
                      ),
                      const SizedBox(width: 6),
                      GlassIconButton(
                        icon: AppIcons.delete,
                        tooltip: '销毁虚拟屏',
                        onPressed: _releasing ? null : _releaseAndClose,
                      ),
                    ],
                  ),
                ),
                // Floating Liquid Glass bottom control dock
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: padding.bottom + 12,
                  child: Center(
                    child: GlassSurface(
                      tier: GlassTier.chrome,
                      stadium: true,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _DockAction(
                            icon: AppIcons.back,
                            label: '返回',
                            onTap: () => unawaited(
                              ref
                                  .read(phoneControlProvider.notifier)
                                  .pressKeyOnDisplay(d.displayId, 'back'),
                            ),
                          ),
                          _DockAction(
                            icon: AppIcons.phoneControl,
                            label: '主页',
                            onTap: () => unawaited(
                              ref
                                  .read(phoneControlProvider.notifier)
                                  .pressKeyOnDisplay(d.displayId, 'home'),
                            ),
                          ),
                          _DockAction(
                            icon: AppIcons.allFeatures,
                            label: '启动应用',
                            onTap: _pickAndLaunchApp,
                          ),
                          _DockAction(
                            icon: AppIcons.edit,
                            label: '输入文字',
                            onTap: _promptInputText,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ] else
                // Compact floating controls in immersive full-screen takeover mode
                Positioned(
                  top: top + 8,
                  right: 12,
                  child: GlassSurface(
                    tier: GlassTier.chrome,
                    stadium: true,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _MiniImmersionButton(
                          icon: AppIcons.back,
                          tooltip: '虚拟屏返回键',
                          onTap: () => unawaited(
                            ref
                                .read(phoneControlProvider.notifier)
                                .pressKeyOnDisplay(d.displayId, 'back'),
                          ),
                        ),
                        _MiniImmersionButton(
                          icon: AppIcons.edit,
                          tooltip: '输入文字',
                          onTap: _promptInputText,
                        ),
                        _MiniImmersionButton(
                          icon: AppIcons.close,
                          tooltip: '退出全屏',
                          onTap: () {
                            HapticFeedback.selectionClick();
                            setState(() => _immersive = false);
                          },
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniImmersionButton extends StatelessWidget {
  const _MiniImmersionButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkResponse(
        onTap: onTap,
        radius: 18,
        child: SizedBox.square(
          dimension: 34,
          child: Icon(
            icon,
            size: 17,
            color: Theme.of(context).colorScheme.onSurface,
          ),
        ),
      ),
    );
  }
}

class _DockAction extends StatelessWidget {
  const _DockAction({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: AppShape.radiusLg,
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 19, color: theme.colorScheme.onSurface),
            const SizedBox(height: 2),
            Text(
              label,
              style: theme.textTheme.labelSmall?.copyWith(fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }
}

class _VirtualDisplayAppPicker extends StatefulWidget {
  const _VirtualDisplayAppPicker({required this.apps});

  final List<PhoneInstalledApp> apps;

  @override
  State<_VirtualDisplayAppPicker> createState() =>
      _VirtualDisplayAppPickerState();
}

class _VirtualDisplayAppPickerState extends State<_VirtualDisplayAppPicker> {
  final _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? widget.apps
        : widget.apps
              .where(
                (a) =>
                    a.label.toLowerCase().contains(q) ||
                    a.packageName.toLowerCase().contains(q),
              )
              .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetHeader('选择要在此虚拟屏启动的应用'),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: SearchCapsule(
            controller: _searchCtrl,
            hint: '搜索应用名或包名（如 微信、设置）…',
            onChanged: (v) => setState(() => _query = v),
            onClear: () {
              _searchCtrl.clear();
              setState(() => _query = '');
            },
          ),
        ),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: Text(
                    '未找到匹配的可启动应用',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: dsh.textTertiary,
                    ),
                  ),
                )
              : ListView.builder(
                  itemCount: filtered.length,
                  itemBuilder: (context, index) {
                    final app = filtered[index];
                    return ListTile(
                      leading: Icon(
                        AppIcons.openExternal,
                        size: 20,
                        color: theme.colorScheme.primary,
                      ),
                      title: Text(
                        app.label.isNotEmpty ? app.label : app.packageName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        app.packageName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.monoLabel(color: dsh.textTertiary),
                      ),
                      onTap: () => Navigator.of(context).pop(app),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _VirtualDisplayInputDialog extends StatefulWidget {
  const _VirtualDisplayInputDialog({required this.displayId});

  final int displayId;

  @override
  State<_VirtualDisplayInputDialog> createState() =>
      _VirtualDisplayInputDialogState();
}

class _VirtualDisplayInputDialogState
    extends State<_VirtualDisplayInputDialog> {
  final _controller = TextEditingController();
  bool _clear = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('向虚拟屏 #${widget.displayId} 输入文本'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            maxLines: 3,
            minLines: 1,
            decoration: const InputDecoration(
              hintText: '输入中英文内容（自动切换辅助输入法提交）',
            ),
          ),
          const SizedBox(height: 8),
          CheckboxListTile(
            value: _clear,
            onChanged: (v) => setState(() => _clear = v ?? false),
            title: const Text('输入前清空原内容'),
            contentPadding: EdgeInsets.zero,
            dense: true,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(
            context,
          ).pop((text: _controller.text, clear: _clear)),
          child: const Text('发送'),
        ),
      ],
    );
  }
}
