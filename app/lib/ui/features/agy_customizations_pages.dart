// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.
// Native Antigravity CLI (`agy`) customizations: Custom Agents, Lifecycle Hooks (`hooks.json`), and Plugins (`plugin.json` / `config.json`).

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/agy_config_state.dart';
import '../../state/plugin_detail_state.dart';
import '../../state/plugin_marketplace_state.dart';
import '../../state/plugin_preflight.dart';
import '../../state/settings_state.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../common/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';
import 'plugin_brand_icon.dart';
import 'plugin_marketplace_view.dart';
import 'plugin_runtime_deps_sheet.dart';

// ─────────────────────────────────────────────────────────────────────────────
// 1. Custom Agents Management Page (/agents)
// ─────────────────────────────────────────────────────────────────────────────

class CustomAgentsPage extends ConsumerWidget {
  const CustomAgentsPage({super.key});

  static const _presets = <({
    String name,
    String label,
    String desc,
    String body,
  })>[
    (
      name: 'code-reviewer',
      label: '代码审查',
      desc: '审查代码改动中的逻辑缺陷、并发安全与边界条件',
      body:
          '# Code Reviewer\n\n专注于严格审查变更：\n- 优先排查逻辑 bug、空指针、并发竞争与权限绕过；\n- 仅输出高置信度问题与具体修复建议，避免空泛点评。',
    ),
    (
      name: 'architect',
      label: '架构设计',
      desc: '先调研代码库并给出清晰模块拆分、数据流与风险权衡方案',
      body:
          '# Architecture Advisor\n\n在动手写代码前：\n- 梳理现有模块边界与关键调用链；\n- 给出 1~2 套权衡清晰的落地设计，标注兼容性与回归风险。',
    ),
    (
      name: 'doc-writer',
      label: '文档助手',
      desc: '整理 README、接口文档与变更说明，确保与真实代码一致',
      body:
          '# Documentation Specialist\n\n编写精炼、与源码一致的技术文档：\n- 所有文件路径、命令与配置字段均以实际代码为准；\n- 避免冗余套话，突出快速上手与常见问题。',
    ),
  ];

  Future<void> _showEditSheet(
    BuildContext context,
    WidgetRef ref, {
    AgyCustomAgentItem? initial,
  }) async {
    final saved = await showAppSheet<bool>(
      context,
      isScrollControlled: true,
      builder: (_) => _CustomAgentEditSheet(
        initial: initial,
        presets: _presets,
      ),
    );
    if (saved == true && context.mounted) {
      showBriefNotice(context, '已保存 Custom Agent，新会话自动生效');
    }
  }

