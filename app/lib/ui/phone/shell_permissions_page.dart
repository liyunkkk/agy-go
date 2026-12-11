import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/phone_state.dart';
import '../common/brief_notice.dart';
import '../common/settings_widgets.dart';
import '../common/status_dot.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';

/// Compact Liquid Glass status pill above ComposerBar when Host Root Shell
/// is active (`safe` -> amber `终端 · 进阶`, `full` -> red `终端 · 高危`).
class ShellRootStatusPill extends ConsumerWidget {
  const ShellRootStatusPill({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(phoneControlProvider.select((p) => p.shell.mode));
    if (mode == PhoneShellMode.original) return const SizedBox.shrink();

    final dsh = DshColors.of(context);
    final isFull = mode == PhoneShellMode.full;
    final tint = isFull ? dsh.danger : dsh.warning;
    final icon = isFull ? Icons.terminal_rounded : Icons.shield_outlined;

    return GlassSurface(
      tier: GlassTier.chrome,
      stadium: true,
      style: DshSurfaces.of(context).chrome.copyWith(
        hairline: tint.withValues(alpha: 0.45),
      ),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const ShellPermissionsPage()),
      ),
      child: Padding(
        padding: compact
            ? const EdgeInsets.symmetric(horizontal: 9, vertical: 6)
            : const EdgeInsets.fromLTRB(10, 6, 10, 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: tint),
            if (!compact) ...[
              const SizedBox(width: 5),
              Text(
                mode.pillLabel,
                maxLines: 1,
                softWrap: false,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: tint,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Three-tier Android Host Root Shell permissions page (`original` / `safe` / `full`),
/// modeled after dsh-go-build's ShellPermissionsPage.
class ShellPermissionsPage extends ConsumerStatefulWidget {
  const ShellPermissionsPage({super.key});

  @override
  ConsumerState<ShellPermissionsPage> createState() =>
      _ShellPermissionsPageState();
}

class _ShellPermissionsPageState extends ConsumerState<ShellPermissionsPage> {
  bool _showCommands = false;
  bool _showRecent = true;
  final Set<String> _expandedGroups = <String>{};

  Future<void> _selectMode(PhoneShellMode next) async {
    final current = ref.read(phoneControlProvider).shell.mode;
    if (next == current) return;
    if (next == PhoneShellMode.full) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('切换到高危（完全 Root）模式？'),
          content: const Text(
            '在高危模式下，AI 可以通过 phone_shell 在 Android 宿主机上以 Root 身份执行任意命令，包括读写其他应用底层数据（/data/data）、修改系统设置、装卸应用和删改文件。\n\n'
            '命令不会逐条弹窗确认，但全部执行都会记入下方「最近执行记录」并在聊天栏显示红色警示胶囊。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认开启高危模式'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    final ok = await ref.read(phoneControlProvider.notifier).setShellMode(next);
    if (!mounted) return;
    if (ok) {
      showBriefNotice(context, '宿主机终端权限已切换为：${next.label}');
    }
  }

  Future<void> _toggleSdcard(bool want) async {
    if (want) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('允许进阶模式读写整个 /sdcard？'),
          content: const Text(
            '开启后，AI 除了 Download 与临时目录外，还可以访问 /sdcard 下的其他用户目录。\n\n'
            '安全兜底仍有效：相册（DCIM / Pictures / Movies）保持只读不可删除，系统的 /system、/data/adb 与其他应用私有数据（/data/data）依然严格禁止访问。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('允许'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await ref.read(phoneControlProvider.notifier).setShellSdcardAllowed(want);
  }

  void _toggleCommand(PhoneShellState shell, String cmdName, bool on) {
    final next = Set<String>.from(shell.allowed);
    if (on) {
      next.add(cmdName);
    } else {
      next.remove(cmdName);
    }
    unawaited(
      ref
          .read(phoneControlProvider.notifier)
          .setShellAllowedCommands(next.toList()),
    );
  }

  void _toggleGroup(PhoneShellState shell, String groupId, bool on) {
    final next = Set<String>.from(shell.allowed);
    for (final c in shell.commands.where((c) => c.group == groupId)) {
      if (on) {
        next.add(c.name);
      } else {
        next.remove(c.name);
      }
    }
    unawaited(
      ref
          .read(phoneControlProvider.notifier)
          .setShellAllowedCommands(next.toList()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final phone = ref.watch(phoneControlProvider);
    final shell = phone.shell;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);

    final (modeColor, modeBadge) = switch (shell.mode) {
      PhoneShellMode.original => (dsh.textTertiary, '已关闭'),
      PhoneShellMode.safe => (dsh.warning, '进阶白名单'),
      PhoneShellMode.full => (dsh.danger, '高危完全 Root'),
    };

    return AppPage.list(
      title: '宿主机终端权限',
      subtitle: const Text('控制 phone_shell 在 Android 宿主机上的三档 Root 权限'),
      children: [
        SettingsSection(
          title: '宿主机 Root 状态',
          children: [
            SettingsTile(
              icon: Icons.admin_panel_settings_outlined,
              title: phone.rootAvailable
                  ? 'KernelSU / Magisk Root 已就绪'
                  : '未检测到 Android 宿主机 Root',
              subtitle: phone.rootAvailable
                  ? 'Droidspaces 容器内 bash 与宿主机隔离；仅 phone_shell 受下方三档权限控制'
                  : '请先在 KernelSU / Magisk 为 AGY Go 授予 Root 权限',
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  StatusDot(
                    tone: phone.rootAvailable
                        ? StatusTone.ok
                        : StatusTone.warn,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    modeBadge,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: modeColor,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
            if (!phone.enabled)
              SettingsTile(
                icon: Icons.info_outline_rounded,
                title: '手机操控 MCP 尚未开启',
                subtitle: '需同时在「手机操控」页面打开总开关，agy 才能调用 phone_shell',
                trailing: TextButton(
                  onPressed: () =>
                      ref.read(phoneControlProvider.notifier).setEnabled(true),
                  child: const Text('立即开启'),
                ),
              ),
          ],
        ),
        SettingsSection(
          title: '三档终端权限',
          children: [
            for (final mode in PhoneShellMode.values)
              SettingsTile(
                icon: switch (mode) {
                  PhoneShellMode.original => Icons.lock_outline_rounded,
                  PhoneShellMode.safe => Icons.shield_outlined,
                  PhoneShellMode.full => Icons.terminal_rounded,
                },
                title: mode.label,
                subtitle: mode.description,
                trailing: Icon(
                  shell.mode == mode
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: shell.mode == mode
                      ? (mode == PhoneShellMode.full
                            ? dsh.danger
                            : mode == PhoneShellMode.safe
                            ? dsh.warning
                            : scheme.primary)
                      : dsh.textTertiary,
                ),
                onTap: () => unawaited(_selectMode(mode)),
              ),
          ],
        ),
        if (shell.mode == PhoneShellMode.safe) ...[
          SettingsSection(
            title: '进阶模式额外设置',
            children: [
              SettingsTile(
                icon: Icons.sd_storage_outlined,
                title: '允许读写整个 /sdcard',
                subtitle: shell.sdcardPref
                    ? '已放开 /sdcard（相册仍只读，/data/data 仍禁止）'
                    : '默认仅限 Download 与 /data/local/tmp',
                trailing: Switch.adaptive(
                  value: shell.sdcardPref,
                  onChanged: (v) => unawaited(_toggleSdcard(v)),
                ),
              ),
              SettingsTile(
                icon: Icons.checklist_rounded,
                title: '展开命令白名单（已开 ${shell.allowed.length} 项）',
                subtitle: '按分类精细开关进阶模式下允许免弹窗执行的命令',
                trailing: Switch.adaptive(
                  value: _showCommands,
                  onChanged: (v) => setState(() => _showCommands = v),
                ),
              ),
            ],
          ),
          if (_showCommands && shell.groups.isNotEmpty)
            for (final group in shell.groups)
              _buildCommandGroupCard(context, shell, group),
        ],
        SettingsSection(
          title: '最近执行记录（${shell.recent.length}）',
          children: [
            SettingsTile(
              icon: Icons.history_rounded,
              title: _showRecent ? '收起执行记录' : '展开执行记录',
              subtitle: '完整记录每次 phone_shell 调用的档位、命令与返回结果',
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (shell.recent.isNotEmpty)
                    TextButton(
                      onPressed: () => ref
                          .read(phoneControlProvider.notifier)
                          .clearShellHistory(),
                      child: const Text('清空'),
                    ),
                  Icon(
                    _showRecent
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    color: dsh.textTertiary,
                  ),
                ],
              ),
              onTap: () => setState(() => _showRecent = !_showRecent),
            ),
            if (_showRecent)
              if (shell.recent.isEmpty)
                const SettingsTile(
                  icon: Icons.check_circle_outline_rounded,
                  title: '暂无宿主机终端调用记录',
                  subtitle: 'AI 调用 phone_shell 后将实时显示在这里',
                )
              else
                for (final entry in shell.recent.take(25))
                  _buildRecentEntry(context, entry),
          ],
        ),
      ],
    );
  }

  Widget _buildCommandGroupCard(
    BuildContext context,
    PhoneShellState shell,
    ShellCommandGroup group,
  ) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final locked = shell.safeLockedGroups.contains(group.id);
    final cmds = shell.commands.where((c) => c.group == group.id).toList();
    final enabledCount = locked
        ? 0
        : cmds.where((c) => shell.allowed.contains(c.name)).length;
    final expanded = _expandedGroups.contains(group.id);

    return SettingsSection(
      children: [
        SettingsTile(
          icon: locked ? Icons.lock_rounded : Icons.folder_outlined,
          title: '${group.title}（${locked ? '进阶锁定' : '$enabledCount/${cmds.length}'}）',
          subtitle: group.desc,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!locked)
                Switch.adaptive(
                  value: cmds.isNotEmpty && enabledCount == cmds.length,
                  onChanged: (v) => _toggleGroup(shell, group.id, v),
                ),
              Icon(
                expanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                color: dsh.textTertiary,
              ),
            ],
          ),
          onTap: () => setState(() {
            if (!_expandedGroups.add(group.id)) {
              _expandedGroups.remove(group.id);
            }
          }),
        ),
        if (expanded)
          for (final cmd in cmds)
            SettingsTile(
              title: cmd.name,
              subtitle: cmd.desc,
              trailing: locked
                  ? Text(
                      '需高危',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: dsh.textTertiary,
                      ),
                    )
                  : Switch.adaptive(
                      value: shell.allowed.contains(cmd.name),
                      onChanged: (v) => _toggleCommand(shell, cmd.name, v),
                    ),
            ),
      ],
    );
  }

  Widget _buildRecentEntry(BuildContext context, ShellAuditEntry entry) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final (statusLabel, color) = switch (entry.outcome) {
      'ok' => ('成功 (0)', dsh.success),
      'denied' => ('已拦截', dsh.warning),
      'timeout' => ('超时', dsh.danger),
      _ => (
        entry.exitCode != null ? '退出 ${entry.exitCode}' : '失败',
        dsh.danger,
      ),
    };
    final ts = DateTime.fromMillisecondsSinceEpoch(entry.atMs);
    final timeStr =
        '${ts.hour.toString().padLeft(2, '0')}:${ts.minute.toString().padLeft(2, '0')}:${ts.second.toString().padLeft(2, '0')}';

    return SettingsTile(
      icon: entry.mode == PhoneShellMode.full
          ? Icons.terminal_rounded
          : Icons.shield_outlined,
      title: entry.command,
      subtitle: [
        timeStr,
        entry.mode.pillLabel,
        if (entry.note != null && entry.note!.isNotEmpty) entry.note!,
      ].join(' · '),
      trailing: Text(
        statusLabel,
        style: theme.textTheme.labelSmall?.copyWith(
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
