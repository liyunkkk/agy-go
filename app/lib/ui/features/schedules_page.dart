import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/schedules_state.dart';
import '../../state/settings_state.dart';
import '../../state/workspaces_state.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../common/overview_card.dart';
import '../common/segmented_pill.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';

/// Local automated schedules page ("定时任务"):
/// lets the user configure recurring or one-shot `agy -p` headless prompts with
/// independent tool-permission levels, manual "立即运行", and persisted run logs.
class SchedulesPage extends ConsumerWidget {
  const SchedulesPage({super.key});

  String _formatDateTime(DateTime? dt) {
    if (dt == null) return '未排程';
    final l = dt.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
  }

  Future<void> _openEditor(
    BuildContext context,
    WidgetRef ref, {
    ScheduledTask? existing,
    String? presetName,
    String? presetPrompt,
    ScheduleFrequency? presetFrequency,
  }) async {
    final defaultWs = ref.read(effectiveWorkingDirProvider);
    final result = await showAppSheet<ScheduledTask>(
      context,
      isScrollControlled: true,
      builder: (_) => _ScheduleEditorSheet(
        existing: existing,
        defaultWorkspace: defaultWs,
        presetName: presetName,
        presetPrompt: presetPrompt,
        presetFrequency: presetFrequency,
      ),
    );
    if (result == null) return;
    await ref.read(schedulesProvider.notifier).upsertTask(result);
    if (context.mounted) {
      showBriefNotice(context, existing == null ? '已创建定时任务' : '已更新定时任务');
    }
  }

