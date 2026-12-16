// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: MIT
// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/app_strings.dart';
import '../../runtime/runtime_models.dart';
import '../../state/agy_config_state.dart';
import '../../state/hosts_state.dart';
import '../../state/live_activity_state.dart';
import '../../state/pet_state.dart';
import '../../state/phone_state.dart';
import '../../state/runtime_state.dart';
import '../../state/settings_state.dart';
import '../../state/system_state.dart';
import '../../state/voice_state.dart';
import '../../state/workspaces_state.dart';
import '../chat/permission_controls.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/list_page_row.dart';
import '../common/overview_card.dart';
import '../common/pressable.dart';
import '../common/search_capsule.dart';
import '../common/settings_widgets.dart';
import '../common/status_chip.dart';
import '../engine/engine_screen.dart';
import '../engine/runtime_mode_sheet.dart';
import '../features/agy_customizations_pages.dart';
import '../features/agy_extensions_pages.dart';
import '../pet/starling_pet.dart';
import '../phone/phone_control_screen.dart';
import '../phone/shell_permissions_page.dart';
import '../remote/ssh_hosts_screen.dart';
import '../share/share_screen.dart';
import '../shell/brand_mark.dart';
import '../shell/page_frame.dart';
import '../system/keep_alive_screen.dart';
import '../theme/theme.dart';
import '../workspace/workspaces_ui.dart';
import 'settings_search_page.dart';
import 'slim_mode_page.dart';

/// One hue per group on the settings hub (exact DSH Go SettingsHues).
abstract final class SettingsHues {
  static const ai = 0;
  static const abilities = 4;
  static const appearance = 1;
  static const general = 5;
  static const hosts = 6;
  static const help = 7;
}

const _chatTextScales = <(double, String)>[
  (0.9, '小'),
  (1.0, '标准'),
  (1.1, '大'),
  (1.2, '特大'),
];

String _maskKey(String key) {
  final t = key.trim();
  if (t.length <= 8) return '••••••••';
  return '${t.substring(0, 4)}••••${t.substring(t.length - 4)}';
}

(StatusTone, String) _engineBadge(RuntimeStatus status) => switch (status.phase) {
  RuntimePhase.running => (StatusTone.ok, '运行中'),
  RuntimePhase.starting || RuntimePhase.installing => (StatusTone.busy, '准备中'),
  RuntimePhase.error => (StatusTone.error, '异常'),
  RuntimePhase.installed => (StatusTone.idle, '已停止'),
  RuntimePhase.stopping => (StatusTone.idle, '停止中'),
  RuntimePhase.notInstalled => (StatusTone.warn, '未安装'),
};

/// Settings hub mirroring DSH Go's exact information architecture:
/// Search capsule + Overview card (Auth + live engine footer), then six hue-grouped sections.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  void _push(BuildContext context, Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final runtime = ref.watch(localRuntimeProvider);
    final phone = ref.watch(phoneControlProvider);
    final pet = ref.watch(petSettingsProvider);
    final hosts = ref.watch(hostsProvider);
    final sys = ref.watch(systemToolsProvider);
    final agyConfig = ref.watch(agyConfigProvider);
    final wsCount = ref.watch(
      workspacesProvider.select((w) => w.workspaces.length),
    );
    final colors = DshColors.of(context);
    final notifier = ref.read(settingsProvider.notifier);
    final s = ref.watch(appStringsProvider);

    final (engineTone, engineLabel) = _engineBadge(runtime.status);
    final phoneValue = !phone.enabled
        ? s.tr('已关闭', 'Off')
        : phone.backendReady
        ? s.tr('已开启', 'On')
        : s.tr('还差一步', 'Setup needed');
    final storageValue = settings.phoneStorage
        ? (runtime.storage.granted ? s.tr('已挂载', 'Mounted') : s.tr('需授权', 'Needs permission'))
        : s.tr('未开启', 'Off');
    final permSummary = settings.agentMode == AgyAgentMode.plan
        ? '${s.tr('计划模式', 'Plan')} · ${settings.toolPermission.label}'
        : settings.toolPermission.label;
    final activeAccentLabel = settings.wallpaperDynamicColor
        ? s.tr('壁纸取色', 'Wallpaper')
        : (settings.customAccentColor != null
              ? s.tr('自定义', 'Custom')
              : (s.isEn
                    ? AppAccent.fromId(settings.accent).labelEn
                    : AppAccent.fromId(settings.accent).label));

    return AppPage.list(
      title: s.settings,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: SearchCapsuleButton(
            hint: s.searchSettingsHint,
            onTap: () => _push(context, const SettingsSearchPage()),
          ),
        ),
        const SettingsOverview(),
        SettingsSection(
          title: s.sectionAiWorkspace,
          children: [
            SettingsTile(
              icon: AppIcons.providers,
              tint: SettingsHues.ai,
              title: s.authAndEngine,
              value: Text(
                settings.authMode == LocalAuthMode.geminiApiKey
                    ? 'Gemini API Key'
                    : s.tr('Google 账号', 'Google Account'),
              ),
              onTap: () => _push(context, const EngineScreen()),
            ),
            SettingsTile(
              icon: settings.toolPermission.isHighRisk
                  ? AppIcons.permissionRisky
                  : AppIcons.permissions,
              tint: settings.toolPermission.isHighRisk ? 3 : SettingsHues.ai,
              title: s.permissions,
              value: Text(
                permSummary,
                style: settings.toolPermission.isHighRisk
                    ? TextStyle(color: colors.danger)
                    : null,
              ),
              onTap: () => _push(context, const PermissionPage()),
            ),
            SettingsTile(
              icon: AppIcons.plugin,
              tint: SettingsHues.ai,
              title: s.mcpServers,
              value: Text('${agyConfig.mcpServers.length}'),
              onTap: () => _push(context, const McpServersPage()),
            ),
            SettingsTile(
              icon: AppIcons.skill,
              tint: SettingsHues.ai,
              title: s.skillsAndRules,
              value: Text('${agyConfig.skills.length}'),
              onTap: () => _push(context, const SkillsAndRulesPage()),
            ),
            SettingsTile(
              icon: AppIcons.subagents,
              tint: SettingsHues.ai,
              title: s.customAgents,
              value: Text('${agyConfig.customAgents.length}'),
              onTap: () => _push(context, const CustomAgentsPage()),
            ),
            SettingsTile(
              icon: AppIcons.workflow,
              tint: SettingsHues.ai,
              title: s.hooks,
              value: Text('${agyConfig.hooks.length}'),
              onTap: () => _push(context, const HooksPage()),
            ),
            SettingsTile(
              icon: AppIcons.artifacts,
              tint: SettingsHues.ai,
              title: s.plugins,
              value: Text('${agyConfig.plugins.length}'),
              onTap: () => _push(context, const PluginsPage()),
            ),
            SettingsTile(
              icon: AppIcons.configure,
              tint: SettingsHues.ai,
              title: s.engineParams,
              onTap: () => _push(context, const AgyEngineParamsPage()),
            ),
            SettingsTile(
              icon: AppIcons.workspace,
              tint: SettingsHues.ai,
              title: s.workspaceManagement,
              value: Text('$wsCount'),
              onTap: () => _push(context, const WorkspacesPage()),
            ),
            SettingsTile(
              icon: AppIcons.phoneStorage,
              tint: SettingsHues.ai,
              title: s.phoneStorageMount,
              value: Text(
                storageValue,
                style: settings.phoneStorage && !runtime.storage.granted
                    ? TextStyle(color: colors.warning)
                    : null,
              ),
              onTap: () => _push(context, const PhoneStoragePage()),
            ),
          ],
        ),
        SettingsSection(
          title: s.sectionAbilities,
          children: [
            if (settings.slimMode.showPhoneControl)
              SettingsTile(
                icon: AppIcons.phoneControl,
                tint: SettingsHues.abilities,
                title: s.tr('手机操控（MCP）', 'Phone Control (MCP)'),
                value: Text(
                  phoneValue,
                  style: phoneValue == s.tr('还差一步', 'Setup needed')
                      ? TextStyle(color: colors.warning)
                      : null,
                ),
                onTap: () => _push(context, const PhoneControlScreen()),
              ),
            SettingsTile(
              icon: Icons.terminal_rounded,
              tint: SettingsHues.abilities,
              title: s.tr('终端权限（Shell Root）', 'Host Shell Root'),
              value: Text(
                phone.shell.mode.pillLabel,
                style: phone.shell.mode == PhoneShellMode.full
                    ? TextStyle(color: colors.danger)
                    : phone.shell.mode == PhoneShellMode.safe
                    ? TextStyle(color: colors.warning)
                    : null,
              ),
              onTap: () => _push(context, const ShellPermissionsPage()),
            ),
            SettingsTile(
              icon: AppIcons.voice,
              tint: SettingsHues.abilities,
              title: s.voiceAndTts,
              onTap: () => _push(context, const VoiceSettingsPage()),
            ),
            SettingsTile(
              icon: AppIcons.share,
              tint: SettingsHues.abilities,
              title: s.tr('分享与对话回放', 'Share & Replay'),
              onTap: () => _push(context, const ShareScreen()),
            ),
          ],
        ),
        SettingsSection(
          title: s.sectionAppearance,
          children: [
            SettingsTile(
              icon: AppIcons.theme,
              tint: SettingsHues.appearance,
              title: s.appearance,
              value: Text('${settings.glassStyle.label} · $activeAccentLabel'),
              onTap: () => _push(context, const AppearancePage()),
            ),
            SettingsSegmentTile<double>(
              icon: AppIcons.textSize,
              tint: SettingsHues.appearance,
              title: s.chatTextSize,
              segments: [
                for (final (scale, label) in _chatTextScales)
                  PillSegment(scale, label),
              ],
              selected: settings.chatTextScale,
              onChanged: (scale) => unawaited(notifier.setChatTextScale(scale)),
            ),
            SettingsSwitchTile(
              icon: AppIcons.foldTurns,
              tint: SettingsHues.appearance,
              title: s.foldTurns,
              subtitle: s.tr('一轮回答结束后将过程收成单行摘要', 'Collapse reasoning & tools into a one-line summary'),
              value: settings.foldCompletedTurns,
              onChanged: (v) => unawaited(notifier.setFoldCompletedTurns(v)),
            ),
            if (settings.slimMode.showPet)
              SettingsTile(
                icon: AppIcons.pet,
                tint: SettingsHues.appearance,
                title: s.pet,
                value: Text(pet.showInApp ? s.tr('已显示', 'Shown') : s.tr('已隐藏', 'Hidden')),
                onTap: () => _push(context, const PetSettingsPage()),
              ),
          ],
        ),
        SettingsSection(
          title: s.sectionGeneral,
          children: [
            SettingsSegmentTile<String>(
              icon: AppIcons.translate,
              tint: SettingsHues.general,
              title: s.language,
              segments: [
                PillSegment('system', s.followSystem),
                const PillSegment('zh', '中文'),
                const PillSegment('en', 'English'),
              ],
              selected: settings.localeCode,
              onChanged: (code) => unawaited(notifier.setLocaleCode(code)),
            ),
            SettingsTile(
              icon: AppIcons.configure,
              tint: SettingsHues.general,
              title: s.slimMode,
              value: Text(
                settings.slimMode.hiddenCount == 0
                    ? s.tr('完整', 'Full')
                    : s.tr('隐藏 ${settings.slimMode.hiddenCount} 项', '${settings.slimMode.hiddenCount} hidden'),
              ),
              onTap: () => _push(context, const SlimModePage()),
            ),
            SettingsTile(
              icon: AppIcons.notifications,
              tint: SettingsHues.general,
              title: s.notifications,
              value: Text(
                settings.liveActivityEnabled ||
                        settings.notifyOnApproval ||
                        settings.notifyOnTurnComplete
                    ? s.tr('已开启', 'On')
                    : s.tr('已关闭', 'Off'),
              ),
              onTap: () => _push(context, const NotificationSettingsPage()),
            ),
            SettingsSwitchTile(
              icon: AppIcons.tip,
              tint: SettingsHues.general,
              title: s.keepScreenOn,
              subtitle: s.tr(
                '停留在 App 页面且模型思考/执行期间不自动熄屏，结束后恢复正常',
                'Keep the screen awake during active turns while app is open',
              ),
              value: settings.keepScreenOnWhileRunning,
              onChanged: (v) =>
                  unawaited(notifier.setKeepScreenOnWhileRunning(v)),
            ),
            SettingsSwitchTile(
              icon: AppIcons.sidebar,
              tint: SettingsHues.general,
              title: s.quickPanelSwipe,
              subtitle: s.tr(
                '在对话页向左轻滑打开快捷导航与会话控制',
                'Swipe left in chat to open quick navigation & controls',
              ),
              value: settings.quickPanelSwipe,
              onChanged: (v) => unawaited(notifier.setQuickPanelSwipe(v)),
            ),
            SettingsTile(
              icon: AppIcons.keepAlive,
              tint: SettingsHues.general,
              title: s.tr('后台保活与更新', 'Keep-Alive & Updates'),
              value: Text(
                sys.device.ignoringBatteryOptimizations
                    ? s.tr('已放行', 'Allowed')
                    : s.tr('建议设置', 'Recommended'),
                style: !sys.device.ignoringBatteryOptimizations
                    ? TextStyle(color: colors.warning)
                    : null,
              ),
              onTap: () => _push(context, const KeepAliveScreen()),
            ),
            SettingsTile(
              icon: AppIcons.systemAccess,
              tint: SettingsHues.general,
              title: s.systemAccess,
              subtitle: s.tr('存储、无障碍、悬浮窗与省电策略', 'Storage, accessibility, overlay & battery'),
              onTap: () => _push(context, const SystemAccessPage()),
            ),
          ],
        ),
        SettingsSection(
          title: '主机',
          children: [
            SettingsTile(
              icon: AppIcons.engine,
              tint: SettingsHues.hosts,
              title: '本机引擎',
              value: StatusChip(tone: engineTone, label: engineLabel),
              onTap: () => _push(context, const EngineScreen()),
            ),
            SettingsTile(
              icon: AppIcons.terminal,
              tint: SettingsHues.hosts,
              title: '本机运行模式',
              subtitle: settings.localRuntimeMode.description,
              value: Text(settings.localRuntimeMode.shortLabel),
              onTap: () => unawaited(showRuntimeModePickerSheet(context, ref)),
            ),
            if (settings.slimMode.showSsh)
              SettingsTile(
                icon: AppIcons.remoteHosts,
                tint: SettingsHues.hosts,
                title: 'SSH 远程主机',
                value: hosts.sshHosts.isEmpty
                    ? null
                    : Text('${hosts.sshHosts.length} 台主机'),
                onTap: () => _push(context, const SshHostsScreen()),
              ),
          ],
        ),
        SettingsSection(
          title: '帮助与关于',
          children: [
            SettingsTile(
              icon: AppIcons.diagnostics,
              tint: SettingsHues.help,
              title: '诊断与日志',
              onTap: () => _push(context, const DiagnosticsPage()),
            ),
            SettingsTile(
              icon: AppIcons.info,
              tint: SettingsHues.help,
              title: '关于 AGY Go',
              value: Text(
                'v${sys.device.versionName}',
                style: AppType.tabular(Theme.of(context).textTheme.bodyMedium!),
              ),
              onTap: () => _push(context, const AboutPage()),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Center(
            child: AgyBrandMark(size: 18, color: colors.textDisabled),
          ),
        ),
      ],
    );
  }
}

