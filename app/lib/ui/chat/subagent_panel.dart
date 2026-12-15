import 'package:acp_client/acp_client.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/theme.dart';

/// Parsed subagent / swarm invocation extracted from ACP tool calls.
class SubagentNode {
  const SubagentNode({
    required this.id,
    required this.toolCallId,
    required this.role,
    required this.typeName,
    required this.status,
    this.promptSummary = '',
    this.outputSummary = '',
  });

  final String id;
  final String toolCallId;
  final String role;
  final String typeName;
  final AcpToolStatus status;
  final String promptSummary;
  final String outputSummary;
}

bool _isSubagentToolCall(AcpToolCall tc) {
  final title = tc.title.trim().toLowerCase();
  if (title.contains('invoke_subagent') ||
      title.contains('subagent') ||
      title.contains('swarm') ||
      title.contains('子代理') ||
      title.contains('子智能体')) {
    return true;
  }
  final input = tc.rawInput;
  if (input is Map) {
    if (input.containsKey('Subagents') ||
        input.containsKey('subagents') ||
        (input.containsKey('TypeName') && input.containsKey('Role')) ||
        (input.containsKey('action') &&
            input['action'] == 'add' &&
            input.containsKey('brief'))) {
      return true;
    }
  }
  return false;
}

String _extractOutputSnippet(AcpToolCall tc) {
  final raw = tc.rawOutput;
  if (raw is String && raw.trim().isNotEmpty) {
    return raw.trim();
  }
  if (raw is Map) {
    final text = raw['summary'] ?? raw['result'] ?? raw['output'] ?? raw['message'];
    if (text is String && text.trim().isNotEmpty) return text.trim();
  }
  for (final c in tc.content) {
    if (c is AcpBlockToolContent && c.block is AcpTextBlock) {
      final text = (c.block as AcpTextBlock).text.trim();
      if (text.isNotEmpty) return text;
    }
  }
  return '';
}

/// Extracts all subagent / swarm nodes from a list of ACP [toolCalls].
List<SubagentNode> extractSubagentNodes(List<AcpToolCall> toolCalls) {
  final nodes = <SubagentNode>[];
  for (final tc in toolCalls) {
    if (!_isSubagentToolCall(tc)) continue;
    final output = _extractOutputSnippet(tc);
    final input = tc.rawInput;
    if (input is Map) {
      final subList = input['Subagents'] ?? input['subagents'];
      if (subList is List && subList.isNotEmpty) {
        var idx = 0;
        for (final entry in subList) {
          if (entry is Map) {
            final role =
                (entry['Role'] ?? entry['role'] ?? 'Subagent ${idx + 1}')
                    .toString()
                    .trim();
            final typeName =
                (entry['TypeName'] ?? entry['typeName'] ?? 'agent')
                    .toString()
                    .trim();
            final prompt = (entry['Prompt'] ?? entry['prompt'] ?? '')
                .toString()
                .trim();
            nodes.add(
              SubagentNode(
                id: '${tc.toolCallId}_$idx',
                toolCallId: tc.toolCallId,
                role: role.isEmpty ? 'Subagent ${idx + 1}' : role,
                typeName: typeName.isEmpty ? 'agent' : typeName,
                status: tc.status,
                promptSummary: prompt,
                outputSummary: output,
              ),
            );
            idx++;
          }
        }
        continue;
      }

      // Single swarm add or single subagent map.
      final role =
          (input['Role'] ?? input['role'] ?? input['name'] ?? tc.title)
              .toString()
              .trim();
      final typeName =
          (input['TypeName'] ?? input['typeName'] ?? input['action'] ?? 'subagent')
              .toString()
              .trim();
      final prompt =
          (input['Prompt'] ?? input['prompt'] ?? input['brief'] ?? '')
              .toString()
              .trim();
      nodes.add(
        SubagentNode(
          id: tc.toolCallId,
          toolCallId: tc.toolCallId,
          role: role.isEmpty ? 'Subagent' : role,
          typeName: typeName.isEmpty ? 'subagent' : typeName,
          status: tc.status,
          promptSummary: prompt,
          outputSummary: output,
        ),
      );
      continue;
    }

    nodes.add(
      SubagentNode(
        id: tc.toolCallId,
        toolCallId: tc.toolCallId,
        role: tc.title.trim().isNotEmpty ? tc.title.trim() : 'Subagent',
        typeName: 'subagent',
        status: tc.status,
        outputSummary: output,
      ),
    );
  }
  return nodes;
}