  Future<void> _openHistory(
    BuildContext context,
    WidgetRef ref,
    ScheduledTask task,
  ) async {
    await showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheetCtx) {
        final theme = Theme.of(sheetCtx);
        final dsh = DshColors.of(sheetCtx);
        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.78,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 14, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '运行记录 · ${task.name}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      if (task.runs.isNotEmpty)
                        TextButton(
                          onPressed: () async {
                            await ref
                                .read(schedulesProvider.notifier)
                                .clearHistory(task.id);
                            if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                          },
                          child: const Text('清空'),
                        ),
                    ],
                  ),
                ),
                if (task.runs.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: EmptyView(
                      icon: AppIcons.scheduled,
                      title: '暂无运行记录',
                      message: '点击任务卡片的「立即运行」或等待到点自动触发后，执行日志将保存在这里。',
                    ),
                  )
                else
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                      itemCount: task.runs.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, index) {
                        final r = task.runs[index];
                        final body = r.ok
                            ? (r.output.isNotEmpty ? r.output : '（无标准输出）')
                            : (r.error ?? r.output);
                        return Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surfaceContainerHighest
                                .withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: (r.ok ? dsh.success : dsh.danger)
                                  .withValues(alpha: 0.35),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    r.ok ? AppIcons.success : AppIcons.error,
                                    size: 15,
                                    color: r.ok ? dsh.success : dsh.danger,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    '${_formatDateTime(r.startedAt)} · ${(r.durationMs / 1000).toStringAsFixed(1)}s',
                                    style: AppType.monoLabel(
                                      color: dsh.textTertiary,
                                    ),
                                  ),
                                  const Spacer(),
                                  IconButton(
                                    icon: const Icon(AppIcons.copy, size: 16),
                                    tooltip: '复制输出',
                                    onPressed: () {
                                      Clipboard.setData(
                                        ClipboardData(text: body),
                                      );
                                      showBriefNotice(context, '已复制执行输出');
                                    },
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              SelectableText(
                                body,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  fontFamily: 'monospace',
                                  height: 1.45,
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final schedules = ref.watch(schedulesProvider);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final next = schedules.nextUpcoming;

    return AppPage.list(
      title: '定时自动化任务',
      subtitle: const Text('按日/周/固定间隔自动调用本机 agy 执行巡检、日报与自动化脚本'),
      actions: [
        GlassIconButton(
          key: const ValueKey('schedules-add-btn'),
          icon: AppIcons.add,
          tooltip: '新建定时任务',
          onPressed: () => unawaited(_openEditor(context, ref)),
        ),
      ],
      children: [
        OverviewCard(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          leading: const OverviewGlyph(AppIcons.scheduled, tint: 2),
          title: Text(
            schedules.tasks.isEmpty
                ? '尚未配置定时任务'
                : '已启用 ${schedules.enabledCount} / ${schedules.tasks.length} 个任务',
          ),
          subtitle: Text(
            next != null
                ? '下次触发：${next.name}（${_formatDateTime(next.nextRunAt)}）'
                : '任务以独立权限级别运行，完成后发送系统通知并记录输出',
          ),
          onTap: () => unawaited(_openEditor(context, ref)),
        ),
        const SizedBox(height: 12),
        if (schedules.tasks.isEmpty) ...[
          const EmptyView(
            icon: AppIcons.scheduled,
            title: '把重复工作交给定时任务',
            message: '支持每天、每周、每隔 N 小时或单次定时运行 agy 提示词，并保留最近 20 次运行日志。',
          ),
          ListPageCard(
            title: '快速模板',
            children: [
              ListPageRow(
                icon: AppIcons.code,
                title: '每日工作区 Git 巡检',
                subtitle: '每天 09:00 检查未提交改动与测试健康状态',
                onTap: () => unawaited(
                  _openEditor(
                    context,
                    ref,
                    presetName: '每日 Git 巡检',
                    presetPrompt: '检查当前工作区 git status、最近 5 条提交，并汇总未完成改动和风险点。',
                    presetFrequency: ScheduleFrequency.daily,
                  ),
                ),
              ),
              ListPageRow(
                icon: AppIcons.document,
                title: '定期整理项目进度日报',
                subtitle: '每天 18:30 根据提交和改动输出今日小结',
                onTap: () => unawaited(
                  _openEditor(
                    context,
                    ref,
                    presetName: '今日开发日报',
                    presetPrompt: '汇总今天在工作区完成的代码变更、已解决问题以及明天的待办建议，用简洁中文要点输出。',
                    presetFrequency: ScheduleFrequency.daily,
                  ),
                ),
              ),
              ListPageRow(
                icon: AppIcons.time,
                title: '单次延时执行任务',
                subtitle: '设定 3 小时后自动跑一次指定指令',
                onTap: () => unawaited(
                  _openEditor(
                    context,
                    ref,
                    presetName: '延时自动任务',
                    presetPrompt: '按预设要求执行一次状态检查，并把结果整理成简要报告。',
                    presetFrequency: ScheduleFrequency.once,
                  ),
                ),
              ),
            ],
          ),
        ] else ...[
          for (final task in schedules.tasks)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: _ScheduleTaskCard(
                task: task,
                isRunning: schedules.runningIds.contains(task.id),
                nextRunLabel: _formatDateTime(task.nextRunAt),
                lastRunLabel: task.lastRunAt != null
                    ? _formatDateTime(task.lastRunAt)
                    : null,
                onToggle: (v) => unawaited(
                  ref
                      .read(schedulesProvider.notifier)
                      .toggleEnabled(task.id, v),
                ),
                onRunNow: () async {
                  showBriefNotice(context, '正在后台执行「${task.name}」…');
                  final rec = await ref
                      .read(schedulesProvider.notifier)
                      .runNow(task.id);
                  if (!context.mounted || rec == null) return;
                  showBriefNotice(
                    context,
                    rec.ok
                        ? '「${task.name}」执行完成（${(rec.durationMs / 1000).toStringAsFixed(1)}s）'
                        : '「${task.name}」执行失败：${rec.error ?? ''}',
                  );
                },
                onViewLogs: () => unawaited(_openHistory(context, ref, task)),
                onEdit: () =>
                    unawaited(_openEditor(context, ref, existing: task)),
                onDelete: () => unawaited(
                  ref.read(schedulesProvider.notifier).deleteTask(task.id),
                ),
              ),
            ),
        ],
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          child: Text(
            '提示：定时任务通过 Android AlarmManager 在本地调度，建议在「保活与更新」中关闭电池优化以获得更准时的后台触发；未安装本机 agy 时无法执行。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: dsh.textTertiary,
              height: 1.5,
            ),
          ),
        ),
        if (schedules.lastError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Text(
              schedules.lastError!,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ),
      ],
    );
  }
}

class _ScheduleTaskCard extends StatelessWidget {
  const _ScheduleTaskCard({
    required this.task,
    required this.isRunning,
    required this.nextRunLabel,
    required this.lastRunLabel,
    required this.onToggle,
    required this.onRunNow,
    required this.onViewLogs,
    required this.onEdit,
    required this.onDelete,
  });