/// Top overview card mirroring DSH Go's SettingsOverview (Auth + Live Engine footer).
class SettingsOverview extends ConsumerWidget {
  const SettingsOverview({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final runtime = ref.watch(localRuntimeProvider);
    final hosts = ref.watch(hostsProvider);
    final st = runtime.status;
    final (tone, label) = _engineBadge(st);

    final isKey = settings.authMode == LocalAuthMode.geminiApiKey;
    final title = isKey
        ? (settings.hasApiKey ? 'Gemini API Key' : '未配置 API Key')
        : 'Google 账号登录';
    final subtitle = isKey
        ? (settings.hasApiKey ? _maskKey(settings.apiKey) : '点击配置 Gemini API Key 或切回 OAuth')
        : '通过官方 agy acp --login 在本机安全授权';

    return OverviewCard(
      leading: OverviewGlyph(
        isKey ? AppIcons.apiKey : AppIcons.account,
        tint: isKey ? 4 : 0,
      ),
      title: Text(title),
      subtitle: Text(
        subtitle,
        style: isKey && settings.hasApiKey
            ? AppType.monoLabel(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ).copyWith(fontSize: 13)
            : null,
      ),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const EngineScreen()),
      ),
      footer: OverviewFooter(
        tone: tone,
        text: [
          hosts.active.isLocal ? '本机引擎' : hosts.activeLabel(),
          label,
          if (st.installedVersion != null) 'agy ${st.installedVersion}',
        ].join(' · '),
      ),
      onFooterTap: () => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const EngineScreen()),
      ),
    );
  }
}

/// Phone storage & workspace mounting page mirroring DSH Go's PhoneStorage mounting flow.
class PhoneStoragePage extends ConsumerStatefulWidget {
  const PhoneStoragePage({super.key});

  @override
  ConsumerState<PhoneStoragePage> createState() => _PhoneStoragePageState();
}

