// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../runtime/runtime_models.dart';
import '../../state/runtime_state.dart';
import '../../state/settings_state.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/status_chip.dart';
import '../theme/theme.dart';

/// Displays a Mist Glass sheet to choose between Native Android Bionic execution
/// and PRoot Ubuntu 24.04 Linux container execution.
///
/// Shown automatically on first launch on Android devices (`isFirstLaunch = true`)
/// and available anytime from Settings or the Local Engine screen.
Future<LocalRuntimeMode?> showRuntimeModePickerSheet(
  BuildContext context,
  WidgetRef ref, {
  bool isFirstLaunch = false,
}) async {
  final initialSettings = ref.read(settingsProvider);
  final initialStatus = ref.read(localRuntimeProvider).status;
  var selected = initialSettings.localRuntimeMode;
  if (!initialStatus.nativeSupported) {
    selected = LocalRuntimeMode.droidspaces;
  }

  var confirmed = false;
  var wantAutoInstall = false;

  final picked = await showAppSheet<LocalRuntimeMode>(
    context,
    isScrollControlled: true,
    builder: (sheet) => StatefulBuilder(
      builder: (sheet, setState) {
        final theme = Theme.of(sheet);
        final dsh = DshColors.of(sheet);
        final status = ref.read(localRuntimeProvider).status;
        final isSelectedInstalled = switch (selected) {
          LocalRuntimeMode.droidspaces => status.droidspacesInstalled,
          LocalRuntimeMode.nativeBionic => status.nativeInstalled,
        };
        final isBusy = status.phase.isBusy;

        final primaryLabel = isSelectedInstalled
            ? (isFirstLaunch
                  ? '使用${selected.label}并启动'
                  : '切换至${selected.label}')
            : switch (selected) {
                LocalRuntimeMode.droidspaces => '选择并安装 Linux agy 到容器',
                LocalRuntimeMode.nativeBionic => '选择并安装官方原生 agy',
              };

        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SheetHeader(isFirstLaunch ? '选择本机运行方式' : '本机运行模式'),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                  child: Text(
                    '两种模式共享同一套 Google 登录态与 MCP / Skills / Agents / Hooks 配置，默认优先使用 Droidspaces 原生 Linux 容器，随时可在「本机引擎」切换。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: dsh.textTertiary,
                      height: 1.45,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _RuntimeModeOptionCard(
                        icon: AppIcons.engine,
                        tintColor: theme.colorScheme.primary,
                        title: 'Droidspaces 容器（Root 原生 Linux）',
                        badgeLabel: status.droidspacesInstalled
                            ? '已就绪 · ${status.droidspacesContainer}${status.droidspacesVersion != null ? ' v${status.droidspacesVersion}' : ''}'
                            : status.droidspacesAvailable
                            ? '默认推荐 · ${status.droidspacesContainer}'
                            : '默认推荐 · 需 Root',
                        badgeTone: status.droidspacesInstalled
                            ? StatusTone.ok
                            : StatusTone.busy,
                        bullets: const [
                          '复用手机现有的 Droidspaces 容器，零 PRoot 损耗、无需重复下载 Ubuntu',
                          '完整原生 Linux 工具链（git / python3 / bash / apt），Host 网络直通手机 MCP',
                          '需先在 KernelSU / Magisk 授予 Root 权限，并确保目标容器正在运行',
                        ],
                        selected: selected == LocalRuntimeMode.droidspaces,
                        enabled: true,
                        onTap: () => setState(
                          () => selected = LocalRuntimeMode.droidspaces,
                        ),
                      ),
                      const SizedBox(height: 12),
                      _RuntimeModeOptionCard(
                        icon: AppIcons.thisPhone,
                        tintColor: dsh.success,
                        title: '原生运行（Android Bionic 备用）',
                        badgeLabel: status.nativeInstalled
                            ? '已安装${status.nativeVersion != null ? ' v${status.nativeVersion}' : ''}'
                            : '免 Root 备用',
                        badgeTone: status.nativeInstalled
                            ? StatusTone.ok
                            : StatusTone.idle,
                        bullets: const [
                          '免 Root、内核直跑，容器未启动时可随时切换作为极简应急备用',
                          '极轻体积、启动最快、最省电，直接访问手机存储路径',
                          '仅内置 POSIX sh + toybox，无 git / python3 / node 工具链',
                        ],
                        selected: selected == LocalRuntimeMode.nativeBionic,
                        enabled: status.nativeSupported,
                        disabledHint: !status.nativeSupported
                            ? '当前设备架构 (${status.abi}) 不支持原生 Android 包，请使用 Droidspaces'
                            : null,
                        onTap: () => setState(
                          () => selected = LocalRuntimeMode.nativeBionic,
                        ),
                      ),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 46),
                        ),
                        onPressed: isBusy
                            ? null
                            : () {
                                confirmed = true;
                                wantAutoInstall = !isSelectedInstalled;
                                Navigator.of(sheet).pop(selected);
                              },
                        icon: Icon(
                          isSelectedInstalled
                              ? AppIcons.play
                              : AppIcons.download,
                          size: 18,
                        ),
                        label: Text(primaryLabel),
                      ),
                      if (!isSelectedInstalled) ...[
                        const SizedBox(height: 6),
                        TextButton(
                          onPressed: isBusy
                              ? null
                              : () {
                                  confirmed = true;
                                  wantAutoInstall = false;
                                  Navigator.of(sheet).pop(selected);
                                },
                          child: const Text('仅保存此模式，稍后再安装'),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );

  if (picked != null && confirmed) {
    await ref.read(localRuntimeProvider.notifier).switchRuntimeMode(
          picked,
          autoInstall: wantAutoInstall,
          autoStartIfInstalled: true,
        );
    if (context.mounted && !isFirstLaunch) {
      showBriefNotice(
        context,
        wantAutoInstall
            ? '已切换至${picked.label}，正在准备运行环境…'
            : '已切换至${picked.label}',
      );
    }
    return picked;
  }

  if (isFirstLaunch) {
    await ref.read(settingsProvider.notifier).markRuntimeModeChosen();
    final st = ref.read(localRuntimeProvider).status;
    if (ref.read(settingsProvider).autoStartLocalEngine &&
        st.phase == RuntimePhase.installed) {
      unawaited(ref.read(localRuntimeProvider.notifier).start());
    }
  }
  return null;
}

class _RuntimeModeOptionCard extends StatelessWidget {
  const _RuntimeModeOptionCard({
    required this.icon,
    required this.tintColor,
    required this.title,
    required this.badgeLabel,
    required this.badgeTone,
    required this.bullets,
    required this.selected,
    required this.enabled,
    required this.onTap,
    this.disabledHint,
  });

  final IconData icon;
  final Color tintColor;
  final String title;
  final String badgeLabel;
  final StatusTone badgeTone;
  final List<String> bullets;
  final bool selected;
  final bool enabled;
  final String? disabledHint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final borderColor = selected
        ? scheme.primary
        : (dark
              ? Colors.white.withValues(alpha: 0.1)
              : scheme.onSurface.withValues(alpha: 0.08));
    final fillColor = selected
        ? scheme.primary.withValues(alpha: dark ? 0.14 : 0.08)
        : (dark
              ? Colors.white.withValues(alpha: 0.04)
              : scheme.onSurface.withValues(alpha: 0.03));

    final shape = SquircleBorder(
      borderRadius: AppShape.radiusLg,
      side: BorderSide(color: borderColor, width: selected ? 1.5 : 0.75),
    );

    return Opacity(
      opacity: enabled ? 1.0 : 0.5,
      child: Material(
        color: fillColor,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: enabled ? onTap : null,
          customBorder: shape,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    DecoratedBox(
                      decoration: ShapeDecoration(
                        color: tintColor.withValues(alpha: 0.14),
                        shape: const SquircleBorder(
                          borderRadius: AppShape.radiusSm,
                        ),
                      ),
                      child: SizedBox.square(
                        dimension: 34,
                        child: Icon(icon, size: 18, color: tintColor),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: theme.textTheme.titleSmall?.copyWith(
                              color: scheme.onSurface,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 4),
                          StatusChip(tone: badgeTone, label: badgeLabel),
                        ],
                      ),
                    ),
                    Icon(
                      selected ? AppIcons.radioOn : AppIcons.radioOff,
                      size: 20,
                      color: selected ? scheme.primary : dsh.textTertiary,
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                for (final b in bullets)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 5),
                          child: Container(
                            width: 4,
                            height: 4,
                            decoration: BoxDecoration(
                              color: selected
                                  ? scheme.primary
                                  : dsh.textTertiary,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            b,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (disabledHint != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    disabledHint!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: dsh.warning,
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
