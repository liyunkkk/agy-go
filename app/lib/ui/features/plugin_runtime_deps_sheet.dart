import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/agy_config_state.dart';
import '../../state/plugin_preflight.dart';
import '../../state/runtime_state.dart';
import '../../state/settings_state.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../terminal/terminal_screen.dart';
import '../theme/theme.dart';

/// Opens the one-tap Plugin Runtime Dependencies installer sheet for Appine
/// Debian 13 and PRoot Ubuntu (installing `curl`, `git`, `jq`, `python3`,
/// `nodejs`/`npm`, or any plugin-specific missing apt tools with live logs).
Future<bool> showPluginRuntimeDepsSheet(
  BuildContext context,
  WidgetRef ref, {
  List<String> highlightTools = const [],
}) async {
  unawaited(ref.read(runtimeToolchainProvider.notifier).refresh());
  final changed = await showAppSheet<bool>(
    context,
    isScrollControlled: true,
    builder: (_) => _PluginRuntimeDepsSheet(highlightTools: highlightTools),
  );
  return changed == true;
}

class _PluginRuntimeDepsSheet extends ConsumerStatefulWidget {
  const _PluginRuntimeDepsSheet({this.highlightTools = const []});

  final List<String> highlightTools;

  @override
  ConsumerState<_PluginRuntimeDepsSheet> createState() =>
      _PluginRuntimeDepsSheetState();
}