  final ScheduledTask task;
  final bool isRunning;
  final String nextRunLabel;
  final String? lastRunLabel;
  final ValueChanged<bool> onToggle;
  final VoidCallback onRunNow;
  final VoidCallback onViewLogs;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                AppIcons.scheduled,
                size: 18,
                color: task.enabled ? scheme.primary : dsh.textTertiary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  task.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Switch.adaptive(
                value: task.enabled,
                onChanged: onToggle,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _PillTag(
                text: task.scheduleSummary,
                color: scheme.primary,
              ),
              _PillTag(
                text: task.permission.label,
                color: task.permission.isHighRisk
                    ? dsh.danger
                    : scheme.secondary,
              ),
              if (task.enabled)
                _PillTag(
                  text: '下次 $nextRunLabel',
                  color: dsh.textTertiary,
                ),
              if (lastRunLabel != null)
                _PillTag(
                  text:
                      '上次 ${task.lastOk == true ? '成功' : '失败'} · $lastRunLabel',
                  color: task.lastOk == true ? dsh.success : dsh.danger,
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            task.prompt,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          if (task.workspacePath.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              task.workspacePath,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.monoLabel(color: dsh.textTertiary),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              FilledButton.tonalIcon(
                onPressed: isRunning ? null : onRunNow,
                icon: isRunning
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(AppIcons.play, size: 15),
                label: Text(isRunning ? '运行中…' : '立即运行'),
              ),
              OutlinedButton.icon(
                onPressed: onViewLogs,
                icon: const Icon(AppIcons.document, size: 15),
                label: Text('记录 (${task.runs.length})'),
              ),
              OutlinedButton(
                onPressed: onEdit,
                child: const Text('编辑'),
              ),
              TextButton(
                onPressed: onDelete,
                child: Text('删除', style: TextStyle(color: dsh.danger)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PillTag extends StatelessWidget {
  const _PillTag({required this.text, required this.color});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _ScheduleEditorSheet extends StatefulWidget {
  const _ScheduleEditorSheet({
    required this.defaultWorkspace,
    this.existing,
    this.presetName,
    this.presetPrompt,
    this.presetFrequency,
  });

  final ScheduledTask? existing;
  final String defaultWorkspace;
  final String? presetName;
  final String? presetPrompt;
  final ScheduleFrequency? presetFrequency;

  @override
  State<_ScheduleEditorSheet> createState() => _ScheduleEditorSheetState();
}

class _ScheduleEditorSheetState extends State<_ScheduleEditorSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _promptCtrl;
  late final TextEditingController _wsCtrl;
  late ScheduleFrequency _frequency;
  late int _hour;
  late int _minute;
  late int _weekday;
  late int _intervalHours;
  late AgyToolPermission _permission;
  int _onceDelayMinutes = 180;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _nameCtrl = TextEditingController(
      text: e?.name ?? widget.presetName ?? '',
    );
    _promptCtrl = TextEditingController(
      text: e?.prompt ?? widget.presetPrompt ?? '',
    );
    _wsCtrl = TextEditingController(
      text: e?.workspacePath.isNotEmpty == true
          ? e!.workspacePath
          : widget.defaultWorkspace,
    );
    _frequency = e?.frequency ?? widget.presetFrequency ?? ScheduleFrequency.daily;
    _hour = e?.hour ?? 9;
    _minute = e?.minute ?? 0;
    _weekday = e?.weekday ?? DateTime.monday;
    _intervalHours = e?.intervalHours ?? 6;
    _permission = e?.permission ?? AgyToolPermission.requestReview;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _promptCtrl.dispose();
    _wsCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: _hour, minute: _minute),
    );
    if (picked != null && mounted) {
      setState(() {
        _hour = picked.hour;
        _minute = picked.minute;
      });
    }
  }

  void _save() {
    final prompt = _promptCtrl.text.trim();
    if (prompt.isEmpty) {
      showBriefNotice(context, '请填写要定时执行的指令内容');
      return;
    }
    final now = DateTime.now();
    final onceAt = _frequency == ScheduleFrequency.once
        ? now.add(Duration(minutes: _onceDelayMinutes))
        : null;
    final task = ScheduledTask(
      id: widget.existing?.id ?? 'sched_${now.microsecondsSinceEpoch}',
      name: _nameCtrl.text.trim().isEmpty ? '定时任务' : _nameCtrl.text.trim(),
      prompt: prompt,
      workspacePath: _wsCtrl.text.trim(),
      frequency: _frequency,
      hour: _frequency == ScheduleFrequency.once && onceAt != null
          ? onceAt.hour
          : _hour,
      minute: _frequency == ScheduleFrequency.once && onceAt != null
          ? onceAt.minute
          : _minute,
      weekday: _weekday,
      intervalHours: _intervalHours,
      onceAt: onceAt,
      permission: _permission,
      enabled: widget.existing?.enabled ?? true,
      lastRunAt: widget.existing?.lastRunAt,
      lastOk: widget.existing?.lastOk,
      runs: widget.existing?.runs ?? const [],
    );
    Navigator.of(context).pop(task);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    String two(int n) => n.toString().padLeft(2, '0');
    const weekdays = <(int, String)>[
      (1, '周一'),
      (2, '周二'),
      (3, '周三'),
      (4, '周四'),
      (5, '周五'),
      (6, '周六'),
      (7, '周日'),
    ];

    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 14, 20, bottom + 18),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.existing == null ? '新建定时任务' : '编辑定时任务',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _nameCtrl,
                decoration: const InputDecoration(
                  labelText: '任务名称',
                  hintText: '例如：每日代码巡检',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _promptCtrl,
                minLines: 3,
                maxLines: 6,
                decoration: const InputDecoration(
                  labelText: '执行提示词 (Prompt)',
                  hintText: '描述要让 agy 自动执行的指令…',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _wsCtrl,
                decoration: const InputDecoration(
                  labelText: '工作区目录',
                  hintText: '/root/workspace',
                ),
              ),
              const SizedBox(height: 14),
              Text('触发频率', style: theme.textTheme.labelMedium),
              const SizedBox(height: 6),
              SegmentedPill<ScheduleFrequency>(
                selected: _frequency,
                onChanged: (f) => setState(() => _frequency = f),
                segments: const [
                  PillSegment(ScheduleFrequency.daily, '每天'),
                  PillSegment(ScheduleFrequency.weekly, '每周'),
                  PillSegment(ScheduleFrequency.intervalHours, '间隔'),
                  PillSegment(ScheduleFrequency.once, '单次'),
                ],
              ),
              const SizedBox(height: 10),
              if (_frequency == ScheduleFrequency.daily ||
                  _frequency == ScheduleFrequency.weekly)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(AppIcons.time),
                  title: const Text('触发时间'),
                  trailing: Text(
                    '${two(_hour)}:${two(_minute)}',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  onTap: () => unawaited(_pickTime()),
                ),
              if (_frequency == ScheduleFrequency.weekly)
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final (wd, label) in weekdays)
                      ChoiceChip(
                        label: Text(label),
                        selected: _weekday == wd,
                        onSelected: (_) => setState(() => _weekday = wd),
                      ),
                  ],
                ),
              if (_frequency == ScheduleFrequency.intervalHours)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('每隔 $_intervalHours 小时运行一次'),
                    Slider(
                      value: _intervalHours.toDouble(),
                      min: 1,
                      max: 24,
                      divisions: 23,
                      label: '$_intervalHours 小时',
                      onChanged: (v) =>
                          setState(() => _intervalHours = v.round()),
                    ),
                  ],
                ),
              if (_frequency == ScheduleFrequency.once)
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final (mins, label) in const [
                      (30, '30 分钟后'),
                      (60, '1 小时后'),
                      (180, '3 小时后'),
                      (360, '6 小时后'),
                      (720, '12 小时后'),
                    ])
                      ChoiceChip(
                        label: Text(label),
                        selected: _onceDelayMinutes == mins,
                        onSelected: (_) =>
                            setState(() => _onceDelayMinutes = mins),
                      ),
                  ],
                ),
              const SizedBox(height: 12),
              Text('独立权限级别', style: theme.textTheme.labelMedium),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final perm in AgyToolPermission.values)
                    ChoiceChip(
                      label: Text(perm.label),
                      selected: _permission == perm,
                      onSelected: (_) => setState(() => _permission = perm),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _save,
                child: Text(widget.existing == null ? '保存并启用' : '保存修改'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
