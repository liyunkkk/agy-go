// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/chat_state.dart';
import '../../state/pet_state.dart';
import '../../state/phone_scripts_state.dart';
import '../../state/phone_state.dart';
import '../../state/runtime_state.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/overview_card.dart';
import '../common/settings_widgets.dart';
import '../common/status_dot.dart';
import '../pet/starling_pet.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';
import 'shell_permissions_page.dart';
import 'virtual_display_preview_page.dart';

/// Inline SafetyGate approval card matching DSH Go's ApprovalCard visual hierarchy.
class PhoneApprovalCard extends StatelessWidget {
  const PhoneApprovalCard({
    super.key,
    required this.prompt,
    required this.onApprove,
    required this.onDeny,
  });

  final PhoneApprovalPrompt prompt;
  final VoidCallback onApprove;
  final VoidCallback onDeny;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final surfaces = DshSurfaces.of(context);
    final accent = prompt.isHighRisk ? dsh.danger : dsh.warning;

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      style: surfaces.card.copyWith(
        hairline: accent.withValues(alpha: 0.6),
        hairlineWidth: 1.0,
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  prompt.isHighRisk
                      ? AppIcons.securityWarning
                      : AppIcons.phoneControl,
                  size: 18,
                  color: accent,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    prompt.isHighRisk ? '高风险手机操作确认' : '手机操控确认',
                    style: theme.textTheme.titleSmall?.copyWith(color: accent),
                  ),
                ),
                Text(
                  localizePhoneToolName(prompt.tool),
                  style: AppType.monoLabel(color: dsh.textTertiary),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              prompt.summary,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              prompt.reason,
              style: theme.textTheme.bodySmall?.copyWith(
                color: dsh.textTertiary,
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 44),
                      foregroundColor: dsh.danger,
                      side: BorderSide(color: dsh.danger.withValues(alpha: 0.5)),
                    ),
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      onDeny();
                    },
                    child: const Text('拒绝'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 44),
                    ),
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      onApprove();
                    },
                    child: const Text('允许执行'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

String localizePhoneToolName(String raw) => switch (raw.trim()) {
  'phone_get_screen' => '读取屏幕',
  'phone_screenshot' => '截取屏幕',
  'phone_tap' => '点击屏幕',
  'phone_double_tap' => '双击屏幕',
  'phone_long_press' => '长按屏幕',
  'phone_swipe' => '滑动屏幕',
  'phone_input_text' => '输入文本',
  'phone_clear_text' => '清空文本',
  'phone_press_key' => '系统按键',
  'phone_launch_app' => '启动应用',
  'phone_list_apps' => '应用列表',
  'phone_list_displays' => '屏幕列表',
  'phone_create_display' => '创建虚拟屏',
  'phone_release_display' => '销毁虚拟屏',
  'phone_shell' => '宿主机终端',
  'phone_deliver_file' => '交付文件卡片',
  _ => raw,
};

class PhoneControlScreen extends ConsumerWidget {
  const PhoneControlScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final phone = ref.watch(phoneControlProvider);
    final pet = ref.watch(petSettingsProvider);
    final runtime = ref.watch(localRuntimeProvider).status;
    final hasActiveChat = ref.watch(
      chatProvider.select((c) => c.hasAnyRunningSession),
    );
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);

    final fullyReady = phone.enabled && phone.backendReady;

    final String overviewTitle;
    if (fullyReady && phone.mcpClientConnected) {
      overviewTitle = '手机操控已完全就绪（${phone.activeBackendLabel}）';
    } else if (fullyReady) {
      overviewTitle = '手机操控已就绪（${phone.activeBackendLabel}）';
    } else if (phone.enabled &&
        phone.backendMode == PhoneBackendMode.root &&
        !phone.rootAvailable) {
      overviewTitle = '还差一步：在 KernelSU / Magisk 授予 Root 权限';
    } else if (phone.enabled &&
        phone.backendMode == PhoneBackendMode.shizuku &&
        !phone.shizukuReady) {
      overviewTitle = phone.shizukuRunning
          ? '还差一步：授权 Shizuku'
          : '请先激活 Shizuku 服务';
    } else if (phone.enabled && phone.accessibilityStuckInSettings) {
      overviewTitle = '无障碍服务未绑定，请重开一次或授权 Shizuku';
    } else if (phone.enabled && phone.likelyBlockedByRestrictedSettings) {
      overviewTitle = '需授权 Shizuku 或解除「受限设置」';
    } else if (phone.enabled) {
      overviewTitle = '还差一步：授权 Shizuku 或开启无障碍';
    } else {
      overviewTitle = '手机操控未开启';
    }

    final String overviewSubtitle;
    if (phone.mcpUrl != null) {
      final clientPart = phone.mcpClientConnected
          ? 'agy 已接入 · 16 个工具'
          : (runtime.isRunning
                ? '已写入 mcp_config.json · 等待新会话或重载引擎接入'
                : '已写入 mcp_config.json');
      overviewSubtitle = '${phone.mcpUrl}（$clientPart）';
    } else {
      overviewSubtitle = '开启后将自动写入 ~/.gemini/config/mcp_config.json 并挂载给本机 agy';
    }

    final String shizukuStatusLabel;
    if (phone.shizukuReady && phone.shizukuServiceConnected) {
      shizukuStatusLabel = '已连接（UID ${phone.shizukuUid ?? 2000}）';
    } else if (phone.shizukuReady) {
      shizukuStatusLabel = '已授权';
    } else if (phone.shizukuRunning) {
      shizukuStatusLabel = '待授权';
    } else if (phone.shizukuInstalled) {
      shizukuStatusLabel = '未启动';
    } else {
      shizukuStatusLabel = '未安装';
    }

    final String rootStatusLabel = phone.rootServiceConnected
        ? '已连接（UID 0）'
        : phone.rootAvailable
        ? '已授权（UID 0）'
        : '未授权';

    final String footerText =
        '当前引擎：${phone.activeBackendLabel} · Root：$rootStatusLabel · 无障碍：${phone.accessibilityConnected ? "已连接" : "未开启"}';

    final selfCheck = phone.lastSelfCheck;

    return AppPage.list(
      title: '手机操控',
      subtitle: const Text('Root 特权引擎直连（免 Shizuku · 支持虚拟屏）+ 无障碍自动恢复'),
      actions: [
        GlassIconButton(
          icon: AppIcons.refresh,
          tooltip: '刷新状态',
          onPressed: () => ref.read(phoneControlProvider.notifier).refresh(),
        ),
      ],
      children: [
        OverviewCard(
          leading: OverviewGlyph(
            AppIcons.phoneControl,
            tint: fullyReady ? 4 : 3,
          ),
          title: Text(overviewTitle),
          subtitle: Text(overviewSubtitle),
          footer: OverviewFooter(
            tone: fullyReady
                ? StatusTone.ok
                : phone.enabled
                ? StatusTone.warn
                : StatusTone.idle,
            text: footerText,
          ),
        ),
        if (phone.pendingApprovals.isNotEmpty)
          for (final prompt in phone.pendingApprovals)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: PhoneApprovalCard(
                prompt: prompt,
                onApprove: () => ref
                    .read(phoneControlProvider.notifier)
                    .resolveApproval(prompt.id, approved: true),
                onDeny: () => ref
                    .read(phoneControlProvider.notifier)
                    .resolveApproval(prompt.id, approved: false),
              ),
            ),
        SettingsSection(
          title: '总开关与操控引擎（Ruto-GLM 融合方案）',
          footer: Text(phone.backendMode.description),
          children: [
            SettingsSwitchTile(
              icon: AppIcons.phoneControl,
              tint: 3,
              title: '启用 MCP 手机操控',
              subtitle: '启动常驻本机 HTTP MCP（支持点击/双击/长按/缓动滑动/辅助输入法/后台虚拟屏）',
              value: phone.enabled,
              onChanged: (v) async {
                await ref.read(phoneControlProvider.notifier).setEnabled(v);
                if (!context.mounted) return;
                if (v && runtime.isRunning && hasActiveChat) {
                  showBriefNotice(context, '已启用；当前对话完成后点击「重载本机引擎」即可接入');
                }
              },
            ),
            SettingsSegmentTile<PhoneBackendMode>(
              icon: AppIcons.configure,
              tint: 4,
              title: '底层操控引擎',
              segments: const [
                PillSegment(PhoneBackendMode.auto, '自动'),
                PillSegment(PhoneBackendMode.root, 'Root'),
                PillSegment(PhoneBackendMode.shizuku, 'Shizuku'),
                PillSegment(PhoneBackendMode.accessibility, '无障碍'),
              ],
              selected: phone.backendMode,
              onChanged: (mode) => unawaited(
                ref.read(phoneControlProvider.notifier).setBackendMode(mode),
              ),
            ),
            SettingsTile(
              icon: AppIcons.engine,
              tint: 4,
              title: phone.rootServiceConnected
                  ? 'Root 特权引擎已连接（免 Shizuku）'
                  : phone.rootAvailable
                  ? 'Root 权限已就绪 · 点击立即启动引擎'
                  : '连接 Root 特权引擎（推荐）',
              subtitle: phone.rootAvailable
                  ? '直接以 UID 0 运行系统级输入注入、稳定截屏、后台虚拟屏与深度保活，无需安装 Shizuku'
                  : '在 KernelSU / Magisk 授予 AGY Go Root 权限后即可彻底替代 Shizuku',
              value: Text(
                rootStatusLabel,
                style: TextStyle(
                  color: phone.rootAvailable ? dsh.success : dsh.warning,
                ),
              ),
              onTap: () async {
                final res = await ref
                    .read(phoneControlProvider.notifier)
                    .connectRootPrivileged();
                if (context.mounted) {
                  showBriefNotice(context, res.message);
                }
              },
            ),
            SettingsSwitchTile(
              icon: AppIcons.accessibility,
              tint: 4,
              title: 'Root 自动恢复无障碍服务',
              subtitle: '检测到无障碍服务被系统杀掉或卡住未绑定时，自动通过 Root 解除受限设置并重新拉起',
              value: phone.autoRestoreAccessibility,
              onChanged: (v) => unawaited(
                ref
                    .read(phoneControlProvider.notifier)
                    .setAutoRestoreAccessibility(v),
              ),
            ),
            SettingsTile(
              icon: AppIcons.refresh,
              tint: 4,
              title: '立即通过 Root 恢复无障碍',
              subtitle: '写入系统无障碍配置并解除 Android 受限设置，无需手动进系统设置反复开关',
              onTap: () async {
                final res = await ref
                    .read(phoneControlProvider.notifier)
                    .restoreAccessibilityNow();
                if (context.mounted) {
                  showBriefNotice(context, res.message);
                }
              },
            ),
            SettingsTile(
              icon: AppIcons.verified,
              tint: 4,
              title: 'Root 一键静默授全套系统权限',
              subtitle: '自动授予所有文件访问、悬浮窗、通知、电池白名单、解除受限设置并开启无障碍',
              onTap: () async {
                final res = await ref
                    .read(phoneControlProvider.notifier)
                    .grantAllPermissionsWithRoot();
                if (context.mounted) {
                  showBriefNotice(context, res.message);
                }
              },
            ),
            SettingsTile(
              icon: Icons.terminal_rounded,
              tint: 2,
              title: '宿主机终端权限（Shell Root）',
              subtitle: '原版关闭 / 进阶白名单 / 高危完全 Root 三档分级与审计记录',
              value: Text(
                phone.shell.mode.pillLabel,
                style: phone.shell.mode == PhoneShellMode.full
                    ? TextStyle(color: dsh.danger)
                    : phone.shell.mode == PhoneShellMode.safe
                    ? TextStyle(color: dsh.warning)
                    : null,
              ),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const ShellPermissionsPage(),
                ),
              ),
            ),
            SettingsTile(
              icon: AppIcons.power,
              tint: 4,
              title: phone.shizukuReady
                  ? 'Shizuku 备用引擎已授权'
                  : phone.shizukuRunning
                  ? '请求 Shizuku 授权（无 Root 备用）'
                  : phone.shizukuInstalled
                  ? '打开 Shizuku（无 Root 备用）'
                  : 'Shizuku（无 Root 备用 · 未安装）',
              subtitle: phone.rootAvailable
                  ? '已检测到 Root 权限，默认直接走 Root 引擎，可忽略 Shizuku'
                  : phone.shizukuReady
                  ? '支持系统级输入注入、稳定截屏与后台虚拟屏操控'
                  : '无 Root 设备可安装 Shizuku 解锁虚拟屏',
              value: Text(
                shizukuStatusLabel,
                style: TextStyle(
                  color: phone.shizukuReady ? dsh.success : dsh.textTertiary,
                ),
              ),
              onTap: () async {
                final ctrl = ref.read(phoneControlProvider.notifier);
                if (phone.shizukuRunning) {
                  final ok = await ctrl.requestShizukuPermission();
                  if (!context.mounted) return;
                  final ready = ref.read(phoneControlProvider).shizukuReady;
                  if (ready) {
                    showBriefNotice(context, 'Shizuku 特权引擎已就绪');
                  } else if (!ok) {
                    showBriefNotice(context, '未能拉起 Shizuku 授权，请确认 Shizuku 版本 ≥ v11');
                  }
                } else if (phone.shizukuInstalled) {
                  final opened = await ctrl.openShizukuApp();
                  if (!opened && context.mounted) {
                    showBriefNotice(context, '无法打开 Shizuku 应用');
                  }
                } else {
                  showBriefNotice(context, '请先安装并激活 Shizuku（shizuku.rikka.app）');
                }
              },
            ),
            SettingsTile(
              icon: AppIcons.accessibility,
              tint: 4,
              title: '系统无障碍设置（免 Shizuku 回退）',
              subtitle: phone.accessibilityStuckInSettings
                  ? '系统已启用但未绑定，请关闭后再重新打开「AGY Go 手机操控」'
                  : '在已下载的应用中找到「AGY Go 手机操控」并开启；与 Shizuku 同时开启可加速读屏',
              value: Text(
                phone.accessibilityConnected
                    ? '已连接'
                    : phone.accessibilityStuckInSettings
                    ? '需重开'
                    : '去开启',
                style: TextStyle(
                  color: phone.accessibilityConnected
                      ? dsh.success
                      : dsh.warning,
                ),
              ),
              onTap: () => ref
                  .read(phoneControlProvider.notifier)
                  .openAccessibilitySettings(),
            ),
            if (!phone.accessibilityConnected && !phone.privilegedReady)
              SettingsTile(
                icon: AppIcons.securityWarning,
                tint: 3,
                title: '打开应用信息（解除受限设置）',
                subtitle: '解决 Android 13+/MIUI/HyperOS 无障碍开关灰显无法开启',
                onTap: () =>
                    ref.read(phoneControlProvider.notifier).openAppDetails(),
              ),
            SettingsTile(
              icon: AppIcons.done,
              tint: 1,
              title: phone.isChecking ? '正在自检连接…' : '一键自检手机操控连接',
              subtitle: selfCheck != null
                  ? selfCheck.summary
                  : '实测本地 MCP 环回通信、mcp_config.json、Shizuku 与无障碍读屏',
              onTap: phone.isChecking
                  ? null
                  : () async {
                      final report = await ref
                          .read(phoneControlProvider.notifier)
                          .runSelfCheck();
                      if (report != null && context.mounted) {
                        showBriefNotice(context, report.summary);
                      }
                    },
            ),
            if (phone.enabled && runtime.isRunning && !phone.mcpClientConnected)
              SettingsTile(
                icon: AppIcons.refresh,
                tint: 0,
                title: '重载本机引擎立即接入 MCP',
                subtitle: hasActiveChat
                    ? '当前有运行中的对话，请等完成后再重载'
                    : '让正在运行的 agy acp 立即重新加载最新 15 个 phone_* MCP 工具',
                onTap: hasActiveChat
                    ? () => showBriefNotice(context, '当前有对话运行中，完成后可重载')
                    : () {
                        unawaited(
                          ref.read(localRuntimeProvider.notifier).restart(),
                        );
                        showBriefNotice(context, '正在重载本机引擎以接入手机操控 MCP…');
                      },
              ),
            if (phone.enabled)
              SettingsTile(
                icon: AppIcons.stop,
                title: '紧急停止并销毁后台虚拟屏',
                danger: true,
                chevron: false,
                onTap: () =>
                    ref.read(phoneControlProvider.notifier).emergencyStop(),
              ),
          ],
        ),
        SettingsSection(
          title: '后台虚拟屏幕（AI 后台操控 · 不抢占主屏）',
          footer: const Text(
            '借助 Shizuku 创建独立虚拟屏幕后，AI 可通过 phone_create_display / displayId 在后台运行并操作应用，你可随时点击虚拟屏实时查看画面或手动触控接管。',
          ),
          children: [
            SettingsTile(
              icon: AppIcons.add,
              tint: 2,
              title: phone.isCreatingDisplay ? '正在创建后台虚拟屏…' : '新建后台虚拟屏幕',
              subtitle: phone.privilegedReady
                  ? '创建与手机主屏同分辨率的隔离虚拟屏，支持直接预览与 AI 后台操作（${phone.rootAvailable ? "Root 直连" : "Shizuku"}）'
                  : '需先授予 Root 权限或 Shizuku 授权后可用',
              onTap: phone.isCreatingDisplay
                  ? null
                  : () async {
                      if (!phone.privilegedReady) {
                        showBriefNotice(context, '请先在 KernelSU / Magisk 授予 Root 权限或激活 Shizuku');
                        return;
                      }
                      final created = await ref
                          .read(phoneControlProvider.notifier)
                          .createVirtualDisplay();
                      if (!context.mounted) return;
                      if (created != null) {
                        showBriefNotice(
                          context,
                          '已创建虚拟屏 #${created.displayId}（${created.width}×${created.height}）',
                        );
                        await Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) =>
                                VirtualDisplayPreviewPage(display: created),
                          ),
                        );
                      } else {
                        final err = ref
                            .read(phoneControlProvider.notifier)
                            .lastDisplayError;
                        showBriefNotice(
                          context,
                          err ?? '创建虚拟屏失败，请检查 Shizuku 状态',
                        );
                      }
                    },
            ),
            if (phone.virtualDisplays.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                child: Text(
                  '当前没有活跃的后台虚拟屏。你也可以直接对 AI 说「新建一个后台虚拟屏并打开某应用」。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: dsh.textTertiary,
                  ),
                ),
              )
            else
              for (final disp in phone.virtualDisplays)
                SettingsTile(
                  icon: AppIcons.preview,
                  tint: 4,
                  title: '虚拟屏 #${disp.displayId} · ${disp.name}',
                  subtitle:
                      '${disp.width}×${disp.height} · ${disp.densityDpi}dpi${disp.foregroundPackage != null ? " · ${disp.foregroundPackage}" : ""}',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '预览接管',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: theme.colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 4),
                      IconButton(
                        tooltip: '销毁虚拟屏',
                        icon: Icon(
                          AppIcons.delete,
                          size: 18,
                          color: dsh.danger,
                        ),
                        onPressed: () async {
                          final ok = await ref
                              .read(phoneControlProvider.notifier)
                              .releaseDisplay(disp.displayId);
                          if (context.mounted) {
                            showBriefNotice(
                              context,
                              ok ? '已销毁虚拟屏 #${disp.displayId}' : '销毁失败',
                            );
                          }
                        },
                      ),
                    ],
                  ),
                  chevron: false,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => VirtualDisplayPreviewPage(display: disp),
                    ),
                  ),
                ),
          ],
        ),
        if (selfCheck != null)
          SettingsSection(
            title: '自检结果明细',
            children: [
              SettingsTile(
                icon: selfCheck.mcpProbeOk ? AppIcons.done : AppIcons.warning,
                tinted: false,
                title: '本地 MCP 环回服务',
                subtitle: selfCheck.mcpProbeDetail,
                chevron: false,
              ),
              SettingsTile(
                icon: selfCheck.mcpConfigOk ? AppIcons.done : AppIcons.warning,
                tinted: false,
                title: 'Antigravity MCP 配置文件',
                subtitle: selfCheck.mcpConfigOk
                    ? '~/.gemini/config/mcp_config.json 已同步 serverUrl'
                    : '未检测到有效 serverUrl 配置',
                chevron: false,
              ),
              SettingsTile(
                icon:
                    selfCheck.shizukuPermissionGranted &&
                        selfCheck.shizukuServiceConnected &&
                        (selfCheck.activeBackend != 'shizuku' ||
                            selfCheck.screenReadOk)
                    ? AppIcons.done
                    : AppIcons.warning,
                tinted: false,
                title: 'Shizuku 特权引擎（Ruto 方案）',
                subtitle: selfCheck.shizukuPermissionGranted &&
                        selfCheck.shizukuServiceConnected
                    ? (selfCheck.activeBackend == 'shizuku' &&
                              (selfCheck.screenReadDetail?.isNotEmpty ?? false)
                          ? selfCheck.screenReadDetail!
                          : 'UserService 已连接，支持后台虚拟屏与系统级注入')
                    : selfCheck.shizukuRunning
                    ? 'Shizuku 运行中但未授权'
                    : (selfCheck.shizukuInstalled ? '已安装但未启动' : '未安装'),
                chevron: false,
              ),
              SettingsTile(
                icon: selfCheck.accessibilityConnected
                    ? AppIcons.done
                    : AppIcons.warning,
                tinted: false,
                title: '无障碍服务与读屏',
                subtitle: selfCheck.accessibilityConnected
                    ? (selfCheck.activeBackend == 'accessibility' &&
                              (selfCheck.screenReadDetail?.isNotEmpty ?? false)
                          ? selfCheck.screenReadDetail!
                          : (selfCheck.screenReadOk ? '已绑定，读屏正常' : '已绑定'))
                    : '未绑定到系统无障碍服务',
                chevron: false,
              ),
              SettingsTile(
                icon: selfCheck.mcpClientConnected
                    ? AppIcons.done
                    : AppIcons.askAi,
                tinted: false,
                title: 'agy 引擎 MCP 握手状态',
                subtitle: selfCheck.mcpClientConnected
                    ? 'agy 已完成 initialize 握手，可直接调用 15 个 phone_* 工具'
                    : '尚未收到 agy 握手请求（可点上方「重载本机引擎立即接入 MCP」）',
                chevron: false,
              ),
            ],
          ),
        SettingsSection(
          title: '应用外悬浮输入与快捷审批（DSH Go 方案）',
          footer: const Text(
            '开启后切出 AGY Go 到微信、浏览器等其他应用时，靠边悬浮球可单击直接弹出悬浮输入框「问一句」，操控确认也会以悬浮卡片弹出，无需切回应用。',
          ),
          children: [
            SettingsSwitchTile(
              icon: AppIcons.overlayBall,
              tint: 1,
              title: '启用应用外悬浮输入球',
              subtitle: pet.canDrawOverlays
                  ? '已获悬浮窗权限，切到其他应用时自动显示'
                  : pet.canUseAccessibilityOverlay
                  ? '通过无障碍悬浮显示（免额外悬浮窗权限）'
                  : '开启无障碍服务或授予「显示在其他应用上层」权限后可用',
              value: pet.showSystemOverlay,
              onChanged: (v) async {
                final ok = await ref
                    .read(petSettingsProvider.notifier)
                    .setShowSystemOverlay(v);
                if (v && !ok && context.mounted) {
                  showBriefNotice(context, '请授予悬浮窗权限或先开启无障碍服务后返回开启');
                }
              },
            ),
            SettingsTile(
              icon: AppIcons.pet,
              tint: 2,
              title: '更多悬浮球与输入条设置',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const PetSettingsPage(),
                ),
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '安全确认档位（SafetyGate）',
          footer: const Text(
            '无论选择何种档位，银行、支付、密码管理器以及包含「支付、转账、验证码、卸载、删除」等关键词的修改操作均强制拦截确认。',
          ),
          children: [
            for (final mode in PhoneSafetyMode.values)
              SettingsTile(
                icon: switch (mode) {
                  PhoneSafetyMode.confirmAll => AppIcons.askFirst,
                  PhoneSafetyMode.confirmSensitive => AppIcons.askPerTask,
                  PhoneSafetyMode.autoNonFinancial => AppIcons.noConfirm,
                },
                tint: 3,
                title: mode.label,
                subtitle: mode.description,
                chevron: false,
                trailing: Icon(
                  phone.safetyMode == mode
                      ? AppIcons.radioOn
                      : AppIcons.radioOff,
                  size: 20,
                  color: phone.safetyMode == mode
                      ? theme.colorScheme.primary
                      : dsh.textTertiary,
                ),
                onTap: () =>
                    ref.read(phoneControlProvider.notifier).setSafetyMode(mode),
              ),
          ],
        ),
        SettingsSection(
          title: '分应用权限规则（独立覆盖）',
          footer: const Text(
            '可针对单个 App 包名设定「始终确认」「禁止操控」或「放行非敏感操作」。无论怎么配置，金融/支付/密码类受保护应用与敏感操作关键词底线始终强制生效。',
          ),
          children: [
            SettingsTile(
              key: const ValueKey('phone-add-app-rule'),
              icon: AppIcons.add,
              tint: 4,
              title: '添加应用规则',
              subtitle: '按包名指定单独放行、始终确认或禁止 AI 操控',
              onTap: () => unawaited(_showAddAppRuleSheet(context, ref)),
            ),
            if (phone.appRules.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                child: Text(
                  '暂无自定义分应用规则（全部应用跟随上方全局 SafetyGate 档位）。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: dsh.textTertiary,
                  ),
                ),
              )
            else
              for (final entry in phone.appRules.entries)
                SettingsTile(
                  icon: switch (entry.value) {
                    PhoneAppRule.alwaysDeny => AppIcons.securityWarning,
                    PhoneAppRule.alwaysAsk => AppIcons.askFirst,
                    PhoneAppRule.allowNonSensitive => AppIcons.verified,
                  },
                  tint: entry.value == PhoneAppRule.alwaysDeny ? 3 : 4,
                  title: entry.key,
                  subtitle: entry.value.label,
                  chevron: false,
                  trailing: IconButton(
                    icon: const Icon(AppIcons.delete, size: 18),
                    tooltip: '移除规则',
                    onPressed: () => unawaited(
                      ref
                          .read(phoneControlProvider.notifier)
                          .setAppRule(entry.key, null),
                    ),
                  ),
                ),
          ],
        ),
        _PhoneScriptsSection(auditLog: phone.auditLog),
        SettingsSection(
          title: '近期操控审计日志',
          children: [
            if (phone.auditLog.isEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  '暂无操控记录。开启后在对话中调用 phone_* 工具即可实时看到操作审计。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: dsh.textTertiary,
                  ),
                ),
              )
            else
              for (final item in phone.auditLog.take(25))
                SettingsTile(
                  icon: item.outcome == 'ok' ? AppIcons.done : AppIcons.warning,
                  tinted: false,
                  title: '${item.tool} · ${item.summary}',
                  subtitle:
                      '${item.at.hour.toString().padLeft(2, '0')}:${item.at.minute.toString().padLeft(2, '0')}:${item.at.second.toString().padLeft(2, '0')} · ${item.outcome}',
                  chevron: false,
                ),
          ],
        ),
      ],
    );
  }

  Future<void> _showAddAppRuleSheet(BuildContext context, WidgetRef ref) async {
    final pkgCtrl = TextEditingController();
    var selectedRule = PhoneAppRule.alwaysAsk;
    final res = await showAppSheet<({String pkg, PhoneAppRule rule})>(
      context,
      isScrollControlled: true,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) {
          final bottom = MediaQuery.viewInsetsOf(sheetCtx).bottom;
          return SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(20, 14, 20, bottom + 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '添加分应用操控规则',
                    style: Theme.of(sheetCtx).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: pkgCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Android 应用包名',
                      hintText: '例如 tv.danmaku.bili 或 com.example.app',
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final rule in PhoneAppRule.values)
                        ChoiceChip(
                          label: Text(rule.label),
                          selected: selectedRule == rule,
                          onSelected: (_) =>
                              setSheetState(() => selectedRule = rule),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    selectedRule.description,
                    style: Theme.of(sheetCtx).textTheme.bodySmall?.copyWith(
                      color: DshColors.of(sheetCtx).textTertiary,
                    ),
                  ),
                  const SizedBox(height: 14),
                  FilledButton(
                    onPressed: () {
                      final pkg = pkgCtrl.text.trim();
                      if (pkg.isEmpty) return;
                      Navigator.of(
                        sheetCtx,
                      ).pop((pkg: pkg, rule: selectedRule));
                    },
                    child: const Text('保存规则'),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    pkgCtrl.dispose();
    if (res == null) return;
    await ref.read(phoneControlProvider.notifier).setAppRule(res.pkg, res.rule);
    if (context.mounted) {
      showBriefNotice(context, '已为 ${res.pkg} 设置「${res.rule.label}」');
    }
  }
}

class _PhoneScriptsSection extends ConsumerWidget {
  const _PhoneScriptsSection({required this.auditLog});

  final List<PhoneAuditEntry> auditLog;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scriptsState = ref.watch(phoneScriptsProvider);
    final dsh = DshColors.of(context);
    final theme = Theme.of(context);
    final hasRecordable = auditLog.any(
      (e) => e.outcome == 'ok' && e.tool.startsWith('phone_'),
    );

    return SettingsSection(
      title: '操作脚本录制与一键回放',
      footer: const Text(
        '可将近期成功的 phone_* 操控记录保存为可复用脚本，一键回放时仍全程经由 SafetyGate 安全闸门审计。',
      ),
      children: [
        SettingsTile(
          key: const ValueKey('phone-record-script-btn'),
          icon: AppIcons.workflow,
          tint: 2,
          title: '从近期审计日志录制脚本',
          subtitle: hasRecordable
              ? '将最近成功的操控步骤整理保存为一键回放脚本'
              : '请先在对话中执行至少一次 phone_* 操控后再录制',
          onTap: !hasRecordable
              ? () => showBriefNotice(context, '暂无可录制的近期操控记录')
              : () => unawaited(_recordFromAudit(context, ref)),
        ),
        for (final script in scriptsState.scripts)
          SettingsTile(
            icon: AppIcons.play,
            tint: 0,
            title: script.name,
            subtitle:
                '${script.steps.length} 步 · ${script.description.isNotEmpty ? script.description : script.steps.map((s) => s.tool).join(' → ')}',
            chevron: false,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FilledButton.tonal(
                  onPressed: () async {
                    final prompt = script.buildReplayPrompt();
                    await ref
                        .read(phoneScriptsProvider.notifier)
                        .markReplayed(script.id);
                    ref
                        .read(petSettingsProvider.notifier)
                        .setPendingPrefill(prompt);
                    if (context.mounted) {
                      showBriefNotice(
                        context,
                        '已将脚本「${script.name}」回放指令填入对话输入框',
                      );
                      Navigator.of(context).popUntil((r) => r.isFirst);
                    }
                  },
                  child: const Text('回放'),
                ),
                IconButton(
                  icon: const Icon(AppIcons.delete, size: 18),
                  tooltip: '删除脚本',
                  onPressed: () => unawaited(
                    ref
                        .read(phoneScriptsProvider.notifier)
                        .deleteScript(script.id),
                  ),
                ),
              ],
            ),
          ),
        if (scriptsState.scripts.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
            child: Text(
              '尚未保存操作脚本。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: dsh.textTertiary,
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _recordFromAudit(BuildContext context, WidgetRef ref) async {
    final nameCtrl = TextEditingController(text: '常用操控脚本');
    final name = await showAppSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            14,
            20,
            MediaQuery.viewInsetsOf(sheetCtx).bottom + 18,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '保存为可回放脚本',
                style: Theme.of(sheetCtx).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(labelText: '脚本名称'),
              ),
              const SizedBox(height: 14),
              FilledButton(
                onPressed: () =>
                    Navigator.of(sheetCtx).pop(nameCtrl.text.trim()),
                child: const Text('保存脚本'),
              ),
            ],
          ),
        ),
      ),
    );
    nameCtrl.dispose();
    if (name == null) return;
    final saved = await ref
        .read(phoneScriptsProvider.notifier)
        .saveFromAuditLog(name: name, entries: auditLog);
    if (context.mounted && saved != null) {
      showBriefNotice(
        context,
        '已录制脚本「${saved.name}」（共 ${saved.steps.length} 步）',
      );
    }
  }
}