class _PhoneStoragePageState extends ConsumerState<PhoneStoragePage> {
  late final AppLifecycleListener _lifecycle;
  bool _pendingEnable = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () => unawaited(_handleResume()),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(ref.read(localRuntimeProvider.notifier).refreshStorage());
      }
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _handleResume() async {
    await ref.read(localRuntimeProvider.notifier).refreshStorage();
    if (!mounted) return;
    final granted = ref.read(localRuntimeProvider).storage.granted ||
        ref.read(localRuntimeProvider).status.phoneStorageGranted;
    if (_pendingEnable && granted) {
      _pendingEnable = false;
      await ref.read(localRuntimeProvider.notifier).setPhoneStorage(true);
      if (mounted) showBriefNotice(context, '已授权并开启手机存储挂载');
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final runtime = ref.watch(localRuntimeProvider);
    final storage = runtime.storage;
    final st = runtime.status;
    final dsh = DshColors.of(context);

    final mountedNow = settings.phoneStorage && storage.granted;

    return AppPage.list(
      title: '手机存储挂载',
      subtitle: const Text('把手机共享存储挂载给本机 Antigravity CLI，参考 DSH Go 挂载机制'),
      children: [
        OverviewCard(
          leading: OverviewGlyph(
            AppIcons.phoneStorage,
            tint: mountedNow ? 4 : 7,
          ),
          title: Text(mountedNow ? '手机存储已挂载' : '手机存储未挂载'),
          subtitle: Text(
            mountedNow
                ? 'agy 可直接访问 /storage/emulated/0 与 ~/手机存储'
                : storage.granted
                ? '已获系统文件权限，开启下方开关即可挂载'
                : '需先向系统申请读写手机文件的权限',
          ),
          footer: OverviewFooter(
            tone: mountedNow
                ? StatusTone.ok
                : storage.granted
                ? StatusTone.idle
                : StatusTone.warn,
            text: storage.granted ? '系统文件权限：已授权' : '系统文件权限：未授权',
          ),
        ),
        SettingsSection(
          title: '挂载开关',
          footer: const Text(
            '开启后本机工作区可直接访问「/storage/emulated/0」；在 Droidspaces 容器里同名挂载该目录后，容器与手机文件即可完全互通。',
          ),
          children: [
            SettingsSwitchTile(
              icon: AppIcons.fileAccess,
              tint: SettingsHues.ai,
              title: '允许 agy 访问手机文件',
              subtitle: '挂载 /storage/emulated/0 与 ~/手机存储',
              value: mountedNow,
              onChanged: (enabled) async {
                if (!enabled) {
                  _pendingEnable = false;
                  await ref
                      .read(localRuntimeProvider.notifier)
                      .setPhoneStorage(false);
                  if (context.mounted) {
                    showBriefNotice(context, '已关闭手机存储挂载');
                  }
                  return;
                }
                _pendingEnable = true;
                final ok = await ensurePhoneStorageMounted(context, ref);
                if (context.mounted && ok) {
                  _pendingEnable = false;
                  showBriefNotice(context, '已开启手机存储挂载');
                }
              },
            ),
            SettingsTile(
              icon: AppIcons.systemAccess,
              tint: SettingsHues.general,
              title: storage.granted ? '重新检查存储权限' : '请求系统存储权限',
              value: Text(
                storage.granted ? '已授权' : '未授权',
                style: TextStyle(
                  color: storage.granted ? dsh.success : dsh.warning,
                ),
              ),
              onTap: () async {
                final res = await ref
                    .read(localRuntimeProvider.notifier)
                    .requestStorage();
                if (context.mounted) {
                  showBriefNotice(
                    context,
                    res.granted ? '已获取手机存储权限' : '权限未授予，可尝试下方的「所有文件访问」',
                  );
                }
              },
            ),
            SettingsTile(
              icon: AppIcons.openExternal,
              tint: SettingsHues.general,
              title: 'Android 11+ 所有文件访问设置',
              subtitle: '若系统拦截非媒体文件，在此开启「所有文件访问权限」',
              onTap: () => unawaited(
                ref.read(localRuntimeProvider.notifier).openAllFilesAccess(),
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '挂载路径映射',
          children: [
            InfoRow(label: '手机共享存储', value: storage.hostPath, mono: true),
            InfoRow(
              label: '默认工作区',
              value: st.workspacePath ?? '~/workspace',
              mono: true,
            ),
            InfoRow(
              label: '运行模式',
              value: switch (st.executionMode) {
                'droidspaces' =>
                  'Droidspaces 原生容器 (${st.droidspacesContainer})',
                _ => 'Android 原生 Bionic (直通 + ~/手机存储)',
              },
            ),
            SettingsTile(
              icon: AppIcons.workspace,
              tint: SettingsHues.ai,
              title: '管理已挂载的工作区目录',
              subtitle: '选择任意子文件夹作为对话工作区',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const WorkspacesPage()),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Appearance settings mirroring DSH Go's AppearancePage with live Liquid Glass preview.
class AppearancePage extends ConsumerWidget {
  const AppearancePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final brightness = Theme.of(context).brightness;

    return AppPage.list(
      title: '外观与液态玻璃',
      subtitle: const Text('光学透镜折射、棱镜色散、OKLCH 主题色与动效'),
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: _LiquidGlassPreviewStage(),
        ),
        SettingsSection(
          title: '玻璃材质与光学（Liquid Glass）',
          footer: Text(settings.glassStyle.description),
          children: [
            SettingsSwitchTile(
              icon: AppIcons.theme,
              tint: SettingsHues.appearance,
              title: '流动地平线动态背景',
              subtitle: '主页底部的极光光晕与点阵波浪动画（关闭更省电流畅）',
              value: settings.prismAuroraEnabled,
              onChanged: (v) => unawaited(notifier.setPrismAuroraEnabled(v)),
            ),
            SettingsSegmentTile<GlassMaterialStyle>(
              icon: AppIcons.edgeGlow,
              tint: SettingsHues.appearance,
              title: '玻璃质感',
              segments: const [
                PillSegment(GlassMaterialStyle.liquid, '液态玻璃'),
                PillSegment(GlassMaterialStyle.frosted, '柔雾磨砂'),
                PillSegment(GlassMaterialStyle.solid, '纯色省电'),
              ],
              selected: settings.glassStyle,
              onChanged: (style) => unawaited(notifier.setGlassStyle(style)),
            ),
            if (settings.glassStyle != GlassMaterialStyle.solid)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(
                          '玻璃通透度',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                        const Spacer(),
                        Text(
                          '${(settings.glassTransparency * 100).round()}% · ${settings.glassTransparency >= 0.78 ? '极透水晶' : settings.glassTransparency <= 0.25 ? '浓雾遮盖' : '均衡通透'}',
                          style: AppType.monoLabel(
                            color: DshColors.of(context).textTertiary,
                          ),
                        ),
                      ],
                    ),
                    Row(
                      children: [
                        Text(
                          '浓雾',
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(
                                color: DshColors.of(context).textTertiary,
                              ),
                        ),
                        Expanded(
                          child: LiquidSlider(
                            key: const ValueKey('glass-transparency-slider'),
                            value: settings.glassTransparency,
                            min: 0.0,
                            max: 1.0,
                            divisions: 20,
                            onChanged: (v) => unawaited(
                              notifier.setGlassTransparency(v, persist: false),
                            ),
                            onChangeEnd: (v) => unawaited(
                              notifier.setGlassTransparency(v, persist: true),
                            ),
                          ),
                        ),
                        Text(
                          '极透',
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(
                                color: DshColors.of(context).textTertiary,
                              ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            if (settings.glassStyle == GlassMaterialStyle.liquid) ...[
              SettingsSwitchTile(
                icon: AppIcons.theme,
                tint: SettingsHues.appearance,
                title: '边缘棱镜色散',
                subtitle: '在曲面玻璃边沿呈现柔和 7 段红蓝光谱色散（参考 AndroidLiquidGlass）',
                value: settings.liquidDispersion,
                onChanged: (v) => unawaited(notifier.setLiquidDispersion(v)),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
                child: Row(
                  children: [
                    Text(
                      '折射与高光强度',
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: LiquidSlider(
                        key: const ValueKey('liquid-intensity-slider'),
                        value: settings.liquidIntensity,
                        min: 0.4,
                        max: 1.6,
                        divisions: 12,
                        onChanged: (v) => unawaited(
                          notifier.setLiquidIntensity(v, persist: false),
                        ),
                        onChangeEnd: (v) => unawaited(
                          notifier.setLiquidIntensity(v, persist: true),
                        ),
                      ),
                    ),
                    Text(
                      '${(settings.liquidIntensity * 100).round()}%',
                      style: AppType.monoLabel(
                        color: DshColors.of(context).textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
        SettingsSection(
          title: '浅色与深色',
          children: [
            SettingsSegmentTile<ThemeMode>(
              icon: AppIcons.theme,
              tint: SettingsHues.appearance,
              title: '界面主题',
              segments: const [
                PillSegment(ThemeMode.system, '跟随系统'),
                PillSegment(ThemeMode.light, '浅色'),
                PillSegment(ThemeMode.dark, '深色'),
              ],
              selected: settings.themeMode,
              onChanged: (m) => unawaited(notifier.setThemeMode(m)),
            ),
          ],
        ),
        SettingsSection(
          title: '主题配色与动态取色',
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
              child: Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  for (final preset in AppAccent.presets)
                    _AccentPill(
                      preset: preset,
                      color: preset.seedFor(brightness),
                      selected:
                          settings.customAccentColor == null &&
                          preset.id == settings.accent.name,
                      onTap: () => unawaited(
                        notifier.setAccent(AppAccentId.parse(preset.id)),
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '自定义色盘',
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: DshColors.of(context).textTertiary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      for (final (label, color) in const <(String, Color)>[
                        ('玫瑰红', Color(0xFFD6336C)),
                        ('翡翠绿', Color(0xFF1E8E6E)),
                        ('樱花粉', Color(0xFFC25E8A)),
                        ('电光蓝', Color(0xFF2563EB)),
                        ('日落橙', Color(0xFFD96B27)),
                        ('紫罗兰', Color(0xFF7C3AED)),
                        ('赤陶红', Color(0xFFB4533C)),
                        ('青柠绿', Color(0xFF5C8A2F)),
                      ])
                        _CustomColorDot(
                          label: label,
                          color: color,
                          selected:
                              !settings.wallpaperDynamicColor &&
                              settings.customAccentColor == color.toARGB32(),
                          onTap: () => unawaited(
                            notifier.setCustomAccentColor(color.toARGB32()),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '全局背景壁纸',
          footer: const Text(
            '无壁纸模式下主页自动启用棱镜流光背景；设置自定义图片后会在主页、设置及全部子页面全局生效，液态玻璃会实时折射并柔化壁纸色彩。',
          ),
          children: [
            SettingsTile(
              icon: AppIcons.image,
              tint: SettingsHues.appearance,
              title: settings.wallpaperPath != null ? '更换背景壁纸' : '选择背景壁纸',
              subtitle: settings.wallpaperPath != null
                  ? settings.wallpaperPath!.split('/').last
                  : '当前为无壁纸模式（主页已启用棱镜流光）；点此选择图片',
              onTap: () async {
                final picked = await ref
                    .read(systemToolsProvider.notifier)
                    .pickImage();
                if (picked != null && picked.path.isNotEmpty) {
                  await notifier.setWallpaperPath(picked.path);
                  if (context.mounted) {
                    showBriefNotice(context, '已应用全局背景壁纸');
                  }
                }
              },
            ),
            SettingsSwitchTile(
              icon: AppIcons.color,
              tint: SettingsHues.appearance,
              title: '随壁纸动态取色',
              subtitle: settings.wallpaperPath != null
                  ? '自动从当前壁纸提取主色并生成浅/深色主题色盘'
                  : '选择壁纸后自动提取主色并应用主题色盘',
              value: settings.wallpaperDynamicColor,
              onChanged: (v) async {
                final applied = await notifier.setWallpaperDynamicColor(v);
                if (context.mounted && v && applied) {
                  showBriefNotice(context, '已从壁纸提取动态主题色');
                }
              },
            ),
            if (settings.wallpaperPath != null) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                child: Row(
                  children: [
                    Text(
                      '壁纸透明度',
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: LiquidSlider(
                        value: settings.wallpaperOpacity,
                        min: 0.08,
                        max: 0.55,
                        divisions: 24,
                        onChanged: (v) => unawaited(
                          notifier.setWallpaperOpacity(v, persist: false),
                        ),
                        onChangeEnd: (v) => unawaited(
                          notifier.setWallpaperOpacity(v, persist: true),
                        ),
                      ),
                    ),
                    Text(
                      '${(settings.wallpaperOpacity * 100).round()}%',
                      style: AppType.monoLabel(
                        color: DshColors.of(context).textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              SettingsTile(
                icon: AppIcons.delete,
                tint: 3,
                title: '清除壁纸',
                onTap: () async {
                  await notifier.setWallpaperPath(null);
                  if (context.mounted) showBriefNotice(context, '已恢复默认背景');
                },
              ),
            ],
          ],
        ),
        SettingsSection(
          title: '桌面应用图标',
          footer: const Text(
            '每套图标均独立配对前景与背景，支持 Android 13+ 单色主题；切换后系统桌面可能需要 1–3 秒刷新缓存，不会清除任何数据。',
          ),
          children: [
            Padding(
              padding: const EdgeInsets.all(14),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final columns = constraints.maxWidth < 260 ? 2 : 3;
                  const gap = 10.0;
                  final tileWidth =
                      (constraints.maxWidth - gap * (columns - 1)) / columns;
                  final activeId = normalizeLauncherIconId(
                    settings.launcherIcon,
                  );
                  return Wrap(
                    spacing: gap,
                    runSpacing: gap,
                    children: [
                      for (final spec in _kLauncherIconSpecs)
                        SizedBox(
                          width: tileWidth,
                          child: _LauncherIconTile(
                            spec: spec,
                            selected: activeId == spec.id,
                            onTap: () async {
                              await notifier.setLauncherIcon(spec.id);
                              final ok = await ref
                                  .read(systemToolsProvider.notifier)
                                  .setLauncherIcon(spec.id);
                              if (context.mounted) {
                                showBriefNotice(
                                  context,
                                  ok
                                      ? '已切换桌面图标为「${spec.label}」'
                                      : '已保存图标偏好「${spec.label}」',
                                );
                              }
                            },
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '视觉与性能',
          children: [
            SettingsSwitchTile(
              icon: AppIcons.systemIsland,
              tint: SettingsHues.appearance,
              title: '隐藏顶部状态栏',
              subtitle: '沉浸隐藏顶部系统状态栏，从屏幕顶部下滑可临时呼出',
              value: settings.hideStatusBar,
              onChanged: (v) => unawaited(notifier.setHideStatusBar(v)),
            ),
            SettingsSwitchTile(
              icon: AppIcons.running,
              tint: SettingsHues.appearance,
              title: '流式灵动动效',
              subtitle: '抽屉视差、按压弹簧与页面跟随手势',
              value: settings.fluidMotion,
              onChanged: (v) => unawaited(notifier.setFluidMotion(v)),
            ),
            SettingsSwitchTile(
              icon: AppIcons.edgeGlow,
              tint: SettingsHues.appearance,
              title: '启动动画',
              subtitle: '冷启动时衔接本机引擎预热，轻点屏幕可随时跳过',
              value: settings.launchAnimationEnabled,
              onChanged: (v) =>
                  unawaited(notifier.setLaunchAnimationEnabled(v)),
            ),
          ],
        ),
      ],
    );
  }
}

/// Interactive Liquid Glass showcase card: drag the floating glass capsule to
/// experience live GPU lens refraction, prismatic dispersion, and Fresnel rims.
class _LiquidGlassPreviewStage extends StatefulWidget {
  const _LiquidGlassPreviewStage();

  @override
  State<_LiquidGlassPreviewStage> createState() =>
      _LiquidGlassPreviewStageState();
}

class _LiquidGlassPreviewStageState extends State<_LiquidGlassPreviewStage> {
  final ValueNotifier<Offset> _offset = ValueNotifier<Offset>(Offset.zero);

  @override
  void dispose() {
    _offset.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = DshSurfaces.of(context);
    final wallpaper = AppWallpaperScope.maybeOf(context);
    final wallpaperPath = wallpaper?.path;
    final hasWallpaper = wallpaperPath != null && wallpaperPath.isNotEmpty;
    final dark = theme.brightness == Brightness.dark;
    final accent = surfaces.accent;

    return RepaintBoundary(
      child: ClipRSuperellipse(
        borderRadius: AppShape.radiusXl,
        child: SizedBox(
          key: const ValueKey('liquid-glass-preview'),
          height: 168,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final maxDx = (constraints.maxWidth * 0.24).clamp(24.0, 96.0);
              const maxDy = 34.0;
              return Stack(
                fit: StackFit.expand,
                children: [
                  // Rich optical backdrop isolated in its own RepaintBoundary so
                  // dragging the preview capsule never re-rasterizes the pattern.
                  RepaintBoundary(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: dark
                                  ? [
                                      accent.containerDark,
                                      surfaces.backdropTop,
                                      accent.hazeDark,
                                    ]
                                  : [
                                      accent.glow,
                                      surfaces.backdropTop,
                                      accent.haze,
                                    ],
                            ),
                          ),
                        ),
                        if (hasWallpaper)
                          Image.file(
                            File(wallpaperPath),
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                            cacheWidth: (constraints.maxWidth *
                                    MediaQuery.devicePixelRatioOf(context))
                                .round()
                                .clamp(240, 1280),
                            opacity: AlwaysStoppedAnimation(
                              (wallpaper!.opacity * 1.15).clamp(0.18, 0.65),
                            ),
                            errorBuilder: (_, _, _) => const SizedBox.shrink(),
                          )
                        else
                          PrismAuroraLayer(
                            brightness: theme.brightness,
                            mode: PrismAuroraMode.welcome,
                            reachOverride: 0.72,
                            animate: false,
                          ),
                        CustomPaint(
                          painter: _PreviewPatternPainter(
                            primary: accent.seedFor(theme.brightness),
                            secondary: dark ? accent.hazeDark : accent.haze,
                            ink: scheme.onSurface,
                            dark: dark,
                          ),
                        ),
                      ],
                    ),
                  ),
                // Draggable floating Liquid Glass lens capsule + companion droplet.
                ValueListenableBuilder<Offset>(
                  valueListenable: _offset,
                  builder: (context, delta, _) {
                    return Center(
                      child: Transform.translate(
                        offset: delta,
                        child: GestureDetector(
                          onPanUpdate: (d) {
                            final next = _offset.value + d.delta;
                            _offset.value = Offset(
                              next.dx.clamp(-maxDx, maxDx),
                              next.dy.clamp(-maxDy, maxDy),
                            );
                          },
                          onDoubleTap: () => _offset.value = Offset.zero,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              GlassSurface(
                                tier: GlassTier.chrome,
                                stadium: true,
                                repaint: _offset,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 18,
                                    vertical: 12,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        AppIcons.edgeGlow,
                                        size: 18,
                                        color: scheme.primary,
                                      ),
                                      const SizedBox(width: 8),
                                      Column(
                                        mainAxisSize: MainAxisSize.min,
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '${surfaces.glassStyle.label} · 通透 ${(surfaces.glassTransparency * 100).round()}%',
                                            style: theme.textTheme.titleSmall
                                                ?.copyWith(
                                                  fontWeight: FontWeight.w600,
                                                ),
                                          ),
                                          Text(
                                            '拖动胶囊体验实时透镜折射',
                                            style: theme.textTheme.labelSmall
                                                ?.copyWith(
                                                  color: DshColors.of(
                                                    context,
                                                  ).textTertiary,
                                                ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              SizedBox.square(
                                dimension: 48,
                                child: GlassSurface(
                                  tier: GlassTier.chrome,
                                  circle: true,
                                  repaint: _offset,
                                  onTap: () => _offset.value = Offset.zero,
                                  child: Center(
                                    child: Icon(
                                      AppIcons.providers,
                                      size: 20,
                                      color: scheme.primary,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            );
          },
        ),
      ),
      ),
    );
  }
}

class _PreviewPatternPainter extends CustomPainter {
  const _PreviewPatternPainter({
    required this.primary,
    required this.secondary,
    required this.ink,
    required this.dark,
  });

  final Color primary;
  final Color secondary;
  final Color ink;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    // Soft luminous color spheres behind the glass.
    void orb(Offset center, double radius, Color color) {
      final bounds = Rect.fromCircle(center: center, radius: radius);
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..shader = RadialGradient(
            colors: [color, color.withValues(alpha: 0)],
          ).createShader(bounds),
      );
    }

    orb(
      Offset(size.width * 0.20, size.height * 0.28),
      size.height * 0.52,
      primary.withValues(alpha: dark ? 0.55 : 0.50),
    );
    orb(
      Offset(size.width * 0.80, size.height * 0.72),
      size.height * 0.56,
      Color.lerp(secondary, const Color(0xFF8B6BFF), 0.55)!
          .withValues(alpha: dark ? 0.48 : 0.45),
    );
    orb(
      Offset(size.width * 0.58, size.height * 0.22),
      size.height * 0.36,
      const Color(0xFF39C6B4).withValues(alpha: dark ? 0.38 : 0.35),
    );

    // Crisp geometric grid lines so edge lens bending is dramatically visible.
    final gridPaint = Paint()
      ..color = ink.withValues(alpha: dark ? 0.14 : 0.10)
      ..strokeWidth = 1.0;
    const step = 22.0;
    for (double x = 0; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), gridPaint);
    }
    for (double y = 0; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }

    // Subtle background editorial typography that curves through the lens bevel.
    final tp = TextPainter(
      text: TextSpan(
        text: 'AGY · LIQUID GLASS · REFRACTION',
        style: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w800,
          letterSpacing: 2.2,
          color: ink.withValues(alpha: dark ? 0.22 : 0.16),
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    for (final y in [22.0, 74.0, 126.0]) {
      tp.paint(canvas, Offset((size.width - tp.width) / 2, y));
    }
    tp.dispose();
  }

  @override
  bool shouldRepaint(_PreviewPatternPainter old) =>
      old.primary != primary ||
      old.secondary != secondary ||
      old.ink != ink ||
      old.dark != dark;
}

class _AccentPill extends StatelessWidget {
  const _AccentPill({
    required this.preset,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final AppAccent preset;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final shape = AppShape.outlined(
      selected ? color : scheme.outlineVariant,
      radius: 14,
      width: selected ? 1.5 : 0.75,
    );
    return Pressable(
      child: Material(
        color: selected ? color.withValues(alpha: 0.14) : Colors.transparent,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          customBorder: shape,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 14,
                  height: 14,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                  child: selected
                      ? Icon(
                          AppIcons.done,
                          size: 10,
                          color: Theme.of(context).brightness == Brightness.dark
                              ? preset.onSeedDark
                              : preset.onSeed,
                        )
                      : null,
                ),
                const SizedBox(width: 7),
                Text(
                  preset.label,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: scheme.onSurface,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CustomColorDot extends StatelessWidget {
  const _CustomColorDot({
    required this.label,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final shape = AppShape.outlined(
      selected ? color : scheme.outlineVariant,
      radius: 12,
      width: selected ? 1.5 : 0.75,
    );
    return Pressable(
      child: Material(
        color: selected ? color.withValues(alpha: 0.14) : Colors.transparent,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          customBorder: shape,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 14,
                  height: 14,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                  child: selected
                      ? const Icon(AppIcons.done, size: 10, color: Colors.white)
                      : null,
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: scheme.onSurface,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LauncherIconSpec {
  const _LauncherIconSpec({
    required this.id,
    required this.label,
    required this.subtitle,
  });

  final String id;
  final String label;
  final String subtitle;
}

const _kLauncherIconSpecs = <_LauncherIconSpec>[
  _LauncherIconSpec(
    id: 'default',
    label: '经典雾蓝',
    subtitle: 'Original Mist',
  ),
  _LauncherIconSpec(
    id: 'mallow',
    label: '柔光糖霜',
    subtitle: 'Agymallow',
  ),
  _LauncherIconSpec(
    id: 'gradient_dark',
    label: '幻彩黑',
    subtitle: 'Gradient Dark',
  ),
  _LauncherIconSpec(
    id: 'gradient_light',
    label: '幻彩白',
    subtitle: 'Gradient Light',
  ),
  _LauncherIconSpec(
    id: 'zenith_dark',
    label: '极简纯黑',
    subtitle: 'Zenith Dark',
  ),
  _LauncherIconSpec(
    id: 'zenith_light',
    label: '极简纯白',
    subtitle: 'Zenith Light',
  ),
];

class _LauncherIconTile extends StatelessWidget {
  const _LauncherIconTile({
    required this.spec,
    required this.selected,
    required this.onTap,
  });

  final _LauncherIconSpec spec;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final shape = AppShape.outlined(
      selected ? scheme.primary : scheme.outlineVariant.withValues(alpha: 0.7),
      radius: 16,
      width: selected ? 1.6 : 0.75,
    );
    return Pressable(
      child: Material(
        key: ValueKey('launcher-icon-${spec.id}'),
        color: selected
            ? scheme.primary.withValues(alpha: 0.09)
            : Colors.transparent,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          customBorder: shape,
          child: Stack(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 12, 8, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Center(
                      child: Container(
                        width: 52,
                        height: 52,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(13),
                          border: Border.all(
                            color: scheme.outlineVariant.withValues(
                              alpha: 0.45,
                            ),
                            width: 0.6,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.14),
                              blurRadius: 10,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(12.5),
                          child: CustomPaint(
                            painter: _LauncherIconArtworkPainter(spec.id),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      spec.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      spec.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontSize: 10,
                      ),
                    ),
                  ],
                ),
              ),
              if (selected)
                Positioned(
                  top: 6,
                  right: 6,
                  child: Container(
                    width: 16,
                    height: 16,
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      AppIcons.selected,
                      size: 11,
                      color: scheme.onPrimary,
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

/// Paints an exact miniature preview of each Android adaptive launcher icon
/// inside the 72x72 visible safe viewport (out of the 108x108 adaptive canvas).
class _LauncherIconArtworkPainter extends CustomPainter {
  const _LauncherIconArtworkPainter(this.iconId);

  final String iconId;

  static final Path _prismPath = Path()
    ..moveTo(54.000, 30.440)
    ..quadraticBezierTo(58.960, 44.080, 73.220, 72.600)
    ..quadraticBezierTo(60.200, 62.680, 54.000, 62.680)
    ..quadraticBezierTo(47.800, 62.680, 34.780, 72.600)
    ..quadraticBezierTo(49.040, 44.080, 54.000, 30.440)
    ..close();

  static final Rect _arcRect = Rect.fromCenter(
    center: const Offset(54, 54),
    width: 28.520 * 2,
    height: 13.640 * 2,
  );

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 72.0, size.height / 72.0);
    canvas.translate(-18.0, -18.0);

    const fullRect = Rect.fromLTWH(0, 0, 108, 108);
    _paintBackground(canvas, fullRect);

    // Balanced 0.90 adaptive safe-zone scale matching the Android assets.
    canvas.save();
    canvas.translate(54, 54);
    canvas.scale(0.90, 0.90);
    canvas.translate(-54, -54);

    _paintForeground(canvas);

    canvas.restore();
    canvas.restore();
  }

  void _paintBackground(Canvas canvas, Rect rect) {
    switch (iconId) {
      case 'mallow':
        canvas.drawRect(
          rect,
          Paint()
            ..shader = const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color(0xFFF7C7C0),
                Color(0xFFE5BFE8),
                Color(0xFFB6E5DC),
              ],
            ).createShader(rect),
        );
        void drawBlob(Offset center, double radius, Color color, double alpha) {
          canvas.drawRect(
            rect,
            Paint()
              ..shader = RadialGradient(
                center: Alignment(
                  center.dx * 2 - 1,
                  center.dy * 2 - 1,
                ),
                radius: radius,
                colors: [
                  color.withValues(alpha: alpha),
                  color.withValues(alpha: 0),
                ],
              ).createShader(rect),
          );
        }
        drawBlob(const Offset(0.22, 0.22), 0.56, const Color(0xFFFFE6B8), 0.88);
        drawBlob(const Offset(0.82, 0.24), 0.56, const Color(0xFFD7A7F9), 0.82);
        drawBlob(const Offset(0.72, 0.86), 0.58, const Color(0xFF9DE4D4), 0.85);
      case 'gradient_dark':
        canvas.drawRect(rect, Paint()..color = const Color(0xFF050507));
      case 'gradient_light':
        canvas.drawRect(rect, Paint()..color = const Color(0xFFFFFFFF));
      case 'zenith_dark':
        canvas.drawRect(rect, Paint()..color = const Color(0xFF000000));
      case 'zenith_light':
        canvas.drawRect(rect, Paint()..color = const Color(0xFFFFFFFF));
      default:
        canvas.drawRect(
          rect,
          Paint()
            ..shader = const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFFE8F0FE), Color(0xFFF7F8FD)],
            ).createShader(rect),
        );
    }
  }

  void _drawMarkGeometry(
    Canvas canvas, {
    required Paint arcPaint,
    required Paint prismPaint,
    required Paint sparkPaint,
  }) {
    canvas.save();
    canvas.translate(54, 54);
    canvas.rotate(-math.pi / 7);
    canvas.translate(-54, -54);
    canvas.drawArc(_arcRect, 0.15, math.pi * 1.48, false, arcPaint);
    canvas.restore();

    canvas.drawPath(_prismPath, prismPaint);
    canvas.drawCircle(const Offset(71.36, 38.50), 4.96, sparkPaint);
  }

  void _drawMarkShadow(
    Canvas canvas, {
    required Offset offset,
    required double blurSigma,
    required Color color,
  }) {
    final filter = MaskFilter.blur(BlurStyle.normal, blurSigma);
    canvas.save();
    canvas.translate(offset.dx, offset.dy);
    _drawMarkGeometry(
      canvas,
      arcPaint: Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5.27
        ..strokeCap = StrokeCap.round
        ..maskFilter = filter,
      prismPaint: Paint()
        ..color = color
        ..maskFilter = filter,
      sparkPaint: Paint()
        ..color = color
        ..maskFilter = filter,
    );
    canvas.restore();
  }

  void _paintForeground(Canvas canvas) {
    const fgBounds = Rect.fromLTRB(34.78, 30.44, 73.22, 72.60);
    switch (iconId) {
      case 'mallow':
        _drawMarkShadow(
          canvas,
          offset: const Offset(0, 2.4),
          blurSigma: 2.5,
          color: const Color(0xFF75496F).withValues(alpha: 0.46),
        );
        _drawMarkGeometry(
          canvas,
          arcPaint: Paint()
            ..color = const Color(0xFFFFFDF9).withValues(alpha: 0.86)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 5.27
            ..strokeCap = StrokeCap.round,
          prismPaint: Paint()..color = const Color(0xFFFFFDF9),
          sparkPaint: Paint()..color = const Color(0xFFFFFFFF),
        );
      case 'gradient_dark':
        _drawMarkShadow(
          canvas,
          offset: Offset.zero,
          blurSigma: 3.0,
          color: const Color(0xFF7C8BFF).withValues(alpha: 0.52),
        );
        final shader = const LinearGradient(
          begin: Alignment(0.7, -0.8),
          end: Alignment(-0.7, 0.8),
          colors: [
            Color(0xFF539BFF),
            Color(0xFF7B86FF),
            Color(0xFFB09EFF),
          ],
        ).createShader(fgBounds);
        _drawMarkGeometry(
          canvas,
          arcPaint: Paint()
            ..shader = shader
            ..color = Colors.white.withValues(alpha: 0.65)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 5.27
            ..strokeCap = StrokeCap.round,
          prismPaint: Paint()..shader = shader,
          sparkPaint: Paint()..color = const Color(0xFF6AA8FF),
        );
      case 'gradient_light':
        _drawMarkShadow(
          canvas,
          offset: const Offset(0, 1.8),
          blurSigma: 1.8,
          color: const Color(0xFF4A5BE2).withValues(alpha: 0.26),
        );
        final shader = const LinearGradient(
          begin: Alignment(0.7, -0.8),
          end: Alignment(-0.7, 0.8),
          colors: [
            Color(0xFF3F87FF),
            Color(0xFF6E78FF),
            Color(0xFFA18CFF),
          ],
        ).createShader(fgBounds);
        _drawMarkGeometry(
          canvas,
          arcPaint: Paint()
            ..shader = shader
            ..color = Colors.white.withValues(alpha: 0.58)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 5.27
            ..strokeCap = StrokeCap.round,
          prismPaint: Paint()..shader = shader,
          sparkPaint: Paint()..color = const Color(0xFF4689FF),
        );
      case 'zenith_dark':
        _drawMarkGeometry(
          canvas,
          arcPaint: Paint()
            ..color = const Color(0xFFFFFFFF).withValues(alpha: 0.58)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 5.27
            ..strokeCap = StrokeCap.round,
          prismPaint: Paint()..color = const Color(0xFFFFFFFF),
          sparkPaint: Paint()..color = const Color(0xFFFFFFFF),
        );
      case 'zenith_light':
        _drawMarkGeometry(
          canvas,
          arcPaint: Paint()
            ..color = const Color(0xFF000000).withValues(alpha: 0.52)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 5.27
            ..strokeCap = StrokeCap.round,
          prismPaint: Paint()..color = const Color(0xFF000000),
          sparkPaint: Paint()..color = const Color(0xFF000000),
        );
      default:
        final shader = const LinearGradient(
          begin: Alignment(-0.6, -0.8),
          end: Alignment(0.6, 0.8),
          colors: [Color(0xFF3B5EC2), Color(0xFF5368C4)],
        ).createShader(fgBounds);
        _drawMarkGeometry(
          canvas,
          arcPaint: Paint()
            ..color = const Color(0xFF4B67B4).withValues(alpha: 0.46)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 5.27
            ..strokeCap = StrokeCap.round,
          prismPaint: Paint()..shader = shader,
          sparkPaint: Paint()..color = const Color(0xFF4665C2),
        );
    }
  }

  @override
  bool shouldRepaint(_LauncherIconArtworkPainter old) => old.iconId != iconId;
}

class PermissionPage extends ConsumerWidget {
  const PermissionPage({super.key});

  IconData _permIcon(AgyToolPermission perm) => switch (perm) {
    AgyToolPermission.strict => AppIcons.safeMode,
    AgyToolPermission.requestReview => AppIcons.permissions,
    AgyToolPermission.proceedInSandbox => AppIcons.verified,
    AgyToolPermission.alwaysProceed => AppIcons.permissionRisky,
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final dsh = DshColors.of(context);
    final scheme = Theme.of(context).colorScheme;
    final isPlan = settings.agentMode == AgyAgentMode.plan;

    return AppPage.list(
      title: '权限层级',
      subtitle: const Text(
        '遵循 Antigravity 官方四级权限预设，同步写入 ~/.gemini/antigravity-cli/settings.json',
      ),
      children: [
        SettingsSection(
          title: 'Antigravity 官方权限预设',
          footer: const Text(
            '「完全放行」会在启动本机 agy 时附加 --dangerously-skip-permissions 并跳过常规工具审批；手机操控的银行/支付安全闸门仍独立强制生效。',
          ),
          children: [
            for (final perm in AgyToolPermission.values)
              ListPageRow(
                icon: _permIcon(perm),
                iconColor: perm.isHighRisk
                    ? dsh.danger
                    : (perm == settings.toolPermission ? scheme.primary : null),
                title: perm.label,
                subtitle: perm.description,
                subtitleMaxLines: 2,
                danger: perm.isHighRisk && perm == settings.toolPermission,
                trailing: Icon(
                  perm == settings.toolPermission
                      ? AppIcons.radioOn
                      : AppIcons.radioOff,
                  size: 20,
                  color: perm == settings.toolPermission
                      ? (perm.isHighRisk ? dsh.danger : scheme.primary)
                      : dsh.textTertiary,
                ),
                chevron: false,
                onTap: () async {
                  if (perm.isHighRisk && settings.toolPermission != perm) {
                    final confirmed = await confirmHighRiskAction(
                      context,
                      title: '将「完全放行」设为默认？',
                      body:
                          '开启后每次启动本机 Antigravity CLI 与新建对话都将跳过命令、改文件、联网和 MCP 的逐次确认。仅建议在受控工作区内启用。',
                      confirmLabel: '确认开启',
                    );
                    if (!confirmed) return;
                  }
                  await notifier.setToolPermission(perm);
                },
              ),
          ],
        ),
        SettingsSection(
          title: '工作流与细粒度规则',
          children: [
            SettingsSwitchTile(
              icon: AppIcons.planMode,
              tint: SettingsHues.ai,
              title: '默认开启计划模式（/plan）',
              subtitle: '只读调研并先输出实施方案，经你同意后再修改代码',
              value: isPlan,
              onChanged: (v) => unawaited(
                notifier.setAgentMode(
                  v ? AgyAgentMode.plan : AgyAgentMode.standard,
                ),
              ),
            ),
            SettingsSegmentTile<AgyQueuedMessageBehavior>(
              icon: AppIcons.queued,
              tint: SettingsHues.ai,
              title: '生成中再发消息',
              segments: const [
                PillSegment(AgyQueuedMessageBehavior.queue, '排队等本轮完'),
                PillSegment(AgyQueuedMessageBehavior.steer, '立即中断发送'),
              ],
              selected: settings.queuedBehavior,
              onChanged: (v) => unawaited(notifier.setQueuedBehavior(v)),
            ),
            SettingsSwitchTile(
              icon: AppIcons.folderOpen,
              tint: SettingsHues.ai,
              title: '允许访问工作区外目录',
              subtitle: '对应 settings.json 的 allowNonWorkspaceAccess',
              value: settings.allowNonWorkspaceAccess,
              onChanged: (v) => unawaited(notifier.setAllowNonWorkspaceAccess(v)),
            ),
            SettingsTile(
              icon: AppIcons.configure,
              tint: SettingsHues.ai,
              title: '高级规则（allow / ask / deny）',
              subtitle: '按命令、文件路径、域名与 MCP 工具精细控制 settings.json',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const AgyEngineParamsPage(),
                ),
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '手机操控安全闸门',
          children: [
            SettingsTile(
              icon: AppIcons.phoneControl,
              tint: SettingsHues.abilities,
              title: '手机操控 SafetyGate 三档规则',
              subtitle: '银行/支付/密码应用强制拦截设置',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const PhoneControlScreen(),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Notification & Android 16+ Live Activity (capsule / island) settings, mirroring DSH Go.
class NotificationSettingsPage extends ConsumerStatefulWidget {
  const NotificationSettingsPage({super.key});

  @override
  ConsumerState<NotificationSettingsPage> createState() =>
      _NotificationSettingsPageState();
}

class _NotificationSettingsPageState
    extends ConsumerState<NotificationSettingsPage> {
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        ref.invalidate(liveActivityStatusProvider);
        unawaited(
          ref
              .read(liveActivityChannelProvider)
              .push(ref.read(liveActivityPushProvider)),
        );
      },
    );
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    super.dispose();
  }

  Future<void> _openLiveSettings() async {
    final opened = await ref
        .read(liveActivityChannelProvider)
        .openLiveSettings();
    if (mounted && !opened) {
      showBriefNotice(context, '无法直接打开系统页面，请在系统设置中手动开启实时活动');
    }
  }

  Future<void> _openNotificationSettings() async {
    final opened = await ref
        .read(liveActivityChannelProvider)
        .openNotificationSettings();
    if (mounted && !opened) {
      showBriefNotice(context, '无法打开系统通知设置');
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final liveAsync = ref.watch(liveActivityStatusProvider);
    final live = liveAsync.value;
    final dsh = DshColors.of(context);
    final theme = Theme.of(context);

    // Avoid flashing "不支持" before the system answers or on non-Android test hosts.
    final liveSupported = live == null || live.unknown || live.supported;
    final liveBlocked =
        settings.liveActivityEnabled &&
        live != null &&
        !live.unknown &&
        live.needsPromotionPermission;
    final systemNotifOff =
        live != null && !live.unknown && live.blockedBySystemNotifications;

    return AppPage.list(
      title: '通知与胶囊提醒',
      subtitle: const Text('实时活动胶囊、灵动岛 / 流体云进度展示，以及后台完成与审批提醒'),
      children: [
        if (systemNotifOff)
          _NotificationBanner(
            icon: AppIcons.notificationsOff,
            title: '系统通知已被关闭',
            text: '请先在系统设置中允许 AGY Go 发送通知，否则后台提醒与状态栏胶囊均无法显示。',
            actionLabel: '前往开启',
            onAction: () => unawaited(_openNotificationSettings()),
          ),
        if (liveBlocked)
          _NotificationBanner(
            icon: AppIcons.notificationsOff,
            title: '系统没有允许实时活动',
            text: '请在系统设置里为 AGY Go 打开「实时活动」（部分机型叫「在流体云中显示」或「超级岛通知」）。',
            actionLabel: '前往开启',
            onAction: () => unawaited(_openLiveSettings()),
          ),
        SettingsSection(
          title: '实时活动（胶囊通知）',
          footer: const Text(
            'Android 16 实时活动（Live Updates）：小米 HyperOS 3.1+（超级岛）、OPPO / 一加 ColorOS 16（流体云）、荣耀 MagicOS 10（灵动胶囊）和 Pixel 会自动放进状态栏胶囊或灵动岛；vivo 原子岛和三星 Now Bar 目前仅对厂商合作应用开放。',
          ),
          children: [
            SettingsSwitchTile(
              icon: AppIcons.providers,
              tint: SettingsHues.ai,
              title: '显示实时活动',
              subtitle: liveSupported
                  ? '干活、等你确认、操作手机时，显示在状态栏胶囊和锁屏上；支持的手机会自动进入灵动岛'
                  : '这台手机的系统还不支持 Android 16 实时活动（当前 API ${live.sdk}）',
              value: settings.liveActivityEnabled && liveSupported,
              onChanged: liveSupported
                  ? (v) => unawaited(notifier.setLiveActivityEnabled(v))
                  : null,
            ),
            if (live != null && !live.unknown)
              SettingsTile(
                icon: live.allowed
                    ? AppIcons.done
                    : live.supported
                    ? AppIcons.warning
                    : AppIcons.info,
                tint: live.allowed ? 4 : SettingsHues.general,
                title: '系统胶囊状态',
                value: Text(
                  live.allowed
                      ? (live.xiaomiFocus
                            ? '已就绪（HyperOS 焦点）'
                            : '已就绪（Live Updates）')
                      : live.supported
                      ? '待系统开启'
                      : '暂不支持',
                  style: TextStyle(
                    color: live.allowed
                        ? dsh.success
                        : live.supported
                        ? dsh.warning
                        : dsh.textTertiary,
                  ),
                ),
                onTap: live.supported
                    ? () => unawaited(_openLiveSettings())
                    : null,
              ),
          ],
        ),
        SettingsSection(
          title: '后台通知事件',
          footer: const Text(
            '仅在 AGY Go 退到后台或锁屏时推送常规系统提醒；前台聊天时不会打扰。',
          ),
          children: [
            SettingsSwitchTile(
              icon: AppIcons.approval,
              tint: 3,
              title: '等待审批确认时高优提醒',
              subtitle: '工具执行或命令需要你点击允许时发出高优先级通知',
              value: settings.notifyOnApproval,
              onChanged: (v) => unawaited(notifier.setNotifyOnApproval(v)),
            ),
            SettingsSwitchTile(
              icon: AppIcons.notificationsOn,
              tint: SettingsHues.general,
              title: '长任务回复完成提醒',
              subtitle: '一轮生成结束后推送完成通知',
              value: settings.notifyOnTurnComplete,
              onChanged: (v) => unawaited(notifier.setNotifyOnTurnComplete(v)),
            ),
          ],
        ),
        SettingsSection(
          title: '系统设置与调试',
          footer: Text(
            '锁屏隐藏敏感内容时，系统只显示脱敏摘要（如「AGY Go 正在干活」），不会暴露对话标题与内容。',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
          ),
          children: [
            SettingsTile(
              icon: AppIcons.configure,
              tint: SettingsHues.general,
              title: '打开系统实时活动设置',
              subtitle: '在系统设置中放行「实时活动 / 流体云 / 超级岛」开关',
              onTap: () => unawaited(_openLiveSettings()),
            ),
            SettingsTile(
              icon: AppIcons.notifications,
              tint: SettingsHues.general,
              title: '打开系统通知设置',
              subtitle: '管理通知渠道、横幅和锁屏显示方式',
              onTap: () => unawaited(_openNotificationSettings()),
            ),
            SettingsTile(
              icon: AppIcons.providers,
              tint: SettingsHues.ai,
              title: '发送测试胶囊通知（10 秒）',
              subtitle: '立即在状态栏胶囊 / 灵动岛预览实时活动效果',
              onTap: () async {
                final accentColor =
                    AppAccent.fromId(settings.accent).seed.toARGB32();
                final ok = await ref
                    .read(liveActivityChannelProvider)
                    .preview(accentColor: accentColor);
                if (!context.mounted) return;
                if (ok) {
                  showBriefNotice(context, '已发送 10 秒实时活动胶囊，可下拉或切回桌面查看');
                } else {
                  showBriefNotice(
                    context,
                    live?.supported == true
                        ? '系统尚未允许实时活动，请先点击上方「前往开启」'
                        : '当前系统不支持实时活动胶囊（需 Android 16+ 或 HyperOS 焦点权限）',
                  );
                }
              },
            ),
            SettingsTile(
              icon: AppIcons.notificationsOn,
              tint: SettingsHues.general,
              title: '发送测试普通通知',
              subtitle: '检查常规通知栏提醒与权限是否正常放行',
              onTap: () async {
                await ref.read(systemToolsProvider.notifier).notifyTurnEvent(
                  title: 'AGY Go 通知测试',
                  body: '当后台任务完成或等待审批时，你将收到类似提醒。',
                  urgent: false,
                );
                if (context.mounted) showBriefNotice(context, '已发送测试通知');
              },
            ),
          ],
        ),
      ],
    );
  }
}

class _NotificationBanner extends StatelessWidget {
  const _NotificationBanner({
    required this.icon,
    required this.title,
    required this.text,
    required this.actionLabel,
    required this.onAction,
  });

  final IconData icon;
  final String title;
  final String text;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: GlassSurface(
        tier: GlassTier.card,
        borderRadius: AppShape.radiusLg,
        style: DshSurfaces.of(context).card.copyWith(
          hairline: dsh.warning.withValues(alpha: 0.45),
        ),
        padding: const EdgeInsets.fromLTRB(14, 12, 12, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(icon, size: 18, color: dsh.warning),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    text,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: dsh.textTertiary,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        foregroundColor: dsh.warning,
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                      ),
                      iconAlignment: IconAlignment.end,
                      icon: const Icon(AppIcons.forward, size: 15),
                      onPressed: onAction,
                      label: Text(actionLabel),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class VoiceSettingsPage extends ConsumerWidget {
  const VoiceSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final voice = ref.watch(voiceProvider);
    return AppPage.list(
      title: '语音与朗读',
      subtitle: const Text('调用 Android 系统语音识别听写与系统 TTS 朗读'),
      children: [
        SettingsSection(
          title: '语音测试',
          children: [
            SettingsTile(
              icon: AppIcons.readAloud,
              tint: SettingsHues.abilities,
              title: voice.isSpeaking ? '停止测试朗读' : '试听语音朗读',
              subtitle: '验证 Android 系统 TTS 引擎是否就绪',
              onTap: () {
                final ctrl = ref.read(voiceProvider.notifier);
                if (voice.isSpeaking) {
                  ctrl.stopSpeaking();
                } else {
                  ctrl.speak('你好，AGY Go 语音朗读已准备就绪。');
                }
              },
            ),
            SettingsTile(
              icon: AppIcons.voice,
              tint: SettingsHues.abilities,
              title: voice.isListening ? '停止语音听写' : '测试语音听写',
              subtitle: voice.error ?? '在聊天输入框右侧直接点击麦克风即可听写',
              onTap: () => ref.read(voiceProvider.notifier).toggleListening(),
            ),
          ],
        ),
      ],
    );
  }
}

/// Unified system permissions overview mirroring DSH Go's SystemAccessPage.
class SystemAccessPage extends ConsumerStatefulWidget {
  const SystemAccessPage({super.key});

  @override
  ConsumerState<SystemAccessPage> createState() => _SystemAccessPageState();
}

class _SystemAccessPageState extends ConsumerState<SystemAccessPage> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _refresh);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refresh();
    });
  }

  void _refresh() {
    unawaited(ref.read(localRuntimeProvider.notifier).refreshStorage());
    unawaited(ref.read(phoneControlProvider.notifier).refresh());
    unawaited(ref.read(petSettingsProvider.notifier).refreshPermission());
    unawaited(ref.read(systemToolsProvider.notifier).refreshDeviceInfo());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final storage = ref.watch(localRuntimeProvider.select((r) => r.storage));
    final phone = ref.watch(phoneControlProvider);
    final pet = ref.watch(petSettingsProvider);
    final dev = ref.watch(systemToolsProvider.select((s) => s.device));
    final dsh = DshColors.of(context);

    Widget badge(bool ok, {String on = '已开启', String off = '未开启'}) => Text(
      ok ? on : off,
      style: TextStyle(color: ok ? dsh.success : dsh.warning),
    );

    return AppPage.list(
      title: '系统权限',
      subtitle: const Text('各项本机功能所需的 Android 系统授权状态'),
      children: [
        SettingsSection(
          title: '读写手机文件',
          children: [
            SettingsTile(
              icon: AppIcons.fileAccess,
              tint: SettingsHues.ai,
              title: '允许访问手机存储',
              subtitle: '将 /storage/emulated/0 挂载给工作区',
              value: badge(storage.granted, on: '已授权', off: '未授权'),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const PhoneStoragePage(),
                ),
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '手机操控与桌宠',
          children: [
            SettingsTile(
              icon: AppIcons.accessibility,
              tint: SettingsHues.abilities,
              title: '无障碍服务',
              subtitle: '供 MCP 手机操控读屏与手势执行使用',
              value: badge(phone.accessibilityConnected),
              onTap: () => ref
                  .read(phoneControlProvider.notifier)
                  .openAccessibilitySettings(),
            ),
            SettingsTile(
              icon: AppIcons.overlayPermission,
              tint: SettingsHues.appearance,
              title: '显示在其他应用上层',
              subtitle: '供极其喵桌面悬浮球使用',
              value: badge(pet.canDrawOverlays),
              onTap: () => ref
                  .read(petSettingsProvider.notifier)
                  .requestOverlayPermission(),
            ),
          ],
        ),
        SettingsSection(
          title: '后台持续运行',
          children: [
            SettingsTile(
              icon: AppIcons.keepAlive,
              tint: SettingsHues.general,
              title: '忽略电池优化',
              subtitle: '避免切到后台时系统中断本机 agy 进程',
              value: badge(dev.ignoringBatteryOptimizations, on: '已放行', off: '受限制'),
              onTap: () => ref
                  .read(systemToolsProvider.notifier)
                  .requestIgnoreBatteryOptimization(),
            ),
          ],
        ),
      ],
    );
  }
}

class DiagnosticsPage extends ConsumerWidget {
  const DiagnosticsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final runtime = ref.watch(localRuntimeProvider);
    final dsh = DshColors.of(context);
    final logs = runtime.logs.join('\n');

    return AppPage.list(
      title: '诊断与日志',
      subtitle: const Text('所有引擎输出均已自动脱敏凭据与密钥'),
      actions: [
        GlassIconButton(
          icon: AppIcons.copy,
          tooltip: '复制日志',
          onPressed: logs.isEmpty
              ? null
              : () {
                  Clipboard.setData(ClipboardData(text: logs));
                  showBriefNotice(context, '已复制脱敏日志');
                },
        ),
      ],
      children: [
        SettingsSection(
          title: '本机运行摘要',
          children: [
            InfoRow(label: '阶段', value: runtime.status.phase.name, mono: true),
            InfoRow(label: '架构', value: runtime.status.abi, mono: true),
            InfoRow(
              label: '模式',
              value: runtime.status.executionMode,
              mono: true,
            ),
            InfoRow(
              label: 'agy 版本',
              value: runtime.status.installedVersion ?? '未安装',
              mono: true,
            ),
            InfoRow(
              label: '存储权限',
              value: runtime.storage.granted ? 'granted' : 'denied',
              mono: true,
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: dsh.codeWellBg,
              shape: AppShape.outlined(dsh.codeWellBorder, radius: 16),
            ),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: logs.isEmpty
                  ? Text(
                      '暂无日志输出。启动或安装本机引擎后将在此实时显示。',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: dsh.textTertiary,
                      ),
                    )
                  : SelectableText(
                      logs,
                      style: AppType.monoSmall(
                        color: dsh.codeWellFg,
                      ).copyWith(fontSize: 11.5),
                    ),
            ),
          ),
        ),
      ],
    );
  }
}

class AboutPage extends ConsumerWidget {
  const AboutPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sys = ref.watch(systemToolsProvider);
    final dev = sys.device;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);

    return AppPage.list(
      title: '关于 AGY Go',
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
          child: Column(
            children: [
              AgyBrandMark(size: 54, color: theme.colorScheme.primary),
              const SizedBox(height: 12),
              Text('AGY Go', style: theme.textTheme.headlineSmall),
              const SizedBox(height: 4),
              Text(
                'v${dev.versionName} (build ${dev.versionCode})',
                style: AppType.tabular(
                  theme.textTheme.bodySmall!.copyWith(color: dsh.textTertiary),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '面向 Google Antigravity CLI 的手机本机 & SSH 远程原生客户端。直连官方二进制与官方 ACP 协议，零反代、零转发。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: dsh.textTertiary,
                  height: 1.5,
                ),
              ),
            ],
          ),
        ),
        SettingsSection(
          title: '开源与致谢',
          children: [
            const InfoRow(label: '开源协议', value: 'GNU AGPL-3.0'),
            const InfoRow(label: 'Linux 用户态运行时', value: 'Appine (AGPL-3.0-or-later)'),
            const InfoRow(label: 'UI 与工作区参考', value: 'DSH Go (AGPL-3.0)'),
            const InfoRow(label: '图标与等宽字体', value: 'Phosphor (MIT) · JetBrains Mono'),
            SettingsTile(
              icon: AppIcons.openLink,
              tint: SettingsHues.help,
              title: 'GitHub 仓库',
              subtitle: 'liyunkkk/agy-go',
              onTap: () => unawaited(
                launchUrl(
                  Uri.parse('https://github.com/liyunkkk/agy-go'),
                  mode: LaunchMode.externalApplication,
                ),
              ),
            ),
            SettingsTile(
              icon: AppIcons.checkUpdate,
              tint: SettingsHues.help,
              title: '检查应用更新',
              subtitle: '查询最新版本并在应用内下载安装',
              onTap: () => unawaited(showUpdateSheet(context, ref)),
            ),
          ],
        ),
      ],
    );
  }
}

/// In-app update sheet checking GitHub latest release & invoking Android APK installer.
Future<void> showUpdateSheet(BuildContext context, WidgetRef ref) {
  unawaited(ref.read(systemToolsProvider.notifier).checkAppUpdate());
  return showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (sheet) => const _UpdateSheetBody(),
  );
}

class _UpdateSheetBody extends ConsumerWidget {
  const _UpdateSheetBody();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sys = ref.watch(systemToolsProvider);
    final rel = sys.latestRelease;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SheetHeader('检查应用更新'),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '当前版本：v${sys.device.versionName} (build ${sys.device.versionCode})',
                    style: AppType.monoLabel(color: dsh.textTertiary),
                  ),
                  const SizedBox(height: 12),
                  if (sys.checkingUpdate)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 20),
                      child: Center(child: CircularProgressIndicator.adaptive()),
                    )
                  else ...[
                    if (sys.updateError != null) ...[
                      Text(
                        rel != null
                            ? '操作失败：${sys.updateError}'
                            : '检查失败：${sys.updateError}',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: dsh.danger,
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (rel != null) ...[
                      Text(
                        rel.isNewer ? '发现新版本 ${rel.tagName}' : '当前已是最新版本',
                        style: theme.textTheme.titleMedium,
                      ),
                      if (rel.releaseNotes.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(
                          rel.releaseNotes,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: dsh.textTertiary,
                            height: 1.5,
                          ),
                        ),
                      ],
                      const SizedBox(height: 14),
                      if (rel.isNewer && rel.apkUrl != null)
                        FilledButton.icon(
                          icon: sys.installingUpdate
                              ? const SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(AppIcons.download, size: 18),
                          label: Text(
                            sys.installingUpdate ? '下载安装中…' : '下载并安装更新',
                          ),
                          onPressed: sys.installingUpdate
                              ? null
                              : () => unawaited(
                                  ref
                                      .read(systemToolsProvider.notifier)
                                      .downloadAndInstallUpdate(),
                                ),
                        )
                      else
                        OutlinedButton.icon(
                          icon: const Icon(AppIcons.refresh, size: 17),
                          label: const Text('重新检查'),
                          onPressed: () => unawaited(
                            ref
                                .read(systemToolsProvider.notifier)
                                .checkAppUpdate(),
                          ),
                        ),
                    ] else if (sys.updateError != null)
                      OutlinedButton.icon(
                        icon: const Icon(AppIcons.refresh, size: 17),
                        label: const Text('重新检查'),
                        onPressed: () => unawaited(
                          ref
                              .read(systemToolsProvider.notifier)
                              .checkAppUpdate(),
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
