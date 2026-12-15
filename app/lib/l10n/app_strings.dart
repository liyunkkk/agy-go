import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../state/settings_state.dart';

/// Bilingual (zh-CN / en) localization table driven by `settingsProvider.localeCode`
/// (`'zh'`, `'en'`, or `'system'`).
class AppStrings {
  const AppStrings({required this.isEn});

  final bool isEn;

  static AppStrings fromLocaleCode(String code) =>
      AppStrings(isEn: code.trim().toLowerCase() == 'en');

  static AppStrings of(BuildContext context) {
    final locale = Localizations.maybeLocaleOf(context);
    return AppStrings(isEn: locale?.languageCode == 'en');
  }

  /// Shorthand inline bilingual selector.
  String tr(String zh, String en) => isEn ? en : zh;

  // Navigation & Top-level titles
  String get settings => tr('设置', 'Settings');
  String get searchSettingsHint =>
      tr('搜索设置、审批、MCP、壁纸…', 'Search settings, approvals, MCP, wallpaper…');
  String get allFeatures => tr('全部功能', 'All Features');
  String get allFeaturesSubtitle => tr(
    '所有 Antigravity 引擎、审批、扩展、工作区与辅助能力',
    'All Antigravity engine, approval, extension, workspace & utility tools',
  );
  String get localEngine => tr('本机引擎', 'Local Engine');
  String get workspaces => tr('工作区', 'Workspaces');
  String get files => tr('文件浏览', 'Files');
  String get sshHosts => tr('SSH 远程主机', 'SSH Hosts');
  String get terminal => tr('远程终端', 'Terminal');
  String get schedules => tr('定时任务', 'Schedules');
  String get activityHeatmap => tr('来过的日子', 'Activity Heatmap');
  String get phoneControl => tr('手机操控', 'Phone Control');
  String get pet => tr('极其喵', 'Starling Pet');
  String get shareReplay => tr('分享与回放', 'Share & Replay');
  String get keepAlive => tr('保活与更新', 'Keep-Alive & Updates');
  String get searchSettings => tr('搜索设置', 'Search Settings');
  String get slimMode => tr('精简模式', 'Slim Mode');
  String get appearance => tr('外观、液态玻璃与壁纸', 'Appearance, Liquid Glass & Wallpaper');
  String get language => tr('界面语言', 'Language');
  String get followSystem => tr('跟随系统', 'System');
  String get theme => tr('界面主题', 'Theme');
  String get themeLight => tr('浅色', 'Light');
  String get themeDark => tr('深色', 'Dark');
  String get sectionAiWorkspace => tr('AI 与工作区', 'AI & Workspace');
  String get sectionAbilities => tr('能力', 'Capabilities');
  String get sectionAppearance => tr('外观', 'Appearance');
  String get sectionGeneral => tr('通用', 'General');
  String get sectionHosts => tr('主机', 'Hosts');
  String get sectionHelp => tr('帮助与关于', 'Help & About');
  String get dynamicWallpaperColor => tr('随壁纸动态取色', 'Dynamic Wallpaper Color');
  String get customAccentColors => tr('自定义主题色', 'Custom Accent Colors');
  String get launcherIcon => tr('桌面应用图标', 'App Launcher Icon');
  String get newChat => tr('新对话', 'New Chat');
  String get currentChat => tr('当前对话', 'Current Chat');
  String get permissions => tr('权限层级', 'Permissions');
  String get notifications => tr('通知与胶囊提醒', 'Notifications & Live Capsule');
  String get systemAccess => tr('系统权限', 'System Permissions');
  String get chatTextSize => tr('聊天字号', 'Chat Text Size');
  String get foldTurns => tr('完成后折叠思考与工具步骤', 'Collapse Thinking & Tools When Done');
  String get keepScreenOn => tr('模型运行时保持屏幕常亮', 'Keep Screen On While Running');
  String get quickPanelSwipe => tr('右侧左滑快捷面板', 'Swipe-Left Quick Panel');
  String get voiceAndTts => tr('语音与朗读', 'Voice & Read Aloud');
  String get phoneStorageMount => tr('手机存储挂载', 'Phone Storage Mount');
  String get mcpServers => tr('MCP 服务管理', 'MCP Servers');
  String get skillsAndRules => tr('Skills 与记忆规则', 'Skills & Rules');
  String get customAgents => tr('自定义 Agents', 'Custom Agents');
  String get hooks => tr('生命周期 Hooks', 'Lifecycle Hooks');
  String get plugins => tr('Plugins 插件管理', 'Plugins');
  String get engineParams => tr('引擎参数与规则 (settings.json)', 'Engine Settings (settings.json)');
  String get authAndEngine => tr('认证与本机引擎', 'Auth & Local Engine');
  String get workspaceManagement => tr('工作区管理', 'Workspace Management');
}

final appStringsProvider = Provider<AppStrings>((ref) {
  final code = ref.watch(settingsProvider.select((s) => s.localeCode));
  return AppStrings.fromLocaleCode(code);
});
