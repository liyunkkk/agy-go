// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: MIT
// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.

import 'package:acp_client/acp_client.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/theme.dart';
import 'tool_format.dart';

/// Translates ACP tool kind enums to concise Chinese badges.
String localizeToolKindLabel(AcpToolKind kind) => switch (kind) {
  AcpToolKind.execute => '执行命令',
  AcpToolKind.edit => '修改文件',
  AcpToolKind.read => '读取文件',
  AcpToolKind.delete => '删除文件',
  AcpToolKind.move => '移动文件',
  AcpToolKind.search => '搜索',
  AcpToolKind.think => '思考',
  AcpToolKind.fetch => '网络请求',
  AcpToolKind.switchMode => '切换模式',
  AcpToolKind.other => '工具调用',
};

/// Translates common English ACP permission button labels (e.g. `Allow once`,
/// `Allow always`, `Reject once`, `Deny`) into natural Chinese.
String localizePermissionOptionLabel(
  AcpPermissionOption? option, {
  required bool isAllow,
}) {
  if (option == null) return isAllow ? '允许' : '拒绝';
  final raw = option.name.trim();
  final lower = raw.toLowerCase();

  // If the server already returned a Chinese label, preserve it as-is.
  if (RegExp(r'[\u4E00-\u9FFF]').hasMatch(raw)) {
    return raw;
  }

  switch (option.kind) {
    case AcpPermissionOptionKind.allowOnce:
      return '允许本次';
    case AcpPermissionOptionKind.allowAlways:
      return '始终允许';
    case AcpPermissionOptionKind.rejectOnce:
      return '拒绝本次';
    case AcpPermissionOptionKind.rejectAlways:
      return '始终拒绝';
    case AcpPermissionOptionKind.other:
      break;
  }

  if (lower.contains('allow always') ||
      lower.contains('always allow') ||
      lower.contains('always approve') ||
      lower.contains('always proceed')) {
    return '始终允许';
  }
  if (lower.contains('allow for session') ||
      lower.contains('allow session') ||
      lower.contains('this session')) {
    return '本会话允许';
  }
  if (lower.contains('allow once') ||
      lower == 'allow' ||
      lower == 'approve' ||
      lower == 'proceed' ||
      lower == 'accept' ||
      lower == 'yes' ||
      lower == 'ok') {
    return '允许本次';
  }
  if (lower.contains('reject always') ||
      lower.contains('always reject') ||
      lower.contains('always deny')) {
    return '始终拒绝';
  }
  if (lower.contains('reject once') ||
      lower == 'reject' ||
      lower == 'deny' ||
      lower == 'decline' ||
      lower == 'no') {
    return '拒绝';
  }
  if (lower.contains('cancel') || lower.contains('abort')) {
    return '取消';
  }
  return isAllow ? '允许本次' : '拒绝';
}

String _localizeFallbackToolName(String? rawName) {
  final n = rawName?.trim() ?? '';
  if (n.isEmpty) return '执行工具调用';
  if (RegExp(r'[\u4E00-\u9FFF]').hasMatch(n)) return n;
  return switch (n.toLowerCase()) {
    'run_command' || 'bash' || 'shell' || 'execute_command' => '运行终端命令',
    'read_file' || 'view_file' => '读取文件内容',
    'write_file' || 'write_to_file' => '写入文件',
    'edit_file' || 'replace_file_content' || 'multi_replace_file_content' => '编辑文件',
    'delete_file' || 'remove_file' => '删除文件',
    'search_web' || 'web_search' => '网页搜索',
    'fetch_url' || 'read_url_content' => '访问网页链接',
    'find_by_name' || 'grep_search' || 'list_dir' => '检索目录与文件',
    _ => n,
  };
}

/// Approval card mirroring DSH Go's ApprovalCard:
/// 1px warning hairline, shield header, monospace command/path well,
/// equal-width Decline / Allow Once buttons, and low-emphasis Allow All link.
class PermissionCard extends StatelessWidget {
  const PermissionCard({
    super.key,
    required this.pending,
    required this.onSelect,
    required this.onCancel,
    this.onAllowAllForChat,
  });

  final PendingPermission pending;
  final void Function(String optionId) onSelect;
  final VoidCallback onCancel;
  final void Function(String allowOptionId)? onAllowAllForChat;

  String _title(AcpToolCall tc) => switch (tc.kind) {
    AcpToolKind.execute => '允许运行这条命令？',
    AcpToolKind.edit => '允许修改这个文件？',
    AcpToolKind.read => '允许读取这个文件？',
    AcpToolKind.delete => '允许删除文件？',
    AcpToolKind.move => '允许移动或重命名文件？',
    AcpToolKind.search => '允许检索工作区文件？',
    AcpToolKind.fetch => '允许访问外部网络？',
    AcpToolKind.switchMode => '允许切换执行模式？',
    _ => '允许执行此操作？',
  };

  @override
  Widget build(BuildContext context) {
    final req = pending.request;
    final tc = req.toolCall;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final surfaces = DshSurfaces.of(context);

    final allowOpt = req.options.where((o) => o.kind.isAllow).firstOrNull;
    final rejectOpt = req.options.where((o) => !o.kind.isAllow).firstOrNull;
    final formatted = formatToolSummary(tc, compact: false);
    final codeSummary = formatted.isNotEmpty
        ? formatted
        : _localizeFallbackToolName(tc.name);

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      style: surfaces.card.copyWith(
        hairline: dsh.warning.withValues(alpha: 0.55),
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
                Icon(AppIcons.approval, size: 18, color: dsh.warning),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _title(tc),
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: colors.onSurface,
                    ),
                  ),
                ),
                Text(
                  localizeToolKindLabel(tc.kind),
                  style: AppType.monoLabel(color: dsh.textTertiary),
                ),
              ],
            ),
            const SizedBox(height: 10),
            DecoratedBox(
              decoration: ShapeDecoration(
                color: dsh.codeWellBg,
                shape: AppShape.outlined(dsh.codeWellBorder, radius: 12),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                child: Text(
                  tc.kind == AcpToolKind.execute ? '\$ $codeSummary' : codeSummary,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.monoSmall(color: dsh.codeWellFg).copyWith(
                    fontSize: 12.5,
                  ),
                ),
              ),
            ),
            if (tc.locations.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                tc.locations.map((l) => displayToolPath(l.path)).join(', '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppType.monoLabel(color: dsh.textTertiary),
              ),
            ],
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      if (rejectOpt != null) {
                        onSelect(rejectOpt.optionId);
                      } else {
                        onCancel();
                      }
                    },
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 44),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      side: BorderSide(
                        color: colors.outline.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Text(
                      localizePermissionOptionLabel(rejectOpt, isAllow: false),
                    ),
                  ),
                ),
                if (allowOpt != null) ...[
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        onSelect(allowOpt.optionId);
                      },
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 44),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        localizePermissionOptionLabel(allowOpt, isAllow: true),
                      ),
                    ),
                  ),
                ],
              ],
            ),
            if (allowOpt != null && onAllowAllForChat != null) ...[
              const SizedBox(height: 4),
              Center(
                child: TextButton(
                  onPressed: () {
                    HapticFeedback.selectionClick();
                    onAllowAllForChat!(allowOpt.optionId);
                  },
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 34),
                    foregroundColor: dsh.textTertiary,
                    textStyle: theme.textTheme.labelMedium,
                  ),
                  child: const Text('本对话都允许'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
