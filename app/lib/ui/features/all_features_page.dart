// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/app_strings.dart';
import '../../state/chat_state.dart';
import '../../state/sessions_state.dart';
import '../../state/settings_state.dart';
import '../chat/diff_and_output_page.dart';
import '../chat/permission_controls.dart';
import '../chat/session_detail_page.dart';
import '../common/app_sheet.dart' show groupTitleStyle;
import '../common/list_page_row.dart';
import '../common/overview_card.dart';
import '../common/tile_grid.dart';
import '../engine/engine_screen.dart';
import '../pet/starling_pet.dart';
import '../phone/phone_control_screen.dart';
import '../remote/ssh_hosts_screen.dart';
import '../settings/settings_screen.dart';
import '../settings/settings_search_page.dart';
import '../settings/slim_mode_page.dart';
import '../share/share_screen.dart';
import '../shell/page_frame.dart';
import '../shell/session_search_page.dart';
import '../system/keep_alive_screen.dart';
import '../terminal/terminal_screen.dart';
import '../theme/theme.dart';
import '../web/remote_control_sheet.dart';
import '../workspace/workspace_screen.dart';
import '../workspace/workspaces_ui.dart';
import 'activity_heatmap_page.dart';
import 'agy_customizations_pages.dart';
import 'agy_extensions_pages.dart';
import 'schedules_page.dart';

/// All Features hub mirroring DSH Go's AllFeaturesPage (2-column FeatureCard TileGrid).
class AllFeaturesPage extends ConsumerWidget {
  const AllFeaturesPage({super.key});