class _PluginRuntimeDepsSheetState
    extends ConsumerState<_PluginRuntimeDepsSheet> {
  static const _displayTools = <(String, String)>[
    ('curl', '网络下载与 HTTP 脚本'),
    ('git', 'Git 仓库与克隆工具'),
    ('jq', 'JSON 命令行解析'),
    ('python3', 'Python 插件脚本（273 个脚本）'),
    ('node', 'Node.js / npm（18 个 stdio MCP）'),
    ('gh', 'GitHub 官方 CLI'),
  ];

  bool _installing = false;
  bool _installedAny = false;
  int? _lastExitCode;
  final _logs = <String>[];
  final _logScroll = ScrollController();

  @override
  void dispose() {
    _logScroll.dispose();
    super.dispose();
  }

  Future<void> _installTools(List<String> tools) async {
    if (_installing) return;
    setState(() {
      _installing = true;
      _lastExitCode = null;
      _logs.clear();
    });
    final runtime = ref.read(localRuntimeProvider).status;
    try {
      final code = await installRuntimeToolsInContainer(
        runtime: runtime,
        tools: tools,
        onLog: (line) {
          if (!mounted) return;
          setState(() {
            _logs.add(line);
            if (_logs.length > 160) {
              _logs.removeRange(0, _logs.length - 160);
            }
          });
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (_logScroll.hasClients) {
              _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
            }
          });
        },
      );
      if (!mounted) return;
      setState(() => _lastExitCode = code);
      await ref.read(runtimeToolchainProvider.notifier).refresh();
      await ref.read(agyConfigProvider.notifier).refresh();
      if (!mounted) return;
      if (code == 0) {
        _installedAny = true;
        showBriefNotice(context, '插件运行库安装完成，已自动刷新插件 MCP 挂载状态');
      } else {
        showBriefNotice(context, '安装退出码 $code，可查看下方日志或点击「在终端安装」');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _lastExitCode = -1;
        _logs.add('安装失败：$e');
      });
      showBriefNotice(context, '安装失败：$e');
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  void _openInTerminal(List<String> tools) {
    final cmd = buildAptInstallCommand(tools);
    Navigator.of(context).pop(_installedAny);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TerminalScreen(initialCommand: cmd),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final toolchain = ref.watch(runtimeToolchainProvider);
    final runtime = ref.watch(localRuntimeProvider).status;
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);
    final isLinux =
        runtime.executionMode == 'appine' || runtime.executionMode == 'proot';
    final containerReady =
        (runtime.executionMode == 'appine' && runtime.appineInstalled) ||
        (runtime.executionMode == 'proot' && runtime.prootInstalled);

    final highlightSet = widget.highlightTools
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet();
    final missingHighlighted = highlightSet
        .where((t) => !toolchain.has(t) && hasAptInstallableTool([t]))
        .toList()
      ..sort();

    return PopScope(
      canPop: !_installing,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_installing) {
          Navigator.of(context).pop(_installedAny);
        }
      },
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const Expanded(child: SheetHeader('插件基础运行库')),
                  IconButton(
                    tooltip: '重新检测',
                    onPressed: _installing
                        ? null
                        : () => unawaited(
                            ref
                                .read(runtimeToolchainProvider.notifier)
                                .refresh(),
                          ),
                    icon: const Icon(AppIcons.refresh, size: 18),
                  ),
                ],
              ),
              Text(
                isLinux
                    ? 'Appine Debian 13 与 PRoot 容器默认保持极简体积，安装常用工具链即可解锁全部 Python / Node / curl 脚本及本地 stdio MCP 插件。'
                    : '当前处于原生 Android Bionic 模式，仅包含基础 POSIX 命令；切换为 Appine Debian 13 即可一键安装完整插件运行库。',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 12),

              // Live tool status grid
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.45),
                  ),
                ),
                child: Column(
                  children: [
                    for (var i = 0; i < _displayTools.length; i++) ...[
                      if (i > 0)
                        Divider(
                          height: 12,
                          color: scheme.outlineVariant.withValues(alpha: 0.35),
                        ),
                      Builder(
                        builder: (context) {
                          final (tool, desc) = _displayTools[i];
                          final installed = toolchain.has(tool);
                          final highlighted = highlightSet.contains(tool);
                          final statusColor = installed
                              ? dsh.success
                              : (highlighted
                                    ? dsh.warning
                                    : dsh.textTertiary);
                          return Row(
                            children: [
                              Icon(
                                installed
                                    ? AppIcons.verified
                                    : (highlighted
                                          ? AppIcons.warning
                                          : AppIcons.command),
                                size: 16,
                                color: statusColor,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                tool,
                                style: const TextStyle(
                                  fontFamily: 'JetBrainsMono',
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  desc,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: statusColor.withValues(alpha: 0.13),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  toolchain.probing && !toolchain.probed
                                      ? '检测中'
                                      : (installed
                                            ? '已安装'
                                            : (highlighted ? '当前缺少' : '未安装')),
                                  style: Theme.of(context).textTheme.labelSmall
                                      ?.copyWith(
                                        color: statusColor,
                                        fontWeight: FontWeight.w600,
                                        fontSize: 10.5,
                                      ),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),

              if (!isLinux) ...[
                FilledButton.icon(
                  key: const ValueKey('runtime-deps-switch-appine'),
                  onPressed: () {
                    Navigator.of(context).pop(false);
                    unawaited(
                      ref
                          .read(localRuntimeProvider.notifier)
                          .switchRuntimeMode(
                            LocalRuntimeMode.appine,
                            autoInstall: !runtime.appineInstalled,
                            autoStartIfInstalled: true,
                          ),
                    );
                    showBriefNotice(context, '正在切换至 Appine Debian 13 运行模式…');
                  },
                  icon: const Icon(AppIcons.engine, size: 16),
                  label: const Text('切换至 Appine Debian 13'),
                ),
              ] else if (!containerReady) ...[
                FilledButton.tonalIcon(
                  onPressed: () => Navigator.of(context).pop(false),
                  icon: const Icon(AppIcons.info, size: 16),
                  label: const Text('请先在「引擎」页完成容器安装'),
                ),
              ] else ...[
                if (missingHighlighted.isNotEmpty) ...[
                  FilledButton.icon(
                    key: const ValueKey('runtime-deps-install-missing'),
                    onPressed: _installing
                        ? null
                        : () => unawaited(_installTools(missingHighlighted)),
                    icon: _installing
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(AppIcons.download, size: 16),
                    label: Text(
                      _installing
                          ? '正在 apt 安装…'
                          : '一键安装当前缺失依赖（${missingHighlighted.join(' / ')}）',
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                FilledButton.tonalIcon(
                  key: const ValueKey('runtime-deps-install-basic'),
                  onPressed: _installing
                      ? null
                      : () =>
                            unawaited(_installTools(kBasicPluginRuntimeTools)),
                  icon: const Icon(AppIcons.download, size: 16),
                  label: Text(
                    toolchain.hasBasicBundle
                        ? '基础运行库已齐备（curl / git / jq / python3）'
                        : '一键安装基础运行库（curl / git / jq / python3）',
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: const ValueKey('runtime-deps-install-full'),
                  onPressed: _installing
                      ? null
                      : () => unawaited(_installTools(kFullPluginRuntimeTools)),
                  icon: const Icon(AppIcons.plugin, size: 16),
                  label: Text(
                    toolchain.hasFullBundle
                        ? '完整运行库已齐备（含 Node.js / npm）'
                        : '一键安装完整运行库（含 Node.js / npm）',
                  ),
                ),
                const SizedBox(height: 6),
                TextButton.icon(
                  key: const ValueKey('runtime-deps-open-terminal'),
                  onPressed: _installing
                      ? null
                      : () => _openInTerminal(
                          missingHighlighted.isNotEmpty
                              ? missingHighlighted
                              : kFullPluginRuntimeTools,
                        ),
                  icon: const Icon(AppIcons.terminal, size: 15),
                  label: const Text('改为在内置终端交互安装'),
                ),
              ],

              if (_logs.isNotEmpty) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Text(
                      _installing
                          ? '安装进度输出'
                          : (_lastExitCode == 0
                                ? '安装完成 (exit 0)'
                                : '输出日志 (exit ${_lastExitCode ?? '?'})'),
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: _lastExitCode == 0
                            ? dsh.success
                            : (_lastExitCode != null && _lastExitCode != 0
                                  ? scheme.error
                                  : scheme.primary),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (_installing) ...[
                      const SizedBox(width: 8),
                      const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 1.8),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 6),
                Container(
                  height: 150,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.55,
                    ),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.45),
                    ),
                  ),
                  child: ListView.builder(
                    controller: _logScroll,
                    itemCount: _logs.length,
                    itemBuilder: (_, i) => Text(
                      _logs[i],
                      style: const TextStyle(
                        fontFamily: 'JetBrainsMono',
                        fontSize: 11,
                        height: 1.35,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