/// Compact expandable subagent lineage & concurrency card displayed inline in
/// chat turns and inside `SessionDetailPage`.
class SubagentLineageCard extends StatefulWidget {
  const SubagentLineageCard({
    super.key,
    required this.nodes,
    this.initiallyExpanded = false,
  });

  final List<SubagentNode> nodes;
  final bool initiallyExpanded;

  @override
  State<SubagentLineageCard> createState() => _SubagentLineageCardState();
}

class _SubagentLineageCardState extends State<SubagentLineageCard> {
  late bool _expanded = widget.initiallyExpanded ||
      widget.nodes.any((n) => n.status.isActive);

  @override
  Widget build(BuildContext context) {
    if (widget.nodes.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);

    final total = widget.nodes.length;
    final active = widget.nodes.where((n) => n.status.isActive).length;
    final done =
        widget.nodes.where((n) => n.status == AcpToolStatus.completed).length;
    final failed =
        widget.nodes.where((n) => n.status == AcpToolStatus.failed).length;
    final progress = total == 0 ? 0.0 : (done + failed) / total;

    return GlassSurface(
      key: const ValueKey('subagent-lineage-card'),
      tier: GlassTier.card,
      borderRadius: AppShape.radiusMd,
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Row(
              children: [
                Icon(
                  AppIcons.subagents,
                  size: 16,
                  color: active > 0 ? scheme.primary : dsh.success,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    active > 0
                        ? '子代理协作 · 运行中 $active / 共 $total'
                        : '子代理协作 · 已完成 $done / $total${failed > 0 ? '（失败 $failed）' : ''}',
                    style: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Icon(
                  _expanded ? AppIcons.collapse : AppIcons.expand,
                  size: 16,
                  color: dsh.textTertiary,
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: active > 0 && progress == 0 ? null : progress,
              minHeight: 3,
              backgroundColor: scheme.onSurface.withValues(alpha: 0.08),
            ),
          ),
          if (_expanded) ...[
            const SizedBox(height: 10),
            for (var i = 0; i < widget.nodes.length; i++)
              _SubagentTreeRow(
                node: widget.nodes[i],
                isLast: i == widget.nodes.length - 1,
              ),
          ],
        ],
      ),
    );
  }
}

class _SubagentTreeRow extends StatelessWidget {
  const _SubagentTreeRow({required this.node, required this.isLast});

  final SubagentNode node;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final color = switch (node.status) {
      AcpToolStatus.inProgress => scheme.primary,
      AcpToolStatus.paused || AcpToolStatus.pending => dsh.warning,
      AcpToolStatus.failed => dsh.danger,
      AcpToolStatus.cancelled => dsh.textTertiary,
      AcpToolStatus.completed => dsh.success,
    };
    final statusText = switch (node.status) {
      AcpToolStatus.inProgress => '运行中',
      AcpToolStatus.paused => '待确认',
      AcpToolStatus.pending => '等待中',
      AcpToolStatus.failed => '失败',
      AcpToolStatus.cancelled => '已取消',
      AcpToolStatus.completed => '完成',
    };

    return Padding(
      padding: EdgeInsets.only(bottom: isLast ? 0 : 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 18,
            child: Column(
              children: [
                const SizedBox(height: 4),
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                ),
                if (!isLast)
                  Container(
                    width: 1.5,
                    height: 26,
                    color: scheme.outlineVariant.withValues(alpha: 0.5),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        node.role,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.onSurface.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        node.typeName,
                        style: AppType.monoLabel(
                          color: dsh.textTertiary,
                        ).copyWith(fontSize: 10),
                      ),
                    ),
                    const Spacer(),
                    Text(
                      statusText,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: color,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                if (node.promptSummary.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      node.promptSummary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontSize: 11.5,
                      ),
                    ),
                  ),
                if (node.outputSummary.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      node.outputSummary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.monoLabel(
                        color: dsh.textTertiary,
                      ).copyWith(fontSize: 10.5),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
