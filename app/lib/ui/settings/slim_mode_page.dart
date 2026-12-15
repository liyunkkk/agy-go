import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/app_strings.dart';
import '../../state/settings_state.dart';
import '../common/brief_notice.dart';
import '../common/overview_card.dart';
import '../common/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';

/// Slim Mode ("精简模式"): lets users hide non-essential feature modules
/// (Phone Control, Starling Pet, SSH, Schedules, Terminal, Activity Heatmap)
/// across QuickPanel, AllFeaturesPage, and Home chat chrome for a focused UI.
class SlimModePage extends ConsumerWidget {
  const SlimModePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slim = ref.watch(settingsProvider.select((s) => s.slimMode));
    final notifier = ref.read(settingsProvider.notifier);
    final s = ref.watch(appStringsProvider);

    return AppPage.list(
      title: s.slimMode,
      subtitle: Text(
        s.tr(
          '按需隐藏不常用功能入口，保持主页、快捷面板与功能中心清爽聚焦',
          'Hide optional modules from navigation and chat chrome for a cleaner, focused workspace',
        ),
      ),
      children: [
        OverviewCard(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          leading: OverviewGlyph(
            AppIcons.configure,
            tint: slim.hiddenCount > 0 ? 4 : 0,
          ),
          title: Text(
            slim.hiddenCount == 0
                ? s.tr('完整模式（全部模块可见）', 'Full Mode (All Modules Visible)')
                : s.tr(
                    '已隐藏 ${slim.hiddenCount} 个可选模块',
                    '${slim.hiddenCount} Optional Modules Hidden',
                  ),
          ),
          subtitle: Text(
            s.tr(
              '隐藏仅收起界面入口，不会删除已配置的数据或停止本机引擎',
              'Hiding only removes UI entries — saved configs and local engine stay intact',
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: FilledButton.tonal(
                  key: const ValueKey('slim-preset-minimal'),
                  onPressed: () async {
                    await notifier.setSlimMode(SlimModeConfig.minimal);
                    if (context.mounted) {
                      showBriefNotice(
                        context,
                        s.tr('已切换为一键极简模式', 'Switched to Minimal preset'),
                      );
                    }
                  },
                  child: Text(s.tr('一键极简', 'Minimal Preset')),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton(
                  key: const ValueKey('slim-preset-full'),
                  onPressed: () async {
                    await notifier.setSlimMode(const SlimModeConfig());
                    if (context.mounted) {
                      showBriefNotice(
                        context,
                        s.tr('已恢复显示全部模块', 'Restored all modules'),
                      );
                    }
                  },
                  child: Text(s.tr('全部恢复', 'Restore All')),
                ),
              ),
            ],
          ),
        ),
        SettingsSection(
          title: s.tr('可选功能模块开关', 'Optional Feature Modules'),
          children: [
            SettingsSwitchTile(
              icon: AppIcons.phoneControl,
              tint: 3,
              title: s.phoneControl,
              subtitle: s.tr('无障碍 / Shizuku 手机操控与虚拟屏入口', 'Accessibility / Shizuku phone automation'),
              value: slim.showPhoneControl,
              onChanged: (v) => unawaited(
                notifier.setSlimMode(slim.copyWith(showPhoneControl: v)),
              ),
            ),
            SettingsSwitchTile(
              icon: AppIcons.pet,
              tint: 2,
              title: s.pet,
              subtitle: s.tr('聊天页内极其喵像素宠物与悬浮窗入口', 'In-app Starling pet and overlay entry'),
              value: slim.showPet,
              onChanged: (v) =>
                  unawaited(notifier.setSlimMode(slim.copyWith(showPet: v))),
            ),
            SettingsSwitchTile(
              icon: AppIcons.remoteHosts,
              tint: 1,
              title: s.sshHosts,
              subtitle: s.tr('SSH 远程 Linux/macOS 主机入口', 'Remote SSH hosts entry'),
              value: slim.showSsh,
              onChanged: (v) =>
                  unawaited(notifier.setSlimMode(slim.copyWith(showSsh: v))),
            ),
            SettingsSwitchTile(
              icon: AppIcons.scheduled,
              tint: 0,
              title: s.schedules,
              subtitle: s.tr('本地定时自动化任务入口', 'Local automated scheduled tasks entry'),
              value: slim.showSchedules,
              onChanged: (v) => unawaited(
                notifier.setSlimMode(slim.copyWith(showSchedules: v)),
              ),
            ),
            SettingsSwitchTile(
              icon: AppIcons.terminal,
              tint: 6,
              title: s.terminal,
              subtitle: s.tr('内置多标签终端入口', 'Embedded multi-tab terminal entry'),
              value: slim.showTerminal,
              onChanged: (v) => unawaited(
                notifier.setSlimMode(slim.copyWith(showTerminal: v)),
              ),
            ),
            SettingsSwitchTile(
              icon: AppIcons.calendar,
              tint: 4,
              title: s.activityHeatmap,
              subtitle: s.tr('52 周对话活跃热力图入口', '52-week conversation activity heatmap'),
              value: slim.showHeatmap,
              onChanged: (v) => unawaited(
                notifier.setSlimMode(slim.copyWith(showHeatmap: v)),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