  Future<void> _confirmDelete(
    BuildContext context,
    WidgetRef ref,
    AgyCustomAgentItem item,
  ) async {
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text('删除 Custom Agent「${item.name}」？'),
        content: Text('将删除文件：\n${item.filePath}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(d).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(d).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await ref.read(agyConfigProvider.notifier).deleteCustomAgent(item);
      if (context.mounted) showBriefNotice(context, '已删除 ${item.name}');
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final config = ref.watch(agyConfigProvider);

    return AppPage.list(
      title: '自定义 Agents',
      subtitle: const Text(
        '管理 ~/.gemini/config/agents 与工作区 .agents/agents 中的专职智能体',
      ),
      actions: [
        GlassIconButton(
          icon: AppIcons.refresh,
          tooltip: '重新扫描',
          onPressed: () =>
              unawaited(ref.read(agyConfigProvider.notifier).refresh()),
        ),
        GlassIconButton(
          icon: AppIcons.add,
          tooltip: '新建 Agent',
          onPressed: () => unawaited(_showEditSheet(context, ref)),
        ),
      ],
      children: [
        if (config.customAgents.isEmpty)
          EmptyView(
            icon: AppIcons.subagents,
            title: '还没有自定义 Agent',
            message:
                'Custom Agents 可将代码审查、架构规划或排障等角色拆分为独立 Markdown 配置（含 mainAgent / subagent 开关），由官方 Antigravity 原生发现并调度。',
            actionLabel: '新建第一个 Agent',
            onAction: () => unawaited(_showEditSheet(context, ref)),
          )
        else
          ListPageCard(
            title: '已发现的 Custom Agents (${config.customAgents.length})',
            children: [
              for (final agent in config.customAgents)
                ListPageRow(
                  icon: AppIcons.subagents,
                  title: agent.name,
                  titleNote: [
                    agent.scope == 'workspace' ? '工作区' : '全局',
                    if (agent.mainAgent) 'Main',
                    if (agent.subagent) 'Sub',
                  ].join(' · '),
                  subtitle: agent.description,
                  subtitleMaxLines: 2,
                  onTap: () =>
                      unawaited(_showEditSheet(context, ref, initial: agent)),
                  onLongPress: () =>
                      unawaited(_confirmDelete(context, ref, agent)),
                ),
            ],
          ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 2. Lifecycle Hooks Management Page (/hooks)
// ─────────────────────────────────────────────────────────────────────────────

class HooksPage extends ConsumerStatefulWidget {
  const HooksPage({super.key});

  @override
  ConsumerState<HooksPage> createState() => _HooksPageState();
}

class _HooksPageState extends ConsumerState<HooksPage> {
  int _tab = 0; // 0 = list, 1 = raw hooks.json
  bool _rawGlobal = true;
  final _rawCtrl = TextEditingController();
  bool _rawSynced = false;

  static const _templates = <({
    String name,
    String label,
    String event,
    String matcher,
    String command,
  })>[
    (
      name: 'command-audit',
      label: '命令审计 (PreToolUse)',
      event: 'PreToolUse',
      matcher: 'run_command',
      command: 'echo \'{"decision":"allow"}\'',
    ),
    (
      name: 'post-run-check',
      label: '后置检查 (PostToolUse)',
      event: 'PostToolUse',
      matcher: 'run_command',
      command: 'echo \'{}\'',
    ),
    (
      name: 'session-banner',
      label: '开场提示 (SessionStart)',
      event: 'SessionStart',
      matcher: '',
      command:
          'echo \'{"injectSteps":[{"systemMessage":{"systemMessage":"当前在 AGY Go 移动端会话中，回答请精炼清晰。"}}]}\'',
    ),
  ];

  @override
  void dispose() {
    _rawCtrl.dispose();
    super.dispose();
  }

  void _syncRawEditor(AgyConfigState config) {
    _rawCtrl.text =
        _rawGlobal ? config.globalHooksJson : config.workspaceHooksJson;
    _rawSynced = true;
  }

  Future<void> _showEditHookSheet({AgyHookEntry? initial}) async {
    final saved = await showAppSheet<bool>(
      context,
      isScrollControlled: true,
      builder: (_) => _EditHookSheet(
        initial: initial,
        templates: _templates,
      ),
    );
    if (saved == true && mounted) {
      _syncRawEditor(ref.read(agyConfigProvider));
      showBriefNotice(context, '已保存 Hook 到 hooks.json');
    }
  }

  Future<void> _confirmDelete(AgyHookEntry entry) async {
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text('删除 Hook「${entry.name}」？'),
        content: Text('将从 ${entry.filePath} 中移除此钩子配置。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(d).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(d).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await ref.read(agyConfigProvider.notifier).deleteHookEntry(entry);
      if (mounted) {
        _syncRawEditor(ref.read(agyConfigProvider));
        showBriefNotice(context, '已删除 ${entry.name}');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(agyConfigProvider);
    final runtimeMode = ref.watch(
      settingsProvider.select((s) => s.localRuntimeMode),
    );
    final dsh = DshColors.of(context);
    if (!_rawSynced && config.loaded) {
      _syncRawEditor(config);
    }

    return AppPage.list(
      title: '生命周期 Hooks',
      subtitle: const Text('配置 ~/.gemini/config/hooks.json 与工作区 .agents/hooks.json'),
      actions: [
        GlassIconButton(
          icon: AppIcons.refresh,
          tooltip: '重新读取',
          onPressed: () async {
            await ref.read(agyConfigProvider.notifier).refresh();
            if (!context.mounted) return;
            _syncRawEditor(ref.read(agyConfigProvider));
            showBriefNotice(context, '已重新加载 hooks.json');
          },
        ),
        if (_tab == 0)
          GlassIconButton(
            icon: AppIcons.add,
            tooltip: '新建 Hook',
            onPressed: () => unawaited(_showEditHookSheet()),
          ),
      ],
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: SegmentedPill<int>(
            selected: _tab,
            onChanged: (v) {
              setState(() => _tab = v);
              if (v == 1) _syncRawEditor(ref.read(agyConfigProvider));
            },
            segments: [
              PillSegment(0, 'Hooks (${config.hooks.length})'),
              const PillSegment(1, '原始 hooks.json'),
            ],
          ),
        ),
        if (_tab == 0) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              switch (runtimeMode) {
                LocalRuntimeMode.droidspaces =>
                  '当前为 Droidspaces 原生 Linux 容器模式：Hook 命令以原生内核性能运行，可使用完整 bash / python3 / git / node 等工具链。',
                LocalRuntimeMode.nativeBionic =>
                  '当前为原生 Bionic 备用模式：Hook 命令通过 /system/bin/sh 执行，如需 python3 / git / node 脚本建议切换回 Droidspaces 容器。',
              },
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: dsh.textTertiary,
                height: 1.4,
              ),
            ),
          ),
          if (config.hooks.isEmpty)
            EmptyView(
              icon: AppIcons.workflow,
              title: '尚未配置生命周期 Hook',
              message:
                  '支持官方 PreToolUse / PostToolUse / SessionStart / PreInvocation / PostInvocation / Stop 事件，用于在工具调用前后执行拦截、审计或自动格式化脚本。',
              actionLabel: '新建第一个 Hook',
              onAction: () => unawaited(_showEditHookSheet()),
            )
          else
            ListPageCard(
              title: '已注册 Hooks (${config.hooks.length})',
              children: [
                for (final entry in config.hooks)
                  ListPageRow(
                    icon: AppIcons.workflow,
                    title: entry.name,
                    titleNote:
                        '${entry.scope == 'workspace' ? '工作区' : '全局'} · ${entry.eventLabel}',
                    subtitle: entry.summary,
                    subtitleMaxLines: 2,
                    trailing: LiquidToggle(
                      value: entry.enabled,
                      onChanged: (v) => unawaited(
                        ref
                            .read(agyConfigProvider.notifier)
                            .setHookEnabled(entry, v),
                      ),
                    ),
                    onTap: () => unawaited(_showEditHookSheet(initial: entry)),
                    onLongPress: () => unawaited(_confirmDelete(entry)),
                  ),
              ],
            ),
        ] else ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: SegmentedPill<bool>(
              selected: _rawGlobal,
              onChanged: (v) {
                setState(() => _rawGlobal = v);
                _syncRawEditor(ref.read(agyConfigProvider));
              },
              segments: const [
                PillSegment(true, '全局 hooks.json'),
                PillSegment(false, '工作区 hooks.json'),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _rawGlobal
                      ? config.globalHooksPath
                      : config.workspaceHooksPath,
                  style: AppType.monoLabel(color: dsh.textTertiary),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _rawCtrl,
                  minLines: 12,
                  maxLines: 24,
                  style: AppType.mono(size: 12.5),
                  decoration: const InputDecoration(
                    hintText: '{\n  "my-hook": { ... }\n}',
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: () async {
                    final err = await ref
                        .read(agyConfigProvider.notifier)
                        .saveRawHooksJson(
                          global: _rawGlobal,
                          raw: _rawCtrl.text,
                        );
                    if (!context.mounted) return;
                    showBriefNotice(context, err ?? '已保存 hooks.json');
                  },
                  icon: const Icon(AppIcons.done, size: 17),
                  label: const Text('校验并保存 hooks.json'),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 3. Plugins Management Page (/plugins)
// ─────────────────────────────────────────────────────────────────────────────

class PluginsPage extends ConsumerStatefulWidget {
  const PluginsPage({super.key, this.initialTab = 0});

  final int initialTab;

  @override
  ConsumerState<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends ConsumerState<PluginsPage> {
  late int _tab = widget.initialTab; // 0 = marketplace, 1 = installed, 2 = custom
  bool _rawGlobal = true;
  final _rawCtrl = TextEditingController();
  bool _rawSynced = false;

  @override
  void dispose() {
    _rawCtrl.dispose();
    super.dispose();
  }

  void _syncRaw(AgyConfigState config) {
    _rawCtrl.text = _rawGlobal
        ? config.globalPluginsJson
        : config.workspacePluginsJson;
    _rawSynced = true;
  }

  Future<void> _showCreatePluginSheet() async {
    final created = await showAppSheet<bool>(
      context,
      isScrollControlled: true,
      builder: (_) => const _CreatePluginSheet(),
    );
    if (created == true && mounted) {
      showBriefNotice(context, '已创建插件目录，新会话自动加载');
    }
  }

  Future<void> _confirmUninstall({
    required String pluginId,
    required String displayName,
    required String dirPath,
    AgyPluginItem? localPlugin,
  }) async {
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text('卸载插件「$displayName」？'),
        content: Text(
          dirPath.isNotEmpty
              ? '将调用 agy plugin uninstall 并移除插件目录：\n$dirPath'
              : '将调用 agy plugin uninstall 卸载该插件。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(d).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(d).pop(true),
            child: const Text('卸载'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final res = await ref
          .read(pluginMarketplaceProvider.notifier)
          .uninstallPlugin(pluginId, localPlugin: localPlugin);
      if (mounted) showBriefNotice(context, res.message);
    }
  }

  List<_MergedInstalledPlugin> _buildMergedInstalled(
    AgyConfigState config,
    PluginMarketplaceState market,
  ) {
    final byId = <String, _MergedInstalledPlugin>{};
    for (final local in config.plugins) {
      final key = local.id.toLowerCase();
      byId[key] = _MergedInstalledPlugin(
        id: local.id,
        displayName: local.name,
        description: local.description,
        version: local.version,
        dirPath: local.dirPath,
        enabled: local.enabled,
        scopeLabel: switch (local.scope) {
          'workspace' => '工作区',
          'external' => '外部路径',
          _ => '全局',
        },
        componentBadges: local.componentBadges,
        localPlugin: local,
      );
    }
    for (final cli in market.cliInstalled) {
      final key = cli.name.toLowerCase();
      final existing = byId[key];
      if (existing != null) {
        byId[key] = _MergedInstalledPlugin(
          id: existing.id,
          displayName: existing.displayName,
          description: existing.description,
          version: cli.version.isNotEmpty ? cli.version : existing.version,
          dirPath: existing.dirPath.isNotEmpty ? existing.dirPath : cli.path,
          enabled: cli.enabled,
          scopeLabel: cli.source.isNotEmpty
              ? cli.sourceLabel
              : existing.scopeLabel,
          componentBadges: cli.componentBadges.isNotEmpty
              ? cli.componentBadges
              : existing.componentBadges,
          localPlugin: existing.localPlugin,
          cliPlugin: cli,
        );
      } else {
        byId[key] = _MergedInstalledPlugin(
          id: cli.name,
          displayName: cli.name,
          description: '',
          version: cli.version,
          dirPath: cli.path,
          enabled: cli.enabled,
          scopeLabel: cli.sourceLabel,
          componentBadges: cli.componentBadges,
          cliPlugin: cli,
        );
      }
    }
    final list = byId.values.toList()
      ..sort(
        (a, b) =>
            a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()),
      );
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(agyConfigProvider);
    final market = ref.watch(pluginMarketplaceProvider);
    final toolchain = ref.watch(runtimeToolchainProvider);
    final dsh = DshColors.of(context);
    if (!_rawSynced && config.loaded) {
      _syncRaw(config);
    }

    final installed = _buildMergedInstalled(config, market);

    return AppPage.list(
      title: 'Plugins 插件管理',
      subtitle: const Text(
        'Google Antigravity 官方插件商店、GitHub 直装、凭据配置与启停管理',
      ),
      actions: [
        GlassIconButton(
          icon: AppIcons.refresh,
          tooltip: '刷新商店与已安装插件',
          onPressed: () async {
            await ref
                .read(pluginMarketplaceProvider.notifier)
                .refreshAll(forceCatalog: true);
            if (!context.mounted) return;
            _syncRaw(ref.read(agyConfigProvider));
            showBriefNotice(context, '已刷新官方商店目录与本地插件');
          },
        ),
        GlassIconButton(
          icon: AppIcons.add,
          tooltip: '新建本地插件模板',
          onPressed: () => unawaited(_showCreatePluginSheet()),
        ),
      ],
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: SegmentedPill<int>(
            selected: _tab,
            onChanged: (v) {
              setState(() => _tab = v);
              if (v == 1) {
                unawaited(
                  ref
                      .read(pluginMarketplaceProvider.notifier)
                      .refreshInstalledFromCli(),
                );
              } else if (v == 2) {
                _syncRaw(ref.read(agyConfigProvider));
              }
            },
            segments: [
              const PillSegment(0, '插件商店'),
              PillSegment(1, '已安装 (${installed.length})'),
              const PillSegment(2, '自定义'),
            ],
          ),
        ),
        if (_tab == 0)
          const PluginMarketplaceDiscoverSection()
        else if (_tab == 1) ...[
          ListPageCard(
            children: [
              SettingsTile(
                key: const ValueKey('installed-plugins-runtime-deps-tile'),
                icon: AppIcons.tool,
                tint: 2,
                title: '插件基础运行库',
                subtitle: toolchain.isLinuxContainer
                    ? 'curl · git · jq · python3 · node（解锁脚本与本地 stdio MCP）'
                    : '当前为原生 Bionic，切换至 Appine Debian 13 后可一键安装',
                value: Text(
                  toolchain.probing && !toolchain.probed
                      ? '检测中'
                      : (toolchain.hasFullBundle
                            ? '已齐备'
                            : '${toolchain.installedCoreCount}/5 已装'),
                ),
                onTap: () =>
                    unawaited(showPluginRuntimeDepsSheet(context, ref)),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (installed.isEmpty)
            EmptyView(
              icon: AppIcons.artifacts,
              title: '尚未安装任何插件',
              message:
                  '可前往「插件商店」一键挑选 Google 官方或合作伙伴插件，或通过「自定义」粘贴 GitHub 链接安装，也可创建本地插件模板。',
              actionLabel: '逛一逛官方插件商店',
              onAction: () => setState(() => _tab = 0),
            )
          else
            ListPageCard(
              title: '已安装插件 (${installed.length})',
              children: [
                for (final item in installed) ...[
                  () {
                    final catalogEntry = market.catalog
                        .cast<MarketplacePluginEntry?>()
                        .firstWhere(
                          (e) => e?.id.toLowerCase() == item.id.toLowerCase(),
                          orElse: () => null,
                        );
                    return ListPageRow(
                      key: ValueKey('installed-plugin-${item.id}'),
                      leadingWidth: 44,
                      leading: PluginBrandIcon(
                        pluginId: item.id,
                        displayName: item.displayName,
                        iconUrl: catalogEntry?.iconUrl ?? '',
                        localIconPath: resolveLocalPluginIconPath(item.dirPath),
                        shelf: catalogEntry?.shelf,
                        publisher:
                            catalogEntry?.publisher ??
                            MarketplacePublisher.community,
                        size: 36,
                        borderRadius: 10,
                      ),
                      title: item.displayName,
                      titleNote: [
                        item.scopeLabel,
                        if (item.version.isNotEmpty) 'v${item.version}',
                      ].join(' · '),
                      subtitle: [
                        if (item.description.isNotEmpty) item.description,
                        if (item.componentBadges.isNotEmpty)
                          item.componentBadges.join(' · ')
                        else if (item.dirPath.isNotEmpty)
                          item.dirPath,
                      ].join('\n'),
                      subtitleMaxLines: 2,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (item.dirPath.isNotEmpty)
                            IconButton(
                              key: ValueKey('installed-plugin-cred-${item.id}'),
                              icon: const Icon(AppIcons.apiKey, size: 17),
                              tooltip: '配置凭据 / OAuth',
                              onPressed: () => unawaited(
                                showPluginCredentialsSheet(
                                  context,
                                  ref,
                                  pluginId: item.id,
                                  displayName: item.displayName,
                                  pluginDir: item.dirPath,
                                  iconUrl: catalogEntry?.iconUrl ?? '',
                                  localPlugin: item.localPlugin,
                                  mobileCompat: catalogEntry?.mobileCompat,
                                ),
                              ),
                            ),
                          if (market.busyIds.contains(item.id.toLowerCase()))
                            const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 10),
                              child: SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            )
                          else
                            LiquidToggle(
                              value: item.enabled,
                              onChanged: (v) async {
                                final res = await ref
                                    .read(pluginMarketplaceProvider.notifier)
                                    .setPluginEnabled(
                                      item.id,
                                      v,
                                      localPlugin: item.localPlugin,
                                    );
                                if (!context.mounted) return;
                                if (res.needsCredentialSetup &&
                                    item.dirPath.isNotEmpty) {
                                  await showPluginCredentialsSheet(
                                    context,
                                    ref,
                                    pluginId: item.id,
                                    displayName: item.displayName,
                                    pluginDir: item.dirPath,
                                    iconUrl: catalogEntry?.iconUrl ?? '',
                                    localPlugin: item.localPlugin,
                                    mobileCompat: catalogEntry?.mobileCompat,
                                  );
                                } else if (!res.ok) {
                                  showBriefNotice(context, res.message);
                                }
                              },
                            ),
                        ],
                      ),
                      onTap: () {
                        final targetEntry =
                            catalogEntry ??
                            MarketplacePluginEntry(
                              id: item.id,
                              marketplace: item.cliPlugin?.source.isNotEmpty == true
                                  ? item.cliPlugin!.source
                                  : 'local',
                              displayName: item.displayName,
                              zhSubtitle: item.scopeLabel,
                              description: item.description,
                              publisher: MarketplacePublisher.community,
                              shelf: MarketplaceShelf.devTools,
                            );
                        unawaited(
                          showMarketplacePluginDetailSheet(
                            context,
                            ref,
                            entry: targetEntry,
                            localPlugin: item.localPlugin,
                            cliPlugin: item.cliPlugin,
                          ),
                        );
                      },
                      onLongPress: () => unawaited(
                        _confirmUninstall(
                          pluginId: item.id,
                          displayName: item.displayName,
                          dirPath: item.dirPath,
                          localPlugin: item.localPlugin,
                        ),
                      ),
                    );
                  }(),
                ],
              ],
            ),
        ] else ...[
          const PluginCustomInstallCard(),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: OutlinedButton.icon(
              onPressed: () => unawaited(_showCreatePluginSheet()),
              icon: const Icon(AppIcons.add, size: 17),
              label: const Text('新建本地 Plugin 开发模板'),
            ),
          ),
          const SizedBox(height: 14),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: SegmentedPill<bool>(
              selected: _rawGlobal,
              onChanged: (v) {
                setState(() => _rawGlobal = v);
                _syncRaw(ref.read(agyConfigProvider));
              },
              segments: const [
                PillSegment(true, '全局 plugins.json'),
                PillSegment(false, '工作区 plugins.json'),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _rawGlobal
                      ? config.globalPluginsJsonPath
                      : config.workspacePluginsJsonPath,
                  style: AppType.monoLabel(color: dsh.textTertiary),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _rawCtrl,
                  minLines: 8,
                  maxLines: 18,
                  style: AppType.mono(size: 12.5),
                  decoration: const InputDecoration(
                    hintText:
                        '{\n  "entries": [\n    { "path": "~/shared-plugins" }\n  ]\n}',
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: () async {
                    final err = await ref
                        .read(agyConfigProvider.notifier)
                        .saveRawPluginsJson(
                          global: _rawGlobal,
                          raw: _rawCtrl.text,
                        );
                    if (!context.mounted) return;
                    showBriefNotice(context, err ?? '已保存 plugins.json');
                  },
                  icon: const Icon(AppIcons.done, size: 17),
                  label: const Text('校验并保存 plugins.json'),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _MergedInstalledPlugin {
  const _MergedInstalledPlugin({
    required this.id,
    required this.displayName,
    required this.description,
    required this.version,
    required this.dirPath,
    required this.enabled,
    required this.scopeLabel,
    required this.componentBadges,
    this.localPlugin,
    this.cliPlugin,
  });

  final String id;
  final String displayName;
  final String description;
  final String version;
  final String dirPath;
  final bool enabled;
  final String scopeLabel;
  final List<String> componentBadges;
  final AgyPluginItem? localPlugin;
  final CliInstalledPlugin? cliPlugin;
}

class _CustomAgentEditSheet extends ConsumerStatefulWidget {
  const _CustomAgentEditSheet({
    this.initial,
    required this.presets,
  });

  final AgyCustomAgentItem? initial;
  final List<({String name, String label, String desc, String body})> presets;

  @override
  ConsumerState<_CustomAgentEditSheet> createState() =>
      _CustomAgentEditSheetState();
}

class _CustomAgentEditSheetState extends ConsumerState<_CustomAgentEditSheet> {
  late final TextEditingController _nameCtrl = TextEditingController(
    text: widget.initial?.name ?? '',
  );
  late final TextEditingController _descCtrl = TextEditingController(
    text: widget.initial?.description ?? '',
  );
  late final TextEditingController _bodyCtrl = TextEditingController(
    text: widget.initial?.body ??
        '# Custom Agent\n\n你是一名专职子智能体，请按以下约束完成任务：\n- \n- ',
  );
  late bool _global =
      widget.initial == null ? true : widget.initial!.scope == 'global';
  late bool _mainAgent = widget.initial?.mainAgent ?? true;
  late bool _subagent = widget.initial?.subagent ?? true;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _bodyCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final initial = widget.initial;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetHeader(
                initial == null ? '新建 Custom Agent' : '编辑 ${initial.name}',
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (initial == null) ...[
                      SegmentedPill<bool>(
                        selected: _global,
                        onChanged: (v) => setState(() => _global = v),
                        segments: const [
                          PillSegment(true, '全局 (~/.gemini/config/agents)'),
                          PillSegment(false, '工作区 (.agents/agents)'),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final preset in widget.presets)
                            ChoiceChip(
                              label: Text('模板：${preset.label}'),
                              selected: _nameCtrl.text == preset.name,
                              onSelected: (_) {
                                setState(() {
                                  _nameCtrl.text = preset.name;
                                  _descCtrl.text = preset.desc;
                                  _bodyCtrl.text = preset.body;
                                });
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                    ],
                    TextField(
                      controller: _nameCtrl,
                      enabled: initial == null,
                      style: AppType.mono(size: 13.5),
                      decoration: const InputDecoration(
                        labelText: 'Agent 名称（英文/短横线）',
                        hintText: '例如 code-reviewer 或 db-debugger',
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _descCtrl,
                      decoration: const InputDecoration(
                        labelText: '职责描述（路由与委派依据）',
                        hintText: '一句话说明何时应当调用该 Agent',
                      ),
                    ),
                    const SizedBox(height: 6),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('可作为主智能体启动 (mainAgent)'),
                      subtitle: const Text('允许直接作为主会话角色或 agy --agent 启动'),
                      value: _mainAgent,
                      onChanged: (v) => setState(() => _mainAgent = v),
                    ),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('可被委派为子智能体 (subagent)'),
                      subtitle: const Text('允许主 Agent 动态派发子任务给它'),
                      value: _subagent,
                      onChanged: (v) => setState(() => _subagent = v),
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _bodyCtrl,
                      minLines: 5,
                      maxLines: 12,
                      style: AppType.mono(size: 12.5),
                      decoration: const InputDecoration(
                        labelText: '系统指令正文 (Markdown)',
                      ),
                    ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () async {
                        if (_nameCtrl.text.trim().isEmpty) {
                          showBriefNotice(context, '请输入 Agent 名称');
                          return;
                        }
                        await ref
                            .read(agyConfigProvider.notifier)
                            .saveCustomAgent(
                              name: _nameCtrl.text,
                              description: _descCtrl.text,
                              body: _bodyCtrl.text,
                              mainAgent: _mainAgent,
                              subagent: _subagent,
                              global: _global,
                              existingFilePath: initial?.filePath,
                            );
                        if (context.mounted) Navigator.of(context).pop(true);
                      },
                      child: Text(initial == null ? '创建 agent.md' : '保存修改'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EditHookSheet extends ConsumerStatefulWidget {
  const _EditHookSheet({
    this.initial,
    required this.templates,
  });

  final AgyHookEntry? initial;
  final List<({
    String name,
    String label,
    String event,
    String matcher,
    String command,
  })> templates;

  @override
  ConsumerState<_EditHookSheet> createState() => _EditHookSheetState();
}

class _EditHookSheetState extends ConsumerState<_EditHookSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _matcherCtrl;
  late final TextEditingController _cmdCtrl;
  late final TextEditingController _timeoutCtrl;
  late bool _global;
  late String _event;
  late bool _enabled;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    final firstRule = initial?.rules.firstOrNull;
    final firstHandler = firstRule?.handlers.firstOrNull;
    _nameCtrl = TextEditingController(text: initial?.name ?? '');
    _matcherCtrl = TextEditingController(
      text: firstRule?.matcher ?? 'run_command',
    );
    _cmdCtrl = TextEditingController(text: firstHandler?.command ?? '');
    _timeoutCtrl = TextEditingController(
      text: '${firstHandler?.timeout ?? 30}',
    );
    _global = initial == null ? true : initial.scope == 'global';
    _event = firstRule?.event ?? 'PreToolUse';
    _enabled = initial?.enabled ?? true;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _matcherCtrl.dispose();
    _cmdCtrl.dispose();
    _timeoutCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final initial = widget.initial;
    final isTool = AgyHookEntry.toolEvents.contains(_event);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetHeader(
                initial == null ? '新建 Lifecycle Hook' : '编辑 ${initial.name}',
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (initial == null) ...[
                      SegmentedPill<bool>(
                        selected: _global,
                        onChanged: (v) => setState(() => _global = v),
                        segments: const [
                          PillSegment(true, '全局 (~/.gemini/config)'),
                          PillSegment(false, '工作区 (.agents)'),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final tpl in widget.templates)
                            ChoiceChip(
                              label: Text(tpl.label),
                              selected: _nameCtrl.text == tpl.name,
                              onSelected: (_) {
                                setState(() {
                                  _nameCtrl.text = tpl.name;
                                  _event = tpl.event;
                                  _matcherCtrl.text = tpl.matcher;
                                  _cmdCtrl.text = tpl.command;
                                });
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                    ],
                    TextField(
                      controller: _nameCtrl,
                      enabled: initial == null,
                      style: AppType.mono(size: 13.5),
                      decoration: const InputDecoration(
                        labelText: 'Hook 名称（hooks.json 键名）',
                        hintText: '例如 lint-checker 或 safety-gate',
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '触发生命周期事件',
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final ev in AgyHookEntry.allEvents)
                          ChoiceChip(
                            label: Text(ev),
                            selected: _event == ev,
                            onSelected: (_) => setState(() => _event = ev),
                          ),
                      ],
                    ),
                    if (isTool) ...[
                      const SizedBox(height: 10),
                      TextField(
                        controller: _matcherCtrl,
                        style: AppType.mono(size: 13.5),
                        decoration: const InputDecoration(
                          labelText: '工具正则匹配器 (matcher)',
                          hintText: '例如 * 或 run_command|write_file',
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    TextField(
                      controller: _cmdCtrl,
                      minLines: 2,
                      maxLines: 5,
                      style: AppType.mono(size: 12.5),
                      decoration: const InputDecoration(
                        labelText: 'Shell 命令 (type: command)',
                        hintText: '通过 stdin 接收事件 JSON，stdout 输出结果 JSON',
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _timeoutCtrl,
                      keyboardType: TextInputType.number,
                      style: AppType.mono(size: 13.5),
                      decoration: const InputDecoration(
                        labelText: '超时秒数 (默认 30)',
                      ),
                    ),
                    const SizedBox(height: 6),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('启用此 Hook'),
                      value: _enabled,
                      onChanged: (v) => setState(() => _enabled = v),
                    ),
                    const SizedBox(height: 10),
                    FilledButton(
                      onPressed: () async {
                        if (_nameCtrl.text.trim().isEmpty) {
                          showBriefNotice(context, '请输入 Hook 名称');
                          return;
                        }
                        if (_cmdCtrl.text.trim().isEmpty) {
                          showBriefNotice(context, '请输入执行命令');
                          return;
                        }
                        final timeout =
                            int.tryParse(_timeoutCtrl.text.trim()) ?? 30;
                        await ref
                            .read(agyConfigProvider.notifier)
                            .upsertHookEntry(
                              name: _nameCtrl.text,
                              event: _event,
                              command: _cmdCtrl.text,
                              matcher: isTool ? _matcherCtrl.text : null,
                              timeout: timeout,
                              enabled: _enabled,
                              global: _global,
                            );
                        if (context.mounted) Navigator.of(context).pop(true);
                      },
                      child: const Text('写入 hooks.json'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CreatePluginSheet extends ConsumerStatefulWidget {
  const _CreatePluginSheet();

  @override
  ConsumerState<_CreatePluginSheet> createState() => _CreatePluginSheetState();
}

class _CreatePluginSheetState extends ConsumerState<_CreatePluginSheet> {
  final _nameCtrl = TextEditingController();
  final _descCtrl = TextEditingController();
  final _authorCtrl = TextEditingController();
  bool _global = true;
  bool _includeRules = true;
  bool _includeSkill = true;
  bool _includeHooks = false;
  bool _includeMcp = false;
  bool _includeAgent = false;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _authorCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SheetHeader('创建本地 Plugin 模板'),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SegmentedPill<bool>(
                      selected: _global,
                      onChanged: (v) => setState(() => _global = v),
                      segments: const [
                        PillSegment(true, '全局 (~/.gemini/config/plugins)'),
                        PillSegment(false, '工作区 (.agents/plugins)'),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _nameCtrl,
                      style: AppType.mono(size: 13.5),
                      decoration: const InputDecoration(
                        labelText: '插件名称（目录名）',
                        hintText: '例如 team-dev-kit',
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _descCtrl,
                      decoration: const InputDecoration(
                        labelText: '插件简介（可选）',
                        hintText: '打包团队通用规则、技能与钩子',
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _authorCtrl,
                      decoration: const InputDecoration(
                        labelText: '作者（可选）',
                      ),
                    ),
                    const SizedBox(height: 8),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('包含 Rules (rules/AGENTS.md)'),
                      value: _includeRules,
                      onChanged: (v) => setState(() => _includeRules = v),
                    ),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('包含示例 Skill (skills/*/SKILL.md)'),
                      value: _includeSkill,
                      onChanged: (v) => setState(() => _includeSkill = v),
                    ),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('包含 Custom Agent (agents/*/agent.md)'),
                      value: _includeAgent,
                      onChanged: (v) => setState(() => _includeAgent = v),
                    ),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('包含 Hooks (hooks.json)'),
                      value: _includeHooks,
                      onChanged: (v) => setState(() => _includeHooks = v),
                    ),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('包含 MCP 配置 (mcp_config.json)'),
                      value: _includeMcp,
                      onChanged: (v) => setState(() => _includeMcp = v),
                    ),
                    const SizedBox(height: 10),
                    FilledButton(
                      onPressed: () async {
                        if (_nameCtrl.text.trim().isEmpty) {
                          showBriefNotice(context, '请输入插件名称');
                          return;
                        }
                        await ref
                            .read(agyConfigProvider.notifier)
                            .createPluginScaffold(
                              name: _nameCtrl.text,
                              description: _descCtrl.text,
                              author: _authorCtrl.text,
                              global: _global,
                              includeRules: _includeRules,
                              includeSkill: _includeSkill,
                              includeHooks: _includeHooks,
                              includeMcp: _includeMcp,
                              includeAgent: _includeAgent,
                            );
                        if (context.mounted) Navigator.of(context).pop(true);
                      },
                      child: const Text('生成插件目录与 plugin.json'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