  void _push(BuildContext context, Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sessions = ref.watch(sessionsProvider);
    final chat = ref.watch(chatProvider);
    final slim = ref.watch(settingsProvider.select((s) => s.slimMode));
    final s = ref.watch(appStringsProvider);
    final current = sessions.currentSession;
    final hasSession = chat.sessionId != null;

    return AppPage.list(
      title: s.allFeatures,
      subtitle: Text(s.allFeaturesSubtitle),
      actions: [
        GlassIconButton(
          icon: AppIcons.search,
          tooltip: s.searchSettings,
          onPressed: () => _push(context, const SettingsSearchPage()),
        ),
      ],
      children: [
        OverviewCard(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          leading: OverviewGlyph(
            hasSession ? AppIcons.chat : AppIcons.conversations,
            tint: hasSession ? 0 : 7,
          ),
          title: Text(
            hasSession
                ? (current != null ? sessions.displayTitle(current) : s.currentChat)
                : s.tr('尚未打开对话', 'No Active Conversation'),
          ),
          subtitle: Text(
            hasSession
                ? s.tr(
                    '点击返回对话，或查看下方对话详情、变更 Diff 与上下文用量',
                    'Tap to return to chat, or inspect details, diffs, and context usage below',
                  )
                : s.tr(
                    '从首页开始新对话，或直接进入下方工具',
                    'Start a new chat from Home, or jump directly into any tool below',
                  ),
          ),
          onTap: hasSession
              ? () => Navigator.of(context).popUntil((r) => r.isFirst)
              : null,
        ),
        _SectionLabel(s.currentChat),
        TileGrid(
          children: [
            FeatureCard(
              icon: AppIcons.sessionDetails,
              tint: 0,
              title: s.tr('对话详情', 'Session Details'),
              subtitle: s.tr('计划清单、工具轨迹与目录', 'Plan, tool trajectory & directories'),
              enabled: hasSession,
              onTap: () => _push(context, const SessionDetailPage()),
            ),
            FeatureCard(
              icon: AppIcons.diff,
              tint: 3,
              title: s.tr('变更 Diff', 'File Diffs'),
              subtitle: s.tr('全屏审阅本对话文件差异', 'Review modified files full-screen'),
              enabled: hasSession,
              onTap: () => _push(
                context,
                DiffViewerPage.fromTranscript(chat.transcript),
              ),
            ),
            FeatureCard(
              icon: AppIcons.diagnostics,
              tint: 1,
              title: s.tr('上下文与用量', 'Context & Quota'),
              subtitle: s.tr('Token 进度条与一键 /compact', 'Token usage & one-tap /compact'),
              enabled: hasSession,
              onTap: () => unawaited(showContextUsageSheet(context, ref)),
            ),
            FeatureCard(
              icon: AppIcons.permissions,
              tint: 4,
              title: s.tr('审批与执行模式', 'Approvals & Mode'),
              subtitle: s.tr('Plan / Auto / YOLO 模式切换', 'Switch Plan / Auto / YOLO modes'),
              onTap: () => unawaited(showApprovalModeSheet(context, ref)),
            ),
            FeatureCard(
              icon: AppIcons.files,
              tint: 5,
              title: s.tr('工作区文件', 'Workspace Files'),
              subtitle: s.tr('浏览、编辑与创建文件', 'Browse, edit & create files'),
              onTap: () => _push(context, const WorkspaceScreen()),
            ),
            if (slim.showTerminal)
              FeatureCard(
                icon: AppIcons.terminal,
                tint: 6,
                title: s.tr('本机 / SSH 终端', 'Local / SSH Terminal'),
                subtitle: s.tr('多标签终端与粘性快捷键条', 'Multi-tab shell & mobile keybar'),
                onTap: () => _push(context, const TerminalScreen()),
              ),
          ],
        ),
        const _SectionLabel('Antigravity 扩展与规则'),
        TileGrid(
          children: [
            FeatureCard(
              icon: AppIcons.plugin,
              tint: 2,
              title: 'MCP 服务',
              subtitle: '管理 Stdio / HTTP / SSE 扩展',
              onTap: () => _push(context, const McpServersPage()),
            ),
            FeatureCard(
              icon: AppIcons.skill,
              tint: 0,
              title: 'Skills 与规则',
              subtitle: '管理 SKILL.md 与 GEMINI.md',
              onTap: () => _push(context, const SkillsAndRulesPage()),
            ),
            FeatureCard(
              icon: AppIcons.subagents,
              tint: 4,
              title: '自定义 Agents',
              subtitle: '管理专职 Main / Subagent 角色',
              onTap: () => _push(context, const CustomAgentsPage()),
            ),
            FeatureCard(
              icon: AppIcons.workflow,
              tint: 3,
              title: '生命周期 Hooks',
              subtitle: '配置 Pre/PostToolUse 与 Stop',
              onTap: () => _push(context, const HooksPage()),
            ),
            FeatureCard(
              icon: AppIcons.artifacts,
              tint: 6,
              title: 'Plugins 插件',
              subtitle: '官方插件商店、GitHub 安装与启停',
              onTap: () => _push(context, const PluginsPage()),
            ),
            FeatureCard(
              icon: AppIcons.configure,
              tint: 5,
              title: '引擎参数',
              subtitle: 'allow/ask/deny 与 settings.json',
              onTap: () => _push(context, const AgyEngineParamsPage()),
            ),
            FeatureCard(
              icon: AppIcons.share,
              tint: 1,
              title: '分享与回放',
              subtitle: '长图卡片、脱敏导出与回放',
              onTap: () => _push(context, const ShareScreen()),
            ),
          ],
        ),
        const _SectionLabel('工作区与主机'),
        TileGrid(
          children: [
            FeatureCard(
              icon: AppIcons.workspace,
              tint: 4,
              title: '工作区管理',
              subtitle: '挂载本机目录、手机存储与分组',
              onTap: () => _push(context, const WorkspacesPage()),
            ),
            FeatureCard(
              icon: AppIcons.search,
              tint: 7,
              title: '搜索对话',
              subtitle: '按标题或工作区路径检索',
              onTap: () async {
                final id = await showSessionSearch(context);
                if (id != null && context.mounted) {
                  ref.read(sessionsProvider.notifier).selectSession(id);
                  Navigator.of(context).popUntil((r) => r.isFirst);
                }
              },
            ),
            FeatureCard(
              icon: AppIcons.engine,
              tint: 0,
              title: '本机引擎',
              subtitle: '安装、启停官方 agy 与认证',
              onTap: () => _push(context, const EngineScreen()),
            ),
            if (slim.showSsh)
              FeatureCard(
                icon: AppIcons.remoteHosts,
                tint: 1,
                title: s.sshHosts,
                subtitle: s.tr('连接 Linux/macOS 远程 agy', 'Connect remote Linux/macOS agy'),
                onTap: () => _push(context, const SshHostsScreen()),
              ),
            FeatureCard(
              icon: AppIcons.webConsole,
              tint: 2,
              title: s.tr('官方网页版', 'Official Web UI'),
              subtitle: s.tr('Remote Control 切换网页版与远程访问', 'Remote Control tunnel & web handoff'),
              onTap: () => unawaited(showRemoteControlSheet(context)),
            ),
          ],
        ),
        _SectionLabel(s.tr('能力与体验', 'Capabilities & Experience')),
        TileGrid(
          children: [
            if (slim.showSchedules)
              FeatureCard(
                icon: AppIcons.scheduled,
                tint: 0,
                title: s.tr('定时自动化任务', 'Scheduled Tasks'),
                subtitle: s.tr('按日/周/间隔自动执行本机 agy 巡检与日报', 'Run automated daily/weekly agy prompts'),
                onTap: () => _push(context, const SchedulesPage()),
              ),
            if (slim.showHeatmap)
              FeatureCard(
                icon: AppIcons.calendar,
                tint: 4,
                title: s.activityHeatmap,
                subtitle: s.tr('52 周对话活跃热力图与连续天数', '52-week conversation heatmap & streaks'),
                onTap: () => _push(context, const ActivityHeatmapPage()),
              ),
            if (slim.showPhoneControl)
              FeatureCard(
                icon: AppIcons.phoneControl,
                tint: 3,
                title: s.phoneControl,
                subtitle: s.tr('无障碍 MCP 服务与安全闸门', 'Accessibility MCP & SafetyGate'),
                onTap: () => _push(context, const PhoneControlScreen()),
              ),
            if (slim.showPet)
              FeatureCard(
                icon: AppIcons.pet,
                tint: 2,
                title: s.pet,
                subtitle: s.tr('状态联动宠物与系统悬浮窗', 'Reactive pixel pet & floating overlay'),
                onTap: () => _push(context, const PetSettingsPage()),
              ),
            FeatureCard(
              icon: AppIcons.keepAlive,
              tint: 5,
              title: s.keepAlive,
              subtitle: s.tr('国产 ROM 保活引导与检查更新', 'Background keep-alive & updates'),
              onTap: () => _push(context, const KeepAliveScreen()),
            ),
            FeatureCard(
              icon: AppIcons.phoneStorage,
              tint: 4,
              title: s.phoneStorageMount,
              subtitle: s.tr('授权挂载 /storage/emulated/0', 'Mount /storage/emulated/0'),
              onTap: () => _push(context, const PhoneStoragePage()),
            ),
          ],
        ),
        _SectionLabel(s.settings),
        ListPageCard(
          children: [
            ListPageRow(
              icon: AppIcons.configure,
              title: s.slimMode,
              subtitle: slim.hiddenCount == 0
                  ? s.tr('按需隐藏不常用功能模块', 'Hide optional feature modules')
                  : s.tr('已隐藏 ${slim.hiddenCount} 个模块', '${slim.hiddenCount} modules hidden'),
              onTap: () => _push(context, const SlimModePage()),
            ),
            ListPageRow(
              icon: AppIcons.settings,
              title: s.tr('全部设置', 'All Settings'),
              subtitle: s.tr('认证、审批、外观壁纸、通知与系统权限', 'Auth, approvals, theme, wallpaper & permissions'),
              onTap: () => _push(context, const SettingsScreen()),
            ),
          ],
        ),
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
    child: Semantics(
      header: true,
      child: Text(text, style: groupTitleStyle(context)),
    ),
  );
}
